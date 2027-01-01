import Datalink
import Foundation

/// The Airframes.io live feed, without Redis or the `datalink` CLI: the
/// Socket.IO websocket is handled here, and each message is decoded by
/// datalink's library (Rust, through UniFFI) into the JSON line the CLI
/// writes. Lines are ingested like any other, and appended to the day's
/// recording (`~/Documents/data/travel/vdl2/<year>/<yyyyMMdd>_airframes.jsonl`)
/// unless recording is off.
///
/// With a radius, only messages of aircraft within it of `center` (the
/// aircraft followed, set by the application) are kept; a message without
/// a position counts where its aircraft was last seen. Without a center,
/// everything is kept.
/// Reconnects after failures, waiting from 1 s up to 60 s.
final class AirframesFeed: LiveFeeding, RecordsLive, @unchecked Sendable {
    static let endpoint = URL(string: "wss://ws.airframes.io/socket.io/?EIO=4&transport=websocket")!
    /// Keychain account of the token.
    static let tokenAccount = "airframes.io token"

    private let name: String
    /// Metres; 0 keeps everything.
    private let radius: Double
    private let recordMode: LiveSource.Recording
    private var _records = false
    /// Live ▸ Record on: written to the day's file.
    private var records: Bool { lock.withLock { _records } }

    func record(_ on: Bool) { lock.withLock { _records = on } }
    private let queue = DispatchQueue(label: "travel.airframes")
    private let onStatus: @Sendable (LiveFeed.Status) -> Void
    private let onBatch: @Sendable ([Series]) -> Void
    private let session = URLSession(configuration: .default)

    // Touched only on `queue`.
    private var stopped = false
    private var attempt = 0
    private var delay = 1.0
    private var connectedAt: Date?
    private let builder = Builder()
    private var timer: DispatchSourceTimer?
    private var task: URLSessionWebSocketTask?
    private var recording: (day: String, handle: FileHandle)?
    private var decodeErrors = 0
    /// Where each aircraft was last reported, by address.
    private var lastSeen: [String: LatLon] = [:]
    private var _center: LatLon?
    private let lock = NSLock()

    /// Where the radius is measured from; set from any thread.
    var center: LatLon? {
        get { lock.withLock { _center } }
        set { lock.withLock { _center = newValue } }
    }

    private var _followed: Set<String> = []
    /// Addresses always kept, whatever the radius: the aircraft followed,
    /// whose messages often come without a position (and its position may
    /// be known from another source only). Set from any thread.
    var followed: Set<String> {
        get { lock.withLock { _followed } }
        set { lock.withLock { _followed = newValue } }
    }

    private let id: UUID

    init(
        source: LiveSource,
        onStatus: @escaping @Sendable (LiveFeed.Status) -> Void,
        onBatch: @escaping @Sendable ([Series]) -> Void
    ) {
        name = source.name
        id = source.id
        radius = max(0, source.radius ?? 0) * 1000
        recordMode = source.record ?? .kept
        self.onStatus = onStatus
        self.onBatch = onBatch
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let batch = self.builder.take()
                if !batch.isEmpty { self.onBatch(batch) }
            }
            timer.resume()
            self.timer = timer
            self.connect()
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.timer?.cancel()
            self.timer = nil
            self.task?.cancel(with: .goingAway, reason: nil)
            self.task = nil
            try? self.recording?.handle.close()
            self.recording = nil
        }
    }

    // MARK: Connection (on `queue`)

    private func connect() {
        guard !stopped else { return }
        attempt += 1
        let current = attempt
        // Without a token, as datalink does: the public feed.
        let token = Keychain.read(Self.tokenAccount, of: id) ?? ""
        onStatus(.connecting)
        var request = URLRequest(url: Self.endpoint)
        request.setValue("https://app.airframes.io", forHTTPHeaderField: "Origin")
        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()
        receive(task, attempt: current, token: token)
    }

    /// Engine.IO v4 / Socket.IO: `0{…}` opens, `40{auth}` joins the default
    /// namespace, `2` is a ping answered by `3`, `42["message",{…}]` an event.
    private func receive(_ task: URLSessionWebSocketTask, attempt current: Int, token: String) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard current == self.attempt, !self.stopped else { return }
                switch result {
                case let .failure(error):
                    self.fail(error.localizedDescription, attempt: current)
                    return
                case let .success(message):
                    let text: String? = switch message {
                    case let .string(text): text
                    case let .data(data): String(data: data, encoding: .utf8)
                    @unknown default: nil
                    }
                    for packet in (text ?? "").split(separator: "\u{1e}") {
                        self.handle(String(packet), task: task, token: token)
                    }
                }
                self.receive(task, attempt: current, token: token)
            }
        }
    }

    private func handle(_ packet: String, task: URLSessionWebSocketTask, token: String) {
        if packet.hasPrefix("0") {
            let auth = (try? JSONSerialization.data(withJSONObject: ["token": token])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            task.send(.string("40" + auth)) { _ in }
        } else if packet == "2" {
            task.send(.string("3")) { _ in }
        } else if packet.hasPrefix("40") {
            connectedAt = Date()
            onStatus(.connected)
        } else if packet.hasPrefix("44") {
            // Namespace connection refused: a wrong or expired token.
            fail("Refused by Airframes.io: \(packet.dropFirst(2))", attempt: attempt, retry: false)
        } else if packet.hasPrefix("42") {
            event(packet.dropFirst(2))
        }
    }

    /// `["message", {…}]`: decoded by datalink, ingested and recorded.
    private func event(_ body: Substring) {
        guard let array = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [Any], array.count >= 2,
              let name = array[0] as? String, name == "message",
              let row = array[1] as? [String: Any]
        else { return }
        let kept = keeps(row)
        // Decoded only when ingested or recorded.
        let records = self.records
        if !records, recording != nil {
            try? recording?.handle.close()
            recording = nil
        }
        guard kept || (records && recordMode == .everything),
              let payload = try? JSONSerialization.data(withJSONObject: row),
              let json = String(data: payload, encoding: .utf8)
        else { return }
        let line: String
        do {
            line = try Datalink.airframesEvent(event: name, payloadJson: json, sourceName: self.name)
        } catch {
            decodeErrors += 1
            return
        }
        var bytes = Array(line.utf8)
        if kept { bytes.withUnsafeBytes { builder.ingest(line: $0) } }
        bytes.append(0x0A)
        if records, recordMode == .everything || (kept && recordMode != .everything) { record(Data(bytes)) }
    }

    /// Within the radius of the center: the row's position (Airframes'
    /// flight tracking, or the message's own), else its aircraft's last one.
    private func keeps(_ row: [String: Any]) -> Bool {
        let address = ((row["airframe"] as? [String: Any])?["icao"] as? String ?? row["from_hex"] as? String)?.lowercased()
        func position(_ object: [String: Any]?) -> LatLon? {
            guard let latitude = (object?["latitude"] as? NSNumber)?.doubleValue,
                  let longitude = (object?["longitude"] as? NSNumber)?.doubleValue,
                  latitude != 0 || longitude != 0, abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
            return LatLon(latitude: latitude, longitude: longitude)
        }
        let here = position(row["flight"] as? [String: Any]) ?? position(row)
        if let address, let here { lastSeen[address] = here }
        guard radius > 0, let center else { return true }
        if let address, followed.contains(address) { return true }
        guard let at = here ?? address.flatMap({ lastSeen[$0] }) else { return false }
        return Geo.distance(at, center) <= radius
    }

    /// Appends to the day's file (UTC), opened again when the day changes.
    private func record(_ line: Data) {
        let day = Self.dayFormat.string(from: Date())
        if recording?.day != day {
            try? recording?.handle.close()
            recording = nil
            let folder = History.folder.appendingPathComponent("vdl2/\(day.prefix(4))")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("\(day)_airframes.jsonl")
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

    /// Reports the failure and connects again later, waiting longer each
    /// time (from 1 s, after a session of a minute or more, up to 60 s).
    private func fail(_ message: String, attempt failed: Int, retry: Bool = true) {
        guard !stopped, failed == attempt else { return }
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        onStatus(.failed(message))
        guard retry else { return }
        if let connectedAt, Date().timeIntervalSince(connectedAt) >= 60 { delay = 1 }
        connectedAt = nil
        let wait = delay
        delay = min(delay * 2, 60)
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, failed == self.attempt else { return }
            self.connect()
        }
    }
}
