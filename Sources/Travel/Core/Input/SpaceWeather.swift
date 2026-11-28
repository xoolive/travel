import Foundation

/// Geomagnetic activity and its driver, for the aurora layer: the planetary
/// Kp index (3-hour values, observed and forecast, and the 1-minute
/// estimate) and the solar wind measured at L1 (Bz, speed), from NOAA SWPC.
struct SpaceWeather: Sendable, Equatable {
    struct KpBlock: Sendable, Equatable {
        enum Kind: String, Sendable { case observed, estimated, predicted }
        /// Start of the 3-hour block.
        var t: Double
        var kp: Double
        var kind: Kind
    }

    var kp3h: [KpBlock] = []
    /// Estimated Kp, every minute.
    var kp1m: [Sample] = []
    /// Interplanetary magnetic field, north-south component (GSM), nT:
    /// southward (negative) drives aurora.
    var bz: [Sample] = []
    /// Solar wind speed, km/s.
    var speed: [Sample] = []

    /// The Kp value at `t`: the 1-minute estimate when recent, else the
    /// 3-hour block.
    func kp(at t: Double) -> Double? {
        if let last = kp1m.last(where: { $0.t <= t }), t - last.t < 600 { return last.v }
        return kp3h.last(where: { $0.t <= t && t < $0.t + 10_800 })?.kp
    }

    /// Latest value at or before `t`, within `within` seconds.
    static func latest(_ samples: [Sample], at t: Double, within: Double = 900) -> Double? {
        guard let last = samples.last(where: { $0.t <= t }), t - last.t <= within else { return nil }
        return last.v
    }
}

extension SpaceWeather {
    static let kp1mURL = URL(string: "https://services.swpc.noaa.gov/json/planetary_k_index_1m.json")!
    static let magURL = URL(string: "https://services.swpc.noaa.gov/json/rtsw/rtsw_mag_1m.json")!
    static let windURL = URL(string: "https://services.swpc.noaa.gov/json/rtsw/rtsw_wind_1m.json")!

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd"
        return formatter
    }()

    /// SWPC times: "2026-11-21T02:20:00", UTC without a zone.
    private static let tag: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }()

    /// Downloads the 1-minute Kp, and the solar wind when `solarWind`, and
    /// appends the new minutes to daily files in `Aurora.directory`:
    /// `kp1m_<day>.jsonl` and `solarwind_<day>.jsonl` (the SWPC files are
    /// large and cover a day or less; these keep what is useful).
    static func fetch(solarWind: Bool) async {
        if let rows = await rows(kp1mURL) {
            append("kp1m", rows.compactMap { row in
                guard let t = time(row), let kp = row["estimated_kp"] as? Double else { return nil }
                return (t, ["kp": kp])
            })
        }
        guard solarWind else { return }
        var merged: [Double: [String: Double]] = [:]
        // Several spacecraft report; `active` marks the one in use.
        if let rows = await rows(magURL) {
            for row in rows where row["active"] as? Bool == true {
                guard let t = time(row) else { continue }
                if let bz = row["bz_gsm"] as? Double { merged[t, default: [:]]["bz"] = bz }
                if let bt = row["bt"] as? Double { merged[t, default: [:]]["bt"] = bt }
            }
        }
        if let rows = await rows(windURL) {
            for row in rows where row["active"] as? Bool == true {
                guard let t = time(row) else { continue }
                if let speed = row["proton_speed"] as? Double { merged[t, default: [:]]["speed"] = speed }
                if let density = row["proton_density"] as? Double { merged[t, default: [:]]["density"] = density }
            }
        }
        append("solarwind", merged.map { ($0.key, $0.value) })
    }

    /// The Kp forecast saved last, and the daily files of `t`'s day and the
    /// day before.
    static func load(around t: Double) -> SpaceWeather {
        var weather = SpaceWeather()
        let directory = Aurora.directory
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        if let latest = names.last(where: { $0.hasPrefix("kp_forecast_") }),
           let data = try? Data(contentsOf: directory.appendingPathComponent(latest)),
           let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            weather.kp3h = rows.compactMap { row in
                guard let time = (row["time_tag"] as? String).flatMap(tag.date(from:)),
                      let kp = (row["kp"] as? NSNumber)?.doubleValue else { return nil }
                let kind = (row["observed"] as? String).flatMap(KpBlock.Kind.init) ?? .predicted
                return KpBlock(t: time.timeIntervalSince1970, kp: kp, kind: kind)
            }
        }
        for offset in [-86_400.0, 0] {
            let stamp = day.string(from: Date(timeIntervalSince1970: t + offset))
            for (t, values) in readDaily("kp1m", stamp) {
                if let kp = values["kp"] { weather.kp1m.append(Sample(t: t, v: kp)) }
            }
            for (t, values) in readDaily("solarwind", stamp) {
                if let bz = values["bz"] { weather.bz.append(Sample(t: t, v: bz)) }
                if let speed = values["speed"] { weather.speed.append(Sample(t: t, v: speed)) }
            }
        }
        return weather
    }

    private static func rows(_ url: URL) async -> [[String: Any]]? {
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    }

    private static func time(_ row: [String: Any]) -> Double? {
        (row["time_tag"] as? String).flatMap(tag.date(from:))?.timeIntervalSince1970
    }

    private static func url(_ kind: String, _ stamp: String) -> URL {
        Aurora.directory.appendingPathComponent("\(kind)_\(stamp).jsonl")
    }

    /// Rows of one daily file, by time.
    private static func readDaily(_ kind: String, _ stamp: String) -> [(Double, [String: Double])] {
        guard let text = try? String(contentsOf: url(kind, stamp), encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Double],
                  let t = row["t"] else { return nil }
            return (t, row)
        }
        .sorted { $0.0 < $1.0 }
    }

    /// Adds the rows not in their daily file yet, in time order.
    private static func append(_ kind: String, _ rows: [(Double, [String: Double])]) {
        try? FileManager.default.createDirectory(at: Aurora.directory, withIntermediateDirectories: true)
        let byDay = Dictionary(grouping: rows) { day.string(from: Date(timeIntervalSince1970: $0.0)) }
        for (stamp, rows) in byDay {
            let known = Set(readDaily(kind, stamp).map(\.0))
            let new = rows.filter { !known.contains($0.0) }.sorted { $0.0 < $1.0 }
            guard !new.isEmpty else { continue }
            var text = ""
            for (t, values) in new {
                var row = values
                row["t"] = t
                if let data = try? JSONSerialization.data(withJSONObject: row, options: .sortedKeys) {
                    text += String(decoding: data, as: UTF8.self) + "\n"
                }
            }
            let file = url(kind, stamp)
            if let handle = try? FileHandle(forWritingTo: file) {
                handle.seekToEndOfFile()
                handle.write(Data(text.utf8))
                try? handle.close()
            } else {
                try? Data(text.utf8).write(to: file, options: .atomic)
            }
        }
    }
}

extension Aurora {
    /// North geomagnetic pole of a centred dipole (IGRF, 2025).
    static let magneticPole = LatLon(latitude: 80.8, longitude: -72.6)

    /// Geomagnetic (centred dipole) latitude.
    static func magneticLatitude(_ p: LatLon) -> Double {
        let rad = Double.pi / 180
        let a = p.latitude * rad, b = magneticPole.latitude * rad
        let dl = (p.longitude - magneticPole.longitude) * rad
        return asin(sin(a) * sin(b) + cos(a) * cos(b) * cos(dl)) / rad
    }

    /// Approximate magnetic latitude of the oval's equatorward edge on the
    /// night side for a given Kp (NOAA: 66.5° at Kp 0, 48° at Kp 9).
    static func ovalEdge(kp: Double) -> Double {
        66.5 - 2.04 * kp
    }
}
