import Foundation

/// What a past flight did around its airports: the runway it took off
/// from, the one it landed on, its go-arounds and holdings. Found once on
/// the full trajectory and kept in DuckDB with it (TraceStore).
struct FlightEvent: Sendable, Equatable {
    enum Kind: String, Sendable {
        case takeoff
        case landing
        case goAround = "go_around"
        case holding
    }

    var kind: Kind
    /// ICAO code.
    var airport: String?
    /// Runway name, such as 32L.
    var runway: String?
    /// Takeoff: the wheels leave the ground; landing: over the threshold;
    /// go-around: the aligned stretch; holding: the turns.
    var start: Double
    var end: Double
    /// Where: the threshold, or the middle of a holding.
    var position: LatLon
    /// Go-around: the lowest altitude before climbing again (ft);
    /// holding: the number of turns.
    var value: Double?
}

enum FlightEvents {
    /// A position of the flight, at full rate.
    struct Fix: Sendable {
        var t: Double
        var position: LatLon
        /// Feet, barometric.
        var altitude: Double?
        /// Degrees, true.
        var track: Double?
        /// A surface position (BDS 0,6).
        var surface: Bool
    }

    /// Climbing this much (ft) after an aligned stretch, before the next
    /// one: a go-around.
    static let goAroundClimb = 400.0
    /// Turning this much (degrees, the same way) within `holdingWindow`
    /// seconds: a holding.
    static let holdingTurn = 600.0
    static let holdingWindow = 600.0

    static func detect(_ fixes: [Fix], origin: String?, destination: String?) -> [FlightEvent] {
        var events: [FlightEvent] = []
        if let origin, let takeoff = takeoff(fixes, at: origin) { events.append(takeoff) }
        if let destination { events += arrival(fixes, at: destination) }
        events += holdings(fixes, near: [origin, destination].compactMap { $0 })
        return events.sorted { $0.start < $1.start }
    }

    /// The airport's elevation: its thresholds'.
    private static func elevation(_ thresholds: [Threshold]) -> Double {
        let known = thresholds.map(\.elevation).filter { $0 != 0 }
        return known.isEmpty ? 0 : known.reduce(0, +) / Double(known.count)
    }

    /// The landing, the last stretch aligned on a runway of the destination
    /// (traffic's aligned on ILS, Landing.swift), and the go-arounds: each
    /// aligned stretch before it followed by a climb.
    private static func arrival(_ fixes: [Fix], at airport: String) -> [FlightEvent] {
        guard let thresholds = Runways.byAirport[airport], let centre = thresholds.first?.position else { return [] }
        let elevation = elevation(thresholds)
        // Within 30 NM, airborne.
        let path = fixes.filter { !$0.surface && Geo.distance($0.position, centre) < 55_000 }
            .map { PathPoint(t: $0.t, position: $0.position, altitude: $0.altitude, track: $0.track, onGround: false) }
        let chunks = Landing.chunks(path, thresholds: thresholds, airportElevation: elevation)
        guard let final = chunks.last else { return [] }
        var events: [FlightEvent] = []
        for (n, chunk) in chunks.dropLast().enumerated() {
            let next = chunks[n + 1].start
            let during = fixes.filter { $0.t >= chunk.start && $0.t <= chunk.end }.compactMap(\.altitude)
            let after = fixes.filter { $0.t > chunk.end && $0.t < next }.compactMap(\.altitude)
            guard let lowest = during.min(), let highest = after.max(), highest - lowest >= goAroundClimb else { continue }
            events.append(FlightEvent(kind: .goAround, airport: airport, runway: chunk.threshold.name,
                                      start: chunk.start, end: chunk.end, position: chunk.threshold.position, value: lowest))
        }
        let over = crossing(fixes, final.threshold, from: final.start) ?? final.end
        events.append(FlightEvent(kind: .landing, airport: airport, runway: final.threshold.name,
                                  start: final.start, end: over, position: final.threshold.position))
        return events
    }

    /// When the flight passes over the threshold: the first position past
    /// it along the runway, close to its centreline.
    private static func crossing(_ fixes: [Fix], _ threshold: Threshold, from start: Double) -> Double? {
        fixes.first { fix in
            guard fix.t >= start else { return false }
            let (along, across) = runwayFrame(fix.position, threshold)
            return along >= 0 && abs(across) < 300
        }?.t
    }

    /// Metres along the runway from its threshold (positive towards the
    /// other end) and across it.
    private static func runwayFrame(_ p: LatLon, _ threshold: Threshold) -> (along: Double, across: Double) {
        let d = Geo.distance(threshold.position, p)
        let angle = (Geo.bearing(threshold.position, p) - threshold.bearing) * .pi / 180
        return (d * cos(angle), d * sin(angle))
    }

    /// The runway of the origin the flight climbed out along: the most
    /// airborne positions past a threshold, close to its centreline, going
    /// its way, below 2,000 ft above the airport. On the ground, taxiing
    /// back along a parallel taxiway would count for the opposite runway:
    /// the surface positions (and Flightradar24's at altitude 0) are left
    /// out. The wheels leave the ground at the first of them.
    private static func takeoff(_ fixes: [Fix], at airport: String) -> FlightEvent? {
        guard let thresholds = Runways.byAirport[airport] else { return nil }
        let elevation = elevation(thresholds)
        // Until the flight is well clear of the airport.
        let climb = fixes.prefix { $0.surface || ($0.altitude ?? 0) < elevation + 5_000 }
            .filter { !$0.surface && ($0.altitude ?? 0) > 0 && ($0.altitude ?? .infinity) < elevation + 2_000 }
        var best: (threshold: Threshold, fixes: [Fix])?
        for threshold in thresholds {
            let aligned = climb.filter { fix in
                guard let track = fix.track else { return false }
                let (along, across) = runwayFrame(fix.position, threshold)
                let turned = abs(remainder(track - threshold.bearing, 360))
                return along > 0 && along < 15_000 && abs(across) < 300 + along * 0.05 && turned < 20
            }
            if aligned.count >= 2, aligned.count > best?.fixes.count ?? 0 { best = (threshold, aligned) }
        }
        guard let best else { return nil }
        return FlightEvent(kind: .takeoff, airport: airport, runway: best.threshold.name,
                           start: best.fixes.first!.t, end: best.fixes.first!.t, position: best.threshold.position)
    }

    /// Turning the same way by `holdingTurn` degrees within
    /// `holdingWindow` seconds, airborne: the stretches where it does,
    /// merged. Tracks every 10 s at least, from the positions.
    private static func holdings(_ fixes: [Fix], near airports: [String]) -> [FlightEvent] {
        var points: [Fix] = []
        for fix in fixes where !fix.surface {
            if let last = points.last, fix.t - last.t < 10 { continue }
            points.append(fix)
        }
        guard points.count >= 3 else { return [] }
        // Cumulated signed turn, from the course between positions.
        var turn = [0.0], courses: [Double] = []
        for i in 1..<points.count {
            courses.append(Geo.bearing(points[i - 1].position, points[i].position))
        }
        for i in 1..<courses.count {
            turn.append(turn[i - 1] + remainder(courses[i] - courses[i - 1], 360))
        }
        // turn[i]: at points[i + 1].
        var marked = [Bool](repeating: false, count: turn.count)
        var j = 0
        for i in turn.indices {
            if j < i { j = i }
            while j + 1 < turn.count, points[j + 2].t - points[i + 1].t <= holdingWindow { j += 1 }
            // The most turned within the window, either way.
            let slice = turn[i...j]
            if let high = slice.max(), let low = slice.min(),
               max(high - turn[i], turn[i] - low) >= holdingTurn {
                let end = high - turn[i] >= holdingTurn ? slice.firstIndex(of: high)! : slice.firstIndex(of: low)!
                for k in i...end { marked[k] = true }
            }
        }
        var events: [FlightEvent] = []
        var k = 0
        while k < marked.count {
            guard marked[k] else { k += 1; continue }
            var end = k
            while end + 1 < marked.count, marked[end + 1] { end += 1 }
            let stretch = points[(k + 1)...(end + 1)]
            let latitude = stretch.map(\.position.latitude).reduce(0, +) / Double(stretch.count)
            let longitude = stretch.map(\.position.longitude).reduce(0, +) / Double(stretch.count)
            let middle = LatLon(latitude: latitude, longitude: longitude)
            let airport = airports.min {
                (Airports.entry(code: $0)?.position).map { Geo.distance($0, middle) } ?? .infinity
                    < (Airports.entry(code: $1)?.position).map { Geo.distance($0, middle) } ?? .infinity
            }
            events.append(FlightEvent(kind: .holding, airport: airport, runway: nil,
                                      start: stretch.first!.t, end: stretch.last!.t, position: middle,
                                      value: abs(turn[end] - turn[k]) / 360))
            k = end + 1
        }
        return events
    }
}
