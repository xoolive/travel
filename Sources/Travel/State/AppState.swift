import Foundation
import VoraciousFFI
import Observation

/// A recording file listed in the sidebar.
struct SourceItem: Identifiable, Hashable {
    let id: String
    let url: URL
    let title: String
    let subtitle: String

    init(url: URL) {
        id = url.path
        self.url = url
        var stem = url.lastPathComponent
        for suffix in [".zst", ".7z", ".jsonl", ".json", ".parquet"] where stem.lowercased().hasSuffix(suffix) {
            stem.removeLast(suffix.count)
        }
        // Names such as 20260903_AA87049241_LFBO_EHAM or 20260617_rotterdam_kinderdijk.
        var parts = stem.split(separator: "_").map(String.init)
        var date = ""
        if let first = parts.first, first.count == 8, first.allSatisfy(\.isNumber) {
            date = "\(first.prefix(4))-\(first.dropFirst(4).prefix(2))-\(first.suffix(2))"
            parts.removeFirst()
        }
        let isAirport: (String) -> Bool = { $0.count == 4 && $0.allSatisfy { $0.isLetter && $0.isUppercase } }
        if parts.count >= 2, isAirport(parts[parts.count - 1]), isAirport(parts[parts.count - 2]) {
            title = "\(parts[parts.count - 2]) → \(parts[parts.count - 1])"
        } else {
            title = parts.isEmpty ? stem : parts.joined(separator: " ")
        }
        subtitle = date
    }
}

/// Recordings of one trip, shown as one card: those opened from a History
/// trip, else those whose names give the same day and airports.
struct RecordingGroup: Identifiable {
    let id: String
    var title: String
    var route: String?
    /// Noon UTC of the day, or the trip's departure.
    var date: Double?
    var timeZone: TimeZone?
    var items: [SourceItem]
    /// The trip's flight plans (B2B), by id, when loaded.
    var plans: [String] = []

    /// Files by provenance, in badge order.
    var provenances: [(provenance: Provenance, items: [SourceItem])] {
        Dictionary(grouping: items) { Provenance($0.url) }
            .sorted { $0.key.order < $1.key.order }
            .map { ($0.key, $0.value) }
    }
}

/// UI-side state: sources, the displayed dataset, the clock and the selection.
@MainActor
@Observable
final class AppState {
    private static let livePrefix = "live:"
    private static let liveSourcesKey = "liveSources"
    private static let uplinkChannelKey = "addedUplink1030Channel"
    private static let databaseKey = "aircraftDatabase"

    enum LiveStatus: Equatable {
        case off
        case connecting
        case connected
        case failed(String)
    }

    /// Sidebar tag of a live source row.
    static func tag(_ source: LiveSource) -> String { livePrefix + source.id.uuidString }

    private(set) var sources: [SourceItem] = []
    /// Second aircraft where Flightradar24 disagrees with the recording
    /// (`Dataset.alternates`): on the map only.
    private(set) var alternateEntities: [Entity] = []
    /// The History trip each recording was opened from, by path.
    @ObservationIgnored private var recordingTrips: [String: History.Entry] = [:]
    /// The flight plans a History trip brought, by trip.
    @ObservationIgnored private var tripPlans: [String: [String]] = [:]
    /// Flight plans kept loaded but not drawn on the map (B2B badge off).
    var hiddenPlans: Set<String> = []

    /// Draws or hides a card's flight plans.
    func togglePlans(of group: RecordingGroup) {
        let ids = Set(group.plans)
        if ids.isSubset(of: hiddenPlans) { hiddenPlans.subtract(ids) } else { hiddenPlans.formUnion(ids) }
    }

    /// The recordings, a card per trip, in the order they were added.
    var recordingGroups: [RecordingGroup] {
        var groups: [RecordingGroup] = []
        var index: [String: Int] = [:]
        for item in sources {
            let group: RecordingGroup
            if let entry = recordingTrips[item.id] {
                group = RecordingGroup(id: entry.id, title: historyAISNames.applying(to: entry).displayTitle,
                                       route: entry.origin.flatMap { o in entry.destination.map { "\(o) → \($0)" } },
                                       date: entry.date, timeZone: entry.calendar.timeZone, items: [],
                                       plans: (tripPlans[entry.id] ?? []).filter { id in flightPlans.contains { $0.id == id } })
            } else {
                // 20261211_AF7420_LFPG_LFBO_opensky: the day and the airports.
                let stem = item.url.lastPathComponent.components(separatedBy: ".")[0]
                let tokens = stem.split(whereSeparator: { "_-() ".contains($0) }).map(String.init)
                let day = tokens.first.flatMap { $0.count == 8 && $0.allSatisfy(\.isNumber) ? $0 : nil }
                let airports = tokens.filter { $0.count == 4 && Airports.entry(code: $0)?.icao == $0 }
                let number = tokens.dropFirst().first { $0.wholeMatch(of: #/[A-Z0-9]{2,3}\d{1,4}[A-Z]{0,2}/#) != nil && !$0.hasPrefix("AA") }
                let date = day.flatMap { day -> Double? in
                    guard let y = Int(day.prefix(4)), let m = Int(day.dropFirst(4).prefix(2)), let d = Int(day.suffix(2)),
                          let date = Calendar.utc.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
                    return date.timeIntervalSince1970 + 43200
                }
                let key = day.map { airports.count >= 2 ? "\($0) \(airports[0])-\(airports[1])" : stem } ?? stem
                group = RecordingGroup(id: "files \(key)", title: number ?? (airports.count >= 2 ? "" : item.title),
                                       route: airports.count >= 2 ? "\(airports[0]) → \(airports[1])" : nil,
                                       date: date, timeZone: nil, items: [])
            }
            if let i = index[group.id] {
                groups[i].items.append(item)
                if groups[i].title.isEmpty { groups[i].title = group.title }
            } else {
                index[group.id] = groups.count
                var group = group
                group.items = [item]
                groups.append(group)
            }
        }
        return groups
    }

    /// Shows a trip's recordings: all of them, or those of the card already
    /// shown when it is.
    func showGroup(_ group: RecordingGroup) {
        let ids = Set(group.items.map(\.id))
        if !selection.isEmpty, selection.isSubset(of: ids) { return }
        selection = ids
    }

    /// Switches recordings of a card on or off (a badge clicked); the
    /// others of the card stay as they are. On a card not shown, shows
    /// that source alone.
    func toggle(_ items: [SourceItem], in group: RecordingGroup) {
        let ids = Set(group.items.map(\.id))
        var shown = selection.intersection(ids)
        let toggled = Set(items.map(\.id))
        // A card not shown: only that source.
        if shown.isEmpty {
            shown = toggled
        } else if toggled.isSubset(of: shown) {
            shown.subtract(toggled)
        } else {
            shown.formUnion(toggled)
        }
        keepingView = !selection.intersection(ids).isEmpty && !shown.isEmpty
        selection = shown
    }

    /// Takes a whole card away.
    func remove(_ group: RecordingGroup) {
        let ids = Set(group.items.map(\.id))
        // Its flight leaves Flights too, unless listed there anyway (around now).
        if let flight = group.items.lazy.compactMap({ self.recordingTrips[$0.id]?.flight }).first,
           canRemoveFromList(flight) {
            removeFromList(flight)
        }
        sources.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        for id in ids { recordingTrips[id] = nil }
        tripPlans[group.id] = nil
        if sources.isEmpty { historyFlights = [:] }
    }
    private(set) var liveSources: [LiveSource] = []
    private(set) var liveStatus: [UUID: LiveStatus] = [:]

    /// Sidebar selection: recordings (several are merged) or live sources.
    /// Selecting any live source displays the live view.
    var selection: Set<String> = [] {
        didSet { if oldValue != selection { activate() } }
    }

    /// The displayed dataset: a recording or the live one.
    private(set) var dataset: Dataset?
    /// Mirrors `dataset.revision` so views refresh when data arrives.
    private(set) var revision = 0
    /// What the plots follow: `revision` and `rangeEnd`, at most every few
    /// seconds live (redrawing every chart at each batch saturates the main thread).
    private(set) var plotRevision = 0
    private(set) var plotRangeEnd = 0.0
    @ObservationIgnored private var plotsUpdated = Date.distantPast
    private static let plotInterval = 5.0
    /// Recordings being read into the live view, 0...1.
    private(set) var backfillProgress: Double?
    private(set) var entities: [Entity] = []
    private(set) var selectedTrack: [TrackSegment] = []
    /// Datalink and TCAS events of the selected aircraft, up to now.
    private(set) var selectedMarks: [TrackMark] = []
    /// The selected aircraft's latest ADS-C projected intent, within the
    /// last 30 minutes.
    private(set) var selectedIntent: [LatLon] = []
    /// Ground stations heard so far.
    private(set) var stationMarks: [TrackMark] = []
    /// Interrogators heard recently, at their candidate site.
    private(set) var radarMarks: [RadarMark] = []
    /// Aircraft interrogated by the hovered interrogator.
    private(set) var highlighted: Set<String> = []
    /// The interrogators under the pointer, on the map or in the chart.
    var hoveredInterrogators: [String] = [] {
        didSet { if hoveredInterrogators != oldValue { refreshInterrogators() } }
    }
    /// Flight plans dropped by the user (B2B .flight.json).
    private(set) var flightPlans: [FlightPlan] = []
    /// Their routes, placed on the map (in the background: the navaid table is large).
    private(set) var planRoutes: [String: PlanRoute] = [:]
    /// The leg of a plan hovered on the map: its field 15 is shown in bold.
    var hoveredLeg: HoveredLeg?

    struct HoveredLeg: Equatable {
        /// The plan (`FlightPlan.id`).
        var plan: String
        /// The field 15 of the leg (`Waypoint.leg`).
        var leg: [String]
    }

    /// Runway designators and stands of the airports of the loaded plans (OSM).
    private(set) var airportLayouts: [String: AirportLayout] = [:]
    @ObservationIgnored private var layoutRequested: Set<String> = []
    /// Their labels on the map; the stands the plans give are highlighted.
    private(set) var layoutMarks: [TrackMark] = []

    /// Fetches (or reads from the cache) the layout of the airports of a plan.
    private func requestLayouts(for plan: FlightPlan) {
        for icao in [plan.departure, plan.destination] { requestLayout(icao) }
    }

    /// Runways and stands from OSM: the file on disk at once, whatever its
    /// age; asked again in the background when it is not a reply to the
    /// current query, and replaced if the answer is not worse.
    private func requestLayout(_ icao: String) {
        guard !layoutRequested.contains(icao) else { return }
        layoutRequested.insert(icao)
        Task {
            let saved = await Task.detached(priority: .utility) { AirportLayout.cached(icao) }.value
            var layout = saved.layout
            if let layout {
                airportLayouts[icao] = layout
                refreshLayoutMarks()
            }
            if !saved.fresh {
                let activity = beginActivity("\(icao) airport layout (OpenStreetMap)")
                do {
                    layout = try await AirportLayout.download(icao, cached: saved.layout)
                    endActivity(activity)
                } catch {
                    endActivity(activity, error: error.localizedDescription)
                }
            }
            guard let layout else {
                layoutRequested.remove(icao)  // asked again later
                return
            }
            // Hidden again while it downloaded.
            guard layoutRequested.contains(icao) else { return }
            airportLayouts[icao] = layout
            refreshLayoutMarks()
        }
    }

    // MARK: Activity

    /// Something that takes a while (a download): shown by the spinner of
    /// the map controls while it runs, and after it when it failed.
    struct Activity: Identifiable {
        let id = UUID()
        var title: String
        var started = Date()
        var ended: Date?
        var error: String?
    }

    /// Running activities, and failed ones until cleared (newest last).
    private(set) var activities: [Activity] = []

    func beginActivity(_ title: String) -> UUID {
        let activity = Activity(title: title)
        activities.append(activity)
        return activity.id
    }

    /// Ends an activity: forgotten when it worked, kept with its error.
    func endActivity(_ id: UUID, error: String? = nil) {
        guard let index = activities.firstIndex(where: { $0.id == id }) else { return }
        if let error {
            activities[index].ended = Date()
            activities[index].error = error
            // The latest 20 failures.
            let failed = activities.filter { $0.error != nil }
            if failed.count > 20, let oldest = failed.first { activities.removeAll { $0.id == oldest.id } }
        } else {
            activities.remove(at: index)
        }
    }

    func clearFailedActivities() {
        activities.removeAll { $0.error != nil }
    }

    /// The "Go to airport" panel (⌘G).
    var showsGoTo = false

    /// Zooms on the airport chosen in "Go to", and shows its runways and stands.
    /// A fix looked up with ⌘G, on the map until clicked.
    var searchedFix: TrackMark?

    /// A navaid looked up with ⌘G: the navaids shown, its card open, the
    /// map on it.
    func goTo(_ navaid: Navaid) {
        showsGoTo = false
        if !showsNavaids { showsNavaids = true }
        selectNavaid(navaid.id)
        requestedFocus = MapFocus(id: UUID(), center: navaid.position, extent: 60_000, frame: true, closest: 15_000)
    }

    /// A fix looked up with ⌘G: on the map, until clicked, the map on it.
    func goTo(fix name: String, at position: LatLon) {
        showsGoTo = false
        searchedFix = TrackMark(id: Self.searchedFixID, kind: .waypoint, position: position, label: name)
        requestedFocus = MapFocus(id: UUID(), center: position, extent: 60_000, frame: true, closest: 15_000)
    }

    static let searchedFixID = "searched-fix"

    func goTo(_ airport: Airports.Entry) {
        showsGoTo = false
        requestLayout(airport.icao)
        if airportLayouts[airport.icao] != nil || Airports.position(of: airport.icao) != nil {
            focus(airport: airport.icao)
        } else {
            requestedFocus = MapFocus(id: UUID(), center: airport.position, extent: 4_000, frame: true, closest: 3_000)
        }
    }

    /// An airport's icon clicked: gone to, its layout shown; clicked
    /// again, its layout hidden (kept for the airports of loaded plans).
    func toggleAirport(_ airport: Airports.Entry) {
        let icao = airport.icao
        let planned = (flightPlans + planStatus.values.compactMap(\.plan))
            .contains { $0.departure == icao || $0.destination == icao }
        guard layoutRequested.contains(icao), !planned else { return goTo(airport) }
        layoutRequested.remove(icao)
        airportLayouts[icao] = nil
        refreshLayoutMarks()
    }

    private func refreshLayoutMarks() {
        // The stands of the loaded plans, by airport.
        var assigned: [String: Set<String>] = [:]
        for plan in flightPlans + planStatus.values.compactMap(\.plan) {
            if let stand = plan.times.departureStand { assigned[plan.departure, default: []].insert(stand) }
            if let stand = plan.times.stand { assigned[plan.destination, default: []].insert(stand) }
        }
        // The gates of the user's flight (Flighty), where they name a stand.
        if let flight = mineFlight {
            if let gate = flight.departureGate { assigned[flight.origin, default: []].insert(gate) }
            if let gate = flight.arrivalGate { assigned[flight.destination, default: []].insert(gate) }
        }
        var marks: [TrackMark] = []
        for (icao, layout) in airportLayouts {
            for (n, runway) in layout.runways.enumerated() {
                marks.append(TrackMark(id: "rwy\(icao)/\(runway.name)/\(n)", kind: .runway, position: runway.position, label: runway.name))
            }
            for stand in layout.stands {
                let highlighted = assigned[icao]?.contains(stand.name) == true
                marks.append(TrackMark(id: "stand\(icao)\(stand.name)", kind: highlighted ? .assignedStand : .stand,
                                       position: stand.position, label: stand.name))
            }
        }
        if marks != layoutMarks { layoutMarks = marks }
    }

    /// The flight plan of an aircraft: by address, else by callsign.
    func flightPlan(for id: String, callsign: String?) -> FlightPlan? {
        flightPlans.last { $0.address == id }
            ?? callsign.flatMap { name in flightPlans.last { $0.callsign == name.uppercased() } }
    }

    /// The user's own flights, from the Flighty app.
    private(set) var ownFlights: [OwnFlight] = []
    /// The aircraft that should be the user's at the displayed time, and its flight.
    private(set) var mineID: String?
    private(set) var mineFlight: OwnFlight?
    /// From the user's aircraft, when selected, to its destination (or to the
    /// runway threshold once aligned).
    private(set) var mineRoute: [LatLon] = []
    /// The runway the user's aircraft is aligned with, or was in the last 5 minutes.
    private(set) var mineAlignment: Alignment?
    /// Runway alignments (a minute or more), by flight: the flight has landed after them.
    @ObservationIgnored private var landed: [String: Alignment] = [:]
    @ObservationIgnored private var scanned: [String: Double] = [:]
    /// The third line of the user's aircraft card.
    var mineNote: String? {
        guard let flight = mineFlight else { return nil }
        guard let a = mineAlignment else { return "\(flight.number) → \(flight.destination)" }
        let runway = a.threshold.name
        if a.ongoing {
            return "\(flight.number) · aligned on \(a.threshold.airport) \(runway)"
        }
        let until = Date(timeIntervalSince1970: a.end).formatted(Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        return "\(flight.number) · was on \(a.threshold.airport) \(runway) until \(until)"
    }
    /// The extended centreline over the aligned stretch.
    private(set) var mineCenterline: [LatLon] = []
    /// The radar whose card is open, by site name.
    var selectedRadar: String? {
        didSet { if selectedRadar != oldValue { refreshInterrogators() } }
    }
    /// The open radar card's content, kept when the radar falls silent.
    private(set) var selectedRadarMark: RadarMark?
    /// Aircraft interrogated by the selected radar now.
    private(set) var selectedRadarCount = 0
    private(set) var rangeStart = 0.0
    private(set) var rangeEnd = 1.0
    /// 0...1 while files are loading.
    private(set) var loadProgress: Double?
    var loadError: String?

    var selectedID: String? {
        didSet {
            if selectedID != nil {
                selectedFlightID = nil
                selectedPlanID = nil
            }
            if oldValue != selectedID {
                if let selectedID, openDay != nil { readDetail(selectedID) }
                refreshTrack()
                refreshInterrogators()
                refreshMine()
            }
        }
    }

    /// Displayed instant, seconds since 1970.
    var currentTime: Double = 0 {
        didSet {
            if oldValue != currentTime {
                refresh()
                refreshAurora()
                refreshWind()
            }
        }
    }

    var isPlaying = false
    /// Live only: the displayed instant tracks the present.
    private(set) var following = true
    /// Replay seconds per wall-clock second.
    var speed: Double = 60

    /// Everything received from all live sources; it keeps filling while a
    /// recording is displayed.
    @ObservationIgnored private var liveDataset: Dataset
    /// Registrations and type codes of aircraft.
    private(set) var database: AircraftDatabase
    @ObservationIgnored private var feeds: [UUID: LiveFeeding] = [:]
    /// Localizers shown on the map, with what was last received of each
    /// (by `Localizer.id`).
    var shownLocalizers: [Localizer] = []
    var localizerReadings: [String: [LocalizerReading]] = [:]
    /// The localizer whose card is open (`Localizer.id`).
    var selectedLocalizer: String?
    var selectedLocalizerItem: Localizer? {
        selectedLocalizer.flatMap { id in shownLocalizers.first { $0.id == id } }
    }

    /// A runway's designator clicked: its localizer drawn, its card
    /// opened; clicked again, both gone. Nothing for a runway without one.
    func toggleLocalizer(airport: String, runway: String) {
        Task {
            let found = await Task.detached { Localizer.at(airport) }.value
            guard let localizer = found.first(where: { $0.runway == runway }) else {
                endActivity(beginActivity("\(airport) \(runway)"), error: "\(airport) \(runway): no ILS")
                return
            }
            if selectedLocalizer == localizer.id {
                closeLocalizer(localizer.id)
            } else {
                if !shownLocalizers.contains(where: { $0.id == localizer.id }) { shownLocalizers.append(localizer) }
                selectedLocalizer = localizer.id
            }
        }
    }

    /// Its card closed and its cone gone (unless received).
    func closeLocalizer(_ id: String) {
        if selectedLocalizer == id { selectedLocalizer = nil }
        if localizerReadings[id]?.isEmpty ?? true { shownLocalizers.removeAll { $0.id == id } }
    }
    var localizerCones: [LocalizerCone] {
        shownLocalizers.map { LocalizerCone($0, reading: localizerReadings[$0.id]?.reading(at: replayTime)) }
    }

    /// The sensors of running SeRo sources, where they stand.
    private(set) var seroPositions: [UUID: [SeroFeed.Sensor]] = [:]
    /// What each receiver heard in the last second, by serial; and its
    /// messages per second over the last minutes (for its card).
    private(set) var receiverStatistics: [UInt64: ReceiverMark.Statistics] = [:]
    private(set) var receiverRates: [UInt64: [Int]] = [:]
    /// When each receiver began to be heard, by serial.
    private(set) var receiverSince: [UInt64: Date] = [:]
    /// The receiver whose card is open (`ReceiverMark.id`).
    var selectedReceiver: String?
    var selectedReceiverMark: ReceiverMark? {
        selectedReceiver.flatMap { id in receiverMarks.first { $0.id == id } }
    }
    @ObservationIgnored private var beastSerials: [String: UInt64] = [:]

    /// jet1090's serial of an address (cached: a hash).
    private func serial(of address: String) -> UInt64 {
        let address = address.trimmingCharacters(in: .whitespaces)
        if let serial = beastSerials[address] { return serial }
        let serial = BeastFeed.serial(of: address)
        beastSerials[address] = serial
        return serial
    }

    fileprivate func receive(statistics: [UInt64: ReceiverMark.Statistics]) {
        let serials = Set(receiverStatistics.keys).union(statistics.keys)
        for serial in serials {
            var rates = receiverRates[serial] ?? []
            rates.append(statistics[serial]?.messages ?? 0)
            if rates.count > 900 { rates.removeFirst(rates.count - 900) }
            receiverRates[serial] = rates
            if statistics[serial] != nil, receiverSince[serial] == nil { receiverSince[serial] = Date() }
        }
        receiverStatistics = statistics
    }

    /// The active receivers (Beast, SeRo sensors) with a known position.
    var receiverMarks: [ReceiverMark] {
        liveSources.flatMap { source -> [ReceiverMark] in
            let status = liveStatus[source.id]
            guard status != nil, status != .off else { return [] }
            let connected = status == .connected
            switch source.service {
            case .beast:
                guard let position = source.receiverPosition else { return [] }
                let serial = serial(of: source.address)
                let kind = BeastGroup(of: source).map { $0 == .services ? "Beast" : "Beast · \($0.rawValue)" } ?? "Beast"
                return [ReceiverMark(id: source.id.uuidString, name: source.name, position: position, connected: connected,
                                     kind: kind, address: source.address, altitude: source.altitude,
                                     serial: serial, statistics: receiverStatistics[serial])]
            case .sero:
                return (seroPositions[source.id] ?? []).map {
                    ReceiverMark(id: "\(source.id.uuidString)/\($0.name)", name: $0.name, position: $0.position, connected: connected,
                                 kind: "SeRo sensor", address: String($0.serial), serial: $0.serial,
                                 statistics: receiverStatistics[$0.serial])
                }
            default:
                return []
            }
        }
    }

    /// Every Beast receiver's decoder, made with the first one.
    @ObservationIgnored private var beastHub: BeastHubClient?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(startServices: Bool = true, historyMapDefaults: UserDefaults? = .standard,
         historyMapWorkers: HistoryMapWorkers = .background) {
        self.historyMapDefaults = historyMapDefaults
        self.historyMapWorkers = historyMapWorkers
        historyMapSettings = historyMapDefaults.map(HistoryMapSettings.load(from:)) ?? HistoryMapSettings()
        historyAISNames = historyMapDefaults.map(History.AISNames.load(from:)) ?? History.AISNames()
        // CSV tables are read in the background; the SQLite databases meanwhile.
        let sources = startServices ? Self.savedDatabaseSources() : [.basestation]
        databaseSources = sources
        let database = AircraftDatabase(sources: sources.filter { !AircraftDatabase.isTable($0.url) })
        self.database = database
        liveDataset = Dataset(name: "Live", isLive: true, database: database)
        guard startServices else { return }
        reloadDatabase()
        // BaseStation not yet in Travel's cache: jet1090's copy, else downloaded.
        if sources.contains(where: { $0.kind == .basestation }),
           !FileManager.default.fileExists(atPath: AircraftDatabase.Source.basestation.url.path) {
            let jet1090 = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/jet1090/basestation.sqb")
            let target = AircraftDatabase.Source.basestation.url
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? FileManager.default.copyItem(at: jet1090, to: target)) != nil {
                reloadDatabase()
            } else if let source = sources.first(where: { $0.kind == .basestation }) {
                refreshDatabase(source)
            }
        }
        if let data = UserDefaults.standard.data(forKey: Self.liveSourcesKey),
           let saved = try? JSONDecoder().decode([LiveSource].self, from: data) {
            liveSources = saved
            // Sources saved before uplink1030 was a default channel: add it
            // once to Redis sources that follow jet1090. Removing it later sticks.
            if !UserDefaults.standard.bool(forKey: Self.uplinkChannelKey) {
                for i in liveSources.indices where liveSources[i].device == nil
                    && liveSources[i].channelList.contains("jet1090") && !liveSources[i].channelList.contains("uplink1030") {
                    liveSources[i].channels += " uplink1030"
                }
                UserDefaults.standard.set(true, forKey: Self.uplinkChannelKey)
                persistLiveSources()
            }
        } else {
            liveSources = LiveSource.defaults
        }
        // Tokens and accounts kept once for all: now each source's own.
        for (service, accounts) in [(LiveSource.Service.airframes, [AirframesFeed.tokenAccount]),
                                    (.sero, [SeroFeed.tokenAccount]),
                                    (.flightradar24, [Flightradar24Feed.credentialsAccount, Flightradar24Feed.tokenAccount])] {
            let ids = liveSources.filter { $0.service == service }.map(\.id)
            for account in accounts { Keychain.migrate(account, to: ids) }
        }
        let live = Set(liveSources.map(\.id))
        Keychain.prune(AirframesFeed.tokenAccount, live: live)
        Keychain.prune(SeroFeed.tokenAccount, live: live)
        Keychain.prune(Flightradar24Feed.credentialsAccount, live: live, companions: [Flightradar24Feed.tokenAccount]) {
            String($0.split(separator: "\n").first ?? "")
        }
        usb.onChange = { [weak self] in self?.adoptPluggedReceivers() }
        adoptPluggedReceivers()
        reloadOwnFlights()
        startUpcomingPlans()
        startLiveLimits()
        if mapLayers.navaids { loadNavaids() }
        if mapLayers.airports { loadResolverAirports() }
        // The globe turns towards where the Mac is, unless data came first.
        // Debugging: the map opens on the radials asked for at launch.
        if let focus = DebugRadials.focus { requestedFocus = focus }
        locator.locate { [weak self] here in
            self?.here = here
            // Not over a recording being opened, which turns the map to its data.
            // Nor over the radials asked for at launch (debugging).
            guard let self, self.dataset == nil, self.selection.isEmpty, self.requestedFocus == nil,
                  DebugRadials.requested.isEmpty else { return }
            self.requestedFocus = MapFocus(id: UUID(), center: here, extent: 0)
        }
    }

    /// The location button's cycle: off, the blue dot shown, the map
    /// centred on it, off again.
    enum MyLocationMode { case off, shown, centered }
    private(set) var myLocationMode = MyLocationMode.off

    func cycleMyLocation() {
        switch myLocationMode {
        case .off:
            myLocationMode = .shown
            // A fresh fix for the dot.
            locator.locate { [weak self] fresh in self?.here = fresh }
        case .shown:
            myLocationMode = .centered
            if let here { centre(on: here) }
            locator.locate { [weak self] fresh in
                guard let self else { return }
                let moved = self.here.map { Geo.distance($0, fresh) > 1_000 } ?? true
                self.here = fresh
                if moved, self.myLocationMode == .centered { self.centre(on: fresh) }
            }
        case .centered:
            myLocationMode = .off
        }
    }

    private func centre(on here: LatLon) {
        requestedFocus = MapFocus(id: UUID(), center: here, extent: 20_000, frame: true, closest: 20_000)
    }

    @ObservationIgnored private let locator = Locator()
    /// Where the Mac is, when Location Services told: a blue dot on the map,
    /// and where live radars are heard from.
    private(set) var here: LatLon? {
        didSet { liveDataset.receiverPosition = here }
    }
    var myPosition: LatLon? { here }

    /// What a live source's radius is measured from: the user's aircraft,
    /// else the selected one, else the Mac.
    private func followedPosition() -> LatLon? {
        for id in [mineID, selectedID].compactMap({ $0 }) {
            if let entity = entities.first(where: { $0.id == id }),
               let latitude = entity.latitude, let longitude = entity.longitude {
                return LatLon(latitude: latitude, longitude: longitude)
            }
        }
        // The Mac's, asked for to services (Flightradar24's area): to a
        // tenth of a degree, no closer.
        return here.map { LatLon(latitude: ($0.latitude * 10).rounded() / 10, longitude: ($0.longitude * 10).rounded() / 10) }
    }

    /// A live source being added or edited (its sheet open).
    var sourceDraft: LiveSource?

    /// An Airframes.io feed is running.
    var runsWorldwideFeed: Bool {
        liveSources.contains { $0.service == .airframes && isRunning($0) }
    }

    /// Keeps the radius of the Airframes.io feeds on the aircraft followed.
    private func refreshFeedCenters() {
        let center = followedPosition()
        let followed = Set([mineID, selectedID].compactMap { $0 })
        for feed in feeds.values {
            (feed as? AirframesFeed)?.center = center
            (feed as? AirframesFeed)?.followed = followed
            (feed as? Flightradar24Feed)?.center = center
        }
        let fr24 = feeds.values.compactMap { $0 as? Flightradar24Feed }
        if !fr24.isEmpty, Date().timeIntervalSince(flightradar24Refreshed) >= 5 {
            flightradar24Refreshed = Date()
            let targets = flightradar24Targets()
            for feed in fr24 { feed.targets = targets }
        }
    }

    @ObservationIgnored private var flightradar24Refreshed = Date.distantPast

    /// What Flightradar24 is asked for: the user's flights in progress now
    /// (written to the data folder too), and the selected aircraft.
    private func flightradar24Targets() -> [Flightradar24Target] {
        let now = Date().timeIntervalSince1970
        let live = liveDataset
        /// Its last position heard in the last 10 minutes, and how old it is.
        func heard(_ id: String) -> (LatLon, Double)? {
            guard let last = live.recentPath(of: id, from: now - 600, to: now + 60).last else { return nil }
            return (last.position, max(0, now - last.t))
        }
        var targets: [Flightradar24Target] = []
        for flight in ownFlights where !flight.isCancelled && flight.covers(now) {
            let plan = plan(for: flight)
            let id = flight.tail.flatMap { database.address(ofRegistration: $0) } ?? plan?.address
            var target = Flightradar24Target(registration: flight.tail, callsign: plan?.callsign ?? flight.callsign, icao24: id)
            target.record = .init(number: flight.number, origin: flight.origin, destination: flight.destination,
                                  departure: flight.departure)
            if let (position, age) = id.flatMap(heard) {
                // About 8° an hour at cruise speed.
                target.expected = position
                target.margin = 1 + age * 0.0025
            } else {
                target.expected = Self.scheduledPosition(flight, at: now)
                target.margin = 3
            }
            targets.append(target)
        }
        if let id = selectedID, !targets.contains(where: { $0.icao24 == id }),
           let entity = entities.first(where: { $0.id == id && $0.kind == .aircraft }),
           let latitude = entity.latitude, let longitude = entity.longitude {
            let registration = database.lookup(id)?.registration
            if registration != nil || entity.name != nil {
                targets.append(Flightradar24Target(registration: registration, callsign: entity.name,
                                                   expected: LatLon(latitude: latitude, longitude: longitude), icao24: id))
            }
        }
        return targets
    }

    /// Where a flight should be from its times alone: at its departure
    /// airport until takeoff, at its destination after landing, along the
    /// great circle in between.
    static func scheduledPosition(_ flight: OwnFlight, at t: Double) -> LatLon? {
        guard let origin = flight.originPosition else { return flight.destinationPosition }
        let times = flight.times
        let takeoff = times.takeOffActual ?? times.takeOffEstimated ?? flight.offBlock + 900
        let landing = times.landingActual ?? times.landingEstimated ?? flight.inBlock - 300
        guard landing > takeoff else { return origin }
        let fraction = min(1, max(0, (t - takeoff) / (landing - takeoff)))
        return Geo.interpolate(origin, flight.destinationPosition, fraction: fraction)
    }

    // MARK: Radio navigation aids layer

    /// What the layers menu of the map shows: the radio navaids (VORs,
    /// DMEs, TACANs, all together) and the airports; the aurora forecast is
    /// in the menu too (`showsAurora`). The airports on at launch, the navaids
    /// off (read the first time they are turned on; a dropped voracious file
    /// turns them on).
    struct MapLayers: Equatable {
        var navaids = false
        var airports = true
        var receivers = UserDefaults.standard.object(forKey: "map.receivers") as? Bool ?? true
        /// Secondary radars heard interrogating.
        var radars = UserDefaults.standard.object(forKey: "map.radars") as? Bool ?? false
    }

    var mapLayers = MapLayers() {
        didSet {
            if mapLayers.navaids { loadNavaids() } else { selectedNavaid = nil }
            if mapLayers.airports { loadResolverAirports() }
            UserDefaults.standard.set(mapLayers.receivers, forKey: "map.receivers")
            if !mapLayers.receivers { selectedReceiver = nil }
            UserDefaults.standard.set(mapLayers.radars, forKey: "map.radars")
            if !mapLayers.radars { selectedRadar = nil }
        }
    }

    /// The airports of the resolver were added to the table: the map's
    /// airports to look at again.
    private(set) var airportTableVersion = 0
    @ObservationIgnored private var resolverAirportsLoaded = false

    /// Completes the airport table with the airports of the resolver's
    /// providers (the airfields of the SIA, LFCX…), once.
    func loadResolverAirports() {
        guard !resolverAirportsLoaded else { return }
        resolverAirportsLoaded = true
        let activity = beginActivity("Reading airports (AIRAC)")
        let heliports = showsHeliports
        Task {
            _ = await Task.detached(priority: .utility) { () -> Int in
                let records = (try? RouteResolver.shared.airports(when: nil)) ?? []
                return Airports.add(records.compactMap { record in
                    // the heliports (Lausanne CHUV) unless left aside, with an H
                    let heliport = record.kind == "heliport"
                    guard heliports || !heliport else { return nil }
                    // the location indicators of EUROCONTROL outside its area
                    // missing from the table: cities (ZBBB BEIJING CITY), old
                    // airfields at rounded positions (ZGCS)
                    guard record.kind != "other" else { return nil }
                    guard let icao = record.icao ?? (Airports.isCode(record.code) ? record.code : nil) else { return nil }
                    return (icao, record.iata, record.name, record.latitude, record.longitude, heliport)
                })
            }.value
            endActivity(activity)
            airportTableVersion += 1
        }
    }

    /// The navaids of the map, when their layer is on.
    var shownNavaids: [Navaid] { mapLayers.navaids ? navaids : [] }

    /// The closed airports on the map and in the history (Kai Tak,
    /// Hellinikon, Montaudran): an option of the settings, kept.
    var showsClosedAirports = UserDefaults.standard.bool(forKey: "map.closedAirports") {
        didSet { UserDefaults.standard.set(showsClosedAirports, forKey: "map.closedAirports") }
    }

    /// The airports without airline traffic on the map, those without an
    /// IATA code: an option of the settings, on by default, kept. Each
    /// option of the airports on shows more of them.
    var showsNonCommercialAirports = UserDefaults.standard.object(forKey: "map.nonCommercialAirports") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsNonCommercialAirports, forKey: "map.nonCommercialAirports") }
    }

    /// The heliports of the AIRAC data (Lausanne CHUV) with the airports,
    /// an H for symbol: an option of the settings, on by default, kept; the
    /// airports read again when it changes.
    var showsHeliports = UserDefaults.standard.object(forKey: "map.heliports") as? Bool ?? true {
        didSet {
            guard showsHeliports != oldValue else { return }
            UserDefaults.standard.set(showsHeliports, forKey: "map.heliports")
            resolverAirportsLoaded = false
            if mapLayers.airports { loadResolverAirports() }
        }
    }

    /// The DMEs of the ILS ("02 GS") with the navaids: an option of the
    /// settings, kept; the navaids read again when it changes.
    var showsILSDMEs = UserDefaults.standard.bool(forKey: Navaids.ilsDMEKey) {
        didSet {
            guard showsILSDMEs != oldValue else { return }
            UserDefaults.standard.set(showsILSDMEs, forKey: Navaids.ilsDMEKey)
            Navaids.reset()
            navaids = []
            selectedNavaid = nil
            if mapLayers.navaids { loadNavaids() }
        }
    }

    var showsNavaids: Bool {
        get { mapLayers.navaids }
        set { mapLayers.navaids = newValue }
    }

    private(set) var navaids: [Navaid] = []
    /// The navaid whose card is open.
    var selectedNavaid: String?
    var selectedNavaidItem: Navaid? {
        selectedNavaid.flatMap { id in navaids.first { $0.id == id } ?? vorSessions.lazy.compactMap(\.navaid).first { $0.id == id } }
    }

    /// Sessions closed on their station's card (still in Recordings).
    var vorSessionsOffCard: Set<String> = []

    /// A station chosen on the map: its card, with every session received from it.
    func selectNavaid(_ id: String?) {
        selectedNavaid = id
        selectedVorSession = id.flatMap { id in vorSessions.first { $0.navaid?.id == id }?.id }
        vorSessionsOffCard = []
    }

    /// A session chosen in the sidebar: its station's card, that session back on it.
    func selectVorSession(_ id: String?) {
        selectedVorSession = id
        selectedNavaid = id.flatMap { id in vorSessions.first { $0.id == id }?.navaid?.id }
        if let id { vorSessionsOffCard.remove(id) }
    }

    // MARK: VOR reception (voracious)

    /// Sessions decoded by voracious, dropped on the window.
    var vorSessions: [VorSession] = []
    /// The session whose card is open.
    var selectedVorSession: String?
    var selectedVorSessionItem: VorSession? { selectedVorSession.flatMap { id in vorSessions.first { $0.id == id } } }

    /// Reads voracious output, finds the station (identifier and frequency;
    /// else the frequency nearest the Mac), shows its radials and frames them.
    func addVorSessions(_ urls: [URL]) {
        let near = here
        let known = vorSessions.compactMap(\.navaid?.position)
        let activity = beginActivity("Reading VOR observations")
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> ([VorSession], [String]) in
                var sessions: [VorSession] = []
                var errors: [String] = []
                for url in urls {
                    do {
                        sessions.append(try Voracious.read(url))
                    } catch {
                        errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                // Those with a decoded identifier first: their stations then
                // place the others (recorded at the same place, often).
                for k in sessions.indices where sessions[k].ident != nil {
                    Voracious.identify(&sessions[k], places: known, near: near)
                }
                let places = known + sessions.compactMap { $0.confirmed ? $0.navaid?.position : nil }
                for k in sessions.indices where sessions[k].navaid == nil {
                    Voracious.identify(&sessions[k], places: places, near: near)
                    if sessions[k].navaid == nil {
                        errors.append("\(sessions[k].url.lastPathComponent): no VOR on \(sessions[k].frequency.map { String(format: "%.2f MHz", $0) } ?? "an unknown frequency")")
                    }
                }
                return (sessions, errors)
            }.value
            endActivity(activity, error: result.1.isEmpty ? nil : result.1.joined(separator: "\n"))
            for session in result.0 {
                vorSessions.removeAll { $0.id == session.id }
                vorSessions.append(session)
            }
            guard let last = result.0.last(where: { $0.navaid != nil }), let navaid = last.navaid else { return }
            if !showsNavaids { showsNavaids = true }
            selectVorSession(last.id)
            let fan = VorFan(last, declination: vorDeclination(last))
            let end = Geo.destination(navaid.position, bearing: fan?.median ?? 0, distance: fan?.length ?? 20_000)
            requestedFocus = MapFocus(
                id: UUID(),
                center: LatLon(latitude: (navaid.position.latitude + end.latitude) / 2, longitude: (navaid.position.longitude + end.longitude) / 2),
                extent: (fan?.length ?? 20_000) * 1.6, frame: true, closest: 15_000
            )
            placeOnVorSession()
        }
    }

    // MARK: Radio recordings decoded here (voracious, linked in)

    /// Running decoders, by recording path (kept alive while they run).
    @ObservationIgnored var decoders: [String: AnyObject] = [:]

    /// Recordings being decoded: their sessions fill as radials come.
    var decoding: Set<String> = []

    /// VOR receptions running on SDRs, by live source.
    var vorReceptions: [UUID: SdrVorReception] = [:]
    /// Delays before reopening a VOR receiver's lost device, per receiver.
    @ObservationIgnored var vorRetries: [UUID: Backoff] = [:]
    /// The table under the map, and its tab.
    var showsTable = false
    var tableTab: TableTab = .aircraft

    /// Datalink received on SDRs, by live source (their feed in `feeds`).
    var datalinkReceptions: [UUID: SdrDatalinkReception] = [:]
    /// Their waterfalls, while a panel shows one.
    @ObservationIgnored var waterfalls: [UUID: Waterfall] = [:]

    /// I/Q and audio recordings dropped on the window. VOR band: the VORs
    /// heard are found, each becomes a session filled as it is decoded.
    /// Other bands are named, not decoded yet.
    func decodeCaptures(_ urls: [URL]) {
        for url in urls where !decoding.contains(url.path) {
            let capture: RadioCapture
            switch RadioCapture.open(url) {
            case let .success(c): capture = c
            case let .failure(error):
                endActivity(beginActivity(url.lastPathComponent), error: error.localizedDescription)
                continue
            }
            // Tuned to a localizer's channel: that localizer.
            if Self.isLocalizerCapture(capture) {
                decodeLocalizer(capture)
                continue
            }
            guard capture.band == .vor else {
                let activity = beginActivity(url.lastPathComponent)
                endActivity(activity, error: String(format: "%@: %@ recording at %.3f MHz, not decodable in Travel yet",
                                                    url.lastPathComponent, capture.band.name, capture.centerMhz))
                continue
            }
            decodeVors(capture)
        }
    }

    private func decodeVors(_ capture: RadioCapture) {
        let url = capture.url
        let activity = beginActivity("Decoding the VORs of \(url.lastPathComponent)")
        decoding.insert(url.path)
        Task {
            // Which VORs: found in the I/Q's first seconds; an audio file is one.
            let found: Result<[Double], Error>
            switch capture.kind {
            case .audio(let frequency):
                found = .success([frequency])
            case .iq:
                found = await Task.detached(priority: .userInitiated) {
                    Result { try findVors(path: url.path).map(\.frequencyMhz) }
                }.value
            }
            guard case let .success(frequencies) = found, !frequencies.isEmpty else {
                decoding.remove(url.path)
                let reason: String
                switch found {
                case let .failure(error): reason = "\(error)"
                case .success: reason = "no VOR heard (a carrier with its 9960 Hz subcarrier)"
                }
                endActivity(activity, error: "\(url.lastPathComponent): \(reason)")
                return
            }
            startSessions(url, frequencies)
            let stream = VorStream { [weak self = self] radials, errors, ended in
                self?.receive(radials, errors: errors, from: url, ended: ended, activity: activity)
            }
            do {
                switch capture.kind {
                case .audio(let frequency):
                    decoders[url.path] = try WavDecoding.start(path: url.path, frequencyMhz: frequency, listener: stream)
                case .iq(let settings):
                    let receiverSettings = ReceiverSettings(
                        input: url.path, sampleRate: settings.sampleRate, centerMhz: settings.centerMhz,
                        format: settings.format, windowSeconds: Voracious.window, paced: false
                    )
                    decoders[url.path] = try Receiver.start(
                        settings: receiverSettings,
                        vors: frequencies.map { VorRequest(frequencyMhz: $0, recording: nil) },
                        listener: stream
                    )
                }
            } catch {
                decoding.remove(url.path)
                endActivity(activity, error: "\(url.lastPathComponent): \(error)")
            }
        }
    }

    static func sessionID(_ url: URL, _ frequency: Double) -> String {
        url.path + String(format: "#%.2f", frequency)
    }

    /// Empty sessions for the VORs about to be decoded, on their likely
    /// station (frequency, file name, the Mac). The map waits for a Morse
    /// identifier to confirm one: a frequency alone can name a station
    /// hundreds of kilometres away (KLO's WAV placed on MUR, 114.85 too).
    private func startSessions(_ url: URL, _ frequencies: [Double]) {
        let known = vorSessions.compactMap(\.navaid?.position)
        for frequency in frequencies {
            var session = VorSession(id: Self.sessionID(url, frequency), url: url, frequency: frequency, observations: [])
            Voracious.identify(&session, places: known, near: here)
            vorSessions.removeAll { $0.id == session.id }
            vorSessions.append(session)
        }
        framedRecordings.remove(url.path)
    }

    /// Recordings whose station the map was turned to.
    @ObservationIgnored private var framedRecordings: Set<String> = []

    /// The station's card open, the map on it: once per recording.
    func frameDecoded(_ session: VorSession) {
        guard let navaid = session.navaid, !framedRecordings.contains(session.url.path) else { return }
        framedRecordings.insert(session.url.path)
        if !showsNavaids { showsNavaids = true }
        selectVorSession(session.id)
        requestedFocus = MapFocus(id: UUID(), center: navaid.position, extent: 60_000, frame: true, closest: 15_000)
    }

    /// Radials as decoded: appended to their session, outliers flagged
    /// again, the station confirmed once an identifier is decoded.
    func receive(_ radials: [VorObservation], errors: [String], from url: URL, ended: Bool, activity: UUID) {
        let hadTime = vorSessions.contains { $0.start != nil }
        var touched = Set<String>()
        for radial in radials {
            let id = Self.sessionID(url, radial.frequencyMhz)
            guard let k = vorSessions.firstIndex(where: { $0.id == id }) else { continue }
            vorSessions[k].observations.append(VorSession.Observation(radial))
            touched.insert(id)
        }
        for id in touched {
            guard let k = vorSessions.firstIndex(where: { $0.id == id }) else { continue }
            var session = vorSessions[k]
            Voracious.flagOutliers(&session.observations)
            let idents = session.observations.compactMap(\.ident)
            let ident = Dictionary(grouping: idents, by: { $0 }).max { $0.value.count < $1.value.count }?.key
            if ident != session.ident {
                session.ident = ident
                if !session.confirmed {
                    let places = vorSessions.compactMap { $0.confirmed ? $0.navaid?.position : nil }
                    Voracious.identify(&session, places: places, near: here)
                }
            }
            vorSessions[k] = session
            if session.confirmed { frameDecoded(session) }
        }
        // The clock on the recording from its first radial (not 1970).
        if !hadTime, dataset == nil, vorReceptions.isEmpty, vorSessions.contains(where: { $0.start != nil }) { spanVorSessions() }
        guard ended, decoders[url.path] != nil || decoding.contains(url.path) else {
            // Stopped by hand: its activity ends with it.
            if ended { endActivity(activity) }
            if !errors.isEmpty { endActivity(beginActivity(url.lastPathComponent), error: errors.joined(separator: "\n")) }
            return
        }
        decoders[url.path] = nil
        // A reception on an SDR that ended by itself (unplugged, claimed):
        // its device opened again later, its sessions going on.
        if let id = vorReceptions.first(where: { $0.value.url == url })?.key {
            retryVor(id, errors.last ?? "the receiver stopped", activity: activity)
            return
        }
        decoding.remove(url.path)
        let empty = vorSessions.filter { $0.url == url && $0.observations.isEmpty }.map(\.id)
        vorSessions.removeAll { empty.contains($0.id) }
        // No identifier decoded: the likely station after all (not confirmed).
        if let guess = vorSessions.last(where: { $0.url == url && $0.navaid != nil }) { frameDecoded(guess) }
        endActivity(activity, error: errors.isEmpty ? nil : "\(url.lastPathComponent): " + errors.joined(separator: "\n"))
        if dataset == nil { spanVorSessions() }
        placeOnVorSession()
    }

    // MARK: Hearing a VOR's ident

    /// The session whose Morse ident is being played.
    private(set) var playingVorSession: String?
    @ObservationIgnored private var playback: AudioPlayback?

    /// Its recording holds the signal (I/Q or WAV), not only radials.
    func canPlay(_ session: VorSession) -> Bool {
        RadioCapture.isCapture(session.url) && session.frequency != nil
    }

    /// Plays the session's ident from the replay's time (its start when the
    /// replay is elsewhere), the replay running along at 1×; again: stops.
    func toggleVorAudio(_ id: String) {
        if playingVorSession == id {
            stopVorAudio()
            isPlaying = false
            return
        }
        stopVorAudio()
        guard let session = vorSessions.first(where: { $0.id == id }), canPlay(session),
              let frequency = session.frequency, let start = session.start, let end = session.end else { return }
        let first = start - Voracious.window
        let from = replayTime.flatMap { (first...end).contains($0) ? $0 : nil } ?? first
        playingVorSession = id
        let path = session.url.path
        let ended = PlaybackEnd { [weak self = self] in
            guard let self, self.playingVorSession == id else { return }
            self.playingVorSession = nil
            self.playback = nil
        }
        Task {
            let started = await Task.detached(priority: .userInitiated) {
                Result { try AudioPlayback.start(path: path, frequencyMhz: frequency, fromUnix: from, listener: ended) }
            }.value
            guard playingVorSession == id else {
                if case let .success(p) = started { Task.detached { p.stop() } }
                return
            }
            switch started {
            case let .success(p):
                playback = p
                // The replay along with the sound.
                if dataset == nil || !(dataset?.isLive ?? false) {
                    currentTime = min(rangeEnd, max(rangeStart, from))
                    speed = 1
                    isPlaying = true
                }
            case let .failure(error):
                playingVorSession = nil
                endActivity(beginActivity(session.url.lastPathComponent), error: "Sound: \(error)")
            }
        }
    }

    func stopVorAudio() {
        guard playingVorSession != nil || playback != nil else { return }
        let p = playback
        playback = nil
        playingVorSession = nil
        if let p { Task.detached { p.stop() } }
    }

    /// Stops what decodes a session's recording or SDR; the sessions keep
    /// their radials, those without any go.
    func stopDecoding(sessionsOf url: URL) {
        if let reception = vorReceptions.values.first(where: { $0.url == url }) {
            stopReception(reception.sourceID)
            return
        }
        stopDecoding(url)
        vorSessions.removeAll { $0.url == url && $0.observations.isEmpty }
        if let selected = selectedVorSession, !vorSessions.contains(where: { $0.id == selected }) { selectVorSession(nil) }
    }

    private func stopDecoding(_ url: URL) {
        guard let decoder = decoders.removeValue(forKey: url.path) else { return }
        decoding.remove(url.path)
        Task.detached {
            (decoder as? Receiver)?.stop()
            (decoder as? WavDecoding)?.stop()
        }
    }

    /// Where the VOR receiver is now: a Strava track when one is loaded,
    /// else the user's aircraft.
    var vorReceiver: LatLon? {
        guard dataset != nil else { return nil }
        let receiver = entities.first { Strava.isEntity($0.id) } ?? mineID.flatMap { id in entities.first { $0.id == id } }
        guard let latitude = receiver?.latitude, let longitude = receiver?.longitude else { return nil }
        return LatLon(latitude: latitude, longitude: longitude)
    }

    /// Degrees east: radials become true bearings with the local magnetic
    /// declination (WMM, at the station, when received), not the station
    /// declination X-Plane gives (TOU: 0.0°, WMM +1.8° in 2026, which the
    /// Strava track confirms: median residual −1.7° → +0.1°).
    func vorDeclination(_ session: VorSession) -> Double {
        guard let navaid = session.navaid else { return 0 }
        return Magnetic.declination(at: navaid.position, time: session.start ?? Date().timeIntervalSince1970)
    }

    /// The entity carrying the VOR receiver: a Strava track, else the user's aircraft.
    var vorReceiverID: String? {
        dataset?.series.first { Strava.isEntity($0.id) }?.id ?? mineID
    }

    /// The magnetic radial the receiver was really on, at the middle of the
    /// window ending at `time`: true bearing from the station, minus the
    /// station declination.
    func expectedRadial(_ session: VorSession, at time: Double) -> Double? {
        guard let navaid = session.navaid, let id = vorReceiverID,
              let position = dataset?.position(of: id, at: time - Voracious.window / 2) else { return nil }
        let bearing = Geo.bearing(navaid.position, position) - vorDeclination(session)
        return (bearing + 360).truncatingRemainder(dividingBy: 360)
    }

    /// With a recording that covers a VOR session: paused a few seconds
    /// before its first radial, the map framed on the station and the receiver.
    func placeOnVorSession() {
        if dataset == nil { spanVorSessions() }
        guard let dataset, !dataset.isLive, let session = selectedVorSessionItem ?? vorSessions.last,
              let start = session.start, let navaid = session.navaid,
              start >= rangeStart, start <= rangeEnd else { return }
        isPlaying = false
        currentTime = max(rangeStart, start - 5)
        guard let id = vorReceiverID, let receiver = dataset.position(of: id, at: start) else { return }
        requestedFocus = MapFocus(
            id: UUID(),
            center: LatLon(latitude: (navaid.position.latitude + receiver.latitude) / 2,
                           longitude: (navaid.position.longitude + receiver.longitude) / 2),
            extent: Geo.distance(navaid.position, receiver) * 1.3, frame: true, closest: 5_000
        )
    }

    func removeVorSession(_ id: String) {
        let url = vorSessions.first { $0.id == id }?.url
        vorSessions.removeAll { $0.id == id }
        // Its recording no longer shown: stop decoding it.
        if let url, !vorSessions.contains(where: { $0.url == url }) { stopDecoding(url) }
        if selectedVorSession == id { selectVorSession(nil) }
        if dataset == nil { spanVorSessions() }
    }

    /// Replaying voracious sessions alone, no recording shown: the clock
    /// spans them, from the start of the first window.
    var replaysVorOnly: Bool { dataset == nil && vorReceptions.isEmpty && vorSessions.contains { $0.start != nil } }

    /// The replay's time, for what follows it (VOR cones, cards); nil when
    /// nothing is replayed.
    var replayTime: Double? {
        // Receiving live: now (the views refresh with each radial).
        if dataset == nil, !vorReceptions.isEmpty { return Date().timeIntervalSince1970 }
        return dataset != nil || replaysVorOnly ? currentTime : nil
    }

    /// The clock over the sessions, at their start, paused, in real time.
    private func spanVorSessions() {
        guard dataset == nil else { return }
        let starts = vorSessions.compactMap(\.start), ends = vorSessions.compactMap(\.end)
        guard let start = starts.min(), let end = ends.max() else {
            isPlaying = false
            return
        }
        isPlaying = false
        rangeStart = start - Voracious.window
        rangeEnd = max(end + 1, rangeStart + 1)
        speed = 1
        currentTime = rangeStart
        startTicker()
    }

    func loadNavaids() {
        guard navaids.isEmpty else { return }
        let activity = beginActivity("Reading navaids (X-Plane, AIRAC)")
        Task {
            let all = await Task.detached(priority: .userInitiated) { Navaids.all() }.value
            navaids = all
            endActivity(activity, error: all.isEmpty ? "No navaid in the AIRAC data of the settings" : nil)
        }
    }

    // MARK: Navigation data settings

    /// Where the navigation data are and which providers are read.
    private(set) var resolverSettings = ResolverSettings.current

    /// New settings: saved, the resolver and the navaids read again (the
    /// plans already resolved keep their routes until fetched again).
    func applyResolverSettings(_ settings: ResolverSettings) {
        guard settings != resolverSettings else { return }
        resolverSettings = settings
        ResolverSettings.apply(settings)
        reloadResolverData()
    }

    /// The AIRAC data read again: the settings changed, or data were
    /// downloaded.
    func reloadResolverData() {
        RouteResolver.reload()
        Navaids.reset()
        navaids = []
        selectedNavaid = nil
        if mapLayers.navaids { loadNavaids() }
        resolverAirportsLoaded = false
        if mapLayers.airports { loadResolverAirports() }
    }

    // MARK: Wind layer

    /// GFS winds shown, at `windLevel`: off at launch. While on, the files of
    /// the displayed day are fetched (and kept, with temperatures and
    /// humidities) every 30 minutes, as new runs come out.
    var showsWind = false {
        didSet {
            guard showsWind != oldValue else { return }
            weatherLayersChanged()
        }
    }
    /// A level's temperature or contrails shaded on the map (instead of
    /// the wind's speed, its particles kept), from the same GFS files.
    var atmosphereShading: AtmosphereShading? {
        didSet {
            guard atmosphereShading != oldValue else { return }
            weatherLayersChanged()
        }
    }
    var showsTemperature: Bool {
        get { atmosphereShading == .temperature }
        set { atmosphereShading = newValue ? .temperature : atmosphereShading == .temperature ? nil : atmosphereShading }
    }
    var showsContrails: Bool {
        get { atmosphereShading == .contrails }
        set { atmosphereShading = newValue ? .contrails : atmosphereShading == .contrails ? nil : atmosphereShading }
    }
    /// Overall propulsion efficiency of the contrails' criterion: 0.3 for
    /// older engines, 0.4 for recent ones.
    var contrailEfficiency = UserDefaults.standard.object(forKey: "map.contrailEfficiency") as? Double ?? 0.3 {
        didSet { UserDefaults.standard.set(contrailEfficiency, forKey: "map.contrailEfficiency") }
    }
    /// Temperature and humidity of the level at the step nearest the displayed time.
    private(set) var atmosphere: AtmosphereField?
    /// Any GFS layer on: the files fetched, the fields read.
    var showsWeather: Bool { showsWind || atmosphereShading != nil }

    private func weatherLayersChanged() {
        if !showsWeather {
            windTask?.cancel(); windTask = nil; wind = nil; atmosphere = nil; windKey = nil
            return
        }
        windKey = nil
        if windTask == nil { startWind() } else { refreshWind() }
    }
    /// The pressure level shown (hPa), one of `GFS.levels`.
    var windLevel = 250 {
        didSet { if windLevel != oldValue { refreshWind() } }
    }
    /// Opacity of the speed shading (the particles stay as they are).
    var windOpacity = 0.3
    /// The wind of the level at the step nearest the displayed time.
    private(set) var wind: WindField?
    @ObservationIgnored private var windTask: Task<Void, Never>?
    @ObservationIgnored private var windSteps: [GFS.Step] = []
    @ObservationIgnored private var windKey: String?

    private func startWind() {
        windTask?.cancel()
        windSteps = GFS.saved()
        refreshWind()
        windTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let t = dataset == nil || currentTime == 0 ? Date().timeIntervalSince1970 : currentTime
                let activity = beginActivity("Downloading GFS (wind, temperature, humidity)")
                let (saved, steps) = await Task.detached(priority: .utility) { () -> (Int, [GFS.Step]) in
                    let now = Date().timeIntervalSince1970
                    let latest = await GFS.latestRun(before: now)
                    // The day displayed, if it is still on AWS (about ten days).
                    let wanted = GFS.steps(forDayOf: min(t, now), latestRun: latest)
                    return (await GFS.fetch(wanted), GFS.saved())
                }.value
                windSteps = steps
                // Said once per download, not at every move of the clock.
                endActivity(activity, error: GFS.nearest(t, in: steps) == nil ? Self.noWind(at: t) : nil)
                if saved > 0 { windKey = nil }
                refreshWind()
                try? await Task.sleep(for: .seconds(1800))
            }
        }
    }

    /// Why there is no wind at a time.
    private static func noWind(at t: Double) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "d MMM yyyy HH:mm"
        let when = formatter.string(from: Date(timeIntervalSince1970: t))
        // NOAA's archive on AWS starts on 26 February 2021.
        return t < 1_614_297_600 ? "No GFS winds before 26 Feb 2021 (\(when) UTC)"
            : "No GFS winds within 1.5 h of \(when) UTC"
    }

    private func refreshWind() {
        guard showsWeather else { return }
        let t = dataset == nil || currentTime == 0 ? Date().timeIntervalSince1970 : currentTime
        guard let step = GFS.nearest(t, in: windSteps) else {
            wind = nil
            atmosphere = nil
            windKey = nil
            return
        }
        let level = windLevel
        let (needsWind, needsAtmosphere) = (showsWind, atmosphereShading != nil)
        let key = "\(step.local.path)|\(level)|\(needsWind)|\(needsAtmosphere)"
        guard key != windKey else { return }
        windKey = key
        Task {
            let (field, air) = await Task.detached(priority: .userInitiated) {
                (needsWind ? WindField.read(step, hPa: level) : nil, needsAtmosphere ? AtmosphereField.read(step, hPa: level) : nil)
            }.value
            if windKey == key {
                wind = field
                atmosphere = air
            }
        }
    }

    // MARK: Aurora forecast layer

    /// The aurora layer is shown: off at launch, nothing fetched until it
    /// is turned on.
    var showsAurora = false {
        didSet {
            guard showsAurora != oldValue else { return }
            if showsAurora { startAurora() } else { auroraTask?.cancel(); auroraTask = nil }
        }
    }
    /// The forecast for the displayed time, if one was saved near it.
    private(set) var aurora: AuroraGrid?
    /// Kp and solar wind saved around the displayed time.
    private(set) var spaceWeather: SpaceWeather?
    @ObservationIgnored private var auroraTask: Task<Void, Never>?
    @ObservationIgnored private var auroraFiles: [(forecast: Double, url: URL)] = []
    @ObservationIgnored private var auroraURL: URL?

    /// While the layer is on: fetch every 5 minutes (each new version is
    /// kept in `~/Documents/data/travel/aurora`), and show the version nearest the displayed time.
    private func startAurora() {
        auroraTask?.cancel()
        auroraTask = Task { [weak self] in
            var pass = 0
            while !Task.isCancelled {
                // The solar wind files are large (5 MB): every 15 minutes.
                let solarWind = pass % 3 == 0
                pass += 1
                let files = await Task.detached(priority: .utility) { () -> [(forecast: Double, url: URL)] in
                    await Aurora.fetch()
                    await SpaceWeather.fetch(solarWind: solarWind)
                    return Aurora.saved()
                }.value
                guard let self else { return }
                auroraFiles = files
                refreshAurora()
                refreshSpaceWeather()
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    /// Reads the saved Kp and solar wind around the displayed time.
    private func refreshSpaceWeather() {
        let t = dataset == nil || currentTime == 0 ? Date().timeIntervalSince1970 : currentTime
        Task {
            let weather = await Task.detached(priority: .utility) { SpaceWeather.load(around: t) }.value
            if weather != spaceWeather { spaceWeather = weather }
        }
    }

    private func refreshAurora() {
        guard showsAurora else { return }
        // Nothing displayed yet: the present.
        let t = dataset == nil || currentTime == 0 ? Date().timeIntervalSince1970 : currentTime
        let url = Aurora.nearest(t, in: auroraFiles)
        guard url != auroraURL else { return }
        auroraURL = url
        refreshSpaceWeather()
        guard let url else {
            aurora = nil
            return
        }
        Task {
            let grid = await Task.detached(priority: .utility) { Aurora.load(url) }.value
            if auroraURL == url { aurora = grid }
        }
    }

    // MARK: Own flights: their filed plans from B2B

    /// Own flights departing within this many seconds get their plan fetched.
    static let upcomingHorizon = 24 * 3600.0
    /// A flight's plan is fetched automatically at most this often, across
    /// launches; asked for by hand, whenever. Within 3 hours of departure
    /// and in the air, every 5 minutes (slots, EOBT and stand change fast
    /// then); within 12 hours, every 15 minutes; else every hour.
    static func upcomingInterval(_ flight: OwnFlight, now: Double = Date().timeIntervalSince1970) -> Double {
        let until = flight.departure - now
        return until < 3 * 3600 ? 300 : until < 12 * 3600 ? 900 : 3600
    }

    /// The last attempt at a flight's plan, kept across launches: what it
    /// gave is shown again until the next one.
    struct PlanAttempt: Codable {
        var date: Date
        /// The plan's file, when one came.
        var path: String?
        /// `notFound`, `indexesNotReady`, `failed`; nil when loaded.
        var outcome: String?
        var message: String?
    }

    /// Where the B2B plan of one own flight stands.
    struct PlanStatus: Equatable {
        enum Phase: Equatable {
            case fetching
            case loaded
            case notFound
            case indexesNotReady(String)
            case failed(String)
        }
        var phase: Phase
        /// When the last attempt ended (or started, while fetching).
        var date: Date
        var plan: FlightPlan?
        var url: URL?
        /// The plan is the copy saved earlier: the database was unavailable.
        var cached = false
    }

    /// By `OwnFlight.id`.
    private(set) var planStatus: [String: PlanStatus] = [:]
    @ObservationIgnored private var upcomingTask: Task<Void, Never>?
    @ObservationIgnored private var upcomingAttempt: [String: PlanAttempt] = {
        guard let data = UserDefaults.standard.data(forKey: AppState.planAttemptsKey),
              let attempts = try? JSONDecoder().decode([String: PlanAttempt].self, from: data) else { return [:] }
        // Flights long gone are forgotten.
        return attempts.filter { Date().timeIntervalSince($0.value.date) < 3 * 86_400 }
    }()
    private static let planAttemptsKey = "upcomingPlanAttempts"

    /// The last attempt at a flight's plan. Its id holds the departure time,
    /// which Flighty moves with every delay: the attempts of the same flight
    /// number departing within 12 hours count too; the latest that gave a
    /// plan, else the latest.
    private func lastAttempt(_ flight: OwnFlight) -> PlanAttempt? {
        let prefix = "\(flight.number)@"
        let attempts = upcomingAttempt
            .filter { key, _ in
                key == flight.id || (key.hasPrefix(prefix)
                    && Double(key.dropFirst(prefix.count)).map { abs($0 - flight.departure) < 12 * 3600 } == true)
            }
            .map(\.value)
            .sorted { $0.date > $1.date }
        return attempts.first { $0.path != nil } ?? attempts.first
    }

    private func recordAttempt(_ flight: OwnFlight, _ attempt: PlanAttempt) {
        upcomingAttempt[flight.id] = attempt
        if let data = try? JSONEncoder().encode(upcomingAttempt) {
            UserDefaults.standard.set(data, forKey: Self.planAttemptsKey)
        }
    }

    /// What the last attempt gave, shown again without asking B2B.
    private func restore(_ flight: OwnFlight, _ attempt: PlanAttempt) {
        var status = PlanStatus(phase: .notFound, date: attempt.date)
        switch attempt.outcome {
        case nil:
            guard let path = attempt.path, FileManager.default.fileExists(atPath: path) else { return }
            let url = URL(fileURLWithPath: path)
            status.phase = .loaded
            status.url = url
            status.plan = FlightPlan.load(url)
            add([url])
        case "indexesNotReady": status.phase = .indexesNotReady(attempt.message ?? "")
        case "failed": status.phase = .failed(attempt.message ?? "")
        default: break
        }
        planStatus[flight.id] = status
    }
    /// Where the map should look, asked for from the sidebar (a flight's
    /// route); cleared when another dataset is shown.
    private(set) var requestedFocus: MapFocus?

    /// The own flights the sidebar lists: in the air, or departing or
    /// arrived within 24 hours of now (wall clock), by departure.
    /// Also, whenever they flew, those whose plan is loaded.
    var listedFlights: [OwnFlight] {
        let now = Date().timeIntervalSince1970
        let opened = historyFlights.values.map(\.flight).filter { past in !ownFlights.contains { $0.id == past.id } }
        return (ownFlights + opened)
            .filter { ($0.departure <= now + Self.upcomingHorizon && $0.arrival >= now - Self.upcomingHorizon)
                || loadedPlan(for: $0) != nil || historyFlights[$0.id] != nil }
            .sorted { $0.departure < $1.departure }
    }

    /// "🇫🇷 39BDA2 · F-HPNC · BCS3", as the side panel writes an aircraft:
    /// the aircraft database's registration and type when it knows the
    /// address (Flighty writes FHPNC), else those given.
    func aircraftLine(address: String?, registration: String?, typecode: String?) -> String {
        let address = address?.lowercased() ?? registration.flatMap { database.address(ofRegistration: $0) }
        let record = address.flatMap { database.lookup($0) }
        let registration = record?.registration ?? registration
        let text = [address?.uppercased(), registration, record?.typecode ?? typecode].compactMap { $0 }.joined(separator: " · ")
        guard let address, let flag = Countries.lookup(icao24: address, registration: registration)?.flag else { return text }
        return "\(flag) \(text)"
    }

    /// Loaded plans that are none of the user's flights (in Flighty).
    var otherPlans: [FlightPlan] {
        let own = Set(ownFlights.compactMap { loadedPlan(for: $0)?.id })
        let fetched = Set(planStatus.values.compactMap { $0.plan?.id })
        return flightPlans.filter { !own.contains($0.id) && !fetched.contains($0.id) }
    }

    /// A loaded plan whose card is open in the side panel, when its
    /// aircraft is not shown.
    var selectedPlanID: String?

    /// Every 5 minutes: re-read Flighty, and for each own flight departing in
    /// the next 24 hours or in the air, fetch its filed plan with atmlab
    /// (at most every `upcomingInterval` per flight, even across launches:
    /// the plan may change until departure) and show it.
    private func startUpcomingPlans() {
        guard ProcessInfo.processInfo.environment["TRAVEL_NO_B2B"] == nil else { return }
        upcomingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.fetchUpcomingPlans()
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    // MARK: History

    /// Flights of trips opened from History (Flighty's manual flights too),
    /// with the aircraft that flew them when known.
    private var historyFlights: [String: (flight: OwnFlight, aircraft: String?)] = [:]

    /// Past trips by year, newest first; nil until first scanned.
    private(set) var history: [History.Year]?
    /// The receivers' Parquet days, latest first (History ▸ Data).
    var parquetDays: [ParquetDays.Day]?
    /// Aircraft of each day, by its id; -1 while counted.
    var parquetAircraft: [String: Int] = [:]
    /// A receivers' day opened: its bar, whose 30 minutes are loaded.
    var openDay: ParquetDays.Day?
    /// What of the day is loaded (30 minutes from a click).
    var dayWindow: ClosedRange<Double>?
    /// The part of the day the bar shows; nil: midnight to midnight.
    var dayZoom: ClosedRange<Double>?
    /// Where the clock goes once the window is loaded.
    @ObservationIgnored private var pendingSeek: Double?

    static let dayWindowLength = 1800.0

    /// Each file of the day read for the map (`RecordingLoader` light).
    @ObservationIgnored private var dayParts: [URL: [Series]] = [:]
    /// The selected aircraft with all its columns, over the files read.
    @ObservationIgnored private var dayDetail: (id: String, files: Set<URL>, series: [Series])?
    @ObservationIgnored private var dayTask: Task<Void, Never>?
    /// The day's datasets are one for the map: it is not moved as the
    /// clock reads on.
    @ObservationIgnored private var dayDatasetID = UUID()
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    /// Reading files of the day.
    var dayBusy = false

    /// 30 minutes of the day from `time`, those files read already kept.
    func loadDayWindow(at time: Double) {
        guard let day = openDay else { return }
        let from = min(max(time, day.start), day.start + 86_400 - 60)
        pendingSeek = from
        if !selection.isEmpty { selection = [] }
        readDay(ParquetDays.files(from: from, to: from + Self.dayWindowLength, in: [day]), keepingView: false)
    }

    /// While playing: the next file read before the clock gets there, those
    /// left 10 minutes behind forgotten.
    private func followDay() {
        guard let day = openDay, dayTask == nil, !dayParts.isEmpty else { return }
        let wanted = ParquetDays.files(from: currentTime - 600, to: currentTime + Self.dayWindowLength, in: [day])
        guard wanted.contains(where: { dayParts[$0] == nil }) else { return }
        readDay(wanted, keepingView: true)
    }

    private func readDay(_ files: [URL], keepingView: Bool) {
        guard !files.isEmpty else { return }
        dayTask?.cancel()
        let missing = files.filter { dayParts[$0] == nil }
        let kept = dayParts.filter { files.contains($0.key) }
        dayBusy = true
        dayTask = Task {
            let read = await Task.detached(priority: .userInitiated) { () -> [URL: [Series]] in
                await withTaskGroup(of: (URL, [Series]?).self) { group in
                    for url in missing {
                        group.addTask { (url, try? RecordingLoader.load([url], fill: false, light: true) { _ in }) }
                    }
                    var parts: [URL: [Series]] = [:]
                    for await (url, series) in group { if let series { parts[url] = series } }
                    return parts
                }
            }.value
            guard !Task.isCancelled, openDay != nil else { return }
            dayParts = kept.merging(read) { a, _ in a }
            dayTask = nil
            dayBusy = false
            showDay(keepingView: keepingView)
            if let id = selectedID { readDetail(id) }
        }
    }

    /// The day's dataset: the files read, the selected aircraft whole.
    private func showDay(keepingView: Bool) {
        let files = dayParts.keys.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let detail = dayDetail.flatMap { $0.files == Set(files) ? $0 : nil }
        var parts = files.map { url in dayParts[url]!.filter { $0.id != detail?.id } }
        if let detail { parts.append(detail.series) }
        let series = RecordingLoader.combine(parts)
        guard !series.isEmpty, let day = openDay else { return }
        let first = dataset?.id != dayDatasetID
        let dataset = Dataset(name: day.id, isLive: false, database: database, id: dayDatasetID)
        dataset.merge(series)
        show(dataset, keepingView: keepingView || pendingSeek == nil)
        dayWindow = dataset.start...max(dataset.end, dataset.start + 1)
        if first { frameMiddle(of: series) }
    }

    /// The map onto where the aircraft were: the middle of their positions
    /// (one per aircraft and minute), as far as nine in ten of them.
    private func frameMiddle(of series: [Series]) {
        var points: [LatLon] = []
        for item in series where item.kind == .aircraft {
            var minute = -1
            for p in item.positions where Int(p.t / 60) != minute {
                minute = Int(p.t / 60)
                points.append(LatLon(latitude: p.latitude, longitude: p.longitude))
            }
        }
        guard !points.isEmpty else { return }
        var x = 0.0, y = 0.0, z = 0.0
        for p in points {
            let la = p.latitude * .pi / 180, lo = p.longitude * .pi / 180
            x += cos(la) * cos(lo); y += cos(la) * sin(lo); z += sin(la)
        }
        let center = LatLon(latitude: atan2(z, (x * x + y * y).squareRoot()) * 180 / .pi, longitude: atan2(y, x) * 180 / .pi)
        let distances = points.map { Geo.distance($0, center) }.sorted()
        let reach = distances[min(distances.count - 1, distances.count * 9 / 10)]
        requestedFocus = MapFocus(id: UUID(), center: center, extent: 2 * max(reach, 20_000), frame: true)
    }

    /// The aircraft selected, with every column (reception, Comm-B),
    /// read from the files of the day read.
    private func readDetail(_ id: String) {
        detailTask?.cancel()
        let files = Set(dayParts.keys)
        guard openDay != nil, id.count == 6, id.allSatisfy(\.isHexDigit), !files.isEmpty else { return }
        if let detail = dayDetail, detail.id == id, detail.files == files { return }
        detailTask = Task {
            let urls = files.sorted { $0.lastPathComponent < $1.lastPathComponent }
            let series = await Task.detached(priority: .userInitiated) {
                try? RecordingLoader.load(urls, fill: false, filter: "icao24 = '\(id)'") { _ in }
            }.value
            guard !Task.isCancelled, let series, selectedID == id, Set(dayParts.keys) == files else { return }
            dayDetail = (id, files, series)
            showDay(keepingView: true)
        }
    }

    /// Leaves the day (its dataset too, when shown).
    func closeDay() {
        let shown = openDay != nil && !dayParts.isEmpty && selection.isEmpty
        forgetDay()
        if shown { show(nil) }
    }

    private func forgetDay() {
        dayTask?.cancel()
        detailTask?.cancel()
        dayTask = nil
        detailTask = nil
        dayParts = [:]
        dayDetail = nil
        dayDatasetID = UUID()
        dayBusy = false
        openDay = nil
        dayWindow = nil
        dayZoom = nil
    }
    private var historyAISNames: History.AISNames
    private(set) var isScanningHistory = false
    /// Sidebar search and the source of the open history map.
    var historyQuery = ""
    @ObservationIgnored var historyMapYears: [History.Year] = []
    /// The trips of the history filter, all on the map (HistoryMap.swift).
    var historyMap: HistoryMap?
    var historyMapStatus: String?
    /// The trips on the history map, for the statistics of an airport.
    var historyMapEntries: [History.Entry] = []
    /// The cancelled ones among those filtered, for the statistics.
    var historyMapCancelled: [History.Entry] = []
    /// What each trip on the map did (runways, go-arounds…), by trip.
    var historyMapEvents: [String: [FlightEvent]] = [:]
    /// What was read of each trip, by trip.
    var historyMapParts: [String: HistoryMapPart] = [:]
    /// Only the flights of the airport whose card is open.
    var historyAirportFilter: HistoryAirportFilter?
    /// The airport whose statistics are shown (ICAO, else the code given).
    var selectedHistoryAirport: String? { historyAirportFilter?.code }
    var historyMapSettings: HistoryMapSettings {
        didSet { if historyMapSettings != oldValue { historyMapSettingsChanged(from: oldValue) } }
    }
    let historyMapDefaults: UserDefaults?
    let historyMapWorkers: HistoryMapWorkers
    @ObservationIgnored var historyMapLoadTask: Task<Void, Never>?
    @ObservationIgnored var historyMapBundleTask: Task<Void, Never>?

    /// Reads Flighty and the data folder again.
    func scanHistory() {
        guard !isScanningHistory else { return }
        isScanningHistory = true
        let activity = beginActivity("History: reading Flighty and \(History.folder.lastPathComponent)/")
        Task {
            let years = await Task.detached(priority: .utility) {
                History.scan(flights: Flighty.ownFlights(manual: true), aisNames: History.AISNames())
            }.value
            history = historyAISNames.applying(to: years)
            isScanningHistory = false
            endActivity(activity)
        }
    }

    func renameAISTrip(_ entry: History.Entry, to name: String) {
        guard entry.isAIS else { return }
        historyAISNames.rename(entry, to: name)
        if let historyMapDefaults { historyAISNames.save(to: historyMapDefaults) }
        if let history {
            let updated = historyAISNames.applying(to: history)
            self.history = updated
            refreshHistoryMapSearch(using: updated)
        }
    }

    /// Opens what Travel can read of a past trip; says what it cannot.
    func open(_ entry: History.Entry, adding extra: [URL] = []) {
        let readable = entry.opened.map(\.url)
        // Its Flighty flight, and the aircraft of its Flightradar24 track,
        // whatever the callsign says (DLH66N for LH1101).
        if let flight = entry.flight {
            let tracked = entry.opened.filter { $0.kind == .flightradar24 }.compactMap(\.url).first
                .flatMap { url in try? Flightradar24.aircraftID(url) }
            // The trip opened last only: it is listed under Flights.
            historyFlights = [flight.id: (flight, tracked)]
            refreshMine()
        }
        if readable.isEmpty, extra.isEmpty {
            let reasons = Set(entry.problems.compactMap(\.problem)).sorted()
            loadError = entry.files.isEmpty
                ? "Nothing in \(History.folder.path) about \(entry.displayTitle)."
                : "Travel cannot read the files of \(entry.displayTitle) yet: " + reasons.joined(separator: "; ") + "."
            return
        }
        for url in readable { recordingTrips[url.path] = entry }
        let plans = entry.opened.filter { $0.kind == .plan }.compactMap { FlightPlan.load($0.url)?.id }
        tripPlans[entry.id] = plans
        hiddenPlans.subtract(plans)
        add(readable + extra)
    }

    /// One pass of the loop above (`force`: whatever the last attempt);
    /// returns the flights it looked at.
    @discardableResult
    func fetchUpcomingPlans(force: Bool = false) async -> [OwnFlight] {
        let flights = await Task.detached(priority: .utility) { Flighty.ownFlights() }.value
        if flights != ownFlights {
            ownFlights = flights
            refreshMine()
        }
        let now = Date().timeIntervalSince1970
        // Departing within 24 hours, or in the air (its plan may still change,
        // and a Travel restarted in flight needs it again).
        let upcoming = flights.filter { $0.departure <= now + Self.upcomingHorizon && $0.arrival >= now }
        // Landed within 24 hours: still listed, the plan last fetched shown
        // again, without asking B2B.
        for flight in flights where flight.arrival < now && flight.arrival >= now - Self.upcomingHorizon
            && planStatus[flight.id] == nil {
            if let last = lastAttempt(flight) { restore(flight, last) }
        }
        for flight in upcoming {
            if !force, let last = lastAttempt(flight), Date().timeIntervalSince(last.date) < Self.upcomingInterval(flight, now: now) - 30 {
                // Just launched: what that attempt gave.
                if planStatus[flight.id] == nil { restore(flight, last) }
                continue
            }
            // The first time, saved files do; then download again: the plan
            // changes until departure, and during the flight.
            await fetchPlan(for: flight, refresh: planStatus[flight.id]?.phase == .loaded)
        }
        return upcoming
    }

    /// Plans being downloaded again from the flight plan section, and what
    /// came of the last attempt, by plan id.
    private(set) var planRefreshing: Set<String> = []
    /// What NM says of the regulations of the plans shown, by "ID day".
    private(set) var regulationInfo: [String: B2BFetch.RegulationInfo] = [:]
    @ObservationIgnored private var regulationAsked: [String: Date] = [:]

    /// Asks NM about a regulation (atmlab), at most every hour.
    func loadRegulation(_ id: String, day: String) async {
        let key = "\(id) \(day)"
        if let asked = regulationAsked[key], Date().timeIntervalSince(asked) < 3600 { return }
        regulationAsked[key] = Date()
        if let info = await B2BFetch.regulation(id, day: day) { regulationInfo[key] = info }
    }
    private(set) var planRefreshNote: [String: String] = [:]

    /// Downloads a loaded plan again (any flight with B2B data), and shows
    /// the new version.
    func refreshPlan(_ plan: FlightPlan) async {
        guard !planRefreshing.contains(plan.id) else { return }
        planRefreshing.insert(plan.id)
        defer { planRefreshing.remove(plan.id) }
        let outcome = await B2BFetch.refresh(plan)
        let format = Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        let now = Date().formatted(format) + "Z"
        switch outcome {
        case .fetched(let url, let cached):
            planRefreshNote[plan.id] = cached ? "B2B unavailable, saved copy kept · \(now)" : "Updated \(now)"
            add([url])
        case .indexesNotReady(let message):
            planRefreshNote[plan.id] = "Indexes not ready (\(message.replacingOccurrences(of: "Indexes not ready: ", with: "")))"
        case .notFound:
            planRefreshNote[plan.id] = "Not found in B2B data · \(now)"
        case .failed(let message):
            planRefreshNote[plan.id] = "Failed: \(message)"
        }
    }

    /// Fetches one flight's plan now, and shows it; `refresh` downloads it
    /// again instead of reusing saved files.
    /// Plans whose trajectory is being downloaded (FR24, OpenSky), and what
    /// came of the last attempt, by plan id.
    private(set) var trackFetching: Set<String> = []
    private(set) var trackNote: [String: String] = [:]

    /// The user's flight a plan is for, if any.
    func ownFlight(of plan: FlightPlan) -> OwnFlight? {
        listedFlights.first { self.plan(for: $0)?.id == plan.id }
    }

    /// What to ask FR24 or OpenSky for a plan's flight: its address and
    /// registration from the plan (or the aircraft database), its number
    /// and block times from Flighty when it is the user's.
    func trackRequest(_ plan: FlightPlan) -> TrackFetch.Request? {
        guard let eobt = Self.planDate(plan.eobt) else { return nil }
        let own = ownFlight(of: plan)
        let times = plan.times
        let off = own?.times.offBlockActual ?? times.aobt.flatMap(Self.planDate) ?? eobt
        let on = own?.times.inBlockActual ?? times.inBlock.flatMap(Self.planDate) ?? times.ata.flatMap(Self.planDate)
            ?? own?.inBlock ?? times.eta.flatMap(Self.planDate) ?? off + 4 * 3600
        let registration = plan.registration ?? own?.tail
        let icao24 = plan.address ?? registration.flatMap { database.address(ofRegistration: $0) }
        return TrackFetch.Request(
            number: own?.number, registration: registration, icao24: icao24,
            origin: plan.departure, destination: plan.destination,
            scheduled: own?.times.offBlockScheduled ?? eobt,
            start: off - 15 * 60, stop: on + 20 * 60,
            reference: Airports.entry(code: plan.departure)?.position)
    }

    /// The plan's flight trajectory from FR24 or OpenSky, when no antenna
    /// recorded it: saved with the other data, and shown.
    func fetchTrack(_ plan: FlightPlan, from source: TrackFetch.Source) async {
        let key = "\(plan.id) \(source.rawValue)"
        guard !trackFetching.contains(key), let request = trackRequest(plan) else { return }
        trackFetching.insert(key)
        defer { trackFetching.remove(key) }
        let activity = beginActivity("\(plan.callsign) \(plan.departure)–\(plan.destination) trajectory (\(source.rawValue))")
        let outcome = await TrackFetch.fetch(request, from: source)
        let format = Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        let now = Date().formatted(format) + "Z"
        switch outcome {
        case .fetched(let url, let count, let last):
            endActivity(activity)
            let unit = source == .opensky ? "messages" : "points"
            let until = last.map { " until " + Date(timeIntervalSince1970: $0).formatted(format) + "Z" } ?? ""
            trackNote[plan.id] = "\(source.rawValue): \(count) \(unit)\(until) · \(now)"
            add([url])
        case .notFound(let message):
            endActivity(activity, error: message)
            trackNote[plan.id] = "\(source.rawValue): \(message) · \(now)"
        case .failed(let message):
            endActivity(activity, error: message)
            trackNote[plan.id] = "\(source.rawValue) failed: \(message) · \(now)"
        }
    }

    func fetchPlan(for flight: OwnFlight, refresh: Bool = false) async {
        guard planStatus[flight.id]?.phase != .fetching else { return }
        var status = planStatus[flight.id] ?? PlanStatus(phase: .fetching, date: Date())
        guard B2BFetch.canFetch(flight) else {
            status.phase = .failed("no ICAO callsign or airports in Flighty")
            planStatus[flight.id] = status
            return
        }
        status.phase = .fetching
        status.date = Date()
        planStatus[flight.id] = status
        let activity = beginActivity("\(flight.number) \(flight.origin)–\(flight.destination) flight plan (B2B)")
        let outcome = await B2BFetch.fetch(flight, refresh: refresh)
        switch outcome {
        case .fetched, .indexesNotReady: endActivity(activity)
        case .notFound: endActivity(activity, error: "Not found in B2B")
        case .failed(let message): endActivity(activity, error: message)
        }
        status.date = Date()
        switch outcome {
        case .fetched(let url, let cached):
            status.phase = .loaded
            status.url = url
            status.cached = cached
            status.plan = FlightPlan.load(url)
            add([url])
        case .indexesNotReady(let message):
            status.phase = .indexesNotReady(message.replacingOccurrences(of: "Indexes not ready: ", with: ""))
        case .notFound:
            status.phase = .notFound
        case .failed(let message):
            status.phase = .failed(message)
        }
        planStatus[flight.id] = status
        // By hand too: the automatic one waits an hour after it.
        var attempt = PlanAttempt(date: status.date, path: status.url?.path)
        switch status.phase {
        case .notFound: attempt.outcome = "notFound"
        case let .indexesNotReady(message): attempt.outcome = "indexesNotReady"; attempt.message = message
        case let .failed(message): attempt.outcome = "failed"; attempt.message = message
        default: break
        }
        recordAttempt(flight, attempt)
    }

    /// The aircraft flying this flight, when it is among what is shown:
    /// by the plan's address, else by registration, else by callsign.
    func aircraft(of flight: OwnFlight) -> String? {
        let ids = Set(panelEntities.filter { $0.latitude != nil }.map(\.id))
        if let address = planStatus[flight.id]?.plan?.address, ids.contains(address) { return address }
        if let tail = flight.tail ?? planStatus[flight.id]?.plan?.registration,
           let address = database.address(ofRegistration: tail), ids.contains(address) { return address }
        if let callsign = flight.callsign {
            return panelEntities.first { $0.latitude != nil && $0.name?.uppercased() == callsign }?.id
        }
        return nil
    }

    /// Selects the flight's aircraft when it is shown, else frames its route
    /// (the filed plan's, else origin to destination).
    /// The own flight whose card is open in the side panel, when its
    /// aircraft is not shown (not received yet, or no ADS-B).
    var selectedFlightID: String?

    /// The flight plan of an own flight: the one fetched for it, else a
    /// loaded plan for the same airports and an EOBT within 3 hours (its
    /// ATC callsign may differ from the flight number: AFR85KM for AF7406).
    func plan(for flight: OwnFlight) -> FlightPlan? {
        planStatus[flight.id]?.plan ?? loadedPlan(for: flight)
    }

    private static let planTime: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd HH:mm"
        return format
    }()

    /// Seconds since 1970 of a plan time ("yyyy-MM-dd HH:mm"). Parsed once:
    /// the sidebar asks for the same few times on every tick.
    static func planDate(_ text: String?) -> Double? {
        guard let text else { return nil }
        let key = String(text.prefix(16))
        if let known = planDates[key] { return known }
        let value = planTime.date(from: key)?.timeIntervalSince1970
        planDates[key] = value
        return value
    }

    private static var planDates: [String: Double?] = [:]

    /// Among the loaded plans, the one of this flight.
    private func loadedPlan(for flight: OwnFlight) -> FlightPlan? {
        flightPlans.last { plan in
            guard plan.departure == flight.origin, plan.destination == flight.destination,
                  let eobt = Self.planDate(plan.eobt) else { return false }
            return abs(eobt - flight.departure) < 3 * 3600
        }
    }

    func show(_ flight: OwnFlight) {
        selectedPlanID = nil
        if let id = aircraft(of: flight) {
            selectedFlightID = nil
            selectedID = id
            return
        }
        selectedID = nil
        selectedFlightID = flight.id
        var points = plan(for: flight).flatMap { planRoutes[$0.id] }?.points.map(\.position) ?? []
        if points.isEmpty, let origin = Airports.position(of: flight.origin) {
            points = [origin, flight.destinationPosition]
        }
        frame(points)
    }

    /// Selects the plan's aircraft when it is shown, else opens the plan's
    /// card and frames its route.
    func show(_ plan: FlightPlan) {
        selectedFlightID = nil
        if let address = plan.address, entities.contains(where: { $0.id == address && $0.latitude != nil }) {
            selectedPlanID = nil
            selectedID = address
            return
        }
        selectedID = nil
        selectedPlanID = plan.id
        var points = planRoutes[plan.id]?.points.map(\.position) ?? []
        if points.isEmpty, let origin = Airports.position(of: plan.departure), let end = Airports.position(of: plan.destination) {
            points = [origin, end]
        }
        frame(points)
    }

    /// A flight as Flighty would give it, from its plan alone.
    static func ownFlight(_ plan: FlightPlan) -> OwnFlight? {
        let t = plan.times
        guard let departure = planDate(t.aobt) ?? planDate(plan.eobt),
              let arrival = planDate(t.inBlock) ?? planDate(t.ata) ?? planDate(t.eta),
              let end = Airports.position(of: plan.destination) else { return nil }
        return OwnFlight(number: plan.callsign, origin: plan.departure, destination: plan.destination,
                         destinationPosition: end, tail: nil, callsign: plan.callsign,
                         aircraftType: plan.aircraftType, departure: departure, arrival: arrival)
    }

    /// Zooms on an airport: its runways when OSM gave them, else its
    /// position; its layout loaded if it was not.
    /// The camera over a place, the view this wide (metres).
    func look(at center: LatLon, extent: Double) {
        requestedFocus = MapFocus(id: UUID(), center: center, extent: extent, frame: true, closest: 1000)
    }

    func focus(airport icao: String) {
        requestLayout(icao)
        let ends = airportLayouts[icao]?.runways.map(\.position) ?? []
        guard let center = ends.isEmpty ? Airports.position(of: icao) : Self.middle(ends) else { return }
        let extent = 2 * (ends.map { Geo.distance($0, center) }.max() ?? 2_000)
        requestedFocus = MapFocus(id: UUID(), center: center, extent: extent, frame: true, closest: 3_000)
    }

    /// Centres the map on a stand, close enough to read its neighbours.
    func focus(stand: String, at icao: String) {
        guard let position = airportLayouts[icao]?.stands.first(where: { $0.name == stand })?.position else {
            focus(airport: icao)
            return
        }
        requestedFocus = MapFocus(id: UUID(), center: position, extent: 300, frame: true, closest: 1_200)
    }

    /// Mean of the unit vectors: also right across the antimeridian or a pole.
    private static func middle(_ points: [LatLon]) -> LatLon? {
        guard !points.isEmpty else { return nil }
        var x = 0.0, y = 0.0, z = 0.0
        for p in points {
            let la = p.latitude * .pi / 180, lo = p.longitude * .pi / 180
            x += cos(la) * cos(lo); y += cos(la) * sin(lo); z += sin(la)
        }
        return LatLon(latitude: atan2(z, (x * x + y * y).squareRoot()) * 180 / .pi, longitude: atan2(y, x) * 180 / .pi)
    }

    /// Moves the map onto these points.
    func frame(_ points: [LatLon]) {
        guard !points.isEmpty else { return }
        // Mean of the unit vectors: also right across the antimeridian or a pole.
        var x = 0.0, y = 0.0, z = 0.0
        for p in points {
            let la = p.latitude * .pi / 180, lo = p.longitude * .pi / 180
            x += cos(la) * cos(lo); y += cos(la) * sin(lo); z += sin(la)
        }
        let center = LatLon(latitude: atan2(z, (x * x + y * y).squareRoot()) * 180 / .pi, longitude: atan2(y, x) * 180 / .pi)
        let extent = 2 * (points.map { Geo.distance($0, center) }.max() ?? 0)
        requestedFocus = MapFocus(id: UUID(), center: center, extent: extent, frame: true)
    }

    /// Frames this much (metres) around a point.
    func frame(around center: LatLon, extent: Double) {
        requestedFocus = MapFocus(id: UUID(), center: center, extent: extent, frame: true)
    }

    /// Reads the user's flights from Flighty in the background.
    func reloadOwnFlights() {
        Task {
            let flights = await Task.detached(priority: .utility) { Flighty.ownFlights() }.value
            if flights != ownFlights {
                ownFlights = flights
                refreshMine()
            }
        }
    }

    /// Runway alignment of the user's aircraft over the last 15 minutes, on
    /// the runways of its destination. Kept 5 minutes after it ends.
    ///
    /// An alignment is remembered for the flight: after it, the
    /// aircraft has landed and no route is drawn any more, however long ago.
    /// Going back in time before it shows the flight as before.
    private func alignment(of id: String, flight: OwnFlight, at t: Double) -> Alignment? {
        guard let dataset, let thresholds = Runways.byAirport[flight.destination] else { return nil }
        let elevation = Airports.elevation(of: flight.destination) ?? 0
        let key = "\(flight.number)@\(Int(flight.departure))"
        let path = dataset.recentPath(of: id, from: t - 900, to: t)
        if let found = Landing.latest(path, thresholds: thresholds, airportElevation: elevation) {
            landed[key] = found
            if found.ongoing || t - found.end < 300 { return found }
        }
        // Jumped past the landing in a replay: look back over the whole
        // flight, at most once per minute of displayed time.
        if landed[key] == nil, t - 900 > flight.departure - 1800, abs(t - (scanned[key] ?? -.infinity)) > 60 {
            scanned[key] = t
            let whole = dataset.recentPath(of: id, from: flight.departure - 1800, to: t)
            if let found = Landing.latest(whole, thresholds: thresholds, airportElevation: elevation) { landed[key] = found }
        }
        if var past = landed[key], t >= past.start {
            past.ongoing = false
            return past
        }
        return nil
    }

    /// The aircraft flying one of the user's flights now: its tail number,
    /// turned into an ICAO address by the aircraft database, among what is heard.
    private func refreshMine() {
        var id: String?
        var flight: OwnFlight?
        let t = currentTime
        // Trips opened from History come first: known aircraft.
        for (candidate, aircraft) in historyFlights.values where candidate.covers(t) {
            guard let aircraft, entities.contains(where: { $0.id == aircraft && $0.latitude != nil }) else { continue }
            id = aircraft
            flight = candidate
            break
        }
        let historyOnly = historyFlights.values.map(\.flight).filter { past in !ownFlights.contains { $0.id == past.id } }
        let flying = (ownFlights + historyOnly).filter { $0.covers(t) }
        for candidate in flying where id == nil {
            guard let tail = candidate.tail, let address = database.address(ofRegistration: tail),
                  entities.contains(where: { $0.id == address && $0.latitude != nil })
            else { continue }
            id = address
            flight = candidate
            break
        }
        // Tail unknown (not assigned yet, or not in the aircraft database):
        // the callsign, when it is the airline's ICAO code and the flight
        // number (AF162 → AFR162). Signal level is no help: on board, the
        // receiver does not hear its own aircraft louder than the others.
        if id == nil {
            for candidate in flying {
                guard let callsign = candidate.callsign,
                      let entity = entities.first(where: { $0.latitude != nil && $0.name?.uppercased() == callsign })
                else { continue }
                id = entity.id
                flight = candidate
                break
            }
        }
        // The flight plan from B2B knows better: the aircraft address, and
        // the ATC callsign when it is not the flight number (AFR85KM for
        // AF7406).
        if id == nil {
            for candidate in flying {
                guard let plan = plan(for: candidate) else { continue }
                if let address = plan.address, entities.contains(where: { $0.id == address && $0.latitude != nil }) {
                    id = address
                } else if let entity = entities.first(where: { $0.latitude != nil && $0.name?.uppercased() == plan.callsign }) {
                    id = entity.id
                }
                if id != nil {
                    flight = candidate
                    break
                }
            }
        }
        // No such flight in Flighty: the plan that came with the recording.
        if id == nil {
            for plan in flightPlans where recordingPlans.contains(plan.id) {
                guard let address = plan.address, let candidate = Self.ownFlight(plan), candidate.covers(t),
                      entities.contains(where: { $0.id == address && $0.latitude != nil }) else { continue }
                id = address
                flight = candidate
                break
            }
        }
        if id != mineID { mineID = id }
        if flight != mineFlight {
            mineFlight = flight
            // Its airports' layouts, with its gates as stands.
            if let flight {
                requestLayout(flight.origin)
                requestLayout(flight.destination)
            }
            refreshLayoutMarks()
        }
        let alignment = id.flatMap { id in flight.flatMap { self.alignment(of: id, flight: $0, at: t) } }
        if alignment != mineAlignment { mineAlignment = alignment }
        var centerline: [LatLon] = []
        // Over the aligned stretch only (at least 1 NM), so that it lies
        // under the trajectory.
        if let alignment {
            let threshold = alignment.threshold
            let outer = Geo.destination(threshold.position, bearing: threshold.bearing + 180, distance: max(alignment.distance, 1) * 1852)
            centerline = [outer, threshold.position]
        }
        if centerline != mineCenterline { mineCenterline = centerline }
        // The dashed route stops once the aircraft is confirmed on a runway:
        // the aligned segment shows the rest, and after landing nothing more.
        // Not drawn either when a filed plan (field 15) gives the real route.
        var route: [LatLon] = []
        if let id, id == selectedID, let flight, alignment == nil,
           flightPlan(for: id, callsign: entities.first(where: { $0.id == id })?.name ?? flight.callsign) == nil,
           let entity = entities.first(where: { $0.id == id }),
           let latitude = entity.latitude, let longitude = entity.longitude {
            let target = alignment.flatMap { $0.ongoing ? $0.threshold.position : nil } ?? flight.destinationPosition
            route = [LatLon(latitude: latitude, longitude: longitude), target]
        }
        if route != mineRoute { mineRoute = route }
    }

    var isLive: Bool { dataset?.isLive ?? false }

    var selected: Entity? {
        guard let selectedID else { return nil }
        return entities.first { $0.id == selectedID }
    }

    /// What the side panel, table and plots show: `entities` and
    /// `currentTime`, refreshed at most every `panelInterval` while playing.
    private(set) var panelEntities: [Entity] = []
    private(set) var panelTime = 0.0
    @ObservationIgnored private var panelUpdated = Date.distantPast
    static let panelInterval = 0.5

    var panelSelected: Entity? {
        guard let selectedID else { return nil }
        return panelEntities.first { $0.id == selectedID }
    }

    // MARK: Recordings

    /// Adds files to the sidebar and shows them.
    func add(_ dropped: [URL]) {
        // Radials decoded by voracious, not aircraft.
        let vors = dropped.filter(Voracious.isOutput)
        if !vors.isEmpty { addVorSessions(vors) }
        // A localizer's frames, decoded by voracious.
        let localizers = dropped.filter(Self.isLocalizerOutput)
        if !localizers.isEmpty { addLocalizerOutputs(localizers) }
        // Radio recordings (I/Q, audio): decoded here.
        let captures = dropped.filter(RadioCapture.isCapture)
        if !captures.isEmpty { decodeCaptures(captures) }
        let urls = dropped.filter { !Voracious.isOutput($0) && !Self.isLocalizerOutput($0) && !RadioCapture.isCapture($0) }
        guard !urls.isEmpty else { return }
        addRecordings(urls)
    }

    private func addRecordings(_ urls: [URL]) {
        // A recording named after a flight (20261120_AA89822045_RJTT_LFPG)
        // brings its plan when it is beside it, or in the data tree
        // (rs1090/2026/… and b2b/2026/…): its aircraft is then the user's.
        let recordings = urls.filter { !FlightPlan.isPlan($0) && RecordingLoader.isSupported($0) }
        let siblings = recordings.flatMap(Self.siblingPlans).filter { sibling in !urls.contains { $0.path == sibling.path } }
        // Flight plans join whatever is shown, live or recorded.
        let plans = urls.filter(FlightPlan.isPlan) + Array(Set(siblings))
        for url in plans {
            if let plan = FlightPlan.load(url) {
                if siblings.contains(url) { recordingPlans.insert(plan.id) }
                flightPlans.removeAll { $0.id == plan.id }
                flightPlans.append(plan)
                requestLayouts(for: plan)
                refreshLayoutMarks()
                Task {
                    let route = await Task.detached(priority: .userInitiated) { plan.resolved() }.value
                    planRoutes[plan.id] = route
                }
            } else {
                loadError = "No flight plan (field 15) in \(url.lastPathComponent)."
            }
        }
        let urls = urls.filter { !FlightPlan.isPlan($0) && RecordingLoader.isSupported($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !urls.isEmpty else {
            if plans.isEmpty {
                loadError = "Drop jet1090 or ship162 recordings (.jsonl, .jsonl.zst, .jsonl.7z or Parquet) or flight plans (.flight.json)."
            }
            return
        }
        for url in urls where !sources.contains(where: { $0.id == url.path }) {
            sources.append(SourceItem(url: url))
        }
        let wanted = Set(urls.map(\.path))
        if selection == wanted {
            // Opening the displayed recording again reloads it.
            activate()
        } else {
            selection = wanted
        }
    }

    /// Plans found beside a recording: the flight the recording was made on.
    @ObservationIgnored private var recordingPlans: Set<String> = []

    /// The plan files of the flight a recording is named after.
    static func siblingPlans(of url: URL) -> [URL] {
        guard let stem = url.lastPathComponent.firstMatch(of: #/^(\d{8})_[A-Z0-9]+_[A-Z0-9]{4}_[A-Z0-9]{4}/#) else { return [] }
        let name = "\(stem.0).flight.json"
        let folder = url.deletingLastPathComponent()
        let year = String(stem.1.prefix(4))
        let candidates = [
            folder.appendingPathComponent(name),
            folder.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("b2b/\(year)/\(name)"),
        ]
        return candidates.filter { FileManager.default.fileExists(atPath: $0.path) }.prefix(1).map { $0 }
    }

    /// Whether a flight listed under Flights can be removed from the list:
    /// those around now stay (their plan is fetched).
    func canRemoveFromList(_ flight: OwnFlight) -> Bool {
        let now = Date().timeIntervalSince1970
        return !(flight.departure <= now + Self.upcomingHorizon && flight.arrival >= now - Self.upcomingHorizon)
    }

    /// Takes a flight off the Flights list: forgets the History trip and
    /// unloads the plans that listed it.
    func removeFromList(_ flight: OwnFlight) {
        historyFlights[flight.id] = nil
        while let plan = loadedPlan(for: flight) { remove(plan) }
        if selectedFlightID == flight.id { selectedFlightID = nil }
    }

    /// Unloads a flight plan.
    func remove(_ plan: FlightPlan) {
        flightPlans.removeAll { $0.id == plan.id }
        planRoutes[plan.id] = nil
        recordingPlans.remove(plan.id)
        if selectedPlanID == plan.id { selectedPlanID = nil }
        refreshLayoutMarks()
    }

    // MARK: Live sources

    func status(of source: LiveSource) -> LiveStatus {
        liveStatus[source.id] ?? .off
    }

    /// USB devices, kept up to date as they are plugged and unplugged.
    let usb = UsbMonitor()

    /// The plugged receiver a device source refers to, if any.
    func receiver(for source: LiveSource) -> UsbDevice? {
        source.device?.match(in: usb.receivers)
    }

    func isRunning(_ source: LiveSource) -> Bool {
        feeds[source.id] != nil
    }

    func toggle(_ source: LiveSource) {
        if isRunning(source) { stop(source) } else { start(source) }
    }

    /// Starts receiving from a source and displays the live view.
    func start(_ source: LiveSource) {
        // Receivers are not connected to a decoder yet.
        guard feeds[source.id] == nil, !source.isDevice else { return }
        let id = source.id
        let (onStatus, onBatch) = liveCallbacks(id)
        let feed: LiveFeeding
        switch source.service {
        case .airframes:
            let airframes = AirframesFeed(source: source, onStatus: onStatus, onBatch: onBatch)
            airframes.center = followedPosition()
            airframes.followed = Set([mineID, selectedID].compactMap { $0 })
            feed = airframes
        case .digitraffic:
            feed = DigitrafficFeed(onStatus: onStatus, onBatch: onBatch)
        case .flightradar24:
            let flightradar24 = Flightradar24Feed(source: source, onStatus: onStatus, onBatch: onBatch)
            flightradar24.targets = flightradar24Targets()
            flightradar24.center = followedPosition()
            feed = flightradar24
        case .sero:
            feed = SeroFeed(hub: beastHubClient(), source: source, onStatus: onStatus) { [weak self] sensors in
                Task { @MainActor in
                    guard let self, self.feeds[id] != nil else { return }
                    self.seroPositions[id] = sensors
                }
            }
        case .beast:
            feed = BeastFeed(hub: beastHubClient(), source: source,
                             reference: source.receiverPosition ?? myPosition, onStatus: onStatus)
        case nil:
            feed = LiveFeed(source: source, onStatus: onStatus, onBatch: onBatch)
        }
        run(feed, for: source)
    }

    /// The Beast receivers' decoder; its batches merged while one runs.
    private func beastHubClient() -> BeastHubClient {
        if let beastHub { return beastHub }
        let hub = BeastHubClient { [weak self] batch in
            Task { @MainActor in
                guard let self, self.liveSources.contains(where: { [.beast, .sero].contains($0.service) && self.isRunning($0) }) else { return }
                let live = self.liveDataset
                live.merge(batch)
                if self.dataset === live {
                    self.revision = live.revision
                    if live.start.isFinite { self.rangeStart = live.start }
                }
            }
        }
        hub.onRecordingError = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.endActivity(self.beginActivity("Parquet"), error: "Parquet, \(History.parquetFolder.path): \(message)")
            }
        }
        hub.onStatistics = { [weak self] statistics in
            Task { @MainActor in self?.receive(statistics: statistics) }
        }
        beastHub = hub
        return hub
    }

    /// Live ▸ Record: the receivers written to Parquet while they run
    /// (other sources later). Kept from one launch to the next.
    var isRecordingLive = UserDefaults.standard.bool(forKey: "live.recording") {
        didSet {
            UserDefaults.standard.set(isRecordingLive, forKey: "live.recording")
            updateBeastRecording()
            updateFeedRecording()
        }
    }

    /// Parquet while recording and a Beast or SeRo source runs.
    func updateBeastRecording() {
        guard let beastHub else { return }
        let recording = isRecordingLive && liveSources.contains { [.beast, .sero].contains($0.service) && isRunning($0) }
        beastHub.record(into: recording ? History.parquetFolder : nil, seconds: History.parquetMinutes * 60)
    }

    /// The services' own files (Airframes.io, Flightradar24, Digitraffic):
    /// written only while Live ▸ Record is on.
    func updateFeedRecording() {
        for feed in feeds.values { (feed as? RecordsLive)?.record(isRecordingLive) }
    }

    /// A feed started for a source: its status shown, the live view too.
    func run(_ feed: LiveFeeding, for source: LiveSource) {
        feeds[source.id] = feed
        liveStatus[source.id] = .connecting
        (feed as? RecordsLive)?.record(isRecordingLive)
        feed.start()
        updateBeastRecording()
        if !isLive { selection = [Self.tag(source)] }
    }

    /// What a feed calls: its status, and batches merged into the live data.
    func liveCallbacks(_ id: UUID) -> (@Sendable (LiveFeed.Status) -> Void, @Sendable ([Series]) -> Void) {
        let onStatus: @Sendable (LiveFeed.Status) -> Void = { [weak self] status in
                Task { @MainActor in
                    guard let self, self.feeds[id] != nil else { return }
                    switch status {
                    case .connecting: self.liveStatus[id] = .connecting
                    case .connected: self.liveStatus[id] = .connected
                    case let .failed(message): self.liveStatus[id] = .failed(message)
                    }
                }
            }
        let onBatch: @Sendable ([Series]) -> Void = { [weak self] batch in
                Task { @MainActor in
                    guard let self, self.feeds[id] != nil else { return }
                    let live = self.liveDataset
                    live.merge(batch)
                    if self.dataset === live {
                        self.revision = live.revision
                        if live.start.isFinite { self.rangeStart = live.start }
                    }
                }
            }
        return (onStatus, onBatch)
    }

    func stop(_ source: LiveSource) {
        feeds[source.id]?.stop()
        feeds[source.id] = nil
        updateBeastRecording()
        seroPositions[source.id] = nil
        liveStatus[source.id] = nil
        datalinkReceptions[source.id] = nil
    }

    /// Adds a source, or replaces the one with the same id; a running one restarts.
    func save(_ source: LiveSource, persist: Bool = true) {
        if let i = liveSources.firstIndex(where: { $0.id == source.id }) {
            let wasRunning = isRunning(liveSources[i])
            stop(liveSources[i])
            liveSources[i] = source
            if wasRunning { start(source) }
        } else {
            liveSources.append(source)
        }
        if persist { persistLiveSources() }
    }

    /// The sources the sidebar lists: receivers only while plugged in.
    var shownLiveSources: [LiveSource] {
        liveSources.filter { !$0.isDevice || receiver(for: $0) != nil }
    }

    /// Reorders the sources, dragged in the sidebar (offsets among the
    /// shown ones); the order is kept, unplugged receivers after.
    func moveLiveSources(from offsets: IndexSet, to destination: Int) {
        var shown = shownLiveSources
        shown.move(fromOffsets: offsets, toOffset: destination)
        let ids = Set(shown.map(\.id))
        liveSources = shown + liveSources.filter { !ids.contains($0.id) }
        persistLiveSources()
    }

    /// Reorders some of the sources (one group of the sidebar) among
    /// themselves: the others stay where they are.
    func moveLiveSources(_ subset: [LiveSource], from offsets: IndexSet, to destination: Int) {
        var moved = subset
        moved.move(fromOffsets: offsets, toOffset: destination)
        let ids = Set(subset.map(\.id))
        let slots = liveSources.indices.filter { ids.contains(liveSources[$0].id) }
        guard slots.count == moved.count else { return }
        for (slot, source) in zip(slots, moved) { liveSources[slot] = source }
        persistLiveSources()
    }

    /// Every plugged receiver has its source, made the first time it is
    /// seen and kept (its name, its place) for when it comes back.
    func adoptPluggedReceivers() {
        let receivers = usb.receivers
        var claimed = Set<Int>()
        for source in liveSources {
            guard let device = source.device else { continue }
            // Identical dongles (same serial): each source takes its own.
            let candidates = receivers.filter {
                !claimed.contains($0.locationID) && $0.vendorID == device.vendorID
                    && $0.productID == device.productID && $0.serial == device.serial
            }
            if let match = candidates.first(where: { $0.locationID == device.locationID }) ?? candidates.first {
                claimed.insert(match.locationID)
            }
        }
        var changed = false
        for receiver in receivers where !claimed.contains(receiver.locationID) {
            liveSources.append(LiveSource(name: "", address: "", channels: "", device: LiveSource.Device(receiver)))
            changed = true
        }
        // Receivers are named, not renamed: their model (their port and
        // serial number under it tell them apart, as in radio).
        for i in liveSources.indices {
            guard let device = liveSources[i].device else { continue }
            let name = receiverName(device)
            if liveSources[i].name != name {
                liveSources[i].name = name
                changed = true
            }
        }
        if changed { persistLiveSources() }
    }

    private func receiverName(_ device: LiveSource.Device) -> String { device.model }

    /// Replaces a source's description (a receiver's settings), kept for
    /// the next launch; what it runs goes on, unlike `save`.
    func keep(_ source: LiveSource) {
        guard let i = liveSources.firstIndex(where: { $0.id == source.id }) else { return }
        liveSources[i] = source
        persistLiveSources()
    }

    /// The feed receiving on a receiver (datalink, uplink), if any.
    func sdrFeed(_ id: UUID) -> SdrFeeding? {
        feeds[id] as? SdrFeeding
    }

    func remove(_ source: LiveSource) {
        stop(source)
        liveSources.removeAll { $0.id == source.id }
        selection.remove(Self.tag(source))
        persistLiveSources()
    }

    /// Reads recordings into the live view, so that it starts with their
    /// history (jet1090, uplink1030, datalink output); live data keeps
    /// arriving meanwhile. Messages both recorded and received live appear once.
    func backfill(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        backfillProgress = 0
        Task {
            let worker = Task.detached(priority: .userInitiated) {
                try RecordingLoader.load(urls) { fraction in
                    Task { @MainActor in
                        if self.backfillProgress != nil { self.backfillProgress = fraction }
                    }
                }
            }
            do {
                let series = try await worker.value
                let live = liveDataset
                live.backfill(series)
                if dataset === live {
                    revision = live.revision
                    if live.start.isFinite { rangeStart = live.start }
                    syncPlots(force: true)
                    refresh()
                }
            } catch {
                loadError = error.localizedDescription
            }
            backfillProgress = nil
        }
    }

    /// Settings ▸ Live: minutes every message is kept, hours positions are
    /// (0: always).
    static let liveDetailsMinutesKey = "live.detailsMinutes"
    static let liveKeepHoursKey = "live.keepHours"
    /// MB the live data may take (0: no limit).
    static let liveMemoryKey = "live.memoryMB"
    static let liveDefaults = [liveDetailsMinutesKey: 60, liveKeepHoursKey: 6, liveMemoryKey: 1000]

    /// Once a minute, what was received live longer ago than the limits
    /// let go.
    private func startLiveLimits() {
        UserDefaults.standard.register(defaults: Self.liveDefaults)
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                self?.applyLiveLimits()
            }
        }
    }

    func applyLiveLimits() {
        let defaults = UserDefaults.standard
        let minutes = Double(defaults.integer(forKey: Self.liveDetailsMinutesKey))
        let hours = Double(defaults.integer(forKey: Self.liveKeepHoursKey))
        let megabytes = Double(defaults.integer(forKey: Self.liveMemoryKey))
        guard minutes > 0 || hours > 0 || megabytes > 0 else { return }
        let now = Date().timeIntervalSince1970
        let live = liveDataset
        var changed = live.forget(before: hours > 0 ? now - hours * 3600 : nil,
                                  detailsBefore: minutes > 0 ? now - minutes * 60 : nil)
        if megabytes > 0, Self.overLimit(live, megabytes) {
            // Over: the details of the oldest first (the last 5 minutes
            // kept whole), then the oldest itself.
            var cut = live.start
            while Self.overLimit(live, megabytes), cut < now - 300 {
                cut = min(now - 300, cut + max(60, (now - cut) * 0.2))
                if live.forget(before: nil, detailsBefore: cut) { changed = true }
            }
            while Self.overLimit(live, megabytes), live.start.isFinite, live.start < now - 60 {
                let next = min(now - 60, live.start + max(60, (now - live.start) * 0.15))
                if live.forget(before: next, detailsBefore: nil) { changed = true } else { break }
            }
        }
        guard changed else { return }
        if dataset === live {
            revision = live.revision
            if live.start.isFinite { rangeStart = live.start }
            if currentTime < rangeStart { seek(to: rangeStart) }
            refresh()
        }
    }

    /// The estimate leaves out a fifth or so (names, indexes, allocations).
    private static func overLimit(_ live: Dataset, _ megabytes: Double) -> Bool {
        Double(live.estimatedBytes) * 1.2 > megabytes * 1_000_000
    }

    /// Forgets everything received live so far; sources keep running.
    func clearLive() {
        let wasDisplayed = isLive
        liveDataset = Dataset(name: "Live", isLive: true, database: database)
        liveDataset.receiverPosition = here
        if wasDisplayed {
            selectedID = nil
            show(liveDataset)
        }
    }

    // MARK: Aircraft database

    /// The sources of registrations and types, in order.
    private(set) var databaseSources: [AircraftDatabase.Source] = []
    /// The sources being refreshed.
    private(set) var refreshingDatabases: Set<UUID> = []

    /// The saved sources; a single file chosen before kept ahead of
    /// BaseStation.
    private static func savedDatabaseSources() -> [AircraftDatabase.Source] {
        if let data = UserDefaults.standard.data(forKey: databaseSourcesKey),
           let sources = try? JSONDecoder().decode([AircraftDatabase.Source].self, from: data) {
            return sources
        }
        if let path = UserDefaults.standard.string(forKey: databaseKey) {
            return [.file(URL(fileURLWithPath: path)), .basestation]
        }
        return [.basestation]
    }

    private static let databaseSourcesKey = "aircraftDatabases"

    /// New sources: saved, read, and all aircraft looked up again.
    func setDatabaseSources(_ sources: [AircraftDatabase.Source]) {
        guard sources != databaseSources else { return }
        databaseSources = sources
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: Self.databaseSourcesKey)
        }
        UserDefaults.standard.removeObject(forKey: Self.databaseKey)
        reloadDatabase()
    }

    /// Downloads BaseStation again, or runs the command of a file; then reads.
    func refreshDatabase(_ source: AircraftDatabase.Source) {
        guard source.refreshable, refreshingDatabases.insert(source.id).inserted else { return }
        let activity = beginActivity("Refreshing \(source.label)")
        Task {
            let error: String? = await Task.detached(priority: .utility) {
                do {
                    if source.kind == .basestation { try AircraftDatabase.downloadBasestation() } else { try AircraftDatabase.runRefresh(source) }
                    return nil
                } catch {
                    return "\(source.label) not refreshed: \(error.localizedDescription)"
                }
            }.value
            refreshingDatabases.remove(source.id)
            endActivity(activity, error: error)
            reloadDatabase()
        }
    }

    /// Reads the sources (CSV tables in the background) and looks all
    /// aircraft up again.
    private func reloadDatabase() {
        let sources = databaseSources
        Task {
            let tables = await Task.detached(priority: .userInitiated) { () -> [UUID: [String: AircraftDatabase.Record]] in
                var tables: [UUID: [String: AircraftDatabase.Record]] = [:]
                for source in sources where AircraftDatabase.isTable(source.url) {
                    tables[source.id] = AircraftTable.readTable(source.url)
                }
                return tables
            }.value
            guard sources == databaseSources else { return }
            let database = AircraftDatabase(sources: sources, tables: tables)
            self.database = database
            liveDataset.use(database)
            if let dataset, dataset !== liveDataset { dataset.use(database) }
            revision = dataset?.revision ?? 0
            syncPlots(force: true)
            refresh()
        }
    }

    private func persistLiveSources() {
        if let data = try? JSONEncoder().encode(liveSources) {
            UserDefaults.standard.set(data, forKey: Self.liveSourcesKey)
        }
    }

    // MARK: Display

    private func activate() {
        // A recording or live source in place of a receivers' day.
        if !selection.isEmpty, openDay != nil { forgetDay() }
        let live = selection.filter { $0.hasPrefix(Self.livePrefix) }
        if !live.isEmpty, live.count < selection.count {
            // Live and recordings are not mixed; this re-enters activate().
            selection = live
            return
        }

        loading?.cancel()
        loading = nil
        loadProgress = nil
        loadError = nil
        requestedFocus = nil

        if !live.isEmpty {
            // With nothing running, selecting a source starts it.
            if feeds.isEmpty {
                for source in liveSources where live.contains(Self.tag(source)) { start(source) }
            }
            if !isLive {
                isPlaying = false
                selectedID = nil
                show(liveDataset)
            }
        } else {
            if !keepingView {
                isPlaying = false
                selectedID = nil
            }
            let items = sources.filter { selection.contains($0.id) }
            if items.isEmpty {
                keepingView = false
                show(nil)
            } else {
                load(items)
            }
        }
    }

    private func show(_ dataset: Dataset?, keepingView: Bool = false) {
        let clock = (time: currentTime, playing: isPlaying)
        self.dataset = dataset
        revision = dataset?.revision ?? 0
        entities = []
        panelEntities = []
        panelUpdated = .distantPast
        selectedTrack = []
        guard let dataset else {
            spanVorSessions()
            return
        }
        if dataset.isLive {
            let now = Date().timeIntervalSince1970
            rangeStart = dataset.start.isFinite ? dataset.start : now - 1
            rangeEnd = now
            following = true
            currentTime = now
        } else {
            rangeStart = dataset.start
            rangeEnd = max(dataset.end, dataset.start + 1)
            // A source switched on or off: where the replay was.
            currentTime = keepingView ? min(rangeEnd, max(rangeStart, clock.time)) : dataset.start
            // A day's window: where it was clicked.
            if let seek = pendingSeek {
                pendingSeek = nil
                currentTime = min(rangeEnd, max(rangeStart, seek))
            }
            isPlaying = keepingView ? clock.playing : true
        }
        syncPlots(force: true)
        refresh()
        startTicker()
    }

    /// Each recording as read, its gaps not filled yet: switching sources
    /// of a trip on and off puts them together again without reading.
    @ObservationIgnored private var loadedParts: [String: [Series]] = [:]
    /// Set by a badge: the clock and the selected aircraft stay.
    @ObservationIgnored private var keepingView = false

    private func load(_ items: [SourceItem]) {
        // Forget what is no longer listed.
        let listed = Set(sources.map(\.id))
        loadedParts = loadedParts.filter { listed.contains($0.key) }
        let missing = items.filter { loadedParts[$0.id] == nil }
        let name = items.count == 1 ? items[0].title : "\(items.count) recordings"
        let keep = keepingView
        keepingView = false
        loadProgress = missing.isEmpty ? nil : 0
        loading = Task {
            do {
                let cached = loadedParts
                let worker = Task.detached(priority: .userInitiated) { () throws -> (parts: [String: [Series]], series: [Series]) in
                    var parts = cached
                    for (n, item) in missing.enumerated() {
                        try Task.checkCancellation()
                        parts[item.id] = try RecordingLoader.load([item.url], fill: false) { fraction in
                            let total = (Double(n) + fraction) / Double(missing.count)
                            Task { @MainActor in
                                if self.loadProgress != nil { self.loadProgress = total }
                            }
                        }
                    }
                    let series = RecordingLoader.combine(items.compactMap { parts[$0.id] })
                    guard !series.isEmpty else { throw RecordingLoader.LoadError.empty }
                    return (parts, series)
                }
                // Cancelling the load stops the worker too.
                let result = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled else { return }
                for item in missing { loadedParts[item.id] = result.parts[item.id] }
                let dataset = Dataset(name: name, isLive: false, database: database)
                dataset.merge(result.series)
                show(dataset, keepingView: keep)
                placeOnVorSession()
            } catch is CancellationError {
                return
            } catch {
                show(nil)
                loadError = error.localizedDescription
            }
            loadProgress = nil
        }
    }

    // MARK: Clock

    func togglePlayback() {
        guard dataset.map({ !$0.isLive }) ?? replaysVorOnly else { return }
        // At the end, it stays there: the slider goes back.
        if !isPlaying, currentTime >= rangeEnd { return }
        isPlaying.toggle()
        if !isPlaying { stopVorAudio() }
    }

    /// Jumps to an instant; in live mode this leaves the present.
    func seek(to time: Double) {
        guard dataset != nil || replaysVorOnly else { return }
        stopVorAudio()
        if isLive { following = false }
        currentTime = min(rangeEnd, max(rangeStart, time))
    }

    /// There is a live view to go back to.
    var canGoLive: Bool { !isLive && !liveSources.isEmpty }

    /// From a recording or a trip back to the live view, at the present:
    /// the sources running stay as they are (their data kept meanwhile);
    /// with none running, the first one is started.
    func goLive() {
        guard !isLive else { return followLive() }
        selectedID = nil
        // The trip's card closes; that of a flight in the air now stays.
        let now = Date().timeIntervalSince1970
        if let id = selectedFlightID, !ownFlights.contains(where: { $0.id == id && $0.covers(now) }) {
            selectedFlightID = nil
        }
        let running = liveSources.filter { isRunning($0) }.map(Self.tag)
        let wanted = running.isEmpty ? shownLiveSources.prefix(1).map(Self.tag) : running
        guard !wanted.isEmpty else { return }
        selection = Set(wanted)
        followLive()
    }

    func followLive() {
        guard isLive else { return }
        following = true
        currentTime = Date().timeIntervalSince1970
    }

    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                let live = self?.isLive ?? false
                // A replay moves the map in batches every 200 ms.
                try? await Task.sleep(for: .milliseconds(live ? 500 : 200))
                guard let self else { return }
                let now = ContinuousClock.now
                let elapsed = now - last
                last = now
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
                self.tick(seconds)
            }
        }
    }

    /// Lets the plots catch up with the data: at once for a recording, at
    /// most every `plotInterval` seconds live.
    private func syncPlots(force: Bool = false) {
        guard force || !isLive || Date().timeIntervalSince(plotsUpdated) >= Self.plotInterval else { return }
        guard force || plotRevision != revision || plotRangeEnd != rangeEnd else { return }
        plotsUpdated = Date()
        if plotRevision != revision { plotRevision = revision }
        if plotRangeEnd != rangeEnd { plotRangeEnd = rangeEnd }
    }

    private func tick(_ elapsed: Double) {
        guard dataset != nil || replaysVorOnly else { return }
        defer { syncPlots() }
        if isLive {
            let now = Date().timeIntervalSince1970
            rangeEnd = now
            if following {
                currentTime = now
            }
        } else if isPlaying {
            let next = min(rangeEnd, currentTime + elapsed * speed)
            currentTime = next
            if openDay != nil { followDay() }
            if next >= rangeEnd, dayTask == nil { isPlaying = false }
        }
    }

    /// Whether a window of the app can be seen (not hidden, minimised,
    /// covered or on another Space). Unseen, the clock goes on and live
    /// data is still received, but targets, map and panels are not updated;
    /// they are, once, when a window shows again.
    @ObservationIgnored var isOnScreen = true {
        didSet { if isOnScreen, !oldValue { refresh() } }
    }

    private func refresh() {
        guard let dataset, isOnScreen else { return }
        // Relayed aircraft far beyond the last horizon are not computed;
        // the margin covers what they fly between two ticks, and more.
        entities = dataset.entities(at: currentTime, around: lastHorizon.map { ($0.place, $0.range + 300_000) }, keep: selectedID)
        refreshMine()
        if let visible = withinRadioHorizon(entities) { entities = visible }
        let ghosts = dataset.isLive ? [] : dataset.alternates(of: entities, at: currentTime)
        if ghosts != alternateEntities { alternateEntities = ghosts }
        // The side panel, table and plots follow at most twice a second
        // while playing: redrawing them on every tick cost more than the map.
        let now = Date()
        if !isPlaying || isLive || now.timeIntervalSince(panelUpdated) >= Self.panelInterval {
            panelEntities = entities
            panelTime = currentTime
            panelUpdated = now
        }
        refreshFeedCenters()
        refreshTrack()
        // On board, ground stations within the radio horizon only.
        let reach = mineHere().map { here in
            (here.0, Self.radioHorizon(here.1, 0))
        }
        let stations = dataset.groundStations(until: currentTime)
            .filter { entry in
                guard let (here, range) = reach else { return true }
                return Geo.distance(here, entry.position) <= range
            }
            .map {
                TrackMark(id: "g" + $0.key, kind: .groundStation, position: $0.position, label: "\($0.code)\n\($0.details)")
            }
        if stations != stationMarks { stationMarks = stations }
        refreshInterrogators()
    }

    // MARK: Radio horizon (on board)

    /// On board (the user's aircraft is recognised at the displayed time),
    /// aircraft known only from Airframes.io are shown within the radio
    /// horizon: those the user's aircraft could exchange with air to air.
    /// Not on board, everything is shown. Hard-coded for now; meant to
    /// become a setting.
    static let onBoardRadioHorizon = true
    /// Altitude assumed for aircraft whose altitude is unknown (Airframes.io
    /// relayed ones), feet.
    static let assumedAltitude = 35_000.0

    /// Radio horizon between two heights (feet), in metres: 1.23 × (√h₁ + √h₂) NM.
    static func radioHorizon(_ h1: Double, _ h2: Double) -> Double {
        1.23 * (max(h1, 0).squareRoot() + max(h2, 0).squareRoot()) * 1852
    }

    /// The user's aircraft position and altitude (feet), when on board.
    private func mineHere() -> (LatLon, Double)? {
        guard Self.onBoardRadioHorizon, let mineID,
              let mine = entities.first(where: { $0.id == mineID }),
              let latitude = mine.latitude, let longitude = mine.longitude else { return nil }
        return (LatLon(latitude: latitude, longitude: longitude), mine[.altitude] ?? 0)
    }

    /// Where the user's flight around now leaves from: Flighty's (trips
    /// opened from History too), else the plan that came with the recording.
    private func departureAirport() -> LatLon? {
        let t = currentTime
        let flights = (ownFlights + historyFlights.values.map(\.flight)).filter { $0.covers(t) || abs($0.departure - t) < 6 * 3600 }
        if let flight = flights.min(by: { abs($0.departure - t) < abs($1.departure - t) }),
           let position = Airports.position(of: flight.origin) ?? flight.originPosition {
            return position
        }
        return flightPlans.first { recordingPlans.contains($0.id) }.flatMap { Airports.position(of: $0.departure) }
    }

    @ObservationIgnored private var mineHorizonAltitude: (id: String, altitude: Double)?

    /// The radio horizon of the last tick: where and how far.
    @ObservationIgnored private var lastHorizon: (place: LatLon, range: Double)?

    /// The entities to show on board, or nil to show them all.
    private func withinRadioHorizon(_ all: [Entity]) -> [Entity]? {
        lastHorizon = nil
        guard Self.onBoardRadioHorizon, all.contains(where: \.relayedOnly) else { return nil }
        let here: LatLon
        let range: Double
        if let mineID, let mine = all.first(where: { $0.id == mineID }),
           let latitude = mine.latitude, let longitude = mine.longitude {
            here = LatLon(latitude: latitude, longitude: longitude)
            // The last altitude heard: a tick without one would shrink the
            // range, and aircraft at its edge would come and go.
            if let altitude = mine[.altitude] { mineHorizonAltitude = (mineID, altitude) }
            let altitude = mineHorizonAltitude?.id == mineID ? mineHorizonAltitude?.altitude : nil
            range = Self.radioHorizon(altitude ?? 0, Self.assumedAltitude)
        } else if let airport = departureAirport() {
            // The user's aircraft not found yet (still at the gate): from
            // the departure airport, on the ground.
            here = airport
            range = Self.radioHorizon(0, Self.assumedAltitude)
        } else {
            // No flight known: around what the receiver hears itself.
            let heard = all.filter { !$0.relayedOnly && !$0.interrogatedOnly }
                .compactMap { entity in entity.latitude.flatMap { lat in entity.longitude.map { LatLon(latitude: lat, longitude: $0) } } }
            guard !heard.isEmpty else { return nil }
            here = LatLon(latitude: heard.map(\.latitude).reduce(0, +) / Double(heard.count),
                          longitude: heard.map(\.longitude).reduce(0, +) / Double(heard.count))
            range = Self.radioHorizon(0, Self.assumedAltitude)
        }
        lastHorizon = (here, range)
        // An aircraft stays `horizonHold` seconds (wall clock) after it was
        // last within the horizon: those at its edge would blink otherwise.
        let now = Date()
        var shown: [String: Date] = [:]
        let kept = all.filter { entity in
            guard entity.relayedOnly, entity.id != selectedID else { return true }
            guard let lat = entity.latitude, let lon = entity.longitude else { return false }
            if Geo.distance(here, LatLon(latitude: lat, longitude: lon)) <= range {
                shown[entity.id] = now
                return true
            }
            guard let since = horizonShown[entity.id], now.timeIntervalSince(since) < Self.horizonHold else { return false }
            shown[entity.id] = since
            return true
        }
        horizonShown = shown
        return kept
    }

    /// Seconds a relayed aircraft stays shown after leaving the horizon.
    static let horizonHold = 5.0
    /// Relayed aircraft shown, and when they were last within the horizon.
    @ObservationIgnored private var horizonShown: [String: Date] = [:]

    /// A radar placed from the receiver on the ground stays shown this long
    /// after it was last heard.
    static let groundRadarHold = 1800.0

    /// How long after its last interrogation an aircraft counts as
    /// interrogated: two turns of the antenna, at least 15 s.
    private static func window(_ period: Double?) -> Double { max(15, 2 * (period ?? 8)) }

    private func refreshInterrogators() {
        guard let dataset else {
            if !radarMarks.isEmpty { radarMarks = [] }
            if !highlighted.isEmpty { highlighted = [] }
            return
        }
        let interrogators = dataset.interrogators
        let now = currentTime
        // Heard within 2 minutes; 30 for a radar placed from the receiver
        // on the ground, which hears it seldom.
        let active = dataset.activeInterrogators(from: now - Self.groundRadarHold, to: now)
        // One badge per site, listing its codes.
        var bySite: [String: RadarMark] = [:]
        for code in active.sorted() {
            guard let interrogator = interrogators[code] else { continue }
            let recent = dataset.activeSites(of: code, from: now - 120, to: now)
            for name in dataset.activeSites(of: code, from: now - Self.groundRadarHold, to: now).sorted() {
                guard let fit = interrogator.fit(named: name), fit.nearReceiver || recent.contains(name) else { continue }
                let rotation = fit.period ?? interrogator.period
                let window = Self.window(rotation)
                // Blinks when the selected aircraft belongs to this population.
                let blinking = selectedID.map {
                    (interrogator.site(of: $0, at: now) ?? interrogator.site(of: $0, at: now - window)) == name
                        && dataset.interrogated(by: code, from: now - window, to: now).contains($0)
                } ?? false
                let period = rotation.map { max(1, $0.rounded()) }
                var mark = bySite[name] ?? RadarMark(
                    codes: [], name: name, position: fit.site.position, period: nil, blinking: false,
                    basis: fit.site.basis, selected: name == selectedRadar
                )
                mark.codes.append(code)
                if !fit.consistent { mark.doubtful.insert(code) }
                mark.fits.append(RadarCodeFit(
                    code: code, period: rotation, aircraft: fit.aircraft, located: interrogator.located,
                    medianDistance: fit.medianDistance, consistent: fit.consistent,
                    nearReceiver: fit.nearReceiver
                ))
                if blinking, !mark.blinking || mark.period == nil {
                    mark.blinking = true
                    mark.period = period
                } else if mark.period == nil {
                    mark.period = period
                }
                bySite[name] = mark
            }
        }
        let marks = bySite.values.sorted { $0.name < $1.name }
        if marks != radarMarks { radarMarks = marks }
        func lit(_ codes: [String]) -> Set<String> {
            codes.reduce(into: Set<String>()) { result, code in
                result.formUnion(dataset.interrogated(by: code, from: now - Self.window(interrogators[code]?.period), to: now))
            }
        }
        // The card stays open when its radar falls silent, marked as such.
        var card = selectedRadar.flatMap { name in marks.first { $0.id == name } }
        if card == nil, var previous = selectedRadarMark, previous.id == selectedRadar {
            previous.heard = false
            previous.blinking = false
            card = previous
        }
        if card != selectedRadarMark { selectedRadarMark = card }
        let selectedLit = lit(card?.heard == true ? card!.codes : [])
        if selectedLit.count != selectedRadarCount { selectedRadarCount = selectedLit.count }
        // Lit for the radar clicked only, not the one hovered.
        if selectedLit != highlighted { highlighted = selectedLit }
    }

    private func refreshTrack() {
        guard let dataset, let id = selectedID else {
            if !selectedTrack.isEmpty { selectedTrack = [] }
            if !selectedMarks.isEmpty { selectedMarks = [] }
            if !selectedIntent.isEmpty { selectedIntent = [] }
            return
        }
        let intent = dataset.datalink(of: id)
            .last { $0.t <= currentTime && !$0.intent.isEmpty }
            .flatMap { currentTime - $0.t < 1800 ? $0.intent : nil } ?? []
        if intent != selectedIntent { selectedIntent = intent }
        let track = dataset.track(for: id, until: currentTime)
        if track != selectedTrack { selectedTrack = track }

        var marks: [TrackMark] = []
        let time = Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second()
        for (n, message) in dataset.datalink(of: id).enumerated() where message.t <= currentTime {
            guard let position = dataset.position(of: id, at: message.t) else { continue }
            let when = Date(timeIntervalSince1970: message.t).formatted(time)
            marks.append(TrackMark(
                id: "d\(n)", kind: message.fromAircraft ? .datalinkDown : .datalinkUp,
                position: position, label: "\(when)  \(message.summary)",
                link: message.stationPosition
            ))
        }
        for (n, uplink) in dataset.uplinks(of: id).enumerated() where uplink.origin == .resolution && uplink.t <= currentTime {
            guard let position = dataset.position(of: id, at: uplink.t) else { continue }
            let when = Date(timeIntervalSince1970: uplink.t).formatted(time)
            marks.append(TrackMark(id: "r\(n)", kind: .resolution, position: position, label: "\(when)  TCAS resolution coordination"))
        }
        if marks != selectedMarks { selectedMarks = marks }
    }
}
