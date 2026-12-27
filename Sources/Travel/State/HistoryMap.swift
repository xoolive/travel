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

    static func load(from defaults: UserDefaults) -> HistoryMapSettings {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

/// Heavy work runs off the main actor. The owning tasks decide whether a
/// completed read or bundle still belongs to the displayed map.
struct HistoryMapWorkers: Sendable {
    var read: @Sendable (HistoryTraces.Request) async -> TraceStore.Trace?
    var bundle: @Sendable ([[LatLon]], Bundling.Settings) async -> Bundling.Result

    static let background = Self(
        read: { request in
            await Task.detached(priority: .userInitiated) { HistoryTraces.trace(request) }.value
        },
        bundle: { traces, settings in
            await Task.detached(priority: .userInitiated) { Bundling.bundle(traces, settings: settings) }.value
        })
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
    /// The taxiing, as received (surface positions), with its trip identity.
    var ground: [GroundRun] = []
    /// What hovering a line shows: airborne traces, great circles, then trips with only taxiing.
    var lines: [Line] = []
    /// The airports of the trips, the busiest first.
    var airports: [Airport]
    var settings = HistoryMapSettings()

    struct GroundRun: Sendable {
        var tripID: String
        var points: [LatLon]
    }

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
    func showHistoryMap(_ years: [History.Year], query: String? = nil, aroundHere: Bool = false) {
        historyMapYears = years
        if let query { historyQuery = query }
        applyHistoryMapSearch()
        guard selectedHistoryAirport == nil else { return }
        let airports = historyMap?.airports ?? []
        if aroundHere, let here = myPosition {
            frame(around: here, extent: 2_500_000)
        } else {
            frame(airports.map(\.position))
        }
    }

    /// Follow the sidebar search while the map is open, once typing pauses.
    /// A complete airport code focuses the airport; other searches leave the camera alone.
    func setHistoryQuery(_ query: String) {
        guard historyQuery != query else { return }
        historyQuery = query
        guard historyMap != nil else { return }
        if let history { historyMapYears = history }
        cancelHistoryMapWork()
        historyMapLoadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.historyMapLoadTask = nil
            self.applyHistoryMapSearch()
        }
    }

    func refreshHistoryMapSearch(using years: [History.Year]) {
        guard historyMap != nil else { return }
        historyMapYears = years
        applyHistoryMapSearch()
    }

    private func applyHistoryMapSearch() {
        let result = History.Search(historyQuery).result(in: historyMapYears)
        let airport = result.airport
        let oldAirport = selectedHistoryAirport
        if airport != oldAirport { historyAirportFilter = airport.map { HistoryAirportFilter(code: $0) } }
        replaceHistoryMapTrips(with: result.years.flatMap(\.entries))
        if let airport, airport != oldAirport { focus(airport: airport) }
    }

    private func replaceHistoryMapTrips(with entries: [History.Entry]) {
        cancelHistoryMapWork()
        // Flown: neither cancelled nor still to come (no great circle, no
        // count); the cancelled ones only in the airports' cancellations.
        let now = Date().timeIntervalSince1970
        let trips = entries.filter { !$0.isCancelled && $0.date <= now }
        historyMapEntries = trips
        historyMapCancelled = entries.filter(\.isCancelled)
        historyMapEvents = [:]
        historyMapParts = [:]
        composeHistoryMap()
        guard !trips.isEmpty else { return scheduleHistoryMapBundle() }
        let requests = trips.map { entry in
            HistoryTraces.Request(
                id: entry.id, files: entry.files,
                address: entry.flight?.tail.flatMap { database.address(ofRegistration: $0) },
                callsigns: entry.callsigns,
                window: entry.flight.map { $0.departure...max($0.departure, $0.arrival) },
                ends: Self.ends(entry).map { [$0.0, $0.1] } ?? [],
                origin: entry.origin.map(AirportStats.key), destination: entry.destination.map(AirportStats.key))
        }
        historyMapStatus = "Reading trajectories · 0/\(trips.count)"

        let read = historyMapWorkers.read
        historyMapLoadTask = Task { [weak self] in
            var parts: [String: HistoryMapPart] = [:], events: [String: [FlightEvent]] = [:]
            for (n, request) in requests.enumerated() {
                guard !Task.isCancelled else { return }
                let trace = await read(request)
                guard !Task.isCancelled else { return }
                if let trace {
                    // The airborne part bundled; the taxiing drawn as it is.
                    let air = zip(trace.points, trace.ground).filter { !$0.1 }.map(\.0)
                    parts[request.id] = HistoryMapPart(airborne: air.count >= 2 ? air : nil, ground: Self.taxiing(trace))
                    events[request.id] = trace.events
                }
                self?.historyMapStatus = "Reading trajectories · \(n + 1)/\(requests.count)"
            }
            guard let self else { return }
            self.historyMapLoadTask = nil
            self.historyMapEvents = events
            self.historyMapParts = parts
            self.composeHistoryMap()
            self.scheduleHistoryMapBundle()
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
        var circles: [[LatLon]] = [], traces: [[LatLon]] = []
        var ground: [HistoryMap.GroundRun] = []
        var traced: [HistoryMap.Line] = [], circled: [HistoryMap.Line] = [], groundOnly: [HistoryMap.Line] = []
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
            } else if let part, !part.ground.isEmpty {
                groundOnly.append(line(entry))
            }
            ground += (part?.ground ?? []).map { HistoryMap.GroundRun(tripID: entry.id, points: $0) }
        }
        historyMap = HistoryMap(trips: trips.count, circles: circles, traces: traces, ground: ground,
                                lines: traced + circled + groundOnly, airports: Self.airports(trips),
                                settings: historyMapSettings)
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
            id: entry.id, title: entry.displayTitle, route: "\(code(entry.origin)) → \(code(entry.destination))",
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

    /// Bundle the current drawing's trajectories independently of trace loading.
    private func scheduleHistoryMapBundle(after delay: Duration? = nil) {
        historyMapBundleTask?.cancel()
        historyMapBundleTask = nil
        // The load will compose and bundle once, with the settings then in effect.
        guard historyMapLoadTask == nil, let map = historyMap else { return }
        let traces = map.traces
        guard !traces.isEmpty else {
            historyMapStatus = map.trips == 0 ? "No matching trips" : "\(map.circles.count) great circles"
            return
        }
        let settings = historyMapSettings.bundling
        let bundle = historyMapWorkers.bundle
        historyMapBundleTask = Task { [weak self] in
            if let delay { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            self?.historyMapStatus = "Bundling \(traces.count) trajectories…"
            let started = ContinuousClock.now
            let bundled = await bundle(traces, settings)
            guard let self, !Task.isCancelled, var map = self.historyMap else { return }
            // Drawing-only edits did not invalidate this computation. Attach it
            // to the current drawing, without restoring a stale settings snapshot.
            map.id = UUID()
            map.traced = bundled
            self.historyMap = map
            let elapsed = started.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18
            self.historyMapStatus = "\(traces.count) trajectories, \(map.circles.count) great circles · bundled in \(String(format: "%.1f", seconds)) s"
            self.historyMapBundleTask = nil
        }
    }

    /// Used by the command-line history map before selecting an airport.
    func waitForHistoryMap() async {
        while !Task.isCancelled, let task = historyMapLoadTask ?? historyMapBundleTask {
            await task.value
        }
    }

    /// Drawing settings take effect immediately; pause before rebundling while a slider moves.
    func historyMapSettingsChanged(from old: HistoryMapSettings) {
        if let historyMapDefaults { historyMapSettings.save(to: historyMapDefaults) }
        guard var map = historyMap else { return }
        map.id = UUID()
        map.settings = historyMapSettings
        historyMap = map
        if old.bundling != historyMapSettings.bundling {
            scheduleHistoryMapBundle(after: .milliseconds(250))
        }
    }

    private func cancelHistoryMapWork() {
        historyMapLoadTask?.cancel()
        historyMapLoadTask = nil
        historyMapBundleTask?.cancel()
        historyMapBundleTask = nil
    }

    func closeHistoryMap() {
        cancelHistoryMapWork()
        historyMap = nil
        historyMapStatus = nil
        historyMapEntries = []
        historyMapCancelled = []
        historyMapEvents = [:]
        historyMapParts = [:]
        historyMapYears = []
        historyAirportFilter = nil
    }

    /// Clicking an airport applies the same search as typing its code.
    func selectHistoryAirport(_ code: String) {
        guard historyMap != nil else { return }
        let code = AirportStats.key(code)
        guard selectedHistoryAirport != code else { return closeHistoryAirport() }
        if let history { historyMapYears = history }
        historyQuery = History.Search(historyQuery).replacingSubject(with: code)
        applyHistoryMapSearch()
    }

    /// Deselecting the airport restores all trips within the active years.
    func closeHistoryAirport() {
        guard selectedHistoryAirport != nil else { return }
        historyQuery = History.Search(historyQuery).replacingSubject(with: "")
        applyHistoryMapSearch()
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
        composeHistoryMap()
        scheduleHistoryMapBundle()
    }

    private static func greatCircle(_ ends: (LatLon, LatLon)) -> [LatLon] {
        let steps = max(2, Int(Geo.distance(ends.0, ends.1) / 50_000))
        return (0...steps).map { Geo.interpolate(ends.0, ends.1, fraction: Double($0) / Double(steps)) }
    }
}
