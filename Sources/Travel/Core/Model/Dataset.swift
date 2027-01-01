import Foundation

/// All series of the active source (a recording or a live feed), queried by time.
@MainActor
final class Dataset {
    /// Track points closer than this to the simplified line are dropped, metres.
    static let trackTolerance = 3.0
    /// Below this speed (100 kt, in m/s) the track is kept nearly whole.
    static let slowSpeed = 51.4
    /// Smallest movement kept at low speed, metres.
    static let slowStep = 1.5
    /// Received positions further apart than this are joined by a curve, seconds.
    static let sparseInterval = 6.0
    /// Spacing of the points drawn along such a curve, seconds.
    static let curveStep = 3.0
    /// The same for plots, as a fraction of the range of values.
    static let plotTolerance = 0.003
    static let maxPlotPoints = 1000
    /// Longer position gaps are drawn dashed.
    static let dashedGap = 300.0
    /// A target is kept on the map across position gaps up to this long.
    static let maxBridge = 7200.0
    /// Two positions implying more than this (m/s, 1,500 km/h) cannot both
    /// be right: one is stale or wrong (Airframes.io flight tracking can
    /// give the last position of the previous flight). They are neither
    /// joined nor interpolated.
    static let maxSpeed = 1500 / 3.6

    /// Whether going from `a` to `b` is possible for an aircraft.
    static func plausible(_ a: Position, _ b: Position) -> Bool {
        let distance = Geo.distance(LatLon(latitude: a.latitude, longitude: a.longitude),
                                    LatLon(latitude: b.latitude, longitude: b.longitude))
        return distance < 20_000 || distance <= maxSpeed * max(b.t - a.t, 1)
    }
    /// Reported values are shown this long after they were received.
    static let valueTimeout = 300.0
    /// How long an aircraft located only by datalink reports stays shown.
    static let reportTimeout = 1800.0
    /// How long an aircraft stays listed after its last datalink message, s.
    static let datalinkTimeout = 900.0

    /// The same for the parts of a whole (a receivers' day read as the
    /// clock goes): the map stays where it is.
    let id: UUID
    let name: String
    let isLive: Bool

    private(set) var series: [Series] = []
    private(set) var start = Double.infinity
    private(set) var end = -Double.infinity
    /// Bumped on every merge.
    private(set) var revision = 0

    /// Ground stations heard, in time order.
    private(set) var stations: [StationReport] = []
    private var index: [String: Int] = [:]
    /// Where a receiver on the ground is (the Mac, live): a radar heard
    /// there, with no aircraft placed to tell which of its code's sites it
    /// is, is taken as the site nearest to it.
    var receiverPosition: LatLon? {
        didSet { if receiverPosition != oldValue { interrogatorCache = nil } }
    }
    private var interrogatorCache: (revision: Int, at: Date, logs: [String: InterrogationLog], interrogators: [String: Interrogator])?
    private var trackCache: TrackCache?
    private var turbulenceCache: (id: String, revision: Int, at: Date, minutes: [TurbulenceMinute])?
    private var plotCache: (revision: Int, entries: [String: [(sample: Sample, run: Int)]]) = (0, [:])
    private var south = 90.0, north = -90.0, west = 180.0, east = -180.0

    /// Where registrations and type codes of aircraft come from.
    private var database: AircraftDatabase?

    init(name: String, isLive: Bool, database: AircraftDatabase?, id: UUID = UUID()) {
        self.id = id
        self.name = name
        self.isLive = isLive
        self.database = database
    }

    /// Looks every aircraft up again in another database.
    func use(_ database: AircraftDatabase?) {
        self.database = database
        for i in series.indices where series[i].kind == .aircraft { identify(i) }
        revision += 1
    }

    var hasPositions: Bool { south <= north }

    /// The earliest position heard: where the map turns when a file opens.
    /// Positions reported by datalink (Airframes relays aircraft from the
    /// whole world) only when nothing was heard.
    var firstPosition: LatLon? { firstHeard ?? firstReported }
    private var firstHeard: LatLon?
    private var firstHeardTime = Double.infinity
    private var firstReported: LatLon?
    private var firstReportedTime = Double.infinity

    var center: LatLon {
        LatLon(latitude: (south + north) / 2, longitude: (west + east) / 2)
    }

    /// Diagonal of the bounding box, metres.
    var extent: Double {
        Geo.distance(LatLon(latitude: south, longitude: west), LatLon(latitude: north, longitude: east))
    }

    /// Whether some aircraft was heard here, not only relayed by Airframes.io.
    var hasReceivedAircraft: Bool {
        series.contains { $0.kind == .aircraft && !$0.activity.isEmpty && !($0.relayedCount > 0 && $0.positions.isEmpty) }
    }

    var hasDatalink: Bool { series.contains { !$0.datalink.isEmpty } }
    var hasUplinks: Bool { series.contains { !$0.uplinks.isEmpty } }

    func count(of kind: Kind) -> Int {
        series.reduce(0) { $0 + ($1.kind == kind && !$1.activity.isEmpty ? 1 : 0) }
    }

    func uplinks(of id: String) -> [Uplink] {
        index[id].map { series[$0].uplinks } ?? []
    }

    /// The same frame is often decoded on neighbouring channels at once:
    /// such copies are merged, keeping the list of channels.
    func datalink(of id: String) -> [DatalinkMessage] {
        guard let i = index[id] else { return [] }
        var merged: [DatalinkMessage] = []
        for message in series[i].datalink {
            if let last = merged.last, message.t - last.t < 1,
               last.summary == message.summary, last.text == message.text,
               last.station == message.station, last.fromAircraft == message.fromAircraft {
                if let channel = message.channel, !merged[merged.count - 1].channels.contains(channel) {
                    merged[merged.count - 1].channels.append(channel)
                }
                continue
            }
            var first = message
            first.channels = message.channel.map { [$0] } ?? []
            merged.append(first)
        }
        return merged
    }

    /// Where an aircraft was at time `t`, between received positions.
    func position(of id: String, at t: Double) -> LatLon? {
        guard let i = index[id] else { return nil }
        let positions = series[i].track
        let after = Self.upperBound(positions.count) { positions[$0].t <= t }
        guard after > 0 else { return positions.first.map { LatLon(latitude: $0.latitude, longitude: $0.longitude) } }
        let p = positions[after - 1]
        guard after < positions.count, positions[after].t - p.t <= Self.maxBridge,
              Self.plausible(p, positions[after]) else {
            return LatLon(latitude: p.latitude, longitude: p.longitude)
        }
        return Self.interpolate(p, positions[after], at: t)
    }

    /// Positions of `id` between `start` and `end`, each with the altitude and
    /// track known at that moment (track derived from the previous position
    /// when none was reported within 10 s).
    func recentPath(of id: String, from start: Double, to end: Double) -> [PathPoint] {
        guard let i = index[id] else { return [] }
        let item = series[i]
        let positions = item.positions
        let first = Self.upperBound(positions.count) { positions[$0].t < start }
        func value(_ channel: Channel, at t: Double, within: Double) -> Double? {
            let samples = item.channels[channel.rawValue]
            let k = Self.upperBound(samples.count) { samples[$0].t <= t }
            guard k > 0, t - samples[k - 1].t <= within else { return nil }
            return samples[k - 1].v
        }
        var path: [PathPoint] = []
        var previous: LatLon?
        for p in positions[first...] where p.t <= end {
            let here = LatLon(latitude: p.latitude, longitude: p.longitude)
            var track = value(.track, at: p.t, within: 10)
            if track == nil, let previous, Geo.distance(previous, here) > 50 {
                track = Geo.bearing(previous, here)
            }
            path.append(PathPoint(
                t: p.t, position: here, altitude: value(.altitude, at: p.t, within: 30), track: track,
                onGround: p.surface
            ))
            previous = here
        }
        return path
    }

    func kind(of id: String) -> Kind? {
        index[id].map { series[$0].kind }
    }

    func name(of id: String) -> String? {
        index[id].flatMap { series[$0].name }
    }

    /// Fills in what the aircraft database and the address ranges say.
    private func identify(_ i: Int) {
        let record = database?.lookup(series[i].id)
        series[i].info.registration = record?.registration
        series[i].info.typecode = record?.typecode
        if let origin = Countries.lookup(icao24: series[i].id, registration: record?.registration) {
            series[i].info.country = origin.country
            series[i].info.flag = origin.flag
        }
    }

    /// Reads a recording into a dataset that may already hold live data:
    /// everything is put back in time order and messages present in both
    /// (same time, same content) are kept once.
    func backfill(_ batch: [Series]) {
        merge(batch)
        for i in series.indices {
            series[i].sortIfNeeded()
            series[i].removeDuplicates()
        }
        stations.sort { $0.t < $1.t }
        var unique: [StationReport] = []
        for report in stations where unique.last != report { unique.append(report) }
        stations = unique
        trackCache = nil
        turbulenceCache = nil
        revision += 1
    }

    /// ACARS heard on VHF carries the registration only: the series comes
    /// under `#reg:REGISTRATION` and joins the aircraft's own here.
    private func resolved(_ item: Series) -> Series {
        guard item.id.hasPrefix(Series.registrationPrefix) else { return item }
        let registration = String(item.id.dropFirst(Series.registrationPrefix.count))
        let id = database?.address(ofRegistration: registration) ?? registration.lowercased()
        var copy = Series(id: id, kind: .aircraft)
        copy.append(item)
        return copy
    }

    /// Appends new data, newer than what is stored or put back in order.
    func merge(_ batch: [Series]) {
        for original in batch {
            let item = resolved(original)
            if item.id == Series.groundStations {
                stations.append(contentsOf: item.stations)
                if !zip(stations, stations.dropFirst()).allSatisfy({ $0.t <= $1.t }) { stations.sort { $0.t < $1.t } }
                continue
            }
            // Interrogations and datalink also extend the time range, so that
            // a file of either alone can be replayed.
            let times = [item.activity.first, item.activity.last, item.uplinks.first?.t, item.uplinks.last?.t,
                         item.datalink.first?.t, item.datalink.last?.t].compactMap { $0 }
            if let first = times.min() { start = min(start, first) }
            if let last = times.max() { end = max(end, last) }
            if let p = item.positions.min(by: { $0.t < $1.t }), p.t < firstHeardTime {
                firstHeardTime = p.t
                firstHeard = LatLon(latitude: p.latitude, longitude: p.longitude)
            }
            if let p = item.reported.min(by: { $0.t < $1.t }), p.t < firstReportedTime {
                firstReportedTime = p.t
                firstReported = LatLon(latitude: p.latitude, longitude: p.longitude)
            }
            for p in item.track {
                south = min(south, p.latitude); north = max(north, p.latitude)
                west = min(west, p.longitude); east = max(east, p.longitude)
            }
            if let i = index[item.id] {
                series[i].append(item)
            } else {
                index[item.id] = series.count
                series.append(item)
                if item.kind == .aircraft { identify(series.count - 1) }
            }
            // Flightradar24 received live: shown where nothing is heard.
            if isLive, !item.external.isEmpty || !item.externalChannels.isEmpty, let i = index[item.id] {
                series[i].fillGapsLive()
            }
        }
        revision += 1
    }

    /// About what the series take in memory, bytes: their arrays as
    /// allocated (what the memory limit counts).
    var estimatedBytes: Int {
        func size<T>(_ array: [T]) -> Int { array.capacity * MemoryLayout<T>.stride }
        var total = size(stations)
        for item in series {
            total += size(item.activity) + size(item.positions) + size(item.reported) + size(item.external)
                + size(item.alternate) + size(item.uplinks) + size(item.replies) + size(item.datalink)
                + item.channels.map(size).reduce(0, +) + item.externalChannels.values.map(size).reduce(0, +)
                + MemoryLayout<Series>.stride
        }
        return total
    }

    /// Live, what the memory limits let go (Settings ▸ Live): received
    /// before `all`, forgotten; before `details`, only what the map needs
    /// (positions, names, datalink; a time heard and a value of each kind
    /// every 10 s; no interrogations). Returns whether anything went.
    @discardableResult
    func forget(before all: Double?, detailsBefore details: Double?) -> Bool {
        var changed = false
        func thinned(_ samples: [Sample], before cut: Double) -> [Sample] {
            guard let first = samples.first, first.t < cut else { return samples }
            var bucket = Int.min
            return samples.filter { sample in
                guard sample.t < cut else { return true }
                let b = Int((sample.t / 10).rounded(.down))
                defer { bucket = b }
                return b != bucket
            }
        }
        for i in series.indices {
            var item = series[i]
            let before = [item.activity.count, item.positions.count, item.uplinks.count, item.replies.count,
                          item.channels.map(\.count).reduce(0, +), item.datalink.count, item.reported.count]
            // New arrays, not emptied ones: their memory goes.
            func keep<T>(_ array: inout [T], _ time: (T) -> Double, after cut: Double) {
                if let first = array.first, time(first) < cut || array.contains(where: { time($0) < cut }) {
                    array = array.filter { time($0) >= cut }
                }
            }
            if let all {
                keep(&item.activity, { $0 }, after: all)
                keep(&item.positions, \.t, after: all)
                keep(&item.reported, \.t, after: all)
                keep(&item.external, \.t, after: all)
                keep(&item.alternate, \.t, after: all)
                keep(&item.uplinks, \.t, after: all)
                keep(&item.replies, \.t, after: all)
                keep(&item.datalink, \.t, after: all)
                for c in item.channels.indices { keep(&item.channels[c], \.t, after: all) }
                for (c, samples) in item.externalChannels { item.externalChannels[c] = samples.filter { $0.t >= all } }
            }
            if let details {
                if let first = item.activity.first, first < details {
                    var bucket = Int.min
                    item.activity = item.activity.filter { t in
                        guard t < details else { return true }
                        let b = Int((t / 10).rounded(.down))
                        defer { bucket = b }
                        return b != bucket
                    }
                }
                keep(&item.uplinks, \.t, after: details)
                keep(&item.replies, \.t, after: details)
                for c in item.channels.indices { item.channels[c] = thinned(item.channels[c], before: details) }
            }
            let after = [item.activity.count, item.positions.count, item.uplinks.count, item.replies.count,
                         item.channels.map(\.count).reduce(0, +), item.datalink.count, item.reported.count]
            if after != before {
                series[i] = item
                changed = true
            }
        }
        if let all {
            let count = series.count
            series.removeAll { item in
                item.activity.isEmpty && item.positions.isEmpty && item.reported.isEmpty && item.external.isEmpty
                    && item.uplinks.isEmpty && item.replies.isEmpty && item.datalink.isEmpty
                    && item.channels.allSatisfy(\.isEmpty)
            }
            let stationCount = stations.count
            if stations.contains(where: { $0.t < all }) { stations = stations.filter { $0.t >= all } }
            if series.count != count || stations.count != stationCount { changed = true }
            if changed {
                index = Dictionary(uniqueKeysWithValues: series.enumerated().map { ($0.element.id, $0.offset) })
                let firsts = series.flatMap { [$0.activity.first, $0.uplinks.first?.t, $0.datalink.first?.t].compactMap { $0 } }
                start = firsts.min() ?? .infinity
            }
        }
        guard changed else { return false }
        interrogatorCache = nil
        trackCache = nil
        turbulenceCache = nil
        plotCache = (0, [:])
        revision += 1
        return true
    }

    /// Interrogations per interrogator code, and what each code tells:
    /// rotation period and candidate site. Rebuilt at most every 10 s live.
    private func interrogatorData() -> (logs: [String: InterrogationLog], interrogators: [String: Interrogator]) {
        if let cache = interrogatorCache,
           cache.revision == revision || (isLive && Date().timeIntervalSince(cache.at) < 10) {
            return (cache.logs, cache.interrogators)
        }
        var logs: [String: InterrogationLog] = [:]
        func add(_ code: String, _ t: Double, _ target: String, heard: Bool) {
            logs[code, default: InterrogationLog()].times.append(t)
            logs[code, default: InterrogationLog()].targets.append(target)
            logs[code, default: InterrogationLog()].heard.append(heard)
        }
        for item in series {
            for uplink in item.uplinks {
                if case let .radar(code?) = uplink.origin { add(code, uplink.t, item.id, heard: true) }
            }
            for reply in item.replies { add(reply.code, reply.t, item.id, heard: false) }
        }
        for code in logs.keys {
            let log = logs[code]!
            let order = log.times.indices.sorted { log.times[$0] < log.times[$1] }
            logs[code] = InterrogationLog(
                times: order.map { log.times[$0] }, targets: order.map { log.targets[$0] }, heard: order.map { log.heard[$0] }
            )
        }
        var interrogators: [String: Interrogator] = [:]
        for (code, log) in logs {
            var interrogator = Interrogator(code: code)
            if !interrogator.isShared {
                interrogator.period = log.rotationPeriod()
                fitSites(&interrogator, log: log)
            }
            interrogators[code] = interrogator
        }
        interrogatorCache = (revision, Date(), logs, interrogators)
        return (logs, interrogators)
    }

    /// Checks the catalogue candidates of a code against the aircraft it
    /// addresses, as in the uplink1030 report: each aircraft, placed at the
    /// middle of its exchanges with the code, goes to the nearest candidate
    /// within range; candidates with enough aircraft are kept, each with the
    /// rotation period of its own population.
    private func fitSites(_ interrogator: inout Interrogator, log: InterrogationLog) {
        // An aircraft counts with at least 2 interrogations heard or 5 DF 11
        // replies naming the code: single replies are dominated by corrupted
        // interrogator identifiers that still look legal.
        var timesOf: [String: [Double]] = [:]
        var targetOf: [String: String] = [:]
        var heard: [String: Int] = [:], replies: [String: Int] = [:]
        for i in log.times.indices {
            let segment = Interrogator.segment(log.targets[i], log.times[i])
            timesOf[segment, default: []].append(log.times[i])
            targetOf[segment] = log.targets[i]
            if log.heard[i] { heard[segment, default: 0] += 1 } else { replies[segment, default: 0] += 1 }
        }
        timesOf = timesOf.filter { heard[$0.key, default: 0] >= 2 || replies[$0.key, default: 0] >= 5 }
        var places: [String: LatLon] = [:]
        for (segment, times) in timesOf {
            if let target = targetOf[segment], let place = position(of: target, at: times[times.count / 2]) {
                places[segment] = place
            }
        }
        interrogator.located = places.count
        let candidates = Radars.sites[interrogator.code] ?? []
        var members: [String: [(String, Double)]] = [:]
        for (target, place) in places {
            let nearest = candidates.map { ($0.name, Geo.distance($0.position, place)) }.min { $0.1 < $1.1 }
            if let nearest, nearest.1 <= Interrogator.range {
                members[nearest.0, default: []].append((target, nearest.1))
            } else {
                interrogator.unexplained += 1
            }
        }
        let needed = max(3, Int((Double(places.count) * 0.1).rounded(.up)))
        for site in candidates {
            guard let group = members[site.name], group.count >= needed else { continue }
            let distances = group.map(\.1).sorted()
            let ids = Set(group.map(\.0))
            interrogator.fits.append(SiteFit(
                site: site, aircraft: group.count,
                medianDistance: distances[distances.count / 2],
                farDistance: distances[min(distances.count - 1, distances.count * 9 / 10)],
                period: log.rotationPeriod(among: ids)
            ))
            for id in ids { interrogator.siteOf[id] = site.name }
        }
        let fewUnexplained = Double(interrogator.unexplained) <= 0.25 * Double(interrogator.located)
        for i in interrogator.fits.indices {
            interrogator.fits[i].consistent = fewUnexplained && interrogator.fits[i].medianDistance <= 350_000
        }
        interrogator.fits.sort { $0.aircraft > $1.aircraft }
        if interrogator.fits.isEmpty { fitNearReceiver(&interrogator, log: log) }
    }

    /// No aircraft placed (none heard on 1090 MHz): the code's candidate
    /// nearest to the receiver, if within sight of it, heard at least twice.
    private func fitNearReceiver(_ interrogator: inout Interrogator, log: InterrogationLog) {
        guard let receiver = receiverPosition, log.heard.filter({ $0 }).count >= 2,
              let nearest = (Radars.sites[interrogator.code] ?? [])
                  .map({ ($0, Geo.distance($0.position, receiver)) }).min(by: { $0.1 < $1.1 }),
              nearest.1 <= Interrogator.groundRange else { return }
        var targets = Set<String>()
        for i in log.times.indices where log.heard[i] {
            targets.insert(log.targets[i])
            interrogator.siteOf[Interrogator.segment(log.targets[i], log.times[i])] = nearest.0.name
        }
        var fit = SiteFit(
            site: nearest.0, aircraft: targets.count,
            medianDistance: nearest.1, farDistance: nearest.1,
            period: log.rotationPeriod()
        )
        fit.consistent = true
        fit.nearReceiver = true
        interrogator.fits = [fit]
    }

    /// Sites of `code` whose aircraft it addressed between `start` and `end`.
    func activeSites(of code: String, from start: Double, to end: Double) -> Set<String> {
        let (logs, interrogators) = interrogatorData()
        guard let log = logs[code], let interrogator = interrogators[code], !interrogator.fits.isEmpty else { return [] }
        var result = Set<String>()
        var i = InterrogationLog.lowerBound(log.times, start)
        while i < log.times.count, log.times[i] <= end {
            if let site = interrogator.site(of: log.targets[i], at: log.times[i]) { result.insert(site) }
            i += 1
        }
        return result
    }

    var interrogators: [String: Interrogator] { interrogatorData().interrogators }

    /// Aircraft interrogated by `code` between `start` and `end`.
    func interrogated(by code: String, from start: Double, to end: Double) -> Set<String> {
        interrogatorData().logs[code]?.targets(from: start, to: end) ?? []
    }

    /// Codes heard between `start` and `end`.
    func activeInterrogators(from start: Double, to end: Double) -> Set<String> {
        var result = Set<String>()
        for (code, log) in interrogatorData().logs {
            let i = InterrogationLog.lowerBound(log.times, start)
            if i < log.times.count, log.times[i] <= end { result.insert(code) }
        }
        return result
    }

    /// Every ground station heard up to `t`, at its latest reported place.
    func groundStations(until t: Double) -> [StationReport] {
        var latest: [String: StationReport] = [:]
        for report in stations {
            guard report.t <= t else { break }
            latest[report.key] = report
        }
        return latest.values.sorted { $0.key < $1.key }
    }

    /// Suffix of the second aircraft drawn where the other source
    /// (Flightradar24) places a target away from its recorded position.
    nonisolated static let alternateSuffix = "~fr24"

    /// The targets of `entities` that the other source places elsewhere at
    /// `t`, there: same identity, `alternateSuffix` on the id.
    func alternates(of entities: [Entity], at t: Double) -> [Entity] {
        entities.compactMap { entity in
            guard let i = index[entity.id] else { return nil }
            let alternate = series[i].alternate
            guard !alternate.isEmpty else { return nil }
            let after = Self.upperBound(alternate.count) { alternate[$0].t <= t }
            guard after > 0, after < alternate.count else { return nil }
            let a = alternate[after - 1], b = alternate[after]
            guard b.t - a.t <= 120 else { return nil }
            let from = LatLon(latitude: a.latitude, longitude: a.longitude), to = LatLon(latitude: b.latitude, longitude: b.longitude)
            let here = Geo.interpolate(from, to, fraction: b.t > a.t ? (t - a.t) / (b.t - a.t) : 0)
            var ghost = Entity(id: entity.id + Self.alternateSuffix, kind: entity.kind, name: entity.name, info: entity.info,
                               latitude: here.latitude, longitude: here.longitude,
                               values: entity.values, count: entity.count, firstSeen: entity.firstSeen, lastSeen: entity.lastSeen)
            ghost.externalPosition = true
            if Geo.distance(from, to) > 50 { ghost.values[Channel.track.rawValue] = Geo.bearing(from, to) }
            return ghost
        }
    }

    /// Targets heard from within their timeout before `t`.
    /// `around`: targets known only from datalink reports (Airframes relays
    /// the whole world) are left out when their last report is farther than
    /// this distance (metres) from this place, except `keep`.
    func entities(at t: Double, around: (place: LatLon, distance: Double)? = nil, keep: String? = nil) -> [Entity] {
        var result: [Entity] = []
        for item in series {
            if let around, item.positions.isEmpty, item.id != keep, let report = Self.lastReport(item, at: t),
               Geo.distance(around.place, LatLon(latitude: report.latitude, longitude: report.longitude)) > around.distance {
                continue
            }
            if let entity = entity(of: item, at: t) { result.append(entity) }
        }
        return result
    }

    /// The latest datalink position report at `t` or before.
    private static func lastReport(_ item: Series, at t: Double) -> Position? {
        let count = upperBound(item.reported.count) { item.reported[$0].t <= t }
        return count > 0 ? item.reported[count - 1] : nil
    }

    /// Track of one target up to time `t`. Reception gaps longer than
    /// `dashedGap` become separate dashed segments. Points are thinned where
    /// the path is straight and kept where it bends.
    func track(for id: String, until t: Double) -> [TrackSegment] {
        guard let i = index[id] else { return [] }
        let positions = series[i].track
        let count = Self.upperBound(positions.count) { positions[$0].t <= t }
        guard count > 0 else { return [] }
        func point(_ p: Position) -> TrackPoint {
            TrackPoint(timestamp: p.t, latitude: p.latitude, longitude: p.longitude)
        }

        var segments: [TrackSegment] = []
        var previous: Position?
        for run in simplifiedRuns(id, positions) {
            guard let first = run.first, first.t <= t else { break }
            if let previous, Self.plausible(previous, first) {
                segments.append(TrackSegment(points: [point(previous), point(first)], isGap: true))
            }
            let shown = Self.upperBound(run.count) { run[$0].t <= t }
            // Stretches from another source apart, sharing their ends with
            // the recorded ones so that the line is unbroken.
            var start = 0
            while start < shown {
                var end = start + 1
                while end < shown, run[end].external == run[start].external { end += 1 }
                let points = run[start..<min(end + 1, shown)].map(point)
                segments.append(TrackSegment(points: points, isGap: false, isExternal: run[start].external))
                start = end
            }
            guard shown == run.count else { break }
            previous = run.last
        }

        // Up to the exact position now, between or beyond the kept points.
        let last = positions[count - 1]
        if let tail = segments.last?.points.last, tail.timestamp < last.t {
            segments[segments.count - 1].points.append(point(last))
        }
        if count < positions.count, t > last.t {
            let next = positions[count]
            let gap = next.t - last.t
            if gap <= Self.maxBridge, Self.plausible(last, next) {
                let here = Self.interpolate(last, next, at: t)
                let now = TrackPoint(timestamp: t, latitude: here.latitude, longitude: here.longitude)
                if gap > Self.dashedGap {
                    segments.append(TrackSegment(points: [point(last), now], isGap: true))
                } else {
                    segments[segments.count - 1].points.append(now)
                }
            }
        }
        segments += alternateTrack(series[i].alternate, of: id, until: t)
        // Minutes above the turbulence threshold are drawn over the track.
        for minute in turbulence(for: id) where minute.qualifies && minute.start <= t {
            let from = Self.upperBound(positions.count) { positions[$0].t < minute.start }
            let to = Self.upperBound(positions.count) { positions[$0].t <= min(t, minute.start + 60) }
            guard to - from >= 2 else { continue }
            segments.append(TrackSegment(
                points: positions[from..<to].map(point), isGap: false,
                mark: minute.isTurbulent ? .turbulent : .aboveThreshold
            ))
        }
        return segments
    }

    /// The other source's track where it disagrees with the recording, in
    /// runs (a new one after two minutes without a point).
    private func alternateTrack(_ alternate: [Position], of id: String, until t: Double) -> [TrackSegment] {
        let count = Self.upperBound(alternate.count) { alternate[$0].t <= t }
        var segments: [TrackSegment] = []
        var run: [TrackPoint] = []
        for p in alternate[..<count] {
            if let last = run.last, p.t - last.timestamp > 120 {
                if run.count > 1 { segments.append(TrackSegment(points: run, isGap: false, isAlternate: true)) }
                run = []
            }
            run.append(TrackPoint(timestamp: p.t, latitude: p.latitude, longitude: p.longitude))
        }
        if run.count > 1 { segments.append(TrackSegment(points: run, isGap: false, isAlternate: true)) }
        return segments
    }

    /// Minute-by-minute turbulence measure of an aircraft; cached for the
    /// target last asked for.
    func turbulence(for id: String) -> [TurbulenceMinute] {
        // Live, the whole flight is analysed again at most every 10 s.
        if let cache = turbulenceCache, cache.id == id,
           cache.revision == revision || (isLive && Date().timeIntervalSince(cache.at) < 10) {
            return cache.minutes
        }
        guard let i = index[id], series[i].kind == .aircraft else { return [] }
        let channels = series[i].channels
        let minutes = Turbulence.analyse(
            barometric: channels[Channel.vrateBarometric.rawValue],
            inertial: channels[Channel.vrateInertial.rawValue],
            verticalRate: channels[Channel.verticalRate.rawValue],
            track: channels[Channel.track.rawValue],
            altitude: channels[Channel.altitude.rawValue]
        )
        turbulenceCache = (id, revision, Date(), minutes)
        return minutes
    }

    /// Positions thinned per block of this many: a completed block is never
    /// thinned again, so a growing live track costs only its last block.
    static let trackBlock = 2000

    /// What is known of the thinned track of the target last asked for.
    private struct TrackCache {
        let id: String
        var revision: Int
        /// Positions seen, and the first and last of them, to tell whether
        /// the track only grew since.
        var count = 0
        var first = 0.0
        var last = 0.0
        /// Completed runs, thinned.
        var closed: [[Position]] = []
        /// The thinned completed blocks of the run going on.
        var open: [Position] = []
        /// Index of the first position of the block not completed yet.
        var cursor = 0
        var runs: [[Position]] = []
    }

    /// The whole track of a target, split at long gaps and prepared for
    /// drawing; cached for the target last asked for, and extended rather
    /// than recomputed while it grows.
    private func simplifiedRuns(_ id: String, _ positions: [Position]) -> [[Position]] {
        if let cache = trackCache, cache.id == id, cache.revision == revision { return cache.runs }
        let n = positions.count
        var cache = TrackCache(id: id, revision: revision)
        if let old = trackCache, old.id == id, old.count > 0, n >= old.count,
           positions[0].t == old.first, positions[old.count - 1].t == old.last {
            cache = old
            cache.revision = revision
        }
        // Appends a thinned block to the run going on; consecutive blocks
        // share their boundary point.
        func add(_ block: [Position]) {
            cache.open.append(contentsOf: cache.open.isEmpty ? block[...] : block.dropFirst())
        }
        var start = cache.cursor
        var i = start + 1
        while i < n {
            if positions[i].t - positions[i - 1].t > Self.dashedGap || !Self.plausible(positions[i - 1], positions[i]) {
                add(Self.prepare(positions, start..<i))
                cache.closed.append(cache.open)
                cache.open = []
                start = i
            } else if i - start >= Self.trackBlock {
                add(Self.prepare(positions, start..<(i + 1)))
                start = i
            }
            i += 1
        }
        cache.cursor = start
        var current = cache.open
        if n > start {
            let tail = Self.prepare(positions, start..<n)
            current.append(contentsOf: current.isEmpty ? tail[...] : tail.dropFirst())
        }
        cache.runs = current.isEmpty ? cache.closed : cache.closed + [current]
        cache.count = n
        cache.first = positions.first?.t ?? 0
        cache.last = positions.last?.t ?? 0
        trackCache = cache
        return cache.runs
    }

    /// Thins one run where the path is straight, keeps nearly everything at
    /// low speed, and rounds the path where reception was sparse.
    private static func prepare(_ positions: [Position], _ range: Range<Int>) -> [Position] {
        func location(_ p: Position) -> LatLon { LatLon(latitude: p.latitude, longitude: p.longitude) }
        var keep = [Bool](repeating: false, count: range.count)
        for k in Simplify.keep(range, tolerance: trackTolerance, deviation: { a, b, p in
            offset(of: positions[p], from: positions[a], to: positions[b])
        }) {
            keep[k - range.lowerBound] = true
        }

        // On the ground and at low speed every movement is kept, down to
        // `slowStep` metres, so that taxiing is drawn as it happened.
        var anchor = positions[range.lowerBound]
        for k in range.dropFirst() {
            let dt = positions[k].t - positions[k - 1].t
            let speed = dt > 0 ? Geo.distance(location(positions[k - 1]), location(positions[k])) / dt : 0
            if keep[k - range.lowerBound] {
                anchor = positions[k]
            } else if speed < slowSpeed, Geo.distance(location(anchor), location(positions[k])) >= slowStep {
                keep[k - range.lowerBound] = true
                anchor = positions[k]
            }
        }
        let kept = range.filter { keep[$0 - range.lowerBound] }

        // Where two consecutive received positions are far apart in time, a
        // straight line cuts the turn: a curve through the neighbouring
        // points, at their speeds, is drawn instead.
        func velocity(_ n: Int) -> (Double, Double) {
            let a = positions[kept[max(0, n - 1)]], b = positions[kept[min(kept.count - 1, n + 1)]]
            let dt = max(b.t - a.t, 1e-6)
            return ((b.latitude - a.latitude) / dt, (b.longitude - a.longitude) / dt)
        }
        var result: [Position] = []
        result.reserveCapacity(kept.count)
        for n in kept.indices {
            let a = positions[kept[n]]
            result.append(a)
            guard n + 1 < kept.count, kept[n + 1] == kept[n] + 1 else { continue }
            let b = positions[kept[n + 1]]
            let dt = b.t - a.t
            guard dt > sparseInterval, Geo.distance(location(a), location(b)) > 200 else { continue }
            let (va, vb) = (velocity(n), velocity(n + 1))
            let steps = min(40, Int(dt / curveStep))
            for step in 1..<max(1, steps) {
                let u = Double(step) / Double(steps)
                let h00 = 2 * u * u * u - 3 * u * u + 1, h10 = u * u * u - 2 * u * u + u
                let h01 = -2 * u * u * u + 3 * u * u, h11 = u * u * u - u * u
                result.append(Position(
                    t: a.t + u * dt,
                    latitude: h00 * a.latitude + h10 * dt * va.0 + h01 * b.latitude + h11 * dt * vb.0,
                    longitude: h00 * a.longitude + h10 * dt * va.1 + h01 * b.longitude + h11 * dt * vb.1
                ))
            }
        }
        return result
    }

    /// Distance in metres from `p` to the segment `a`–`b`, on a local flat Earth.
    private static func offset(of p: Position, from a: Position, to b: Position) -> Double {
        let k = cos((a.latitude + b.latitude) / 2 * .pi / 180) * 111_320
        func wrapped(_ degrees: Double) -> Double { (degrees + 540).truncatingRemainder(dividingBy: 360) - 180 }
        let bx = wrapped(b.longitude - a.longitude) * k, by = (b.latitude - a.latitude) * 110_540
        let px = wrapped(p.longitude - a.longitude) * k, py = (p.latitude - a.latitude) * 110_540
        let length = bx * bx + by * by
        let f = length > 0 ? min(1, max(0, (px * bx + py * by) / length)) : 0
        return ((px - f * bx) * (px - f * bx) + (py - f * by) * (py - f * by)).squareRoot()
    }

    /// One channel of one target over the whole dataset, thinned for plotting:
    /// flat stretches keep few points, changes keep their detail.
    /// `run` numbers the stretches of continuous reception: it increases
    /// whenever two consecutive samples are more than `gap` seconds apart.
    func samples(for id: String, _ channel: Channel, gap: Double) -> [(sample: Sample, run: Int)] {
        let key = "\(id) \(channel.rawValue) \(gap)"
        if plotCache.revision != revision { plotCache = (revision, [:]) }
        if let cached = plotCache.entries[key] { return cached }
        guard let i = index[id] else { return [] }
        var all = series[i].channels[channel.rawValue]
        guard !all.isEmpty else { return [] }
        if channel == .altitude, all.count >= 3 {
            // Corrupted Mode S replies give isolated wild altitudes:
            // a median of three removes them.
            let raw = all
            for j in 1..<(raw.count - 1) {
                let (a, b, c) = (raw[j - 1].v, raw[j].v, raw[j + 1].v)
                all[j].v = max(min(a, b), min(max(a, b), c))
            }
        }

        var bounds: [Range<Int>] = []
        var start = 0
        for j in 1...all.count where j == all.count || all[j].t - all[j - 1].t > gap {
            bounds.append(start..<j)
            start = j
        }
        let low = all.map(\.v).min() ?? 0, high = all.map(\.v).max() ?? 0
        // Noisy series would keep everything: loosen until the plot is light.
        var tolerance = max(1e-9, (high - low) * Self.plotTolerance)
        var result: [(sample: Sample, run: Int)] = []
        for _ in 0..<8 {
            result.removeAll(keepingCapacity: true)
            for (run, range) in bounds.enumerated() {
                let kept = Simplify.keep(range, tolerance: tolerance) { a, b, p in
                    // Vertical distance from the straight line between a and b.
                    let f = (all[p].t - all[a].t) / max(all[b].t - all[a].t, 1e-9)
                    return abs(all[p].v - (all[a].v + (all[b].v - all[a].v) * f))
                }
                result.append(contentsOf: kept.map { (all[$0], run) })
            }
            if result.count <= Self.maxPlotPoints { break }
            tolerance *= 2
        }
        plotCache.entries[key] = result
        return result
    }

    /// Position between two samples; along the great circle when they are far apart in time.
    private static func interpolate(_ p: Position, _ q: Position, at t: Double) -> LatLon {
        let f = min(1, max(0, (t - p.t) / max(q.t - p.t, 1e-6)))
        if q.t - p.t > 60 {
            return Geo.interpolate(
                LatLon(latitude: p.latitude, longitude: p.longitude),
                LatLon(latitude: q.latitude, longitude: q.longitude),
                fraction: f
            )
        }
        return LatLon(
            latitude: p.latitude + (q.latitude - p.latitude) * f,
            longitude: p.longitude + (q.longitude - p.longitude) * f
        )
    }

    /// Interrogations within this window, at least `interrogatedMinimum` of
    /// them, make an aircraft that is never heard a detected target.
    static let interrogatedWindow = 60.0
    static let interrogatedMinimum = 3
    /// Fewer interrogations still list an aircraft with those received
    /// (heard on the ground, a few a minute) for this long after the last.
    static let uplinkTimeout = 300.0

    private func entity(of item: Series, at t: Double) -> Entity? {
        received(item, at: t) ?? interrogated(item, at: t)
    }

    /// An aircraft only interrogated (by our aircraft's TCAS, or a radar),
    /// with no reply heard: detected, not placed. Extended length messages
    /// (UF 24) are left out: their addresses are often wrong.
    private func interrogated(_ item: Series, at t: Double) -> Entity? {
        guard item.kind == .aircraft, !item.uplinks.isEmpty else { return nil }
        let uplinks = item.uplinks
        let upTo = Self.upperBound(uplinks.count) { uplinks[$0].t <= t }
        guard upTo > 0 else { return nil }
        var recent = 0
        for k in stride(from: upTo - 1, through: 0, by: -1) {
            guard t - uplinks[k].t <= Self.interrogatedWindow else { break }
            if uplinks[k].origin != .elm { recent += 1 }
        }
        let seldom = recent < Self.interrogatedMinimum
        guard !seldom || t - uplinks[upTo - 1].t <= Self.uplinkTimeout else { return nil }
        return Entity(
            id: item.id,
            kind: item.kind,
            name: item.name,
            info: item.info,
            latitude: nil,
            longitude: nil,
            values: [Double](repeating: .nan, count: Channel.allCases.count),
            count: upTo,
            firstSeen: uplinks[0].t,
            lastSeen: uplinks[upTo - 1].t,
            interrogatedOnly: true,
            uplinkCount: upTo,
            lastUplink: uplinks[upTo - 1],
            seldomInterrogated: seldom
        )
    }

    /// A target heard here (or relayed): replies, squitters, datalink.
    private func received(_ item: Series, at t: Double) -> Entity? {
        // Datalink position reports, such as ADS-C, come every 10 to 30 minutes.
        let timeout = item.positions.isEmpty && !item.reported.isEmpty ? Self.reportTimeout : item.kind.timeout
        let heard = Self.upperBound(item.activity.count) { item.activity[$0] <= t }
        // Datalink messages count too, for longer (they come minutes apart):
        // an aircraft only heard on VHF or VDL2 is listed, unplaced.
        let messages = Self.upperBound(item.datalink.count) { item.datalink[$0].t <= t }
        guard heard > 0 || messages > 0 else { return nil }
        let first = min(heard > 0 ? item.activity[0] : .infinity, messages > 0 ? item.datalink[0].t : .infinity)
        let lastHeard = heard > 0 ? item.activity[heard - 1] : -.infinity
        let lastMessage = messages > 0 ? item.datalink[messages - 1].t : -.infinity
        let recentlyHeard = t - lastHeard <= timeout || t - lastMessage <= Self.datalinkTimeout

        // A target that is silent now but whose position is known again later
        // stays on the map, moved along the bridge between both positions.
        let positions = item.track
        let after = Self.upperBound(positions.count) { positions[$0].t <= t }
        var latitude: Double?, longitude: Double?
        var bridging = false
        var derivedTrack = Double.nan
        if after > 0 {
            let p = positions[after - 1]
            if after < positions.count, positions[after].t - p.t <= Self.maxBridge, Self.plausible(p, positions[after]) {
                let q = positions[after]
                let here = Self.interpolate(p, q, at: t)
                latitude = here.latitude
                longitude = here.longitude
                bridging = q.t - p.t > timeout
                let to = LatLon(latitude: q.latitude, longitude: q.longitude)
                if Geo.distance(here, to) > 20 { derivedTrack = Geo.bearing(here, to) }
            } else if t - p.t <= timeout {
                latitude = p.latitude
                longitude = p.longitude
            }
        }
        guard recentlyHeard || bridging else { return nil }
        let uplinks = Self.upperBound(item.uplinks.count) { item.uplinks[$0].t <= t }

        var values = [Double](repeating: .nan, count: Channel.allCases.count)
        for c in values.indices {
            let samples = item.channels[c]
            guard !samples.isEmpty else { continue }
            let k = Self.upperBound(samples.count) { samples[$0].t <= t }
            if k > 0, t - samples[k - 1].t <= max(Self.valueTimeout, timeout) { values[c] = samples[k - 1].v }
        }
        // Across a gap the last reported track is stale: follow the bridge.
        if bridging || values[Channel.track.rawValue].isNaN, !derivedTrack.isNaN {
            values[Channel.track.rawValue] = derivedTrack
        }

        return Entity(
            id: item.id,
            kind: item.kind,
            name: item.name,
            info: item.info,
            latitude: latitude,
            longitude: longitude,
            values: values,
            count: max(heard, messages),
            firstSeen: first,
            lastSeen: max(lastHeard, lastMessage),
            relayed: item.relayedCount > 0,
            relayedOnly: item.relayedCount > 0 && item.positions.isEmpty,
            datalinkCount: messages,
            lastDatalink: messages > 0 ? item.datalink[messages - 1] : nil,
            uplinkCount: uplinks,
            lastUplink: uplinks > 0 ? item.uplinks[uplinks - 1] : nil,
            externalPosition: after > 0 && positions[after - 1].external,
            externalDelay: item.externalDelay
        )
    }

    /// Number of leading elements for which `predicate` holds (it must be monotonic).
    private static func upperBound(_ count: Int, _ predicate: (Int) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if predicate(mid) { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
