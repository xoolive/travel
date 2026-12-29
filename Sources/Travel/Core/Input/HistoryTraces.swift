import Foundation

/// The trajectory of a past trip, for the map of many trips: from its
/// Flightradar24 track when there is one (quick to read), else from its
/// ADS-B recording (the aircraft found by address or callsign), with the
/// taxiing from the recording (surface positions, kept as received). The
/// airborne part simplified; kept in DuckDB (TraceStore), so that a trip
/// is read once.
enum HistoryTraces {
    /// What to look for in a trip's files.
    struct Request: Sendable {
        var id: String
        var files: [History.File]
        /// The aircraft's address, from its registration.
        var address: String?
        var callsigns: Set<String>
        /// Departure and arrival, when Flighty knows them: positions
        /// outside (other legs of the aircraft) left out.
        var window: ClosedRange<Double>?
        /// Departure and destination airports: surface positions far from
        /// both are wrong.
        var ends: [LatLon] = []
        /// ICAO codes, for the runways.
        var origin: String?
        var destination: String?
    }

    /// Changed when the simplification is: traces read again.
    static let version = 6

    /// Reads recordings; throws when they cannot be read.
    typealias Loader = @Sendable ([URL]) throws -> [Series]

    static let loader: Loader = { try RecordingLoader.load($0, progress: { _ in }) }

    /// Blocking. Nil: no trace (no file, or the aircraft not found), or the
    /// files could not be read (then nothing kept: tried again next time).
    static func trace(_ request: Request, store: TraceStore = .shared, load: Loader = loader) -> TraceStore.Trace? {
        let fr24 = request.files.filter { $0.kind == .flightradar24 && $0.isReadable }
        let adsb = request.files.filter { $0.kind == .adsb && $0.isReadable }
        let files = fr24.isEmpty ? adsb : fr24
        guard !files.isEmpty else { return nil }
        let key = key(request, files: fr24 + adsb)
        if let kept = store.trace(trip: request.id, files: key, version: version) { return kept }
        guard var trace = read(files.map(\.url), request, fr24: !fr24.isEmpty, load: load) else { return nil }
        var complete = true
        // The taxiing is in the recording only (surface positions, BDS 0,6).
        if !fr24.isEmpty, !adsb.isEmpty, trace.points.count >= 2 {
            if let taxi = read(adsb.map(\.url), request, fr24: false, groundOnly: true, load: load) {
                trace = merged(trace, taxi)
            } else {
                complete = false
            }
        }
        let found = trace.points.count >= 2 ? trace : nil
        if complete {
            store.store(trip: request.id, file: files.first.map { relative($0.url) }, files: key,
                        version: version, trace: found)
        }
        return found
    }

    /// What the kept trace depends on: the files (path, size, modification
    /// time: a recording repaired in place is read again) and what is looked
    /// for in them.
    static func key(_ request: Request, files: [History.File]) -> String {
        let fingerprints = files.map { file in
            // Not URL.resourceValues: cached in the URL, it misses a change.
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.url.path)
            let size = (attributes?[.size] as? NSNumber).map { "\($0)" } ?? "?"
            let modified = (attributes?[.modificationDate] as? Date).map { "\($0.timeIntervalSince1970)" } ?? "?"
            return "\(relative(file.url))\t\(size)\t\(modified)"
        }.sorted()
        let criteria = [
            "address=\(request.address ?? "")",
            "callsigns=\(request.callsigns.map { $0.uppercased() }.sorted().joined(separator: ","))",
            "window=\(request.window.map { "\($0.lowerBound)...\($0.upperBound)" } ?? "")",
            "ends=\(request.ends.map { "\($0.latitude),\($0.longitude)" }.joined(separator: ";"))",
            "origin=\(request.origin ?? "")",
            "destination=\(request.destination ?? "")",
        ]
        return (fingerprints + criteria).joined(separator: "\n")
    }

    /// Under the data folder (`rs1090/2025/…`).
    private static func relative(_ url: URL) -> String {
        let base = History.folder.standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }

    /// The flight in the air, from the takeoff to the landing runway's
    /// threshold, simplified; on the ground, the surface positions (BDS
    /// 0,6) near the airports of the trip, all kept; in time order. With
    /// the events found on the full trajectory (runways, go-arounds,
    /// holdings). Nil when the files cannot be read; an empty trace when
    /// they hold no message or not the aircraft.
    private static func read(_ urls: [URL], _ request: Request, fr24: Bool, groundOnly: Bool = false,
                             load: Loader) -> TraceStore.Trace? {
        let series: [Series]
        do {
            series = try load(urls)
        } catch RecordingLoader.LoadError.empty {
            return TraceStore.Trace()
        } catch {
            return nil
        }
        let candidates = series.filter { !$0.positions.isEmpty }
        let mine: Series?
        if fr24 {
            // One aircraft in a Flightradar24 track.
            mine = candidates.max { $0.positions.count < $1.positions.count }
        } else if let address = request.address, let found = candidates.first(where: { $0.id == address }) {
            mine = found
        } else {
            let callsigns = Set(request.callsigns.map { $0.uppercased() })
            mine = candidates.filter { ($0.name?.uppercased()).map(callsigns.contains) ?? false }
                .max { $0.positions.count < $1.positions.count }
        }
        guard let mine else { return TraceStore.Trace() }
        var positions = mine.positions
        if groundOnly { positions = positions.filter(\.surface) }
        if let window = request.window {
            let wide = (window.lowerBound - 1800)...(window.upperBound + 1800)
            let inside = positions.filter { wide.contains($0.t) }
            if inside.count >= 2 || groundOnly { positions = inside }
        }
        let altitudes = latest(positions, mine.channels[Channel.altitude.rawValue], within: 60)
        let tracks = latest(positions, mine.channels[Channel.track.rawValue], within: 10)
        var fixes = zip(positions.indices, positions).map { n, p in
            FlightEvents.Fix(t: p.t, position: LatLon(latitude: p.latitude, longitude: p.longitude),
                             altitude: altitudes[n], track: tracks[n], surface: p.surface)
        }
        // A track from the positions where none was received.
        for n in fixes.indices where fixes[n].track == nil {
            let a = fixes[max(0, n - 1)].position, b = fixes[min(fixes.count - 1, n + 1)].position
            if Geo.distance(a, b) > 20 { fixes[n].track = Geo.bearing(a, b) }
        }
        let events = groundOnly ? [] : FlightEvents.detect(fixes, origin: request.origin, destination: request.destination)
        return trace(fixes, events: events, near: request.ends)
    }

    /// The trace of these positions: in the air between the takeoff and the
    /// threshold of the landing runway (when found; else without the
    /// positions at altitude 0 at either end, Flightradar24's on the
    /// ground), simplified; on the ground, the surface positions.
    private static func trace(_ fixes: [FlightEvents.Fix], events: [FlightEvent], near ends: [LatLon]) -> TraceStore.Trace {
        let takeoff = events.first { $0.kind == .takeoff }?.end
        let landing = events.last { $0.kind == .landing }?.end
        var air = fixes.filter { !$0.surface }
        air = air.filter { fix in
            (takeoff.map { fix.t >= $0 } ?? true) && (landing.map { fix.t <= $0 } ?? true)
        }
        while let first = air.first, first.altitude == 0 { air.removeFirst() }
        while let last = air.last, last.altitude == 0 { air.removeLast() }
        let kept = air.count >= 2
            ? keep(air.map(\.position), altitudes: air.map(\.altitude)).map { air[$0] }
            : []
        let ground = taxiing(fixes.filter(\.surface), near: ends)
        let all = (kept + ground).sorted { $0.t < $1.t }
        return TraceStore.Trace(points: all.map(\.position), altitudes: all.map(\.altitude), ground: all.map(\.surface),
                                times: all.map(\.t), events: events)
    }

    /// The surface positions near an airport of the trip (a position decoded
    /// against the wrong reference lands far away), without lone jumps.
    private static func taxiing(_ fixes: [FlightEvents.Fix], near ends: [LatLon]) -> [FlightEvents.Fix] {
        let near = ends.isEmpty ? fixes : fixes.filter { fix in ends.contains { Geo.distance($0, fix.position) < 8_000 } }
        return near.indices.compactMap { i in
            let previous = i > 0 ? Geo.distance(near[i - 1].position, near[i].position) : 0
            let next = i + 1 < near.count ? Geo.distance(near[i].position, near[i + 1].position) : 0
            // Far from both neighbours: a bad position.
            return previous > 1_000 && next > 1_000 ? nil : near[i]
        }
    }

    /// The taxiing of the recording added to the Flightradar24 trace, in
    /// time order.
    private static func merged(_ trace: TraceStore.Trace, _ taxi: TraceStore.Trace) -> TraceStore.Trace {
        let indices = (trace.times.indices.map { (0, $0, trace.times[$0]) } + taxi.times.indices.map { (1, $0, taxi.times[$0]) })
            .sorted { $0.2 < $1.2 }
        var result = TraceStore.Trace()
        result.events = trace.events
        for (source, n, t) in indices {
            let from = source == 0 ? trace : taxi
            result.points.append(from.points[n])
            result.altitudes.append(from.altitudes[n])
            result.ground.append(from.ground[n])
            result.times.append(t)
        }
        return result
    }

    /// Douglas–Peucker with a tolerance by altitude band, as the 30 Day Map
    /// Challenge's day 27 does (simplify_bands.py): 50 m below FL100, 150 m
    /// up to FL250, 500 m above. The flight is cut into runs of the same
    /// band, each simplified with its tolerance from the previous run's
    /// last point, so that it stays continuous.
    static func simplified(_ points: [LatLon], altitudes: [Double?]) -> TraceStore.Trace {
        let kept = keep(points, altitudes: altitudes)
        return TraceStore.Trace(points: kept.map { points[$0] }, altitudes: kept.map { altitudes[$0] })
    }

    /// The indices `simplified` keeps.
    static func keep(_ points: [LatLon], altitudes: [Double?]) -> [Int] {
        func band(_ altitude: Double?) -> Int {
            guard let altitude else { return 1 }
            return altitude < 10_000 ? 0 : altitude <= 25_000 ? 1 : 2
        }
        let tolerances = [50.0, 150, 500]
        let bands = altitudes.map(band)
        var kept: [Int] = []
        var start = 0
        while start < points.count {
            var stop = start + 1
            while stop < points.count, bands[stop] == bands[start] { stop += 1 }
            let from = max(start - 1, 0)
            let run = Simplify.keep(from..<stop, tolerance: tolerances[bands[start]]) { a, b, p in
                crossTrack(points[p], points[a], points[b])
            }
            for i in run where kept.last.map({ i > $0 }) ?? true { kept.append(i) }
            start = stop
        }
        return kept
    }

    /// The latest sample before each position, if that recent (seconds).
    private static func latest(_ positions: [Position], _ samples: [Sample], within: Double) -> [Double?] {
        var j = 0
        return positions.map { p in
            while j + 1 < samples.count, samples[j + 1].t <= p.t { j += 1 }
            guard j < samples.count, abs(samples[j].t - p.t) < within else { return nil }
            return samples[j].v
        }
    }

    /// Metres from `p` to the segment `a`–`b` (flat, locally).
    private static func crossTrack(_ p: LatLon, _ a: LatLon, _ b: LatLon) -> Double {
        let k = cos(a.latitude * .pi / 180) * 111_320, m = 110_540.0
        let bx = (b.longitude - a.longitude) * k, by = (b.latitude - a.latitude) * m
        let px = (p.longitude - a.longitude) * k, py = (p.latitude - a.latitude) * m
        let l2 = bx * bx + by * by
        guard l2 > 0 else { return hypot(px, py) }
        let f = max(0, min(1, (px * bx + py * by) / l2))
        return hypot(px - f * bx, py - f * by)
    }
}
