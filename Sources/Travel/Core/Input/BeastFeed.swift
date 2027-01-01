import Adsb
import Foundation

/// Travel's jet1090: every Beast receiver (WebSocket, TCP, UDP: jet1090's
/// addresses) decoded together by rs1090 in Travel's library, a frame heard
/// by several receivers kept once. Created with the first receiver, kept
/// afterwards (its aircraft state with it).
final class BeastHubClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "travel.beast")
    private let onBatch: @Sendable ([Series]) -> Void
    /// Each receiver's last second, by serial.
    var onStatistics: @Sendable ([UInt64: ReceiverMark.Statistics]) -> Void = { _ in }
    /// Writing the Parquet files failed.
    var onRecordingError: @Sendable (String) -> Void = { _ in }

    // Touched only on `queue`.
    private let builder = Builder()
    private var hub: BeastHub?
    private var timer: DispatchSourceTimer?
    private var statuses: [String: @Sendable (LiveFeed.Status) -> Void] = [:]
    private var recording: (folder: URL, seconds: Int)?

    init(onBatch: @escaping @Sendable ([Series]) -> Void) {
        self.onBatch = onBatch
    }

    func add(id: String, address: String, reference: LatLon?, onStatus: @escaping @Sendable (LiveFeed.Status) -> Void) {
        queue.async { [self] in
            do {
                let hub = try hub ?? start()
                statuses[id] = onStatus
                onStatus(.connecting)
                try hub.add(id: id, address: address, latitude: reference?.latitude, longitude: reference?.longitude)
            } catch {
                onStatus(.failed("\(error)"))
            }
        }
    }

    /// A SeRo Systems account's sensors (their aliases).
    func addSero(id: String, token: String, sensors: [String], onStatus: @escaping @Sendable (LiveFeed.Status) -> Void) {
        queue.async { [self] in
            do {
                let hub = try hub ?? start()
                statuses[id] = onStatus
                onStatus(.connecting)
                hub.addSero(id: id, token: token, aliases: sensors)
            } catch {
                onStatus(.failed("\(error)"))
            }
        }
    }

    /// Writes every message into this folder (Parquet), a file every
    /// `seconds`, or stops.
    func record(into folder: URL?, seconds: Int) {
        queue.async { [self] in
            let asked = folder.map { (folder: $0, seconds: seconds) }
            guard asked?.folder != recording?.folder || asked?.seconds != recording?.seconds else { return }
            recording = asked
            hub?.record(directory: folder?.path, intervalSeconds: UInt64(seconds))
        }
    }

    func remove(id: String) {
        queue.async { [self] in
            statuses[id] = nil
            hub?.remove(id: id)
        }
    }

    private func start() throws -> BeastHub {
        let hub = try BeastHub(listener: Listener(client: self))
        self.hub = hub
        if let recording { hub.record(directory: recording.folder.path, intervalSeconds: UInt64(recording.seconds)) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let batch = builder.take()
            if !batch.isEmpty { onBatch(batch) }
        }
        timer.resume()
        self.timer = timer
        return hub
    }

    fileprivate func received(_ lines: [String]) {
        queue.async { [self] in
            for line in lines {
                var line = line
                line.withUTF8 { builder.ingest(line: UnsafeRawBufferPointer($0)) }
            }
        }
    }

    fileprivate func status(_ id: String, _ status: String) {
        if id == "parquet" {
            onRecordingError(status.hasPrefix("error: ") ? String(status.dropFirst(7)) : status)
            return
        }
        queue.async { [self] in
            switch status {
            case "connected": statuses[id]?(.connected)
            case "reconnecting": statuses[id]?(.failed("Unreachable"))
            case let failure where failure.hasPrefix("error: "): statuses[id]?(.failed(String(failure.dropFirst(7))))
            default: statuses[id]?(.connecting)
            }
        }
    }

    private final class Listener: BeastListener, @unchecked Sendable {
        weak var client: BeastHubClient?

        init(client: BeastHubClient) {
            self.client = client
        }

        func messages(lines: [String]) { client?.received(lines) }
        func status(source: String, status: String) { client?.status(source, status) }
        func statistics(receivers: [ReceiverStatistics]) {
            guard let client else { return }
            client.onStatistics(Dictionary(receivers.map {
                ($0.serial, ReceiverMark.Statistics(messages: Int($0.messages), aircraft: Int($0.aircraft)))
            }, uniquingKeysWith: { a, _ in a }))
        }
    }
}

/// A Beast receiver: its address, its positions decoded around it.
final class BeastFeed: LiveFeeding {
    private let hub: BeastHubClient
    private let id: String
    private let address: String
    private let reference: LatLon?
    private let onStatus: @Sendable (LiveFeed.Status) -> Void

    init(hub: BeastHubClient, source: LiveSource, reference: LatLon?, onStatus: @escaping @Sendable (LiveFeed.Status) -> Void) {
        self.hub = hub
        id = source.id.uuidString
        address = source.address.trimmingCharacters(in: .whitespaces)
        self.reference = reference
        self.onStatus = onStatus
    }

    /// jet1090's serial of an address: what its messages' metadata carry.
    static func serial(of address: String) -> UInt64 { beastSerial(address: address) }

    /// Where a receiver is: coordinates, or an airport's code.
    static func position(_ text: String?) -> LatLon? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        return CoordinatesText.parse(text) ?? Airports.entry(code: text)?.position
    }

    func start() { hub.add(id: id, address: address, reference: reference, onStatus: onStatus) }
    func stop() { hub.remove(id: id) }
}

/// The sensors of a SeRo Systems account, streamed into the Beast receivers'
/// decoder; the token in the keychain.
final class SeroFeed: LiveFeeding {
    static let tokenAccount = "SeRo Systems token"

    private let hub: BeastHubClient
    private let id: String
    private let sensors: [String]
    private let onStatus: @Sendable (LiveFeed.Status) -> Void
    /// The chosen sensors' positions, once asked for (for the map).
    private let onPositions: @Sendable ([SeroFeed.Sensor]) -> Void

    /// A chosen sensor, where it stands.
    struct Sensor: Sendable {
        var name: String
        var serial: UInt64
        var position: LatLon
        var lastSeen: Date?
    }

    init(hub: BeastHubClient, source: LiveSource, onStatus: @escaping @Sendable (LiveFeed.Status) -> Void,
         onPositions: @escaping @Sendable ([SeroFeed.Sensor]) -> Void = { _ in }) {
        self.hub = hub
        id = source.id.uuidString
        sensors = source.sensors ?? []
        self.onStatus = onStatus
        self.onPositions = onPositions
    }

    /// A token as pasted: without spaces or quotes around it (copied from
    /// jet1090's configuration, `sero.token = "…"`).
    static func cleaned(_ token: String) -> String {
        var token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if let equals = token.firstIndex(of: "="), token.hasPrefix("sero") { token = String(token[token.index(after: equals)...]) }
        return token.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
    }

    /// The account's sensors. Blocking: off the main thread.
    static func sensors(token: String) throws -> [SeroSensor] {
        try seroSensors(token: token).sorted { $0.alias.localizedStandardCompare($1.alias) == .orderedAscending }
    }

    func start() {
        guard let uuid = UUID(uuidString: id), let token = Keychain.read(Self.tokenAccount, of: uuid), !token.isEmpty else {
            return onStatus(.failed("No SeRo token"))
        }
        guard !sensors.isEmpty else { return onStatus(.failed("No sensor chosen")) }
        hub.addSero(id: id, token: token, sensors: sensors, onStatus: onStatus)
        let chosen = Set(sensors)
        let onPositions = onPositions
        DispatchQueue.global(qos: .utility).async {
            guard let all = try? Self.sensors(token: token) else { return }
            onPositions(all.compactMap { sensor in
                guard chosen.contains(sensor.alias), let latitude = sensor.latitude, let longitude = sensor.longitude else { return nil }
                return Sensor(name: sensor.alias, serial: sensor.serial, position: LatLon(latitude: latitude, longitude: longitude),
                              lastSeen: sensor.lastSeen > 0 ? Date(timeIntervalSince1970: Double(sensor.lastSeen) / 1000) : nil)
            })
        }
    }

    func stop() { hub.remove(id: id) }
}
