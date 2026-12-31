import Foundation
import Uplink1030

extension SdrGain {
    var uplink: UplinkGain {
        switch self {
        case .auto: .auto
        case let .manual(db): .manual(db: db)
        case let .stages(lna, mixer, vga): .stages(lna: lna, mixer: mixer, vga: vga)
        }
    }
}

/// 1030 MHz interrogations (radars, ACAS) received on a local SDR, decoded
/// by uplink1030's library (Rust, through UniFFI): no Redis, no CLI. Each
/// is the JSON line the `uplink1030` CLI writes, ingested like any other and
/// appended to the day's recording
/// (`~/Documents/data/travel/uplink1030/<year>/<yyyyMMdd>_sdr.jsonl`).
///
/// The decoder needs 8 MS/s at least: an Airspy at 10 MS/s (the Mini too,
/// though it lists 3 and 6 MS/s only), centred on 1030 MHz.
final class SdrUplinkFeed: SdrFeeding, @unchecked Sendable {
    static let sampleRate: UInt32 = 10_000_000

    private let name: String
    private let uri: String
    private let gain: SdrGain
    private var biasTee: Bool
    private let queue = DispatchQueue(label: "travel.sdr-uplink")
    private let onStatus: @Sendable (LiveFeed.Status) -> Void
    private let onBatch: @Sendable ([Series]) -> Void
    private let onTuned: @Sendable (SdrTuning) -> Void
    private let onMessages: @Sendable (Int) -> Void
    /// How the reception goes, about once a second.
    var onReception: (@Sendable (UplinkReception) -> Void)?
    var onSpectrum: (@Sendable (Double, UInt32, [Float]) -> Void)?

    // Touched only on `queue`.
    private var stopped = false
    private var receiver: UplinkReceiver?
    private let builder = Builder()
    private var timer: DispatchSourceTimer?
    private let recorder = DayRecorder(folder: "uplink1030")
    private var messages = 0
    private var reported = 0
    private var spectrum = false
    private var publisher: RedisPublisher?
    private var backoff = Backoff()

    init(
        name: String, uri: String, gain: SdrGain, biasTee: Bool,
        onStatus: @escaping @Sendable (LiveFeed.Status) -> Void,
        onBatch: @escaping @Sendable ([Series]) -> Void,
        onTuned: @escaping @Sendable (SdrTuning) -> Void,
        onMessages: @escaping @Sendable (Int) -> Void
    ) {
        self.name = name
        self.uri = uri
        self.gain = gain
        self.biasTee = biasTee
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
            publisher?.stop()
            publisher = nil
            timer?.cancel()
            timer = nil
            let receiver = self.receiver
            self.receiver = nil
            recorder.close()
            // Waits for its thread: not on the queue its listener calls.
            if let receiver { DispatchQueue.global().async { receiver.stop() } }
        }
    }

    private func open() {
        let center = uplinkFrequency()
        // The switch's state in the URI: a reopened device keeps it.
        let uri = biasTee == uriBiasTee ? self.uri : Self.with(biasTee, self.uri)
        let settings = UplinkSettings(device: uri, sampleRate: Self.sampleRate, centerHz: center)
        do {
            let receiver = try UplinkReceiver.start(settings: settings, listener: Listener(feed: self))
            if gain != .auto { try? receiver.setGain(gain: gain.uplink) }
            if spectrum { try? receiver.startSpectrum(size: 1024, linesPerSecond: 10) }
            self.receiver = receiver
            onTuned(SdrTuning(sampleRate: Self.sampleRate, centerHz: center, channels: 1, leftOut: 0))
            onStatus(.connected)
            settle(receiver)
        } catch {
            retry("\(error)")
        }
    }

    /// The device failed (unplugged, claimed, a transfer interrupted):
    /// opened again later, until it works or the feed is stopped.
    private func retry(_ message: String) {
        let delay = backoff.next()
        onStatus(.failed("\(message) · trying again in \(Int(delay)) s"))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped, self.receiver == nil else { return }
            self.onStatus(.connecting)
            self.open()
        }
    }

    /// Working a while: the next failure is retried after 1 s again.
    private func settle(_ opened: AnyObject) {
        queue.asyncAfter(deadline: .now() + Backoff.settle) { [weak self] in
            guard let self, self.receiver === opened else { return }
            self.backoff.reset()
        }
    }

    /// Each interrogation also published on this Redis server (host:port),
    /// on `uplink1030` as the CLI does; nil: not published.
    func publish(to address: String?) {
        queue.async { [self] in
            guard publisher?.address != address, !stopped else { return }
            publisher?.stop()
            publisher = address.map { RedisPublisher(address: $0, channel: "uplink1030") }
        }
    }

    func showSpectrum(_ shown: Bool) {
        queue.async { [self] in
            spectrum = shown
            guard let receiver else { return }
            DispatchQueue.global().async {
                if shown { try? receiver.startSpectrum(size: 1024, linesPerSecond: 10) } else { try? receiver.stopSpectrum() }
            }
        }
    }

    /// Whether the URI it was given asks for the bias tee.
    private var uriBiasTee: Bool { uri.contains("bias_tee=1") }

    /// The URI with `bias_tee` set to this.
    static func with(_ on: Bool, _ uri: String) -> String {
        var components = URLComponents(string: uri)
        var items = (components?.queryItems ?? []).filter { $0.name != "bias_tee" }
        items.append(URLQueryItem(name: "bias_tee", value: on ? "1" : "0"))
        components?.queryItems = items
        return components?.string ?? uri
    }

    /// Power on the antenna connector, switched while receiving; kept when
    /// the device is opened again.
    func setBiasTee(_ on: Bool, failed: @escaping @Sendable (String) -> Void) {
        queue.async { [self] in
            biasTee = on
            guard let receiver else { return }
            DispatchQueue.global().async {
                do { try receiver.setBiasTee(on: on) } catch { failed("\(error)") }
            }
        }
    }

    func setGain(_ gain: SdrGain) {
        queue.async { [self] in
            guard let receiver else { return }
            DispatchQueue.global().async { try? receiver.setGain(gain: gain.uplink) }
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
            publisher?.publish(json)
            var bytes = Array(json.utf8)
            bytes.withUnsafeBytes { builder.ingest(line: $0) }
            bytes.append(0x0A)
            recorder.append(Data(bytes))
        }
    }

    fileprivate func ended(_ error: String?) {
        queue.async { [self] in
            guard !stopped, let lost = receiver else { return }
            receiver = nil
            // Its thread has ended: joined off this queue.
            DispatchQueue.global().async { lost.stop() }
            retry(error ?? "the receiver stopped")
        }
    }

    /// Called from the receiver's thread.
    private final class Listener: UplinkListener, @unchecked Sendable {
        weak var feed: SdrUplinkFeed?
        private var lastError: String?

        init(feed: SdrUplinkFeed) { self.feed = feed }

        func onMessage(json: String) { feed?.message(json) }
        func onError(message: String) { lastError = message }
        func onSpectrum(centerMhz: Double, sampleRate: UInt32, powerDb: [Float]) {
            feed?.onSpectrum?(centerMhz, sampleRate, powerDb)
        }
        func onReception(reception: UplinkReception) { feed?.onReception?(reception) }
        func onStopped() { feed?.ended(lastError ?? "the receiver stopped (unplugged?)") }
    }
}
