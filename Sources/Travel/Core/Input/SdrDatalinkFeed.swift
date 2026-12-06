import Datalink
import Foundation

/// VHF ACARS and VDL2 received on a local SDR, decoded by datalink's
/// library (Rust, through UniFFI): no Redis, no CLI. Each message is the
/// JSON line the `datalink` CLI writes, ingested like any other and appended
/// to the day's recording (`~/Documents/data/travel/vdl2/<year>/<yyyyMMdd>_sdr.jsonl`).
///
/// The device's sample rate is the first of the rates given that takes
/// every channel chosen (else the one taking most), and that the device
/// accepts.
final class SdrDatalinkFeed: LiveFeeding, @unchecked Sendable {
    /// What the device was opened with.
    struct Tuning: Sendable, Equatable {
        var sampleRate: UInt32
        var centerHz: UInt32
        var channels: Int
        /// The region's channels outside the band.
        var leftOut: Int
    }

    private let name: String
    private let uri: String
    private let rates: [UInt32]
    private let channels: [DatalinkChannel]
    private let gain: DatalinkGain
    private let queue = DispatchQueue(label: "travel.sdr-datalink")
    private let onStatus: @Sendable (LiveFeed.Status) -> Void
    private let onBatch: @Sendable ([Series]) -> Void
    private let onTuned: @Sendable (Tuning) -> Void
    private let onMessages: @Sendable (Int) -> Void
    /// The band's spectrum (centre MHz, rate, power dB), while asked for.
    var onSpectrum: (@Sendable (Double, UInt32, [Float]) -> Void)?

    // Touched only on `queue`.
    private var stopped = false
    private var receiver: DatalinkReceiver?
    private let builder = Builder()
    private var timer: DispatchSourceTimer?
    private var recording: (day: String, handle: FileHandle)?
    private var messages = 0
    private var reported = 0
    /// Lines per second asked for (a waterfall shown), kept across opening.
    private var spectrum: Bool = false

    /// `rates`: the device's, in order of preference.
    init(
        name: String, uri: String, rates: [UInt32], channels: [DatalinkChannel], gain: DatalinkGain,
        onStatus: @escaping @Sendable (LiveFeed.Status) -> Void,
        onBatch: @escaping @Sendable ([Series]) -> Void,
        onTuned: @escaping @Sendable (Tuning) -> Void,
        onMessages: @escaping @Sendable (Int) -> Void
    ) {
        self.name = name
        self.uri = uri
        self.rates = rates
        self.channels = channels
        self.gain = gain
        self.onStatus = onStatus
        self.onBatch = onBatch
        self.onTuned = onTuned
        self.onMessages = onMessages
    }

    func start() {
        queue.async { [self] in
            onStatus(.connecting)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
            timer.setEventHandler { [weak self] in self?.flush() }
            timer.resume()
            self.timer = timer
            open()
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            timer?.cancel()
            timer = nil
            let receiver = self.receiver
            self.receiver = nil
            try? recording?.handle.close()
            recording = nil
            // Waits for its thread: not on the queue its listener calls.
            if let receiver { DispatchQueue.global().async { receiver.stop() } }
        }
    }

    /// The rates whose plan takes every channel first, then the others.
    private func open() {
        let plans = rates.map { (rate: $0, plan: datalinkPlanChannels(channels: channels, sampleRate: $0)) }
        let ordered = plans.filter { $0.plan.leftOut.isEmpty }
            + plans.filter { !$0.plan.leftOut.isEmpty }.sorted { $0.plan.channels.count > $1.plan.channels.count }
        var failure = "no sample rate accepted"
        for (rate, plan) in ordered where !plan.channels.isEmpty {
            let settings = DatalinkSettings(device: uri, sampleRate: rate, centerHz: plan.centerHz,
                                            channels: plan.channels, name: name)
            do {
                let receiver = try DatalinkReceiver.start(settings: settings, listener: Listener(feed: self))
                if gain != .auto { try? receiver.setGain(gain: gain) }
                if spectrum { try? receiver.startSpectrum(size: 1024, linesPerSecond: 10) }
                self.receiver = receiver
                onTuned(Tuning(sampleRate: rate, centerHz: plan.centerHz, channels: plan.channels.count,
                               leftOut: plan.leftOut.count))
                onStatus(.connected)
                return
            } catch {
                failure = "\(error)"
            }
        }
        onStatus(.failed(failure))
    }

    /// The band's spectrum through `onSpectrum`, for a waterfall shown.
    func showSpectrum(_ shown: Bool) {
        queue.async { [self] in
            spectrum = shown
            guard let receiver else { return }
            DispatchQueue.global().async {
                if shown { try? receiver.startSpectrum(size: 1024, linesPerSecond: 10) } else { try? receiver.stopSpectrum() }
            }
        }
    }

    /// Applied without interrupting the samples.
    func setGain(_ gain: DatalinkGain) {
        queue.async { [self] in
            guard let receiver else { return }
            DispatchQueue.global().async { try? receiver.setGain(gain: gain) }
        }
    }

    private func flush() {
        let batch = builder.take()
        if !batch.isEmpty { onBatch(batch) }
        if messages != reported {
            reported = messages
            onMessages(messages)
        }
    }

    fileprivate func message(_ json: String) {
        queue.async { [self] in
            guard !stopped else { return }
            messages += 1
            var bytes = Array(json.utf8)
            bytes.withUnsafeBytes { builder.ingest(line: $0) }
            bytes.append(0x0A)
            record(Data(bytes))
        }
    }

    fileprivate func ended(_ error: String?) {
        queue.async { [self] in
            guard !stopped else { return }
            if let error { onStatus(.failed(error)) }
        }
    }

    /// Appends to the day's file (UTC), opened again when the day changes.
    private func record(_ line: Data) {
        let day = Self.dayFormat.string(from: Date())
        if recording?.day != day {
            try? recording?.handle.close()
            recording = nil
            let folder = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Documents/data/travel/vdl2/\(day.prefix(4))")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("\(day)_sdr.jsonl")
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

    private static let dayFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMdd"
        return format
    }()

    /// Called from the receiver's thread.
    private final class Listener: DatalinkListener, @unchecked Sendable {
        weak var feed: SdrDatalinkFeed?
        private var lastError: String?

        init(feed: SdrDatalinkFeed) { self.feed = feed }

        func onMessage(json: String) { feed?.message(json) }
        func onError(message: String) { lastError = message }
        func onSpectrum(centerMhz: Double, sampleRate: UInt32, powerDb: [Float]) {
            feed?.onSpectrum?(centerMhz, sampleRate, powerDb)
        }
        func onStopped() { feed?.ended(lastError ?? "the receiver stopped (unplugged?)") }
    }
}
