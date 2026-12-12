import Foundation

/// What the trips of the history map say about one airport: a first set of
/// figures, to be refined.
struct AirportStats: Sendable {
    /// How late, as Flighty sorts it: off-block for a departure, in-block
    /// for an arrival, against the schedule.
    enum Punctuality: String, CaseIterable, Sendable {
        case early = "Early"
        case onTime = "On time"
        case late15 = "15m late"
        case late30 = "30m late"
        case late45 = "45m+ late"
        case cancelled = "Cancelled"
        case diverted = "Diverted"

        /// Minutes late (negative: early).
        init(minutes: Double) {
            switch minutes {
            case ..<(-5): self = .early
            case ..<15: self = .onTime
            case ..<30: self = .late15
            case ..<45: self = .late30
            default: self = .late45
            }
        }
    }

    /// ICAO when known, else the code given.
    var code: String
    var airport: Airports.Entry?
    var departures = 0
    var arrivals = 0
    /// Flights by year, every year from `since` to this one.
    var years: [(year: Int, count: Int)] = []
    /// The airports flown to or from, the most frequent first.
    var connections: [(code: String, count: Int)] = []
    /// Airlines (IATA code of the flight number), the most frequent first.
    var airlines: [(code: String, count: Int)] = []
    /// Kilometres flown from or to here, great circle.
    var distance = 0.0
    /// Takeoffs and landings by runway, the most used first.
    var takeoffRunways: [(runway: String, count: Int)] = []
    var landingRunways: [(runway: String, count: Int)] = []
    var goArounds = 0
    var holdings = 0
    /// Flights of each class; only those whose times are known.
    var departurePunctuality: [Punctuality: Int] = [:]
    var arrivalPunctuality: [Punctuality: Int] = [:]

    var flights: Int { departures + arrivals }

    /// The ICAO code of a code as History gives it (ICAO or IATA).
    static func key(_ code: String) -> String {
        Airports.entry(code: code)?.icao ?? code.uppercased()
    }

    /// `since`: the first year of the histogram (that of the first trip of
    /// all, so that the airports compare).
    init(code: String, trips: [History.Entry], cancelled: [History.Entry] = [], events: [String: [FlightEvent]] = [:],
         since: Int? = nil) {
        self.code = code
        airport = Airports.entry(code: code)
        var years: [Int: Int] = [:], connections: [String: Int] = [:], airlines: [String: Int] = [:]
        var takeoffs: [String: Int] = [:], landings: [String: Int] = [:]
        for entry in trips {
            let origin = entry.origin.map(Self.key), destination = entry.destination.map(Self.key)
            let departing = origin == code
            guard departing || destination == code else { continue }
            if departing { departures += 1 } else { arrivals += 1 }
            years[entry.calendar.component(.year, from: Date(timeIntervalSince1970: entry.date)), default: 0] += 1
            if let other = departing ? destination : origin {
                connections[other, default: 0] += 1
                if let a = airport?.position, let b = Airports.entry(code: other)?.position {
                    distance += Geo.distance(a, b) / 1000
                }
            }
            if let number = entry.flight?.number, number.count > 2 {
                airlines[String(number.prefix(2)), default: 0] += 1
            }
            let flown = events[entry.id] ?? []
            let landing = flown.last { $0.kind == .landing }
            for event in flown where event.airport == code {
                switch event.kind {
                case .takeoff: if departing, let runway = event.runway { takeoffs[runway, default: 0] += 1 }
                case .landing: if let runway = event.runway { landings[runway, default: 0] += 1 }
                case .goAround: goArounds += 1
                case .holding: holdings += 1
                }
            }
            // Landed elsewhere than planned: diverted.
            if let landed = landing?.airport, let destination, landed != destination {
                if departing { departurePunctuality[.diverted, default: 0] += 1 } else { arrivalPunctuality[.diverted, default: 0] += 1 }
                continue
            }
            let times = entry.flight?.times
            if departing, let actual = times?.offBlockActual, let scheduled = times?.offBlockScheduled {
                departurePunctuality[Punctuality(minutes: (actual - scheduled) / 60), default: 0] += 1
            } else if !departing, let actual = times?.inBlockActual, let scheduled = times?.inBlockScheduled {
                arrivalPunctuality[Punctuality(minutes: (actual - scheduled) / 60), default: 0] += 1
            }
        }
        for entry in cancelled {
            if entry.origin.map(Self.key) == code { departurePunctuality[.cancelled, default: 0] += 1 }
            if entry.destination.map(Self.key) == code { arrivalPunctuality[.cancelled, default: 0] += 1 }
        }
        let now = Calendar(identifier: .gregorian).component(.year, from: Date())
        if let first = since ?? years.keys.min() {
            self.years = (min(first, now)...max(now, years.keys.max() ?? now)).map { ($0, years[$0] ?? 0) }
        }
        func ranked(_ counts: [String: Int]) -> [(String, Int)] {
            counts.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }.map { ($0.key, $0.value) }
        }
        self.connections = ranked(connections)
        self.airlines = ranked(airlines)
        takeoffRunways = ranked(takeoffs)
        landingRunways = ranked(landings)
    }
}
