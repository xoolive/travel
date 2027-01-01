import Foundation

/// A live feed owning an SDR (datalink, 1030 MHz uplink): its gain changed
/// without stopping, the band's spectrum while a waterfall is shown.
protocol SdrFeeding: LiveFeeding {
    func setGain(_ gain: SdrGain)
    func showSpectrum(_ shown: Bool)
    /// The band's spectrum (centre MHz, rate, power dB), while asked for.
    var onSpectrum: (@Sendable (Double, UInt32, [Float]) -> Void)? { get set }
}

/// What a device was opened with.
struct SdrTuning: Sendable, Equatable {
    var sampleRate: UInt32
    var centerHz: UInt32
    var channels: Int
    /// The region's channels outside the band.
    var leftOut: Int
}

/// The day's recording of a feed (UTC): JSON lines appended to
/// `~/Documents/data/travel/<folder>/<year>/<yyyyMMdd>_sdr.jsonl`, opened
/// again when the day changes. Not thread-safe: used on its feed's queue.
final class DayRecorder {
    private let folder: String
    private let suffix: String
    private var recording: (day: String, handle: FileHandle)?

    init(folder: String, suffix: String = "sdr") {
        self.folder = folder
        self.suffix = suffix
    }

    /// The file of the day `date` falls in (UTC).
    static func url(folder: String, suffix: String = "sdr", date: Date = Date()) -> URL {
        let day = dayFormat.string(from: date)
        return History.folder.appendingPathComponent("\(folder)/\(day.prefix(4))/\(day)_\(suffix).jsonl")
    }

    func append(_ line: Data) {
        let now = Date()
        let day = Self.dayFormat.string(from: now)
        if recording?.day != day {
            close()
            let url = Self.url(folder: folder, suffix: suffix, date: now)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                recording = (day, handle)
            }
        }
        try? recording?.handle.write(contentsOf: line)
    }

    func close() {
        try? recording?.handle.close()
        recording = nil
    }

    private static let dayFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMdd"
        return format
    }()
}

/// Delays before opening a failed device again: 1 s, 2 s, 4 s… up to 30 s,
/// as jet1090 and Radio do; back to 1 s once it has worked a while.
struct Backoff {
    private var delay = 1.0
    /// Working this long resets the delays.
    static let settle = 10.0

    mutating func next() -> Double {
        defer { delay = min(delay * 2, 30) }
        return delay
    }

    mutating func reset() { delay = 1 }
}
