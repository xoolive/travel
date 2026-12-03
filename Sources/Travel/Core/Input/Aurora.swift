import Foundation

/// Probability of aurora on a 1° grid, from NOAA SWPC's OVATION model: a
/// nowcast valid at `forecast`, about 30–90 minutes after `observation`.
struct AuroraGrid: Sendable, Equatable {
    var observation: Double
    var forecast: Double
    /// Percent, by `(latitude + 90) * 360 + longitude`, longitude 0…359.
    var values: [UInt8]

    static let longitudes = 360
    static let latitudes = 181

    func value(latitude: Int, longitude: Int) -> UInt8 {
        values[(latitude + 90) * Self.longitudes + ((longitude % 360) + 360) % 360]
    }

    /// At the nearest grid point.
    func value(at position: LatLon) -> Int {
        Int(value(latitude: Int(position.latitude.rounded()), longitude: Int(position.longitude.rounded())))
    }

    /// The highest probability within `radius` metres (an aurora about
    /// 100 km up is seen that far from cruise level), and its bearing.
    func strongest(around position: LatLon, radius: Double = 500_000) -> (value: Int, bearing: Double)? {
        var best: (value: Int, bearing: Double)?
        for distance in stride(from: 100_000.0, through: radius, by: 100_000) {
            for bearing in stride(from: 0.0, to: 360, by: 15) {
                let point = Geo.destination(position, bearing: bearing, distance: distance)
                let v = value(at: point)
                if v > (best?.value ?? 0) { best = (v, bearing) }
            }
        }
        return best
    }
}

/// Fetches the OVATION aurora forecast and keeps every version it gets, so
/// that a replay shows the forecast of its time. Also keeps the 3-day Kp
/// forecast, not displayed yet.
///
/// Files: `ovation_<observation>_<forecast>.json` (times as 20261120T1948Z)
/// and `kp_forecast_<fetch time>.json`, in `TRAVEL_AURORA_DIR` or `~/Documents/data/travel/aurora`.
enum Aurora {
    static let ovation = URL(string: "https://services.swpc.noaa.gov/json/ovation_aurora_latest.json")!
    static let kp = URL(string: "https://services.swpc.noaa.gov/products/noaa-planetary-k-index-forecast.json")!
    /// A saved forecast is shown within this time of its validity.
    static let validity = 3600.0

    static var directory: URL {
        if let path = ProcessInfo.processInfo.environment["TRAVEL_AURORA_DIR"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/data/travel/aurora")
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmm'Z'"
        return formatter
    }()

    private static let iso = ISO8601DateFormatter()

    /// Reads one OVATION file.
    static func parse(_ data: Data) -> AuroraGrid? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let observation = (root["Observation Time"] as? String).flatMap(iso.date(from:)),
              let forecast = (root["Forecast Time"] as? String).flatMap(iso.date(from:)),
              let coordinates = root["coordinates"] as? [[NSNumber]]
        else { return nil }
        var values = [UInt8](repeating: 0, count: AuroraGrid.longitudes * AuroraGrid.latitudes)
        for point in coordinates where point.count >= 3 {
            let longitude = point[0].intValue, latitude = point[1].intValue
            guard (0..<360).contains(longitude), (-90...90).contains(latitude) else { continue }
            values[(latitude + 90) * AuroraGrid.longitudes + longitude] = UInt8(clamping: point[2].intValue)
        }
        return AuroraGrid(
            observation: observation.timeIntervalSince1970,
            forecast: forecast.timeIntervalSince1970,
            values: values
        )
    }

    /// Downloads the latest forecast and keeps a copy (once per version);
    /// the Kp forecast too. Returns whether a new version was saved.
    @discardableResult
    static func fetch() async -> Bool {
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var saved = false
        if let (data, _) = try? await URLSession.shared.data(from: ovation), let grid = parse(data) {
            let name = "ovation_\(stamp.string(from: Date(timeIntervalSince1970: grid.observation)))"
                + "_\(stamp.string(from: Date(timeIntervalSince1970: grid.forecast))).json"
            let url = directory.appendingPathComponent(name)
            if !manager.fileExists(atPath: url.path) {
                saved = (try? data.write(to: url, options: .atomic)) != nil
            }
        }
        // Updated a few times a day: one copy per hour is plenty.
        let hour = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 3600).rounded(.down) * 3600)
        let kpURL = directory.appendingPathComponent("kp_forecast_\(stamp.string(from: hour)).json")
        if !manager.fileExists(atPath: kpURL.path), let (data, _) = try? await URLSession.shared.data(from: kp) {
            try? data.write(to: kpURL, options: .atomic)
        }
        return saved
    }

    /// The saved OVATION files, by forecast time.
    static func saved() -> [(forecast: Double, url: URL)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name -> (Double, URL)? in
            guard name.hasPrefix("ovation_"), name.hasSuffix(".json") else { return nil }
            let parts = name.dropLast(5).split(separator: "_")
            guard parts.count == 3, let forecast = stamp.date(from: String(parts[2])) else { return nil }
            return (forecast.timeIntervalSince1970, directory.appendingPathComponent(name))
        }
        .sorted { $0.0 < $1.0 }
    }

    /// The saved file whose forecast time is nearest `t`, within `validity`.
    static func nearest(_ t: Double, in files: [(forecast: Double, url: URL)]) -> URL? {
        files.min { abs($0.forecast - t) < abs($1.forecast - t) }
            .flatMap { abs($0.forecast - t) <= validity ? $0.url : nil }
    }

    static func load(_ url: URL) -> AuroraGrid? {
        (try? Data(contentsOf: url)).flatMap(parse)
    }
}
