import Foundation

/// The user's past trips: Flighty's own flights, with what the data folder
/// (`~/Documents/data/travel`) holds about each, and the files of the
/// folder that no Flighty flight explains. Files Travel cannot read yet are
/// listed with the reason, so that the gaps show.
///
/// The folder layout is fixed: `<kind>/<year>/<yyyyMMdd>_…` (`rs1090`,
/// `raw`, `decoded`, `b2b`, `vdl2`, `uplink1030`), and `flightradar24/`,
/// `ais/` without years. The root folder is a setting (Settings ▸ History);
/// what Travel records goes there too (`vdl2`, `vor`, `gfs`, `osm`, `nat`…).
enum History {
    static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/data/travel")
    static let folderKey = "history.folder"

    static var folder: URL {
        if let path = UserDefaults.standard.string(forKey: folderKey), !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return defaultFolder
    }

    /// The Beast receivers' messages, as jet1090 writes them (date=…/).
    static var parquetFolder: URL { folder.appendingPathComponent("parquet") }

    /// Minutes of a Parquet file (Settings ▸ Record).
    static let parquetMinutesKey = "record.parquetMinutes"
    static var parquetMinutes: Int {
        let minutes = UserDefaults.standard.integer(forKey: parquetMinutesKey)
        return minutes > 0 ? minutes : 10
    }

    /// "~/Documents/data/travel", for the texts.
    static var displayFolder: String { (folder.path as NSString).abbreviatingWithTildeInPath }


    struct File: Sendable, Identifiable, Hashable {
        enum Kind: String, Sendable, CaseIterable {
            case adsb = "ADS-B"
            case plan = "B2B"
            case datalink = "VDL2"
            case uplink = "1030"
            case ais = "AIS"
            case raw = "Raw"
            case decoded = "Pickle"
            case flightradar24 = "FR24"
        }

        var url: URL
        var kind: Kind
        /// Why Travel cannot read it; nil when it can.
        var problem: String?
        var id: String { url.path }
        var isReadable: Bool { problem == nil }
        /// Raw frames and pickles: kept, never opened; a gap only when the
        /// trip has no decoded ADS-B.
        var isArchive: Bool { kind == .raw || kind == .decoded }
    }

    struct Entry: Sendable, Identifiable {
        var id: String
        /// Departure (Flighty), else noon UTC of the day in the file names.
        var date: Double
        /// Flight number (Flighty), else what the file names say.
        var title: String
        var customTitle: String?
        var displayTitle: String { customTitle ?? title }
        var isAIS: Bool { files.contains { $0.kind == .ais } }
        var origin: String?
        var destination: String?
        var fromFlighty: Bool
        var files: [File]
        /// The Flighty flight, when the trip is one.
        var flight: OwnFlight?
        /// Callsigns known for the trip: Flighty's, and those in its plans
        /// and file names (KLM62E), for the filter.
        var callsigns: Set<String> = []

        var readable: [File] { files.filter { $0.isReadable && !$0.isArchive } }
        /// Cancelled in Flighty: not flown.
        var isCancelled: Bool { flight?.isCancelled == true }

        /// What opening the trip loads: Flightradar24 too (it only fills the
        /// recording's gaps), and NM plans by the AA… identifier (publish/subscribe, later)
        /// rather than AT… (a reply) when both exist.
        var opened: [File] {
            var files = readable
            func identifier(_ file: File) -> String? {
                file.url.lastPathComponent.firstMatch(of: #/_(A[AT])\d{8}_/#).map { String($0.1) }
            }
            if files.contains(where: { $0.kind == .plan && identifier($0) == "AA" }) {
                files.removeAll { $0.kind == .plan && identifier($0) == "AT" }
            }
            return files
        }
        var problems: [File] { files.filter { !$0.isReadable } }
        /// Where the day of `date` is counted: the departure airport's time
        /// zone, as Flighty does; UTC for what the folder alone tells.
        var timeZone: TimeZone?
        var calendar: Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone ?? TimeZone(identifier: "UTC")!
            return calendar
        }
        var year: Int { calendar.component(.year, from: Date(timeIntervalSince1970: date)) }
        /// Days since 1970 of the local day.
        var localDay: Int {
            let offset = Double((timeZone ?? TimeZone(identifier: "UTC")!).secondsFromGMT(for: Date(timeIntervalSince1970: date)))
            return Int(((date + offset) / 86400).rounded(.down))
        }
    }

    struct Year: Sendable, Identifiable {
        var year: Int
        var entries: [Entry]
        var id: Int { year }
        /// The trips flown: neither cancelled nor still to come.
        var flown: Int {
            let now = Date().timeIntervalSince1970
            return entries.count { !$0.isCancelled && $0.date <= now }
        }
    }

    /// Blocking: reads Flighty and walks the folder.
    static func scan(flights: [OwnFlight], folder: URL = folder, aisNames: AISNames = .load()) -> [Year] {
        let files = listFiles(in: folder)
        // Where each flight's airports are, for comparing cities.
        var places: [String: (LatLon?, LatLon?)] = [:]
        var entries = flights.map { flight in
            Entry(id: "flighty \(flight.id)", date: flight.offBlock, title: flight.number,
                  origin: Airports.entry(code: flight.origin)?.icao ?? flight.origin,
                  destination: Airports.entry(code: flight.destination)?.icao ?? flight.destination,
                  fromFlighty: true, files: [], flight: flight,
                  callsigns: Set([flight.callsign].compactMap { $0 }), timeZone: flight.originTimeZone)
        }
        for (entry, flight) in zip(entries, flights) {
            places[entry.id] = (Airports.entry(code: flight.origin)?.position ?? flight.originPosition,
                                Airports.entry(code: flight.destination)?.position ?? flight.destinationPosition)
        }
        /// Same city: the same airport, or airports less than 40 km apart
        /// (LFPG and LFPO; LFSB, which Flighty may call MLH).
        func sameCity(_ code: String, _ position: LatLon?, _ other: String?) -> Bool {
            if code == other { return true }
            guard let position, let place = Airports.entry(code: code)?.position else { return false }
            return Geo.distance(position, place) < 40_000
        }
        // Each file goes to the flight of the closest day (files are named
        // after the local or UTC day) whose airports or number it names.
        var orphans: [Named] = []
        for file in files {
            // AIS captures are trips in their own right, not Flighty attachments.
            if file.file.kind == .ais {
                orphans.append(file)
                continue
            }
            var best: (index: Int, distance: Int)?
            for (index, entry) in entries.enumerated() {
                // File names carry the local day, as Flighty's dates do.
                let distance = abs(entry.localDay - file.day)
                guard distance <= 1, best.map({ distance < $0.distance }) ?? true else { continue }
                // The day and the airports in the name are enough; the
                // number only says it when the name has no airports.
                let place = places[entry.id]
                let matches = file.airports.count >= 2
                    ? sameCity(file.airports[0], place?.0, entry.origin) && sameCity(file.airports[1], place?.1, entry.destination)
                    : file.tokens.contains(entry.title)
                if matches { best = (index, distance) }
            }
            if let best {
                entries[best.index].files.append(file.file)
                entries[best.index].callsigns.formUnion(file.callsigns)
            } else {
                orphans.append(file)
            }
        }
        // The others, grouped by day and airports (or by the rest of the name).
        var groups: [String: Entry] = [:]
        for orphan in orphans {
            let ais = orphan.file.kind == .ais
            let pair = !ais && orphan.airports.count >= 2 ? Array(orphan.airports.prefix(2)) : nil
            let kind = ais ? "ais" : "folder"
            let key = "\(kind) \(orphan.day) " + (pair?.joined(separator: "-") ?? orphan.label)
            if groups[key] == nil {
                let title = ais ? (orphan.label.isEmpty ? "AIS" : orphan.label) : orphan.number ?? (pair == nil ? orphan.label : "")
                groups[key] = Entry(id: key, date: Double(orphan.day) * 86400 + 43200, title: title,
                                    origin: pair?[0], destination: pair?[1], fromFlighty: false, files: [])
            }
            groups[key]?.files.append(orphan.file)
            groups[key]?.callsigns.formUnion(orphan.callsigns)
            if !ais, groups[key]?.title.isEmpty == true, let number = orphan.number { groups[key]?.title = number }
        }
        // A cancelled flight was not flown: listed as Flighty lists it,
        // struck through, and counted in the airports' cancellations.
        entries += groups.values
        for index in entries.indices {
            // Raw frames and pickles are a gap only without decoded ADS-B.
            if entries[index].files.contains(where: { $0.kind == .adsb && $0.isReadable }) {
                for file in entries[index].files.indices where entries[index].files[file].isArchive {
                    entries[index].files[file].problem = nil
                }
            }
            entries[index].files.sort { ($0.kind.order, $0.url.lastPathComponent) < ($1.kind.order, $1.url.lastPathComponent) }
            entries[index] = aisNames.applying(to: entries[index])
        }
        return Dictionary(grouping: entries, by: \.year)
            .map { Year(year: $0.key, entries: $0.value.sorted { $0.date > $1.date }) }
            .sorted { $0.year > $1.year }
    }

    // MARK: Files

    /// A file and what its name says.
    private struct Named {
        var file: File
        /// Days since 1970 (UTC) of the date in the name.
        var day: Int
        /// Known ICAO airport codes in the name, in order.
        var airports: [String]
        /// The words of the name.
        var tokens: Set<String>
        /// A flight number or callsign in the name.
        var number: String?
        /// Callsigns and flight numbers the file names or holds.
        var callsigns: Set<String> = []
        /// The name without its date, identifiers and extension.
        var label: String
    }

    private static let datePattern = #/^(\d{4})-?(\d{2})-?(\d{2})[_-]/#

    private static func listFiles(in folder: URL) -> [Named] {
        // The directory enumerator can return resolved paths (e.g. /private/var on macOS).
        let folder = folder.resolvingSymlinksInPath().standardizedFileURL
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles])
        else { return [] }
        var result: [Named] = []
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: Set(keys)).isRegularFile) == true,
                  let kind = kind(of: url, in: folder)
            else { continue }
            let name = url.lastPathComponent
            guard let match = name.firstMatch(of: datePattern),
                  let year = Int(match.1), let month = Int(match.2), let day = Int(match.3),
                  let date = Calendar.utc.date(from: DateComponents(year: year, month: month, day: day))
            else { continue }
            let stem = String(name[match.range.upperBound...]).components(separatedBy: ".")[0]
            var tokens = stem.split(whereSeparator: { "_-() ".contains($0) }).map(String.init)
            var airports = tokens.filter { $0.count == 4 && Airports.entry(code: $0)?.icao == $0 }
            var problem = problem(url, kind)
            var fileDay = dayNumber(date.timeIntervalSince1970)
            // Flightradar24 files say their flight inside.
            if kind == .flightradar24 {
                do {
                    let flight = try Flightradar24.read(url)
                    if flight.messages.isEmpty { problem = "No track point in the file" }
                    if let origin = flight.origin, let destination = flight.destination, airports.count < 2 {
                        airports = [origin, destination]
                    }
                    // Its name may carry another day than its track.
                    if let t = flight.messages.first?["timestamp"] as? Double { fileDay = dayNumber(t) }
                    // Without airports (the website's export), where the track starts and ends.
                    if airports.count < 2, let from = Self.position(flight.messages.first), let to = Self.position(flight.messages.last),
                       let origin = Airports.nearest(from, within: 15_000), let destination = Airports.nearest(to, within: 15_000) {
                        airports = [origin.icao, destination.icao]
                    }
                    tokens += [flight.number, flight.callsign].compactMap { $0 }
                } catch {
                    problem = error.localizedDescription
                }
            }
            // AA12345678, AT01109953: NM flight identifiers; (2de5dba5): Flightradar24's.
            let identifiers = tokens.filter { $0.wholeMatch(of: #/A[AT]\d{8}|[0-9a-f]{7,8}/#) != nil }
            let words = tokens.filter { !airports.contains($0) && !identifiers.contains($0) }
            let number = words.first { $0.wholeMatch(of: #/[A-Z0-9]{2,3}\d{1,4}[A-Z]{0,2}/#) != nil }
            let label = words.filter { !["vdl2", "acars", "airframes", "uplink", "part", "ship162"].contains($0) }
                .joined(separator: " ")
            // Callsigns: in the name (KLM62E, AFR291A), in a plan, in a Flightradar24 file.
            var callsigns = Set(words.filter { $0.wholeMatch(of: #/[A-Z]{2,3}\d{1,4}[A-Z]{0,2}/#) != nil })
            if kind == .flightradar24 { callsigns.formUnion(tokens.filter { $0.wholeMatch(of: #/[A-Z0-9]{2,3}\d{1,4}[A-Z]{0,2}/#) != nil }) }
            if kind == .plan, problem == nil, let plan = FlightPlan.load(url) { callsigns.insert(plan.callsign) }
            result.append(Named(file: File(url: url, kind: kind, problem: problem),
                                day: fileDay, airports: airports,
                                tokens: Set(tokens), number: number, callsigns: callsigns, label: label))
        }
        return result
    }

    /// What a file of the folder is, from where it is; nil for what is not
    /// a trip (OSM layouts, references, B2B raw replies kept beside plans).
    private static func kind(of url: URL, in folder: URL) -> File.Kind? {
        let prefix = folder.path + "/"
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(prefix) else { return nil }
        let top = path.dropFirst(prefix.count).split(separator: "/").first.map(String.init) ?? ""
        let name = url.lastPathComponent.lowercased()
        switch top {
        case "rs1090": return .adsb
        case "raw": return .raw
        case "decoded": return .decoded
        case "b2b":
            if name.hasSuffix(".raw.json.gz") { return nil }
            // Earlier versions of a plan kept beside it (`<stem>_v0005.json`,
            // `<stem>.json.1`): the plan stands for them.
            if let match = url.lastPathComponent.wholeMatch(of: #/(.+?)(?:_v\d+\.json|\.json\.\d+)/#),
               FileManager.default.fileExists(atPath: url.deletingLastPathComponent()
                   .appendingPathComponent("\(match.1).json").path) {
                return nil
            }
            // XML converted by scripts/b2b-xml-to-json.py: the JSON stands for it.
            if name.hasSuffix(".xml"),
               let match = url.lastPathComponent.wholeMatch(of: #/(\d{8})_(AT\d+)_[A-Z0-9]+_([A-Z0-9]{4})_([A-Z0-9]{4})\.xml/#),
               FileManager.default.fileExists(atPath: url.deletingLastPathComponent()
                   .appendingPathComponent("\(match.1)_\(match.2)_\(match.3)_\(match.4).json").path) {
                return nil
            }
            return .plan
        case "vdl2": return .datalink
        case "uplink1030": return .uplink
        case "ais":
            // Rewritten by scripts/ais-text-timestamps.py: the copy stands for it.
            let twin = url.deletingPathExtension().lastPathComponent + "_ship162.jsonl"
            if FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(twin).path) {
                return nil
            }
            return .ais
        case "flightradar24": return .flightradar24
        default: return nil
        }
    }

    /// Why Travel cannot read the file, or nil.
    private static func problem(_ url: URL, _ kind: File.Kind) -> String? {
        let name = url.lastPathComponent
        switch kind {
        case .adsb, .datalink, .uplink:
            return RecordingLoader.isSupported(url) ? nil : "Not a .jsonl, .jsonl.zst or .jsonl.7z recording"
        case .ais:
            guard RecordingLoader.isSupported(url) else { return "Not a .jsonl recording" }
            // ship162 writes seconds since 1970; older AIS files wrote text dates.
            if name.hasSuffix(".jsonl"), let handle = try? FileHandle(forReadingFrom: url) {
                defer { try? handle.close() }
                let head = String(decoding: (try? handle.read(upToCount: 512)) ?? Data(), as: UTF8.self)
                if head.contains(#/"timestamp":\s*"/#) { return "Timestamps written as text dates (\"2024-11-07 06:31:24\"), not seconds" }
            }
            return nil
        case .plan:
            if name.hasSuffix(".xml") { return "NM B2B reply in XML: convert with scripts/b2b-xml-to-json.py" }
            guard FlightPlan.isPlan(url) else { return "Unknown file name or format" }
            if FlightPlan.load(url) != nil { return nil }
            guard let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return "Not JSON" }
            if root["flightData"] != nil { return "NM B2B publish/subscribe message (flightData): not read" }
            if root.keys.contains(where: { $0.hasPrefix("@xmlns") }) { return "NM B2B XML reply converted to JSON: not read" }
            return "No flight plan (field 15) found"
        case .raw:
            return "Raw Mode S frames: to decode with decode1090"
        case .decoded:
            return "pandas pickle (Python traffic): to convert"
        case .flightradar24:
            return nil
        }
    }

    private static func position(_ message: NSDictionary?) -> LatLon? {
        guard let latitude = message?["latitude"] as? Double, let longitude = message?["longitude"] as? Double else { return nil }
        return LatLon(latitude: latitude, longitude: longitude)
    }

    private static func dayNumber(_ t: Double) -> Int { Int((t / 86400).rounded(.down)) }
}

extension History.File.Kind {
    /// Readable first, in the order they matter.
    var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

extension Calendar {
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
}

/// Where a file's data comes from: one badge each in History and in the
/// Recordings cards. Raw frames and pickles count as the ADS-B (or
/// OpenSky) they were decoded from.
enum Provenance: String, CaseIterable, Sendable {
    case adsb = "ADS-B"
    case opensky = "OpenSky"
    case flightradar24 = "FR24"
    case plan = "B2B"
    case vdl2 = "VDL2"
    case airframes = "Airframes"
    case uplink = "Uplink"
    case ais = "AIS"
    case strava = "Strava"

    var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    /// Sources of the same kind share theirs: aircraft positions (an
    /// airplane), datalink (an antenna).
    var symbol: String {
        switch self {
        case .adsb, .opensky, .flightradar24: "airplane"
        case .plan: "doc.text"
        case .vdl2, .airframes: "antenna.radiowaves.left.and.right"
        case .uplink: "scope"
        case .ais: "ferry"
        case .strava: "figure.walk"
        }
    }

    var help: String {
        switch self {
        case .adsb: "ADS-B recorded on board (jet1090)"
        case .opensky: "ADS-B downloaded from OpenSky"
        case .flightradar24: "Flightradar24: saved live, or its playback downloaded"
        case .plan: "Flight plan from NM B2B"
        case .vdl2: "VDL2 and ACARS received on board"
        case .airframes: "Datalink messages relayed by Airframes.io"
        case .uplink: "1030 MHz interrogations (uplink) recorded on board"
        case .ais: "AIS recorded on board (ship162)"
        case .strava: "Strava activity"
        }
    }

    /// From the file's folder and name.
    init(_ url: URL) {
        let name = url.lastPathComponent.lowercased()
        let folders = Set(url.deletingLastPathComponent().pathComponents.map { $0.lowercased() })
        if Flightradar24.isExport(url) || folders.contains("flightradar24") {
            self = .flightradar24
        } else if Strava.isExport(url) {
            self = .strava
        } else if folders.contains("b2b") || FlightPlan.isPlan(url) {
            self = .plan
        } else if name.contains("airframes") {
            self = .airframes
        } else if folders.contains("vdl2") || name.contains("vdl2") || name.contains("acars") {
            self = .vdl2
        } else if folders.contains("uplink1030") || name.contains("uplink") {
            self = .uplink
        } else if folders.contains("ais") || name.contains("ship162") {
            self = .ais
        } else {
            self = name.contains("opensky") ? .opensky : .adsb
        }
    }
}

extension History.File {
    var provenance: Provenance { Provenance(url) }
}
