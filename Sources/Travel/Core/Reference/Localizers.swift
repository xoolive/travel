import Foundation

/// The localizer of an ILS (or a LOC alone): its antenna, beyond the far
/// end of the runway, and the course it gives (true), from X-Plane's
/// `earth_nav.dat` (rows 4 and 5).
struct Localizer: Sendable, Equatable, Identifiable {
    var ident: String
    var airport: String
    var runway: String
    var position: LatLon
    /// MHz.
    var frequency: Double
    /// The approach course, degrees true (towards the antenna).
    var course: Double
    /// The landing threshold, when known: the full scale is set there.
    var threshold: LatLon?

    var id: String { "\(ident)@\(airport)/\(runway)" }

    /// Full scale of the course deviation (ICAO Annex 10).
    static let fullScale = 0.155

    /// Half the course sector, degrees: full scale 105 m from the centre
    /// line at the threshold, at most 3°.
    var halfSector: Double {
        guard let threshold else { return 3 }
        let distance = Geo.distance(position, threshold)
        guard distance > 500 else { return 3 }
        return min(atan(105 / distance) * 180 / .pi, 3)
    }

    /// The angle off the centre line of a deviation, degrees, positive
    /// left of it on the approach (the sign of the DDM).
    func angle(ddm: Double) -> Double { halfSector * ddm / Self.fullScale }

    /// The true bearing from the antenna of a point `angle` degrees left
    /// of the centre line on the approach.
    func bearing(angle: Double) -> Double { (course + 180 + angle).truncatingRemainder(dividingBy: 360) }

    /// A row 4 or 5 of earth_nav.dat; the heading field holds the magnetic
    /// course × 360 + the true one (X-Plane 12).
    static func parse(_ line: Substring) -> Localizer? {
        let f = line.split(separator: " ", omittingEmptySubsequences: true)
        guard f.count >= 11, f[0] == "4" || f[0] == "5",
              let lat = Double(f[1]), let lon = Double(f[2]), let frequency = Double(f[4]),
              let heading = Double(f[6]) else { return nil }
        let course = heading >= 360 ? heading.truncatingRemainder(dividingBy: 360) : heading
        return Localizer(ident: String(f[7]), airport: String(f[8]), runway: String(f[10]),
                         position: LatLon(latitude: lat, longitude: lon), frequency: frequency / 100, course: course)
    }

    /// 108.10–111.95 MHz with an odd tenth: a localizer's channel (the
    /// even ones are VORs).
    static func isChannel(_ mhz: Double) -> Bool {
        let tenths = Int((mhz * 10).rounded(.down))
        return mhz >= 108.09 && mhz < 112 && tenths % 2 == 1
    }

    /// Every localizer on a frequency, nearest `near` first.
    static func on(_ mhz: Double, near: LatLon?) -> [Localizer] {
        lock.lock()
        if loaded == nil { loaded = read() }
        let all = (loaded ?? [:]).values.joined().filter { abs($0.frequency - mhz) < 0.006 }
        lock.unlock()
        let sorted = near.map { here in all.sorted { Geo.distance($0.position, here) < Geo.distance($1.position, here) } } ?? Array(all)
        return sorted.map { localizer in
            var localizer = localizer
            localizer.threshold = Runways.byAirport[localizer.airport]?.first { $0.name == localizer.runway }?.position
            return localizer
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: [String: [Localizer]]?

    /// The localizers of an airport, read once from the X-Plane data of
    /// the resolver's settings; thresholds from the runway table.
    static func at(_ airport: String) -> [Localizer] {
        lock.lock()
        defer { lock.unlock() }
        if loaded == nil { loaded = read() }
        return (loaded?[airport] ?? []).map { localizer in
            var localizer = localizer
            localizer.threshold = Runways.byAirport[airport]?.first { $0.name == localizer.runway }?.position
            return localizer
        }
    }

    private static func read() -> [String: [Localizer]] {
        var url = ResolverSettings.current.url(.xplane)
        let plain = url.appendingPathComponent("earth_nav.dat")
        // A folder of archives (xplane11_native_1901.zip,
        // xplane12-native-2613-r1.zip): the latest.
        if url.pathExtension != "zip", !FileManager.default.fileExists(atPath: plain.path),
           let latest = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil))?
               .filter({ $0.pathExtension == "zip" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).last {
            url = latest
        }
        let data = url.pathExtension == "zip" ? Airac.unzip(url, member: "earth_nav.dat") : try? Data(contentsOf: plain)
        guard let data, let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return [:] }
        var result: [String: [Localizer]] = [:]
        // Rows padded with spaces: " 4  59.657944444 …".
        // Lines end in \r\n: one Character in Swift, not "\n".
        for line in text.split(whereSeparator: \.isNewline) {
            let row = line.drop { $0 == " " }
            guard row.hasPrefix("4 ") || row.hasPrefix("5 "), let localizer = parse(row) else { continue }
            result[localizer.airport, default: []].append(localizer)
        }
        return result
    }
}

/// What a frame of a localizer says: its deviation, or only a side.
struct LocalizerReading: Sendable, Equatable {
    enum Side: String, Sendable { case left, right, onCourse, unknown }

    /// The end of its window (Unix seconds).
    var time: Double
    /// Seconds.
    var window: Double = 1
    var ddm: Double
    var side: Side
    var valid: Bool
    /// Without the carrier (a WAV): side and centre line sure, scale not.
    var estimated: Bool = false
    /// Spread of the DDM over the frame (DDM units).
    var ddmSpread: Double?
}

extension LocalizerReading {
    /// A line voracious writes for a localizer (`IlsFrame`); nil for
    /// anything else.
    init?(json: [String: Any]) {
        guard let time = json["timestamp"] as? Double, let ddm = json["ddm"] as? Double else { return nil }
        let side: Side = switch json["side"] as? String {
        case "Left": .left
        case "Right": .right
        case "OnCourse": .onCourse
        default: .unknown
        }
        let quality = json["signal_quality"] as? [String: Any]
        self.init(time: time, window: 1, ddm: ddm, side: side, valid: json["valid"] as? Bool ?? true,
                  estimated: json["ddm_estimated"] as? Bool ?? false, ddmSpread: quality?["ddm_std"] as? Double)
    }

    /// A file of such lines: the frequency and the frames; nil when it
    /// is not one (its first line tells).
    static func read(_ url: URL) -> (frequency: Double, readings: [LocalizerReading])? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var frequency: Double?
        var readings: [LocalizerReading] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let reading = LocalizerReading(json: json) else {
                if readings.isEmpty { return nil } else { continue }
            }
            frequency = frequency ?? json["frequency_mhz"] as? Double
            readings.append(reading)
        }
        guard let frequency, !readings.isEmpty else { return nil }
        return (frequency, readings.sorted { $0.time < $1.time })
    }
}

extension Array where Element == LocalizerReading {
    /// The frame covering `time` (its window, half a second more); the
    /// latest without a time (live).
    func reading(at time: Double?) -> LocalizerReading? {
        guard let time else { return last }
        return last { $0.time - $0.window - 0.25 <= time && time <= $0.time + 0.5 }
    }
}

/// A reading turned into what the map draws from the antenna.
struct LocalizerCone: Equatable, Identifiable {
    enum Shape: Equatable {
        /// Inside the course sector: a direction and its width (bearings, degrees).
        case cone(bearing: Double, halfWidth: Double, estimated: Bool, spreadKnown: Bool)
        /// Beyond full scale: the side only, from the sector's edge to 35°.
        case side(from: Double, to: Double)
    }

    var localizer: Localizer
    var shape: Shape?
    /// Metres.
    var length: Double

    var id: String { localizer.id }

    /// Beyond 35° of the centre line, a localizer is not to be received.
    static let coverage = 35.0

    init(_ localizer: Localizer, reading: LocalizerReading?, length: Double = 18_520) {
        self.localizer = localizer
        self.length = length
        guard let reading, reading.valid, reading.side != .unknown else {
            shape = nil
            return
        }
        let a = localizer.halfSector
        if abs(reading.ddm) <= Localizer.fullScale {
            let angle = localizer.angle(ddm: reading.ddm)
            let spread = reading.ddmSpread.map { localizer.angle(ddm: $0) }
            let halfWidth = min(max(spread ?? a / 4, 0.1), a)
            shape = .cone(bearing: localizer.bearing(angle: angle), halfWidth: halfWidth,
                          estimated: reading.estimated, spreadKnown: spread != nil)
        } else {
            let left = reading.ddm > 0
            let near = localizer.bearing(angle: left ? a : -a)
            let far = localizer.bearing(angle: left ? Self.coverage : -Self.coverage)
            shape = .side(from: near, to: far)
        }
    }
}
