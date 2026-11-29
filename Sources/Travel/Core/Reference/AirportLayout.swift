import Foundation

/// Runway designators and stands (parking positions) of an airport, from
/// OpenStreetMap through the Overpass API, as traffic.js queries them
/// (`area["icao"=…]`). Each reply is cached as is, in
/// `~/Documents/data/travel/osm/<ICAO>.json` (or `TRAVEL_OSM_DIR`), and read
/// from there afterwards: Overpass is rate-limited.
struct AirportLayout: Sendable, Equatable {
    struct Label: Sendable, Equatable {
        var name: String
        var position: LatLon
    }

    var icao: String
    /// One label per runway end: 09L at the threshold of 09L.
    var runways: [Label] = []
    /// Stands by reference (L59, F08).
    var stands: [Label] = []
    /// Pavements and buildings, drawn over the base map.
    var surfaces: [Surface] = []

    /// A runway, taxiway, apron or building from OSM.
    struct Surface: Sendable, Equatable {
        enum Kind: String, Sendable {
            case apron, terminal, hangar, taxiway, taxilane, runway
            /// Drawn as areas; the others as lines of their width.
            var isArea: Bool { self == .apron || self == .terminal || self == .hangar }
            /// Width when OSM gives none, metres.
            var defaultWidth: Double {
                switch self {
                case .runway: 45
                case .taxiway: 23
                case .taxilane: 12
                default: 0
                }
            }
        }

        var kind: Kind
        var points: [LatLon]
        /// Metres, for lines.
        var width: Double
    }

    /// Runways and pavements: what an airport known to OSM should have.
    var isComplete: Bool { !runways.isEmpty && surfaces.contains { $0.kind != .runway } }

    /// The main Overpass server, then a mirror: the main one is often at capacity.
    static let endpoints = [
        URL(string: "https://overpass-api.de/api/interpreter")!,
        URL(string: "https://overpass.private.coffee/api/interpreter")!,
    ]

    static var directory: URL {
        if let path = ProcessInfo.processInfo.environment["TRAVEL_OSM_DIR"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/data/travel/osm")
    }

    static func cache(_ icao: String) -> URL { directory.appendingPathComponent("\(icao.uppercased()).json") }

    /// What is asked of OSM; written into each cached reply, so that replies
    /// cached by an earlier query (runways and stands only) are asked again.
    static let kinds = "runway|parking_position|taxiway|taxilane|apron|terminal|hangar"

    /// Cached layouts lacking runways or pavements are asked again, at most
    /// this often (seconds): OSM may have been completed since.
    static let retryMissing: TimeInterval = 86_400

    /// The cached layout, else fetched (and cached); nil when neither works.
    static func load(_ icao: String) async -> AirportLayout? {
        let code = icao.uppercased()
        guard code.wholeMatch(of: #/[A-Z0-9]{4}/#) != nil else { return nil }
        var cached: AirportLayout?
        if let data = try? Data(contentsOf: cache(code)),
           (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["travel_kinds"] as? String == kinds,
           let layout = parse(data, icao: code) {
            let age = (try? cache(code).resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate.map { Date().timeIntervalSince($0) } ?? 0
            if layout.isComplete || age < retryMissing { return layout }
            cached = layout
        }
        let query = """
            [out:json][timeout:90];
            area["icao"="\(code)"]->.airport;
            (nwr["aeroway"~"^(\(kinds))$"](area.airport););
            out geom;
            """
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = ("data=" + (query.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")).data(using: .utf8)
        // Each server in turn, three rounds, waiting longer each time.
        var reply: (Data, AirportLayout)?
        attempts: for round in 0..<3 {
            for endpoint in endpoints {
                var request = URLRequest(url: endpoint, timeoutInterval: 120)
                request.httpMethod = "POST"
                // Overpass refuses requests without a user agent (406).
                request.setValue("Travel/0.1", forHTTPHeaderField: "User-Agent")
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.httpBody = body
                if let (data, response) = try? await URLSession.shared.data(for: request),
                   (response as? HTTPURLResponse)?.statusCode == 200,
                   let layout = parse(data, icao: code) {
                    reply = (data, layout)
                    break attempts
                }
            }
            try? await Task.sleep(for: .seconds(10 << round))
        }
        guard var (data, layout) = reply else { return cached }
        // Not worse than what was cached.
        if let cached, cached.surfaces.count > layout.surfaces.count {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cache(code).path)
            return cached
        }
        if var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root["travel_kinds"] = kinds
            data = (try? JSONSerialization.data(withJSONObject: root)) ?? data
        }
        // An airport OSM does not know is cached too (empty): asked again a day later.
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: cache(code), options: .atomic)
        return layout
    }

    /// Reads an Overpass reply (`out geom`), or GeoJSON as the traffic.js
    /// notebooks export it (`osm_subset_lfbo.json`).
    static func parse(_ data: Data, icao: String) -> AirportLayout? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // (tags, is a node, points) for each element.
        var items: [([String: String], Bool, [LatLon])] = []
        if let elements = root["elements"] as? [[String: Any]] {
            for element in elements {
                guard let tags = element["tags"] as? [String: String] else { continue }
                if let lat = element["lat"] as? Double, let lon = element["lon"] as? Double {
                    items.append((tags, true, [LatLon(latitude: lat, longitude: lon)]))
                    continue
                }
                func line(_ geometry: Any?) -> [LatLon] {
                    (geometry as? [[String: Any]] ?? []).compactMap { point -> LatLon? in
                        guard let lat = point["lat"] as? Double, let lon = point["lon"] as? Double else { return nil }
                        return LatLon(latitude: lat, longitude: lon)
                    }
                }
                if let members = element["members"] as? [[String: Any]] {
                    // A multipolygon (aprons): each closed outer ring on its own.
                    for member in members where member["role"] as? String == "outer" {
                        let ring = line(member["geometry"])
                        if ring.count >= 4, ring.first == ring.last { items.append((tags, false, ring)) }
                    }
                    continue
                }
                items.append((tags, false, line(element["geometry"])))
            }
        } else if let features = root["features"] as? [[String: Any]] {
            for feature in features {
                guard let properties = feature["properties"] as? [String: Any],
                      let geometry = feature["geometry"] as? [String: Any] else { continue }
                let tags = properties.compactMapValues { $0 as? String }
                func position(_ value: Any) -> LatLon? {
                    guard let pair = value as? [Double], pair.count >= 2 else { return nil }
                    return LatLon(latitude: pair[1], longitude: pair[0])
                }
                switch geometry["type"] as? String {
                case "Point":
                    if let point = geometry["coordinates"].flatMap(position) { items.append((tags, true, [point])) }
                case "LineString":
                    items.append((tags, false, (geometry["coordinates"] as? [Any] ?? []).compactMap(position)))
                default:
                    continue
                }
            }
        } else {
            return nil
        }
        var layout = AirportLayout(icao: icao)
        var standNodes: [String: LatLon] = [:]
        var standWays: [String: LatLon] = [:]
        for (tags, isNode, points) in items {
            guard let kind = tags["aeroway"] else { continue }
            guard let first = points.first, let last = points.last else { continue }
            if let surface = Surface.Kind(rawValue: kind), !isNode, points.count >= 2 {
                let closed = points.count >= 4 && points.first == points.last
                // A runway or taxiway mapped as an area is drawn as one.
                let area = surface.isArea || (closed && tags["area"] == "yes")
                if !surface.isArea || closed {
                    let width = tags["width"].flatMap { Double($0.replacingOccurrences(of: " m", with: "")) } ?? surface.defaultWidth
                    layout.surfaces.append(Surface(kind: area && !surface.isArea ? .apron : surface, points: points, width: width))
                }
            }
            switch kind {
            case "parking_position":
                // The reference only: names are descriptions ("Entrée de poste E05").
                guard let ref = tags["ref"], !ref.contains(" ") else { continue }
                // The node is the stand; a way is its lead-in line, ending at the stand.
                if isNode { standNodes[ref] = first } else { standWays[ref] = last }
            case "runway":
                // 09L/27R: each designator at the end it is flown from.
                guard let ref = tags["ref"], points.count >= 2 else { continue }
                let ends = ref.split(separator: "/").map(String.init)
                guard ends.count == 2 else { continue }
                let bearing = Geo.bearing(first, last)
                func heading(_ end: String) -> Double? { Double(end.prefix { $0.isNumber }).map { $0 * 10 } }
                func gap(_ a: Double, _ b: Double) -> Double { abs((a - b + 540).truncatingRemainder(dividingBy: 360) - 180) }
                // The end whose heading matches the way's direction is at its start.
                let startFirst = (heading(ends[0]).map { gap($0, bearing) } ?? 0) <= (heading(ends[1]).map { gap($0, bearing) } ?? 180)
                layout.runways.append(Label(name: ends[startFirst ? 0 : 1], position: first))
                layout.runways.append(Label(name: ends[startFirst ? 1 : 0], position: last))
            default:
                continue
            }
        }
        layout.stands = standWays.merging(standNodes) { _, node in node }
            .map { Label(name: $0.key, position: $0.value) }
            .sorted { $0.name < $1.name }
        return layout
    }
}
