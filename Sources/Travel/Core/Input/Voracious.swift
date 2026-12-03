import Foundation

/// VOR observations decoded by voracious (desperado), one JSON object per
/// line: `{"timestamp", "radial_deg", "frequency_mhz", "signal_quality":
/// {"snr_30hz_db", "snr_9960hz_db", "lock_quality", "radial_variance", …},
/// "ident"}`, one line per radial window (3 s by default).
struct VorSession: Identifiable, Sendable {
    struct Observation: Sendable, Identifiable {
        var time: Double
        /// Magnetic radial, degrees.
        var radial: Double
        var snr30: Double?
        var snr9960: Double?
        var lock: Double?
        var variance: Double?
        var ident: String?
        /// Far from its neighbours: left out of the session's median and
        /// spread, not of the window's quality (it needs the next windows,
        /// which a live reception does not have).
        var outlier = false
        var id: Double { time }

        enum Quality: Int, Sendable, Comparable {
            case poor, fair, good
            static func < (a: Quality, b: Quality) -> Bool { a.rawValue < b.rawValue }
        }

        /// This window's reading, from the window alone (real time): the
        /// worst of its SNRs and phase lock against `Voracious.ranges`.
        var quality: Quality {
            let levels = [(snr30, Voracious.ranges.snr30), (snr9960, Voracious.ranges.snr9960), (lock, Voracious.ranges.lock)]
                .compactMap { value, range in value.map { $0 >= range.good ? Quality.good : $0 >= range.fair ? .fair : .poor } }
            return levels.min() ?? .fair
        }
    }

    let id: String
    let url: URL
    var frequency: Double?
    var observations: [Observation]
    /// The identifier decoded most often.
    var ident: String?
    var navaid: Navaid?
    /// Identifier and frequency both match the station.
    var confirmed = false

    var valid: [Observation] { observations.filter { !$0.outlier } }

    /// Circular median of the valid radials and their robust spread
    /// (1.4826 × median absolute deviation), degrees.
    var radial: (median: Double, spread: Double)? {
        let radials = valid.map(\.radial)
        guard let median = Self.circularMedian(radials) else { return nil }
        let deviations = radials.map { abs(Self.wrap180($0 - median)) }
        return (median, 1.4826 * (Self.median(deviations) ?? 0))
    }

    /// The radial being shown at `time`: the last one decoded, kept until
    /// the next for up to `Voracious.hold`, then none.
    func current(at time: Double) -> Observation? {
        guard let last = observations.last(where: { $0.time <= time }), time - last.time < Voracious.hold else { return nil }
        return last
    }

    var start: Double? { observations.first?.time }
    var end: Double? { observations.last?.time }

    static func wrap180(_ angle: Double) -> Double {
        var a = angle.truncatingRemainder(dividingBy: 360)
        if a > 180 { a -= 360 }
        if a <= -180 { a += 360 }
        return a
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let n = sorted.count
        return n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    }

    /// The angle minimising the summed angular distance, among the values.
    static func circularMedian(_ angles: [Double]) -> Double? {
        angles.min { a, b in
            angles.reduce(0) { $0 + abs(wrap180($1 - a)) } < angles.reduce(0) { $0 + abs(wrap180($1 - b)) }
        }
    }
}

enum Voracious {
    /// A radial further than this from the median of its neighbours is an outlier.
    static let outlierDegrees = 5.0
    /// Neighbours on each side for that median.
    static let neighbours = 3
    /// voracious' radial window, seconds: an observation's timestamp ends it.
    static let window = 3.0
    /// Fair and good from, per metric, after voracious' readme: SNR 30 Hz
    /// good from 10 dB, 9960 Hz from 6 dB, phase lock near 1; bad near 0.
    static let ranges = (
        snr30: (fair: 3.0, good: 10.0),
        snr9960: (fair: 2.0, good: 6.0),
        lock: (fair: 0.2, good: 0.5)
    )

    /// How long a decoded radial stays shown during a replay, seconds.
    static let hold = 10.0

    /// The first line has a radial: voracious, not jet1090.
    static func isOutput(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "jsonl" || url.lastPathComponent.lowercased().hasSuffix(".json"),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
        return head.contains("\"radial_deg\"")
    }

    static func read(_ url: URL) throws -> VorSession {
        let text = try String(contentsOf: url, encoding: .utf8)
        var observations: [VorSession.Observation] = []
        var frequencies: [Double: Int] = [:]
        var idents: [String: Int] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let time = (object["timestamp"] as? NSNumber)?.doubleValue,
                  let radial = (object["radial_deg"] as? NSNumber)?.doubleValue else { continue }
            let quality = object["signal_quality"] as? [String: Any] ?? [:]
            if let f = (object["frequency_mhz"] as? NSNumber)?.doubleValue { frequencies[f, default: 0] += 1 }
            let ident = (object["ident"] as? String).flatMap { $0.isEmpty ? nil : $0.uppercased() }
            if let ident { idents[ident, default: 0] += 1 }
            observations.append(VorSession.Observation(
                time: time, radial: radial,
                snr30: number(quality["snr_30hz_db"]), snr9960: number(quality["snr_9960hz_db"]),
                lock: number(quality["lock_quality"]), variance: number(quality["radial_variance"]),
                ident: ident
            ))
        }
        observations.sort { $0.time < $1.time }
        flagOutliers(&observations)
        return VorSession(
            id: url.path, url: url,
            frequency: frequencies.max { $0.value < $1.value }?.key,
            observations: observations,
            ident: idents.max { $0.value < $1.value }?.key
        )
    }

    /// Finds the station, a VOR at the time of the recording (one withdrawn
    /// since is accepted): the decoded identifier and the frequency (unique
    /// within thousands of kilometres), confirmed. Else, not confirmed, the
    /// station on that frequency named in the file (`…_ARL.jsonl`,
    /// `…_BIG-115.1M…`), else the one nearest the stations of other
    /// sessions (`places`: the same evening's recordings), else nearest `near`.
    static func identify(_ session: inout VorSession, places: [LatLon] = [], near: LatLon?) {
        if let ident = session.ident, let navaid = Navaids.find(ident: ident, frequency: session.frequency, near: places.first ?? near, at: session.start) {
            session.navaid = navaid
            session.confirmed = true
            return
        }
        guard let frequency = session.frequency else { return }
        let candidates = Navaids.all().filter { navaid in
            navaid.hadVOR(at: session.start) && navaid.frequency.map { abs($0 - frequency) < 0.026 } ?? false
        }
        let words = Set(session.url.deletingPathExtension().lastPathComponent.uppercased()
            .split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let named = candidates.filter { words.contains($0.ident) }
        let pool = named.isEmpty ? candidates : named
        let anchors = places.isEmpty ? (near.map { [$0] } ?? []) : places
        func distance(_ navaid: Navaid) -> Double { anchors.map { Geo.distance(navaid.position, $0) }.min() ?? 0 }
        session.navaid = anchors.isEmpty && named.count != 1 ? nil : pool.min { distance($0) < distance($1) }
    }

    /// Numbers come as numbers or as text ("1.71e-1", "<1.82e-7").
    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        guard let text = value as? String else { return nil }
        return Double(text.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")))
    }

    private static func flagOutliers(_ observations: inout [VorSession.Observation]) {
        let radials = observations.map(\.radial)
        for k in observations.indices {
            let window = radials[max(0, k - neighbours)...min(radials.count - 1, k + neighbours)]
            guard window.count >= 3, let median = VorSession.circularMedian(Array(window)) else { continue }
            observations[k].outlier = abs(VorSession.wrap180(radials[k] - median)) > outlierDegrees
        }
    }
}
