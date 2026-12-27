import Foundation
import ThrustFFI

/// Radio navigation aids: VOR, DME, TACAN and their combinations.
///
/// The navaids of thrust's resolver, from the providers of the settings
/// merged (the official sources first, X-Plane completing their frequency,
/// elevation, range and declination; a navaid known to X-Plane alone is
/// kept, of unknown date). The older EUROCONTROL AIXM baselines in
/// `~/Documents/data/airac/eurocontrol_aixm` say what was there (Orly: VOR
/// POY in AIRAC 1910, only DME LOL in 2606).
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
    /// Nautical miles, as X-Plane publishes it (130 en route, 40, 25).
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

    /// How the station is tuned: a VOR (with a DME or not) by its
    /// frequency, a DME or a TACAN alone (or one whose VOR was withdrawn) by
    /// its channel ("82Y"), its paired VHF frequency meaning nothing on its
    /// own; a station withdrawn altogether by the frequency it had. `unit`
    /// adds "MHz" to a frequency.
    func tuning(unit: Bool = false) -> String? {
        let mhz = frequency.map { String(format: unit ? "%.2f MHz" : "%.2f", $0) }
        guard !isWithdrawn, !hadVOR(at: nil) else { return mhz }
        return channel ?? mhz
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

    /// The same station in two sources: within this distance, metres.
    static let samePlace = 2_000.0

    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: [Navaid]?

    /// All of them, read once (a second or so). Blocking.
    static func all() -> [Navaid] {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        var navaids = fromResolver()
        if ResolverSettings.current.isEnabled(.eurocontrol) { datePast(&navaids) }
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

    // MARK: Resolver

    /// The types shown: VORs, DMEs and TACANs (no NDB, no ILS).
    private static func kind(_ type: String?) -> Navaid.Kind? {
        switch type {
        case "VOR": .vor
        case "VOR/DME": .vorDME
        case "VORTAC": .vortac
        case "TACAN": .tacan
        case "DME": .dme
        default: nil
        }
    }

    /// The settings' key of the ILS DMEs option.
    static let ilsDMEKey = "map.ilsDMEs"

    /// "EUROCONTROL AIRAC 2612", "SIA France 2026-11-26", "X-Plane AIRAC 1901".
    private static func sourceText(_ label: String, cycles: [String: String]) -> String {
        let title = ResolverSettings.Provider.of(label: label)?.title ?? label
        guard let cycle = cycles[label] else { return title }
        return cycle.count == 4 ? "\(title) AIRAC \(cycle)" : "\(title) \(cycle)"
    }

    /// The navaids of the latest data of the resolver: the VOR and the DME
    /// of a station published apart (at the same place, under the same
    /// code) are one VOR/DME (or VORTAC, with a TACAN).
    private static func fromResolver() -> [Navaid] {
        let withILSDMEs = UserDefaults.standard.bool(forKey: ilsDMEKey)
        let resolver = RouteResolver.shared
        guard let records = try? resolver.navaids(when: nil) else { return [] }
        let cycles = Dictionary(RouteResolver.sources(when: nil).compactMap { s in s.airac.map { (s.label, $0) } }) { a, _ in a }
        var result: [Navaid] = []
        var byCode: [String: [Int]] = [:]
        for record in records {
            guard let kind = kind(record.type) else { continue }
            // The DME of an ILS, published as a DME named after its glide
            // slope ("02 GS"): an option of the settings.
            if !withILSDMEs, let last = record.name?.split(separator: " ").last,
               ["GS", "ILS", "DME-ILS", "ILS/DME"].contains(last) { continue }
            let position = LatLon(latitude: record.latitude, longitude: record.longitude)
            let official = record.source != "xplane"
            let source = sourceText(record.source, cycles: cycles)
            // The other half of a station already there.
            if let k = byCode[record.code]?.first(where: { Geo.distance(result[$0].position, position) < samePlace }) {
                var navaid = result[k]
                let tacan = kind == .tacan || navaid.kind == .tacan || kind == .vortac || navaid.kind == .vortac
                let vor = kind.hasVOR || navaid.kind.hasVOR
                navaid.kind = vor ? (tacan ? .vortac : .vorDME) : (tacan ? .tacan : .dme)
                if kind.hasVOR {
                    // The VOR's frequency, name and declination.
                    navaid.frequency = record.frequency ?? navaid.frequency
                    navaid.declination = record.declination ?? navaid.declination
                }
                navaid.elevation = navaid.elevation ?? record.elevation
                navaid.range = navaid.range ?? record.range
                if !navaid.sources.contains(source) { navaid.sources.append(source) }
                result[k] = navaid
                continue
            }
            var navaid = Navaid(
                id: "\(record.code)@\(String(format: "%.3f,%.3f", record.latitude, record.longitude))",
                ident: record.code,
                name: displayName(record.name ?? record.code),
                kind: kind,
                position: position,
                frequency: record.frequency,
                elevation: record.elevation,
                range: record.range,
                declination: kind.hasVOR ? record.declination : nil
            )
            navaid.status = record.inService == false ? .withdrawn(lastSeen: "") : official ? .current : .unlisted
            navaid.sources = [source]
            byCode[record.code, default: []].append(result.count)
            result.append(navaid)
        }
        // A station of X-Plane alone where the official data have another
        // designator (Orly's POY, LOL since): one station, under X-Plane's
        // designator (recordings name it so), the official one kept aside.
        let official = Grid(result.map(\.position))
        var replaced = Set<Int>()
        for k in result.indices where result[k].status == .unlisted {
            guard let o = official.near(result[k].position, within: samePlace)
                .filter({ result[$0].status == .current && result[$0].ident != result[k].ident && !replaced.contains($0) })
                .min(by: { Geo.distance(result[$0].position, result[k].position) < Geo.distance(result[$1].position, result[k].position) })
            else { continue }
            result[k].airacIdent = result[o].ident
            result[k].status = .current
            result[k].sources = result[o].sources + result[k].sources
            replaced.insert(o)
        }
        return result.enumerated().filter { !replaced.contains($0.offset) }.map(\.element)
    }

    /// "KLOTEN ZURICH VOR-DME" → "Kloten Zurich".
    private static func displayName(_ name: String) -> String {
        var words = name.split(separator: " ").map(String.init)
        if let last = words.last, ["VOR", "VOR-DME", "VOR/DME", "VORTAC", "DME", "TACAN", "DME-ILS", "NDB"].contains(last) {
            words.removeLast()
        }
        // Abbreviations kept in capitals.
        let acronyms: Set<String> = ["GS", "ILS", "DME", "VOR", "TACAN", "NDB", "AFB", "NAS", "RAF", "VFR", "II", "III"]
        return words.map { word in
            acronyms.contains(word.uppercased()) || word.contains(where: \.isNumber) ? word.uppercased() : word.titleCased
        }.joined(separator: " ")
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

    /// The VORs of a past cycle, kept in the caches once read (a past
    /// cycle does not change): a small file per cycle, in place of its
    /// baseline unzipped and gone through (half a second).
    static func pastVORs(_ folder: URL) -> [AiracNavaid] {
        let baseline = ["Navaid.BASELINE", "Navaid.BASELINE.zip"].map(folder.appendingPathComponent)
            .first { FileManager.default.fileExists(atPath: $0.path) }
        let modified = baseline.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        let stamp = Int(modified?.timeIntervalSince1970 ?? 0)
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("travel/airac-vors/\(folder.lastPathComponent)-\(stamp).tsv")
        if let text = try? String(contentsOf: cache, encoding: .utf8) {
            return text.split(separator: "\n").compactMap { line in
                let f = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard f.count == 5, let lat = Double(f[3]), let lon = Double(f[4]) else { return nil }
                return AiracNavaid(type: String(f[0]), designator: String(f[1]), name: String(f[2]),
                                   position: LatLon(latitude: lat, longitude: lon))
            }
        }
        let vors = readAirac(folder).filter { hasVOR($0.type) }
        let text = vors.map { "\($0.type)\t\($0.designator)\t\($0.name)\t\($0.position.latitude)\t\($0.position.longitude)" }
            .joined(separator: "\n")
        try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: cache, atomically: true, encoding: .utf8)
        return vors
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

    /// The VORs of the older EUROCONTROL cycles gone since, newest first:
    /// what the official data say today is the navaids of the resolver
    /// marked current.
    /// The navaids of the past cycles, filled from several threads.
    private final class Read: @unchecked Sendable {
        private var values: [[AiracNavaid]]
        private let lock = NSLock()
        init(count: Int) { values = Array(repeating: [], count: count) }
        func set(_ i: Int, _ value: [AiracNavaid]) { lock.lock(); values[i] = value; lock.unlock() }
        var all: [[AiracNavaid]] { lock.lock(); defer { lock.unlock() }; return values }
    }

    private static func datePast(_ navaids: inout [Navaid]) {
        let folders = airacFolders
        guard let latest = folders.last else { return }
        let latestCycle = cycle(latest)
        let now = navaids.filter { $0.status == .current }.map { navaid in
            AiracNavaid(type: navaid.kind.hasVOR ? "VOR" : "DME", designator: navaid.ident, name: navaid.name,
                        position: navaid.position)
        }
        let grid = Grid(now.map(\.position))
        func current(_ position: LatLon) -> [AiracNavaid] { grid.near(position, within: samePlace).map { now[$0] } }

        var known = Grid(navaids.map(\.position))
        // the past cycles read side by side (half a second each), then
        // gone through newest first
        let past = Array(folders.dropLast().reversed())
        let read = Read(count: past.count)
        DispatchQueue.concurrentPerform(iterations: past.count) { i in read.set(i, pastVORs(past[i])) }
        for (folder, records) in zip(past, read.all) {
            let label = cycle(folder)
            for old in records where hasVOR(old.type) {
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
                    name: old.name.titleCased,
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
