import Foundation

/// Radio navigation aids: VOR, DME, TACAN and their combinations.
///
/// Read from X-Plane's `earth_nav.dat` (traffic's copy, as `earth_awy.dat`):
/// frequency, elevation, range and station declination, of unknown date.
/// Checked against the EUROCONTROL AIXM baselines in `~/Documents/data/airac/eurocontrol_aixm`:
/// the latest one says what is there today, the older ones what was there
/// (Orly: VOR POY in AIRAC 1910, only DME LOL in 2606).
struct Navaid: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable {
        case vor = "VOR"
        case vorDME = "VOR-DME"
        case vortac = "VORTAC"
        case dme = "DME"
        case tacan = "TACAN"

        var hasVOR: Bool { self == .vor || self == .vorDME || self == .vortac }
        var hasDME: Bool { self != .vor }
    }

    enum Status: Sendable, Equatable {
        /// In the latest AIRAC data.
        case current
        /// The VOR is gone, its DME (or TACAN) remains.
        case vorWithdrawn(lastSeen: String)
        /// Gone altogether.
        case withdrawn(lastSeen: String)
        /// Outside what the AIRAC data covers, or missing from it.
        case unlisted
    }

    var id: String
    var ident: String
    var name: String
    var kind: Kind
    var position: LatLon
    /// MHz: the VOR frequency, or for a DME the VHF frequency paired with it.
    var frequency: Double?
    /// Feet.
    var elevation: Double?
    /// Nautical miles, as published in `earth_nav.dat` (130 en route, 40, 25).
    var range: Double?
    /// Degrees east: the true direction of the 0° radial.
    var declination: Double?
    var status: Status = .unlisted
    /// The AIRAC designator, when it differs (DME LOL for Orly's POY).
    var airacIdent: String?
    var sources: [String] = []

    /// DME channel paired with the VHF frequency (108.00 → 17X, 117.95 → 126Y).
    var channel: String? {
        guard let frequency, kind.hasDME else { return nil }
        let steps = Int(((frequency - 108) * 20).rounded())
        guard steps >= 0, steps <= 199 else { return nil }
        let tenth = steps / 2
        let number = frequency < 112.3 ? 17 + tenth : 70 + tenth - 43
        return "\(number)\(steps % 2 == 0 ? "X" : "Y")"
    }

    var isWithdrawn: Bool { if case .withdrawn = status { true } else { false } }
    var isVORWithdrawn: Bool { if case .vorWithdrawn = status { true } else { false } }

    /// The latest AIRAC cycle listing it ("2612").
    var airacCycle: String? {
        sources.first { $0.hasPrefix("AIRAC ") }.map { String($0.dropFirst("AIRAC ".count)) }
    }

    /// Had a VOR at `time` (seconds; now when nil): it has one, or it was
    /// withdrawn after that time, i.e. no earlier than the first cycle we
    /// have without it.
    func hadVOR(at time: Double?) -> Bool {
        switch status {
        case .current, .unlisted:
            return kind.hasVOR
        case .vorWithdrawn(let seen), .withdrawn(let seen):
            guard let time, !seen.isEmpty else { return false }
            let next = Navaids.cycles.first { $0 > seen }
            return next.flatMap(Airac.start(of:)).map { time < $0 } ?? true
        }
    }
}

enum Navaids {
    /// X-Plane's `earth_nav.dat` of the settings: `TRAVEL_EARTH_NAV`, else
    /// traffic's copy next to this repository.
    static var url: URL { ResolverSettings.current.url(.xplane) }

    /// The same station in two sources: within this distance, metres.
    static let samePlace = 2_000.0

    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: [Navaid]?

    /// All of them, read once (a second or so). Blocking.
    static func all() -> [Navaid] {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        let settings = ResolverSettings.current
        var navaids = settings.isEnabled(.xplane) ? readEarthNav() : []
        if settings.isEnabled(.eurocontrol) { checkAgainstAirac(&navaids) }
        loaded = navaids
        return navaids
    }

    /// Read again next time: the settings changed.
    static func reset() {
        lock.lock()
        loaded = nil
        lock.unlock()
        cyclesLock.lock()
        cachedCycles = nil
        cyclesLock.unlock()
    }

    /// The one with this identifier and frequency, nearest `near` when several
    /// share them (5 pairs worldwide, always thousands of kilometres apart).
    /// `time`: when the station was received (seconds), to accept a VOR
    /// withdrawn since.
    static func find(ident: String, frequency: Double?, near: LatLon?, at time: Double? = nil) -> Navaid? {
        let candidates = all().filter { navaid in
            navaid.ident == ident.uppercased() && navaid.hadVOR(at: time)
                && (frequency.map { f in navaid.frequency.map { abs($0 - f) < 0.026 } ?? false } ?? true)
        }
        guard let near else { return candidates.first }
        return candidates.min { Geo.distance($0.position, near) < Geo.distance($1.position, near) }
    }

    // MARK: earth_nav.dat

    /// Rows `TYPE LAT LON ELEV FREQ RANGE VARIATION IDENT NAME…`: 3 is a VOR
    /// (alone, or the VOR of a VOR-DME or VORTAC), 12 the DME of a VOR-DME
    /// or VORTAC, 13 a DME or TACAN alone.
    private static func readEarthNav() -> [Navaid] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var vors: [Navaid] = []
        var dmes: [(row: Int, navaid: Navaid)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 9, let type = Int(f[0]), type == 3 || type == 12 || type == 13,
                  let lat = Double(f[1]), let lon = Double(f[2]) else { continue }
            let name = f[8...].joined(separator: " ")
            // The DMEs of instrument landing systems belong with them.
            guard !name.hasSuffix("DME-ILS") else { continue }
            let ident = String(f[7])
            var navaid = Navaid(
                id: "\(ident)@\(String(format: "%.3f,%.3f", lat, lon))",
                ident: ident,
                name: displayName(name),
                kind: kind(name, type: type),
                position: LatLon(latitude: lat, longitude: lon),
                frequency: Double(f[4]).map { $0 / 100 },
                elevation: Double(f[3]),
                range: Double(f[5]),
                declination: type == 3 ? Double(f[6]) : nil
            )
            navaid.sources = ["X-Plane earth_nav.dat"]
            if type == 3 { vors.append(navaid) } else { dmes.append((type, navaid)) }
        }
        // A DME at the same place under the same identifier is the VOR's own.
        var byIdent: [String: [Int]] = [:]
        for (k, vor) in vors.enumerated() { byIdent[vor.ident, default: []].append(k) }
        var result = vors
        for (row, dme) in dmes {
            let twin = byIdent[dme.ident]?.first { Geo.distance(vors[$0].position, dme.position) < samePlace }
            if row == 12, twin != nil { continue }
            if twin != nil { continue }
            result.append(dme)
        }
        return result
    }

    private static func kind(_ name: String, type: Int) -> Navaid.Kind {
        if name.hasSuffix("VORTAC") { return .vortac }
        if name.hasSuffix("TACAN") { return .tacan }
        if type == 3 { return name.hasSuffix("DME") ? .vorDME : .vor }
        return .dme
    }

    /// "KLOTEN ZURICH VOR-DME" → "Kloten Zurich".
    private static func displayName(_ name: String) -> String {
        var words = name.split(separator: " ").map(String.init)
        if let last = words.last, ["VOR", "VOR-DME", "VORTAC", "DME", "TACAN", "DME-ILS", "NDB"].contains(last) {
            words.removeLast()
        }
        return words.joined(separator: " ").capitalized
    }

    // MARK: AIRAC

    struct AiracNavaid {
        var type: String
        var designator: String
        var name: String
        var position: LatLon
    }

    /// AIRAC folders with a Navaid baseline, oldest first.
    /// The AIRAC cycles we have ("1901" … "2612"), from the folder names alone.
    static var cycles: [String] {
        cyclesLock.lock()
        defer { cyclesLock.unlock() }
        if let cachedCycles { return cachedCycles }
        let base = AiracData.eurocontrol
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        let cycles = names.filter { $0.hasPrefix("AIRAC_") }.map { String($0.dropFirst("AIRAC_".count)) }.sorted()
        cachedCycles = cycles
        return cycles
    }

    private static let cyclesLock = NSLock()
    nonisolated(unsafe) private static var cachedCycles: [String]?

    static var airacFolders: [URL] {
        let base = AiracData.eurocontrol
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        return names.filter { $0.hasPrefix("AIRAC_") }.sorted()
            .map { base.appendingPathComponent($0) }
            .filter { airacText($0) != nil }
    }

    private static func airacText(_ folder: URL) -> Data? {
        let plain = folder.appendingPathComponent("Navaid.BASELINE")
        if let data = try? Data(contentsOf: plain) { return data }
        return Airac.unzip(folder.appendingPathComponent("Navaid.BASELINE.zip"))
    }

    static func readAirac(_ folder: URL) -> [AiracNavaid] {
        guard let data = airacText(folder) else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        let pattern = #/<aixm:type>([^<]*)</aixm:type><aixm:designator>([^<]*)</aixm:designator>(?:<aixm:name>([^<]*)</aixm:name>)?.*?<gml:pos[^>]*>([^<]*)</#
        var result: [AiracNavaid] = []
        for match in text.matches(of: pattern.dotMatchesNewlines()) {
            let coordinates = match.4.split(separator: " ").compactMap { Double($0) }
            guard coordinates.count == 2 else { continue }
            result.append(AiracNavaid(
                type: String(match.1), designator: String(match.2), name: String(match.3 ?? ""),
                position: LatLon(latitude: coordinates[0], longitude: coordinates[1])
            ))
        }
        return result
    }

    private static func cycle(_ folder: URL) -> String {
        String(folder.lastPathComponent.dropFirst("AIRAC_".count))
    }

    private static func hasVOR(_ type: String) -> Bool { type.hasPrefix("VOR") }
    private static func isRadio(_ type: String) -> Bool { hasVOR(type) || type == "DME" || type == "TACAN" }

    /// Status from the AIRAC data: the latest cycle says what is there now;
    /// older cycles, newest first, date the VORs withdrawn since.
    private static func checkAgainstAirac(_ navaids: inout [Navaid]) {
        let folders = airacFolders
        guard let latest = folders.last else { return }
        let latestCycle = cycle(latest)
        let now = readAirac(latest).filter { isRadio($0.type) }
        let grid = Grid(now.map(\.position))
        func current(_ position: LatLon) -> [AiracNavaid] { grid.near(position, within: samePlace).map { now[$0] } }

        for k in navaids.indices {
            let here = current(navaids[k].position)
            guard !here.isEmpty else { continue }
            navaids[k].sources.append("AIRAC \(latestCycle)")
            let vorNow = here.contains { hasVOR($0.type) }
            navaids[k].status = !navaids[k].kind.hasVOR || vorNow ? .current : .vorWithdrawn(lastSeen: "")
            if !here.contains(where: { $0.designator == navaids[k].ident }),
               let nearest = here.min(by: { Geo.distance($0.position, navaids[k].position) < Geo.distance($1.position, navaids[k].position) }) {
                navaids[k].airacIdent = nearest.designator
            }
        }

        var known = Grid(navaids.map(\.position))
        for folder in folders.dropLast().reversed() {
            let label = cycle(folder)
            for old in readAirac(folder) where hasVOR(old.type) {
                let here = current(old.position)
                // Still a VOR there.
                guard !here.contains(where: { hasVOR($0.type) }) else { continue }
                let remaining = here.first
                let status: Navaid.Status = remaining != nil ? .vorWithdrawn(lastSeen: label) : .withdrawn(lastSeen: label)
                // The same identifier first (Orly's POY), else the nearest.
                let candidates = known.near(old.position, within: samePlace)
                if let k = candidates.first(where: { navaids[$0].ident == old.designator })
                    ?? candidates.min(by: { Geo.distance(navaids[$0].position, old.position) < Geo.distance(navaids[$1].position, old.position) }) {
                    // Dated by the newest cycle that still had it.
                    switch navaids[k].status {
                    case .current, .unlisted, .vorWithdrawn(lastSeen: ""): navaids[k].status = status
                    default: break
                    }
                    if !navaids[k].sources.contains("AIRAC \(label)") { navaids[k].sources.append("AIRAC \(label)") }
                    continue
                }
                var navaid = Navaid(
                    id: "\(old.designator)@\(String(format: "%.3f,%.3f", old.position.latitude, old.position.longitude))",
                    ident: old.designator,
                    name: old.name.capitalized,
                    kind: remaining.map { $0.type == "TACAN" ? .vortac : .vorDME } ?? (old.type == "VOR" ? .vor : .vorDME),
                    position: old.position
                )
                navaid.status = status
                navaid.airacIdent = remaining.flatMap { $0.designator == old.designator ? nil : $0.designator }
                navaid.sources = ["AIRAC \(label)"] + (remaining != nil ? ["AIRAC \(latestCycle)"] : [])
                navaids.append(navaid)
                known.insert(old.position, index: navaids.count - 1)
            }
        }
    }

    /// Points in 0.1° cells, for neighbours within a few kilometres.
    struct Grid {
        private var cells: [Int: [Int]] = [:]
        private var points: [LatLon] = []

        init(_ points: [LatLon]) {
            for (k, point) in points.enumerated() { insert(point, index: k) }
        }

        private static func key(_ lat: Int, _ lon: Int) -> Int { (lat + 900) * 4000 + (lon + 1800) }

        mutating func insert(_ point: LatLon, index: Int) {
            while points.count <= index { points.append(point) }
            points[index] = point
            cells[Self.key(Int((point.latitude * 10).rounded(.down)), Int((point.longitude * 10).rounded(.down))), default: []].append(index)
        }

        func near(_ point: LatLon, within distance: Double) -> [Int] {
            let lat = Int((point.latitude * 10).rounded(.down)), lon = Int((point.longitude * 10).rounded(.down))
            var result: [Int] = []
            for a in -1...1 {
                for b in -1...1 {
                    for k in cells[Self.key(lat + a, lon + b)] ?? [] where Geo.distance(points[k], point) < distance {
                        result.append(k)
                    }
                }
            }
            return result
        }
    }
}
