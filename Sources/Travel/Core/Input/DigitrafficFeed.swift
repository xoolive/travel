import Foundation

/// Fintraffic's Digitraffic: the ships of the Baltic around Finland, from
/// its public MQTT broker over a WebSocket (no key), already decoded as
/// JSON (no AIS bits, no signal). Positions (`vessels-v2/<mmsi>/location`)
/// and static data (`…/metadata`) become the ship messages Travel reads.
/// A small MQTT 3.1.1 client: connect, subscribe at QoS 0, ping.
/// Reconnects after failures, waiting from 1 s up to 30 s.
final class DigitrafficFeed: LiveFeeding, RecordsLive, @unchecked Sendable {
    static let endpoint = URL(string: "wss://meri.digitraffic.fi/mqtt")!
    static let topics = ["vessels-v2/+/location", "vessels-v2/+/metadata"]

    private let queue = DispatchQueue(label: "travel.digitraffic")
    private let onStatus: @Sendable (LiveFeed.Status) -> Void
    private let onBatch: @Sendable ([Series]) -> Void
    private let session = URLSession(configuration: .default)

    // Touched only on `queue`.
    private var stopped = false
    private var attempt = 0
    private var delay = 1.0
    private let builder = Builder()
    private var timer: DispatchSourceTimer?
    private var ping: DispatchSourceTimer?
    private var task: URLSessionWebSocketTask?
    private var buffer = Data()
    /// Live ▸ Record on: the ship messages written to
    /// `digitraffic/<year>/<yyyyMMdd>_digitraffic.jsonl`.
    private var records = false
    private let recorder = DayRecorder(folder: "digitraffic", suffix: "digitraffic")

    func record(_ on: Bool) {
        queue.async { [self] in
            records = on
            if !on { recorder.close() }
        }
    }

    init(onStatus: @escaping @Sendable (LiveFeed.Status) -> Void, onBatch: @escaping @Sendable ([Series]) -> Void) {
        self.onStatus = onStatus
        self.onBatch = onBatch
    }

    func start() {
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let batch = builder.take()
                if !batch.isEmpty { onBatch(batch) }
            }
            timer.resume()
            self.timer = timer
            connect()
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            timer?.cancel()
            timer = nil
            recorder.close()
            ping?.cancel()
            ping = nil
            task?.cancel(with: .goingAway, reason: nil)
            task = nil
        }
    }

    // MARK: Connection (on `queue`)

    private func connect() {
        guard !stopped else { return }
        attempt += 1
        let current = attempt
        onStatus(.connecting)
        var request = URLRequest(url: Self.endpoint)
        request.setValue("mqtt", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        // Digitraffic asks its clients to name themselves.
        request.setValue("Travel", forHTTPHeaderField: "Digitraffic-User")
        let task = session.webSocketTask(with: request)
        self.task = task
        buffer = Data()
        task.resume()
        // A client identifier of its own: two connections under one are cut.
        let client = "travel-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        send(Self.connectPacket(client: client, keepAlive: 30), on: task)
        send(Self.subscribePacket(topics: Self.topics, id: 1), on: task)
        receive(task, attempt: current)
    }

    private func send(_ packet: Data, on task: URLSessionWebSocketTask) {
        task.send(.data(packet)) { _ in }
    }

    private func receive(_ task: URLSessionWebSocketTask, attempt current: Int) {
        task.receive { [weak self] result in
            guard let self else { return }
            queue.async {
                guard current == self.attempt, !self.stopped else { return }
                switch result {
                case let .success(.data(data)):
                    self.buffer.append(data)
                    self.drain(task)
                    self.receive(task, attempt: current)
                case let .success(.string(text)):
                    self.buffer.append(Data(text.utf8))
                    self.drain(task)
                    self.receive(task, attempt: current)
                case let .failure(error):
                    self.fail(error.localizedDescription)
                @unknown default:
                    self.receive(task, attempt: current)
                }
            }
        }
    }

    private func fail(_ reason: String) {
        ping?.cancel()
        ping = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        guard !stopped else { return }
        onStatus(.failed(reason))
        let wait = delay
        delay = min(delay * 2, 30)
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.connect() }
    }

    /// Every whole packet in the buffer.
    private func drain(_ task: URLSessionWebSocketTask) {
        while let (type, flags, body, length) = Self.packet(in: buffer) {
            buffer.removeFirst(length)
            switch type {
            case 2:  // CONNACK
                guard body.count >= 2, body[body.startIndex + 1] == 0 else {
                    return fail("refused by the broker")
                }
                delay = 1
                onStatus(.connected)
                startPing(task)
            case 3:  // PUBLISH
                publish(body, qos: (flags >> 1) & 3, task: task)
            default:  // SUBACK, PINGRESP
                break
            }
        }
    }

    private func startPing(_ task: URLSessionWebSocketTask) {
        ping?.cancel()
        let ping = DispatchSource.makeTimerSource(queue: queue)
        ping.schedule(deadline: .now() + 20, repeating: 20)
        ping.setEventHandler { [weak self] in self?.send(Data([0xC0, 0x00]), on: task) }
        ping.resume()
        self.ping = ping
    }

    private func publish(_ body: Data, qos: UInt8, task: URLSessionWebSocketTask) {
        let bytes = [UInt8](body)
        guard bytes.count >= 2 else { return }
        let topicLength = Int(bytes[0]) << 8 | Int(bytes[1])
        var offset = 2 + topicLength
        guard bytes.count >= offset, let topic = String(bytes: bytes[2..<offset], encoding: .utf8) else { return }
        if qos > 0, bytes.count >= offset + 2 {
            // Acknowledged, though asked at QoS 0.
            send(Data([0x40, 0x02, bytes[offset], bytes[offset + 1]]), on: task)
            offset += 2
        }
        guard let message = Self.message(topic: topic, payload: Data(bytes[offset...])) else { return }
        builder.ingest(message: message)
        if records, var line = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]) {
            line.append(0x0A)
            recorder.append(line)
        }
    }

    // MARK: Messages

    /// Travel's ship message for a topic and its JSON; nil for anything
    /// else (`vessels-v2/status`).
    static func message(topic: String, payload: Data) -> NSDictionary? {
        let parts = topic.split(separator: "/")
        guard parts.count == 3, parts[0] == "vessels-v2", let mmsi = Int64(parts[1]),
              let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
        var message: [String: Any] = ["mmsi": NSNumber(value: mmsi)]
        switch parts[2] {
        case "location":
            guard let time = json["time"] as? Double, let lat = json["lat"] as? Double, let lon = json["lon"] as? Double else { return nil }
            message["timestamp"] = time
            message["latitude"] = lat
            message["longitude"] = lon
            if let sog = json["sog"] as? Double, sog < 102.3 { message["speed"] = sog }
            if let cog = json["cog"] as? Double, cog < 360 { message["course"] = cog }
            if let heading = json["heading"] as? Double, heading < 360 { message["heading"] = heading }
            if let status = (json["navStat"] as? Int).flatMap(navigationStatus) { message["status"] = status }
        case "metadata":
            // Milliseconds, here.
            guard let time = json["timestamp"] as? Double else { return nil }
            message["timestamp"] = time / 1000
            for (key, name) in [("name", "shipname"), ("callSign", "callsign"), ("destination", "destination")] {
                if let text = (json[key] as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty { message[name] = text }
            }
            if let type = (json["type"] as? Int).flatMap(shipType) { message["ship_type"] = type }
        default:
            return nil
        }
        return message as NSDictionary
    }

    /// AIS ship and cargo types (ITU-R M.1371), by their tens.
    static func shipType(_ code: Int) -> String? {
        switch code {
        case 30: "Fishing"
        case 31, 32: "Towing"
        case 33: "Dredging"
        case 34: "Diving"
        case 35: "Military"
        case 36: "Sailing"
        case 37: "Pleasure craft"
        case 40...49: "High-speed craft"
        case 50: "Pilot vessel"
        case 51: "Search and rescue"
        case 52: "Tug"
        case 53: "Port tender"
        case 55: "Law enforcement"
        case 58: "Medical transport"
        case 60...69: "Passenger"
        case 70...79: "Cargo"
        case 80...89: "Tanker"
        default: nil
        }
    }

    static func navigationStatus(_ code: Int) -> String? {
        switch code {
        case 0: "Under way using engine"
        case 1: "At anchor"
        case 2: "Not under command"
        case 3: "Restricted manoeuvrability"
        case 4: "Constrained by draught"
        case 5: "Moored"
        case 6: "Aground"
        case 7: "Engaged in fishing"
        case 8: "Under way sailing"
        default: nil
        }
    }

    // MARK: MQTT packets

    static func connectPacket(client: String, keepAlive: UInt16) -> Data {
        var body = Data()
        body.append(string: "MQTT")
        body.append(contentsOf: [4, 0x02, UInt8(keepAlive >> 8), UInt8(keepAlive & 0xFF)])  // 3.1.1, clean session
        body.append(string: client)
        return packet(0x10, body)
    }

    static func subscribePacket(topics: [String], id: UInt16) -> Data {
        var body = Data([UInt8(id >> 8), UInt8(id & 0xFF)])
        for topic in topics {
            body.append(string: topic)
            body.append(0)  // QoS 0
        }
        return packet(0x82, body)
    }

    private static func packet(_ header: UInt8, _ body: Data) -> Data {
        var data = Data([header])
        var length = body.count
        repeat {
            var byte = UInt8(length % 128)
            length /= 128
            if length > 0 { byte |= 0x80 }
            data.append(byte)
        } while length > 0
        return data + body
    }

    /// The first whole packet of `data`: its type, flags, body and size.
    static func packet(in data: Data) -> (type: UInt8, flags: UInt8, body: Data, length: Int)? {
        let bytes = [UInt8](data.prefix(5))
        guard bytes.count >= 2 else { return nil }
        var length = 0, multiplier = 1, index = 1
        while true {
            guard index < bytes.count else { return nil }
            let byte = bytes[index]
            length += Int(byte & 0x7F) * multiplier
            index += 1
            if byte & 0x80 == 0 { break }
            multiplier *= 128
            guard index < 5 else { return nil }
        }
        guard data.count >= index + length else { return nil }
        let start = data.startIndex + index
        return (bytes[0] >> 4, bytes[0] & 0x0F, Data(data[start..<start + length]), index + length)
    }
}

private extension Data {
    mutating func append(string: String) {
        let utf8 = Array(string.utf8)
        append(contentsOf: [UInt8(utf8.count >> 8), UInt8(utf8.count & 0xFF)])
        append(contentsOf: utf8)
    }
}
