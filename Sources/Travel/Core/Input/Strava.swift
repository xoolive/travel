import Foundation

/// A Strava activity exported by `scripts/strava-export.py`
/// (`strava_<yyyymmdd>_<HHMMSS>_<id>.csv`: a `# name` line, then
/// `timestamp,latitude,longitude`), read as a ground vehicle: a receiver on
/// a bike or in a cable car, replayed with the rest.
enum Strava {
    static func isExport(_ url: URL) -> Bool {
        url.lastPathComponent.wholeMatch(of: #/strava_\d{8}_\d{6}_\d+\.csv/#) != nil
    }

    /// The identifier its entity gets: `strava-<activity id>`.
    static func entityID(_ url: URL) -> String {
        "strava-" + (url.deletingPathExtension().lastPathComponent.split(separator: "_").last.map(String.init) ?? "track")
    }

    static func isEntity(_ id: String) -> Bool { id.hasPrefix("strava-") }

    static func read(_ url: URL) throws -> [NSDictionary] {
        let text = try String(contentsOf: url, encoding: .utf8)
        let id = entityID(url)
        var name = "Strava"
        var messages: [NSDictionary] = []
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#") {
                name = line.dropFirst().trimmingCharacters(in: .whitespaces)
                continue
            }
            let fields = line.split(separator: ",")
            guard fields.count >= 3, let t = Double(fields[0]), let lat = Double(fields[1]), let lon = Double(fields[2]) else { continue }
            let message = NSMutableDictionary()
            message["timestamp"] = t
            message["icao24"] = id
            message["latitude"] = lat
            message["longitude"] = lon
            message["callsign"] = name
            // Drawn as a ground vehicle.
            message["df"] = "18"
            messages.append(message)
        }
        return messages
    }
}
