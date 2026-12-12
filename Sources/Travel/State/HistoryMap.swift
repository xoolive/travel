import Foundation

/// What the history map draws of a trip, once read.
struct HistoryMapPart: Sendable {
    var airborne: [LatLon]?
    var ground: [[LatLon]]
}

/// The flights of one airport on the history map.
struct HistoryAirportFilter: Sendable, Equatable {
    var code: String
    var departures = true
    var arrivals = true
    /// Runways whose flights are hidden.
    var hiddenTakeoffRunways: Set<String> = []
    var hiddenLandingRunways: Set<String> = []
}

/// How the trips of the history map are bundled and drawn; set in the
/// History section, kept in the user defaults.
struct HistoryMapSettings: Sendable, Codable, Equatable {
    var bundling = Bundling.Settings()
    /// Streams of this many flights or more are drawn in the top colour.
    var colorCap = 8
    /// Fully bundled up to this zoom level…
    var bundledUntilZoom = 6.5
    /// …relaxed into the real trajectories over this many zoom levels.
    var relaxOverZooms = 2.0

    private static let key = "historyMapSettings"

    static func load() -> HistoryMapSettings {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}

/// Trips of the history drawn together: their trajectories bundled into
/// streams coloured by the number of flights, and a great circle for
/// those without one.
struct HistoryMap: Sendable {
    /// Changes with what is drawn (trips, bundling or settings).
    var id = UUID()
    var trips: Int
    /// Departure to destination, for the trips without a trace.
    var circles: [[LatLon]]
    var traced: Bundling.Result?
    /// The simplified trajectories, in the order of `traced`: drawn as they
    /// are once zoomed in.
    var traces: [[LatLon]] = []
    /// The taxiing, as received (surface positions): runs of it.
    var ground: [[LatLon]] = []
    /// What hovering a line shows: the trajectories' trips (in the order
    /// of `traces`), then the great circles'.
    var lines: [Line] = []
    /// The airports of the trips, the busiest first.
    var airports: [Airport]
    var settings = HistoryMapSettings()

    /// A trip, as hovering its line shows it.
    struct Line: Sendable, Equatable {
        var id: String
        /// Flight number.
        var title: String
        /// "TLS → AMS".
        var route: String
        var date: String
        /// Type and registration.
        var aircraft: String?
        /// "RWY 14L → 18R", go-arounds, holdings.
        var runways: String?
        /// No trajectory: the great circle stands for it.
        var circle = false
    }

    struct Airport: Sendable, Equatable {
        /// ICAO when known, else the code given.
        var code: String
        var position: LatLon
        /// Take-offs and landings among the trips.
        var count: Int
    }
}

extension AppState {
    /// Shows all these trips on the map: great circles at once, then the
    /// trajectories read (once, then kept in DuckDB) and bundled.
    /// `aroundHere`: the map centred on the Mac rather than framing them
    /// (all the trips: the world).
    func showHistoryMap(_ entries: [History.Entry], aroundHere: Bool = false) {
        historyMapTask?.cancel()
        let trips = entries.filter { !$0.isCancelled }
        guard !trips.isEmpty else { return closeHistoryMap() }
        historyMapEntries = trips
        historyMapCancelled = entries.filter(\.isCancelled)
        historyMapEvents = [:]
        historyMapParts = [:]
        selectedHistoryAirport = nil
        historyAirportFilter = nil
        let requests = trips.map { entry in
            HistoryTraces.Request(
                id: entry.id, files: entry.files,
                address: entry.flight?.tail.flatMap { database.address(ofRegistration: $0) },
                callsigns: entry.callsigns,
                window: entry.flight.map { $0.departure...max($0.departure, $0.arrival) },
                ends: Self.ends(entry).map { [$0.0, $0.1] } ?? [],
                origin: entry.origin.map(AirportStats.key), destination: entry.destination.map(AirportStats.key))
        }
        composeHistoryMap()
        let airports = historyMap?.airports ?? []
        if aroundHere, let here = myPosition {
            frame(around: here, extent: 2_500_000)
        } else {
            frame(airports.map(\.position))
        }
        historyMapStatus = "Reading trajectories · 0/\(trips.count)"

        historyMapTask = Task { [weak self] in
            var parts: [String: HistoryMapPart] = [:], events: [String: [FlightEvent]] = [:]
            for (n, request) in requests.enumerated() {
                if Task.isCancelled { return }
                let trace = await Task.detached(priority: .userInitiated) { HistoryTraces.trace(request) }.value
                if let trace {
                    // The airborne part bundled; the taxiing drawn as it is.
                    let air = zip(trace.points, trace.ground).filter { !$0.1 }.map(\.0)
                    parts[request.id] = HistoryMapPart(airborne: air.count >= 2 ? air : nil, ground: Self.taxiing(trace))
                    events[request.id] = trace.events
                }
                self?.historyMapStatus = "Reading trajectories · \(n + 1)/\(requests.count)"
            }
            guard let self, !Task.isCancelled else { return }
            self.historyMapEvents = events
            self.historyMapParts = parts
            self.composeHistoryMap()
            await self.bundleHistoryMap()
        }
    }

    /// The trips shown: all, or those of the airport clicked (its
    /// departures, its arrivals, or both).
    private var shownTrips: [History.Entry] {
        guard let filter = historyAirportFilter else { return historyMapEntries }
        return historyMapEntries.filter { entry in
            let events = historyMapEvents[entry.id] ?? []
            func runway(_ kind: FlightEvent.Kind) -> String? {
                events.last { $0.kind == kind && $0.airport == filter.code }?.runway
            }
            let departure = filter.departures && entry.origin.map(AirportStats.key) == filter.code
                && !(runway(.takeoff).map(filter.hiddenTakeoffRunways.contains) ?? false)
            let arrival = filter.arrivals && entry.destination.map(AirportStats.key) == filter.code
                && !(runway(.landing).map(filter.hiddenLandingRunways.contains) ?? false)
            return departure || arrival
        }
    }

    /// The map of the trips shown, from what was read of them: their
    /// trajectories (to bundle again), else great circles.
    private func composeHistoryMap() {
        let trips = shownTrips
        var circles: [[LatLon]] = [], traces: [[LatLon]] = [], ground: [[LatLon]] = []
        var traced: [HistoryMap.Line] = [], circled: [HistoryMap.Line] = []
        for entry in trips {
            let part = historyMapParts[entry.id]
            if let air = part?.airborne {
                traces.append(air)
                traced.append(line(entry))
            } else if let ends = Self.ends(entry) {
                circles.append(Self.greatCircle(ends))
                var line = line(entry)
                line.circle = true
                circled.append(line)
            }
            ground += part?.ground ?? []
        }
        historyMap = HistoryMap(trips: trips.count, circles: circles, traces: traces, ground: ground,
                                lines: traced + circled, airports: Self.airports(trips), settings: historyMapSettings)
    }

    private static let lineDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE d MMM yyyy"
        formatter.locale = Locale(identifier: "en_GB")
        return formatter
    }()

    /// What hovering the trip's line shows.
    private func line(_ entry: History.Entry) -> HistoryMap.Line {
        func code(_ code: String?) -> String { code.map { Airports.entry(code: $0)?.iata ?? $0 } ?? "?" }
        let formatter = Self.lineDate
        formatter.timeZone = entry.calendar.timeZone
        let flight = entry.flight
        let aircraft = [flight?.aircraftType, flight?.tail].compactMap { $0 }.joined(separator: " · ")
        let events = historyMapEvents[entry.id] ?? []
        let takeoff = events.first { $0.kind == .takeoff }?.runway
        let landing = events.last { $0.kind == .landing }?.runway
        var runways = [String]()
        if takeoff != nil || landing != nil { runways.append("RWY \(takeoff ?? "?") → \(landing ?? "?")") }
        let goArounds = events.filter { $0.kind == .goAround }.count
        if goArounds > 0 { runways.append("\(goArounds) go-around\(goArounds == 1 ? "" : "s")") }
        let holdings = events.filter { $0.kind == .holding }.count
        if holdings > 0 { runways.append("\(holdings) holding\(holdings == 1 ? "" : "s")") }
        return HistoryMap.Line(
            id: entry.id, title: entry.title, route: "\(code(entry.origin)) → \(code(entry.destination))",
            date: formatter.string(from: Date(timeIntervalSince1970: entry.date)),
            aircraft: aircraft.isEmpty ? nil : aircraft,
            runways: runways.isEmpty ? nil : runways.joined(separator: " · "))
    }

    /// Departure and destination, when known and apart.
    private static func ends(_ entry: History.Entry) -> (LatLon, LatLon)? {
        let origin = entry.origin.flatMap { Airports.entry(code: $0)?.position } ?? entry.flight?.originPosition
        let destination = entry.destination.flatMap { Airports.entry(code: $0)?.position } ?? entry.flight?.destinationPosition
        guard let origin, let destination, origin != destination else { return nil }
        return (origin, destination)
    }

    /// The runs of surface positions, broken where they jump.
    private static func taxiing(_ trace: TraceStore.Trace) -> [[LatLon]] {
        var runs: [[LatLon]] = [], run: [LatLon] = []
        for (p, ground) in zip(trace.points, trace.ground) {
            if !ground || (run.last.map { Geo.distance($0, p) > 600 } ?? false) {
                if run.count >= 2 { runs.append(run) }
                run = []
            }
            if ground { run.append(p) }
        }
        if run.count >= 2 { runs.append(run) }
        return runs
    }

    /// The airports of the trips, with their take-offs and landings.
    private static func airports(_ trips: [History.Entry]) -> [HistoryMap.Airport] {
        var found: [String: HistoryMap.Airport] = [:]
        for entry in trips {
            let ends = [(entry.origin, entry.flight?.originPosition), (entry.destination, entry.flight?.destinationPosition)]
            for (code, fallback) in ends {
                guard let code else { continue }
                let airport = Airports.entry(code: code)
                guard let position = airport?.position ?? fallback else { continue }
                let key = airport?.icao ?? code.uppercased()
                found[key, default: HistoryMap.Airport(code: key, position: position, count: 0)].count += 1
            }
        }
        return found.values.sorted { $0.count > $1.count }
    }

    /// Bundles the trajectories shown again, with the current settings.
    func bundleHistoryMap() async {
        guard var map = historyMap, !map.traces.isEmpty else {
            historyMapStatus = historyMap.map { "\($0.circles.count) great circles" }
            return
        }
        let settings = historyMapSettings
        historyMapStatus = "Bundling \(map.traces.count) trajectories…"
        let traces = map.traces
        let started = Date()
        let bundled = await Task.detached(priority: .userInitiated) { Bundling.bundle(traces, settings: settings.bundling) }.value
        // Settings changed meanwhile: that bundling is done again.
        guard historyMapSettings == settings, historyMap?.id == map.id else { return }
        map.id = UUID()
        map.traced = bundled
        map.settings = settings
        historyMap = map
        let seconds = Date().timeIntervalSince(started)
        historyMapStatus = "\(traces.count) trajectories, \(map.circles.count) great circles · bundled in \(String(format: "%.1f", seconds)) s"
    }

    /// The settings changed: bundled again if the bundling did, else drawn again.
    func historyMapSettingsChanged(from old: HistoryMapSettings) {
        historyMapSettings.save()
        guard var map = historyMap else { return }
        if old.bundling != historyMapSettings.bundling {
            historyMapTask?.cancel()
            historyMapTask = Task { [weak self] in
                // While a slider moves: once it rests.
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                await self?.bundleHistoryMap()
            }
        } else {
            map.id = UUID()
            map.settings = historyMapSettings
            historyMap = map
        }
    }

    func closeHistoryMap() {
        historyMapTask?.cancel()
        historyMapTask = nil
        historyMap = nil
        historyMapStatus = nil
        historyMapEntries = []
        historyMapCancelled = []
        historyMapEvents = [:]
        historyMapParts = [:]
        selectedHistoryAirport = nil
        historyAirportFilter = nil
    }

    /// An airport of the history map clicked: its statistics, only its
    /// flights on the map, framing it with its runways and taxiways
    /// (OpenStreetMap); clicked again, closed.
    func selectHistoryAirport(_ code: String) {
        guard selectedHistoryAirport != code else { return closeHistoryAirport() }
        selectedHistoryAirport = code
        historyAirportFilter = HistoryAirportFilter(code: code)
        focus(airport: code)
        regroupHistoryMap()
    }

    /// The card closed: all the trips again.
    func closeHistoryAirport() {
        selectedHistoryAirport = nil
        guard historyAirportFilter != nil else { return }
        historyAirportFilter = nil
        regroupHistoryMap()
    }

    /// The airport's departures (or arrivals) shown or hidden, with all
    /// their runways.
    func toggleHistoryAirportFlights(departures: Bool) {
        guard var filter = historyAirportFilter else { return }
        let runways = historyAirportRunways(filter.code, takeoff: departures)
        if departures {
            filter.departures.toggle()
            filter.hiddenTakeoffRunways = filter.departures ? [] : runways
        } else {
            filter.arrivals.toggle()
            filter.hiddenLandingRunways = filter.arrivals ? [] : runways
        }
        historyAirportFilter = filter
        regroupHistoryMap()
    }

    /// The flights of one of the airport's runways shown or hidden; all its
    /// runways hidden, its departures (or arrivals) are, and back.
    func toggleHistoryAirportRunway(_ runway: String, departures: Bool) {
        guard var filter = historyAirportFilter else { return }
        let runways = historyAirportRunways(filter.code, takeoff: departures)
        if departures {
            if filter.hiddenTakeoffRunways.remove(runway) == nil { filter.hiddenTakeoffRunways.insert(runway) }
            filter.departures = !runways.isSubset(of: filter.hiddenTakeoffRunways)
        } else {
            if filter.hiddenLandingRunways.remove(runway) == nil { filter.hiddenLandingRunways.insert(runway) }
            filter.arrivals = !runways.isSubset(of: filter.hiddenLandingRunways)
        }
        historyAirportFilter = filter
        regroupHistoryMap()
    }

    /// The runways the trips took off from (or landed on) at an airport.
    private func historyAirportRunways(_ code: String, takeoff: Bool) -> Set<String> {
        Set(historyMapEvents.values.flatMap { $0 }
            .filter { $0.kind == (takeoff ? .takeoff : .landing) && $0.airport == code }
            .compactMap(\.runway))
    }

    /// The year of the first trip on the map.
    var historyMapFirstYear: Int? {
        historyMapEntries.map(\.date).min().map { Calendar(identifier: .gregorian).component(.year, from: Date(timeIntervalSince1970: $0)) }
    }

    /// The map of the trips shown now, bundled again.
    private func regroupHistoryMap() {
        guard historyMap != nil else { return }
        // Still reading: the map is composed at the end.
        guard historyMapTask == nil || !historyMapParts.isEmpty else { return composeHistoryMap() }
        historyMapTask?.cancel()
        composeHistoryMap()
        historyMapTask = Task { [weak self] in await self?.bundleHistoryMap() }
    }

    private static func greatCircle(_ ends: (LatLon, LatLon)) -> [LatLon] {
        let steps = max(2, Int(Geo.distance(ends.0, ends.1) / 50_000))
        return (0...steps).map { Geo.interpolate(ends.0, ends.1, fraction: Double($0) / Double(steps)) }
    }
}
