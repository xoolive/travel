import Foundation
import Network

/// Publishes JSON lines on a Redis channel (`PUBLISH`, one event a message,
/// as the decoders' CLIs do). Messages sent while disconnected are dropped;
/// it connects again after a failure, until stopped.
final class RedisPublisher: @unchecked Sendable {
    let address: String
    let channel: String
    private let queue = DispatchQueue(label: "travel.redis-publish")

    // Touched only on `queue`.
    private var connection: NWConnection?
    private var ready = false
    private var stopped = false
    private var attempt = 0

    init(address: String, channel: String) {
        self.address = address
        self.channel = channel
        queue.async { self.connect() }
    }

    func publish(_ json: String) {
        // Not heard back from Travel's own subscription.
        SelfPublished.shared.record(json)
        queue.async { [self] in
            guard ready, let connection else { return }
            let parts = ["PUBLISH", channel, json].map { Array($0.utf8) }
            var command = Array("*\(parts.count)\r\n".utf8)
            for part in parts {
                command += Array("$\(part.count)\r\n".utf8) + part + Array("\r\n".utf8)
            }
            connection.send(content: Data(command), completion: .contentProcessed { _ in })
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            disconnect()
        }
    }

    private func connect() {
        guard !stopped else { return }
        attempt += 1
        let current = attempt
        let parts = address.split(separator: ":")
        guard let host = parts.first, parts.count <= 2,
              let port = NWEndpoint.Port(rawValue: parts.count == 2 ? UInt16(parts[1]) ?? 6379 : 6379)
        else { return }
        let connection = NWConnection(host: NWEndpoint.Host(String(host)), port: port, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, current == self.attempt else { return }
            switch state {
            case .ready:
                self.ready = true
                self.discardReplies(connection, attempt: current)
            case .waiting, .failed:
                self.retry(current)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// The number of subscribers each `PUBLISH` answers: read, unused.
    private func discardReplies(_ connection: NWConnection, attempt current: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] _, _, isComplete, error in
            guard let self, current == self.attempt, !self.stopped else { return }
            if isComplete || error != nil { self.retry(current) } else { self.discardReplies(connection, attempt: current) }
        }
    }

    private func retry(_ failed: Int) {
        guard !stopped, failed == attempt else { return }
        disconnect()
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, failed == self.attempt else { return }
            self.connect()
        }
    }

    private func disconnect() {
        ready = false
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }
}

/// What Travel published on Redis lately, so that its own subscription
/// (Redis sources) does not take it a second time.
final class SelfPublished: @unchecked Sendable {
    static let shared = SelfPublished()

    private let lock = NSLock()
    /// Payload hashes, with when they were sent.
    private var sent: [Int: Date] = [:]
    /// Echoes come back within milliseconds; kept longer for a busy server.
    private static let keep: TimeInterval = 30

    func record(_ payload: String) {
        let key = Self.hash(Array(payload.utf8))
        lock.withLock {
            let now = Date()
            if sent.count > 10_000 { sent = sent.filter { now.timeIntervalSince($0.value) < Self.keep } }
            sent[key] = now
        }
    }

    /// Whether this payload is one Travel published (then forgotten).
    func take(_ payload: UnsafeRawBufferPointer) -> Bool {
        let key = Self.hash(Array(payload))
        return lock.withLock {
            guard let at = sent.removeValue(forKey: key) else { return false }
            return Date().timeIntervalSince(at) < Self.keep
        }
    }

    private static func hash(_ bytes: [UInt8]) -> Int {
        var hasher = Hasher()
        bytes.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }
}
