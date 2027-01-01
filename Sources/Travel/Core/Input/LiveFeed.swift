import Foundation
import Network

/// A configured live source: Redis pub/sub channels carrying jet1090 or
/// ship162 JSON messages, or an SDR receiver plugged in locally.
struct LiveSource: Identifiable, Codable, Hashable {
    /// A local receiver, recognised again when plugged back in.
    struct Device: Codable, Hashable {
        var vendorID: Int
        var productID: Int
        /// Not always unique: RTL-SDR dongles often share theirs.
        var serial: String?
        /// Where it was plugged, to tell identical devices apart.
        var locationID: Int
        var model: String

        /// The serial number as shown (radio shows it alike): an
        /// Airspy's descriptor `AIRSPY SN:35AC…` without its prefix, the
        /// number airspy_info prints; others' as they are.
        static func shownSerial(_ serial: String) -> String {
            guard let range = serial.range(of: "SN:") else { return serial }
            return String(serial[range.upperBound...])
        }

        init(_ device: UsbDevice) {
            vendorID = device.vendorID
            productID = device.productID
            serial = device.serial
            locationID = device.locationID
            model = device.sdr?.name ?? device.product
        }

        /// The plugged device this refers to: same model and serial number,
        /// preferring the same port when several match.
        func match(in receivers: [UsbDevice]) -> UsbDevice? {
            let candidates = receivers.filter {
                $0.vendorID == vendorID && $0.productID == productID && $0.serial == serial
            }
            return candidates.first { $0.locationID == locationID } ?? candidates.first
        }
    }

    var id = UUID()
    var name: String
    /// host:port; the port defaults to 6379.
    var address: String
    /// Channel names separated by spaces or commas.
    var channels: String
    /// Set for a local receiver; nil for Redis.
    var device: Device?
    /// A service connected to directly (no Redis); nil for Redis and receivers.
    var service: Service?
    /// A receiver's settings; nil for the defaults.
    var sdr: SdrSettings?
    /// SeRo Systems: the sensors streamed (their aliases).
    var sensors: [String]?
    /// A Beast receiver's airport (its code): its positions decoded around
    /// it, unless `latitude` and `longitude` say where it stands; neither:
    /// around the Mac.
    var position: String?
    var latitude: Double?
    var longitude: Double?
    /// Metres above the ellipsoid, for later (multilateration).
    var altitude: Double?

    /// Where a Beast receiver stands: its coordinates, else its airport.
    var receiverPosition: LatLon? {
        if let latitude, let longitude { return LatLon(latitude: latitude, longitude: longitude) }
        return BeastFeed.position(position)
    }

    /// Airframes.io: keep only messages within this many kilometres of the
    /// aircraft followed (the user's, else the selected one, else the Mac);
    /// nil or 0 keeps everything.
    var radius: Double?
    /// Flightradar24: degrees either side (north, south, west, east) of
    /// the aircraft followed, else the Mac, all of it shown; nil: only
    /// your flights and the selected aircraft.
    var span: Double?
    /// Airframes.io: what is written to the day's file.
    var record: Recording?

    enum Recording: String, Codable, Hashable, CaseIterable {
        /// Nothing.
        case off
        /// What the radius keeps (the default).
        case kept
        /// The whole feed, whatever the radius.
        case everything
    }

    enum Service: String, Codable, Hashable {
        /// Airframes.io's websocket, decoded by datalink's library; its
        /// token is in the keychain.
        case airframes
        /// Flightradar24's live feed, polled around the user's flights and
        /// the selected aircraft; the account from fr24's configuration or
        /// the keychain.
        case flightradar24
        /// Fintraffic's Digitraffic: ships around Finland (public MQTT).
        case digitraffic
        /// A receiver of ADS-B in Beast format (`address`: ws://, tcp:// or
        /// udp://), decoded here by rs1090 with every other one (BeastHubClient).
        case beast
        /// SeRo Systems' sensors (`sensors`), decoded with the Beast
        /// receivers; the token in the keychain.
        case sero
    }

    var isDevice: Bool { device != nil }

    static let defaults = [template]

    /// Prefilled values for a new source.
    static var template: LiveSource {
        LiveSource(name: "Redis", address: "127.0.0.1:6379", channels: "jet1090 ship162 datalink-* uplink1030")
    }

    var channelList: [String] {
        channels.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
    }
}

/// Tuner gain, as the panels set it.
enum SdrGain: Codable, Hashable {
    case auto
    /// RTL-SDR tuner gain, dB.
    case manual(Double)
    /// Airspy stages, dB.
    case stages(lna: Double, mixer: Double, vga: Double)
}

/// What a receiver keeps between uses: its gain, and the datalink channels
/// chosen (nil: every channel of the region).
struct SdrSettings: Codable, Hashable {
    var gain: SdrGain?
    /// `europe`, `north-america`, `world`; nil: from the Mac's region.
    var region: String?
    var acars: [UInt32]?
    var vdl2: [UInt32]?
    /// Interrogations decoded here also published on Redis (`uplink1030`).
    var publishUplink: Bool?
    /// DC voltage on the antenna connector, for an LNA or an active
    /// antenna; off unless asked. Applied when the device is opened.
    var biasTee: Bool?

    /// Drivers whose bias tee Travel's libraries switch (desperado 0.7:
    /// VOR, ILS and 1030 MHz; datalink's 0.6 ignores it on an Airspy).
    static let biasTeeDrivers: Set<String> = ["rtlsdr", "airspy"]
}

extension LiveSource {
    /// Parses redis://host:port/channel1,channel2, a Beast address
    /// (ws://, tcp://, udp://), or
    /// airframes://?radius=<km>&record=off|kept|everything (the Airframes.io
    /// websocket, with the token from the keychain).
    init?(url text: String) {
        if text.hasPrefix("fr24:") || text.hasPrefix("flightradar24:") {
            self.init(name: "Flightradar24", address: "flightradar24.com", channels: "", service: .flightradar24)
            return
        }
        if ["ws://", "wss://", "tcp://", "udp://"].contains(where: text.hasPrefix) {
            self.init(name: "Beast", address: text, channels: "", service: .beast)
            return
        }
        if text.hasPrefix("airframes:") {
            // airframes://?radius=300&record=off
            let items = URLComponents(string: text)?.queryItems ?? []
            let value = { (name: String) in items.first { $0.name == name }?.value }
            self.init(name: "Airframes.io", address: "airframes.io", channels: "", service: .airframes,
                      radius: value("radius").flatMap(Double.init),
                      record: value("record").flatMap(Recording.init(rawValue:)))
            return
        }
        guard let url = URL(string: text), url.scheme == "redis", let host = url.host else { return nil }
        let channels = url.path.split(separator: "/").joined(separator: " ").replacingOccurrences(of: ",", with: " ")
        self.init(
            name: "Redis \(host)",
            address: url.port.map { "\(host):\($0)" } ?? host,
            channels: channels.isEmpty ? LiveSource.template.channels : channels
        )
    }
}

/// A running live source.
protocol LiveFeeding: AnyObject {
    func start()
    func stop()
}

/// Subscribes to one live source, parses what arrives and delivers batches
/// twice a second. Reconnects after failures until stopped.
final class LiveFeed: LiveFeeding, @unchecked Sendable {
    enum Status: Sendable, Equatable {
        case connecting
        case connected
        case failed(String)
    }

    private enum Node {
        case bulk(Range<Int>)
        case array([Node])
        case other
    }

    private static let retryDelay = 3.0

    private let source: LiveSource
    private let queue = DispatchQueue(label: "travel.live")
    private let onStatus: @Sendable (Status) -> Void
    private let onBatch: @Sendable ([Series]) -> Void

    // Touched only on `queue`.
    private var stopped = false
    private var attempt = 0
    private var buffer: [UInt8] = []
    private let builder = Builder()
    private var timer: DispatchSourceTimer?
    private var connection: NWConnection?

    init(
        source: LiveSource,
        onStatus: @escaping @Sendable (Status) -> Void,
        onBatch: @escaping @Sendable ([Series]) -> Void
    ) {
        self.source = source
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
            self.disconnect()
        }
    }

    // MARK: Connection (on `queue`)

    private func connect() {
        guard !stopped else { return }
        attempt += 1
        let current = attempt
        buffer.removeAll()
        onStatus(.connecting)

        let parts = source.address.split(separator: ":")
        guard let host = parts.first, parts.count <= 2,
              let port = parts.count == 2 ? UInt16(parts[1]) : 6379,
              let endpoint = NWEndpoint.Port(rawValue: port)
        else {
            fail("Address must be host:port", attempt: current, retry: false)
            return
        }
        guard !source.channelList.isEmpty else {
            fail("No channel to subscribe to", attempt: current, retry: false)
            return
        }

        let connection = NWConnection(host: NWEndpoint.Host(String(host)), port: endpoint, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, current == self.attempt else { return }
            switch state {
            case .ready:
                // Names with wildcards, such as datalink-*, are patterns.
                let isPattern: (String) -> Bool = { $0.contains { "*?[".contains($0) } }
                let channels = self.source.channelList.filter { !isPattern($0) }
                let patterns = self.source.channelList.filter(isPattern)
                var command = ""
                if !channels.isEmpty { command += "SUBSCRIBE \(channels.joined(separator: " "))\r\n" }
                if !patterns.isEmpty { command += "PSUBSCRIBE \(patterns.joined(separator: " "))\r\n" }
                connection.send(content: Data(command.utf8), completion: .contentProcessed { _ in })
                self.onStatus(.connected)
                self.receive(connection, attempt: current)
            case let .waiting(error), let .failed(error):
                self.fail(error.localizedDescription, attempt: current)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func disconnect() {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    /// Reports the failure and retries later, unless it is from a stale attempt.
    private func fail(_ message: String, attempt failed: Int, retry: Bool = true) {
        guard !stopped, failed == attempt else { return }
        disconnect()
        onStatus(.failed(message))
        guard retry else { return }
        queue.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            guard let self, failed == self.attempt else { return }
            self.connect()
        }
    }

    private func receive(_ connection: NWConnection, attempt current: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] data, _, isComplete, error in
            guard let self, current == self.attempt, !self.stopped else { return }
            if let data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                self.drain()
            }
            if isComplete || error != nil {
                self.fail(error?.localizedDescription ?? "Connection closed", attempt: current)
            } else {
                self.receive(connection, attempt: current)
            }
        }
    }

    // MARK: Parsing (on `queue`)

    /// Parses every complete RESP value in the buffer and ingests message payloads.
    private func drain() {
        var consumed = 0
        buffer.withUnsafeBytes { bytes in
            while consumed < bytes.count {
                var position = consumed
                guard let node = Self.parse(bytes, &position) else { break }
                consumed = position
                // Pushed messages are ["message", channel, payload], or
                // ["pmessage", pattern, channel, payload] for patterns.
                guard case let .array(items) = node, items.count >= 3,
                      case let .bulk(kind) = items[0], case let .bulk(payload) = items[items.count - 1]
                else { continue }
                let name = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[kind]), as: UTF8.self)
                let line = UnsafeRawBufferPointer(rebasing: bytes[payload])
                // What Travel published itself is already in.
                if (name == "message" && items.count == 3) || (name == "pmessage" && items.count == 4),
                   !SelfPublished.shared.take(line) {
                    builder.ingest(line: line)
                }
            }
        }
        buffer.removeFirst(consumed)
    }

    /// Returns nil when the value is not complete yet.
    private static func parse(_ bytes: UnsafeRawBufferPointer, _ position: inout Int) -> Node? {
        guard position < bytes.count else { return nil }
        let type = bytes[position]
        guard let line = readLine(bytes, &position) else { return nil }
        switch type {
        case UInt8(ascii: "*"):
            let count = integer(bytes, line)
            guard count > 0 else { return .other }
            var items: [Node] = []
            for _ in 0..<count {
                guard let item = parse(bytes, &position) else { return nil }
                items.append(item)
            }
            return .array(items)
        case UInt8(ascii: "$"):
            let length = integer(bytes, line)
            guard length >= 0 else { return .other }
            guard position + length + 2 <= bytes.count else { return nil }
            let range = position..<(position + length)
            position += length + 2
            return .bulk(range)
        default:
            return .other
        }
    }

    /// Reads up to CRLF; returns the content after the type byte.
    private static func readLine(_ bytes: UnsafeRawBufferPointer, _ position: inout Int) -> Range<Int>? {
        var i = position
        while i + 1 < bytes.count {
            if bytes[i] == 0x0D, bytes[i + 1] == 0x0A {
                let range = (position + 1)..<i
                position = i + 2
                return range
            }
            i += 1
        }
        return nil
    }

    private static func integer(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>) -> Int {
        Int(String(decoding: UnsafeRawBufferPointer(rebasing: bytes[range]), as: UTF8.self)) ?? -1
    }
}

/// A feed that writes what it receives to a file, only while Live ▸
/// Record is on; set from any thread.
protocol RecordsLive: AnyObject {
    func record(_ on: Bool)
}
