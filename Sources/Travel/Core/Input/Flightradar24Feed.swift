import Foundation

/// An aircraft the Flightradar24 feed looks for, set by the application:
/// the user's flights in progress, and the selected aircraft.
struct Flightradar24Target: Sendable, Equatable {
    /// With or without the dash: F-HRBA, FHRBA.
    var registration: String?
    /// The ATC callsign, AFR162.
    var callsign: String?
    /// Where it should be now: the box asked for is around it.
    var expected: LatLon?
    /// Degrees of latitude either side of `expected`: wider when the
    /// position is a guess from the schedule.
    var margin = 1.5
    /// The address its positions are filed under, when known.
    var icao24: String?
    /// One of the user's flights: its track is also written to
    /// `flightradar24/<yyyyMMdd>_<number>_<origin>_<destination>_(<id>).csv`
    /// in the data folder, as the History reads Flightradar24 tracks.
    var record: Record?

    struct Record: Sendable, Equatable {
        /// AF7403.
        var number: String
        var origin: String
        var destination: String
        /// Departure, seconds since 1970: the day of the file name (UTC).
        var departure: Double
    }
}

/// Flightradar24's live feed (the website's gRPC-web `LiveFeed` call),
/// polled every 10 s for each target. With an account, by registration or
/// callsign over the whole world; without, in a box around its expected
/// position, and by its Flightradar24 identifier once found.
///
/// Each flight comes with the positions of the following ~10 s (the
/// position buffer, for the website's animation), so the track is denser
/// than one point per request. They are ingested as
/// another source (`travel_external`): they only fill what the receivers
/// do not hear, and their delay is measured and taken off.
///
/// With the user's account (fr24's `fr24.conf`, or email and password in
/// the keychain), 6 fields per request instead of 4: squawk and vertical
/// rate too. The access token (valid about a month) is kept in the keychain:
/// Flightradar24 refuses logins in quick succession.
final class Flightradar24Feed: LiveFeeding, @unchecked Sendable, RecordsLive {
    static let endpoint = URL(string: "https://data-feed.flightradar24.com/fr24.feed.api.v1.Feed/LiveFeed")!
    static let loginEndpoint = URL(string: "https://www.flightradar24.com/user/login")!
    /// Keychain accounts: the account's email and password (one line each),
    /// and the access token with its expiry.
    static let credentialsAccount = "flightradar24 login"
    static let tokenAccount = "flightradar24 token"
    static let interval = 10.0

    private let queue = DispatchQueue(label: "travel.flightradar24")
    private let onStatus: @Sendable (LiveFeed.Status) -> Void
    private let onBatch: @Sendable ([Series]) -> Void
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration)
    }()
    private let lock = NSLock()
    private var _targets: [Flightradar24Target] = []
    /// The source's, whose account and token are its own.
    private let id: UUID
    /// Degrees either side of `center`: everything in it shown.
    private let span: Double?
    private var _center: LatLon?
    /// The aircraft followed, else the Mac; set from any thread.
    var center: LatLon? {
        get { lock.withLock { _center } }
        set { lock.withLock { _center = newValue } }
    }
    private var _records = false
    /// Live ▸ Record on: your flights' tracks written.
    private var records: Bool { lock.withLock { _records } }

    func record(_ on: Bool) { lock.withLock { _records = on } }

    /// The account refused: said on the source until it logs in.
    private var loginFailure: String?

    // Touched only on `queue`.
    private var stopped = false
    private var timer: DispatchSourceTimer?
    private var busy = false
    private var token: Token?
    /// No login before then: after a refused one.
    private var nextLogin = Date.distantPast
    /// Flightradar24 identifiers of the flights found, by target key.
    private var found: [String: UInt32] = [:]
    /// Flights whose file and track so far were read in this run.
    private var backfilled = Set<UInt32>()
    /// Last time ingested, by Flightradar24 identifier.
    private var last: [UInt32: Double] = [:]
    /// Track files open during one round, by Flightradar24 identifier.
    private var files: [UInt32: FileHandle] = [:]
    private let deviceID = "web-\(String(UInt64(Date().timeIntervalSince1970 * 1000), radix: 32))-\(Flightradar24Feed.nanoid())"

    /// What to look for; set from any thread.
    var targets: [Flightradar24Target] {
        get { lock.withLock { _targets } }
        set { lock.withLock { _targets = newValue } }
    }

    init(
        source: LiveSource,
        onStatus: @escaping @Sendable (LiveFeed.Status) -> Void,
        onBatch: @escaping @Sendable ([Series]) -> Void
    ) {
        id = source.id
        span = source.span.flatMap { $0 > 0 ? min($0, 20) : nil }
        self.onStatus = onStatus
        self.onBatch = onBatch
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.token = Token.saved(of: self.id)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: Self.interval)
            timer.setEventHandler { [weak self] in self?.poll() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.timer?.cancel()
            self.timer = nil
            for handle in self.files.values { try? handle.close() }
            self.files = [:]
        }
    }

    // MARK: Polling (on `queue`)

    private func poll() {
        guard !stopped, !busy else { return }
        let targets = self.targets
        guard !targets.isEmpty || (span != nil && center != nil) else {
            onStatus(loginFailure.map { .failed($0) } ?? .connected)
            return
        }
        busy = true
        Task {
            await self.round(targets)
            self.queue.async { self.busy = false }
        }
    }

    private func round(_ targets: [Flightradar24Target]) async {
        var token = queue.sync { self.token }
        if token == nil { token = await login() }
        // Flights already found come back by identifier, whatever the box.
        let known = queue.sync { targets.compactMap { self.found[Self.key($0)] } }
        var flights: [Flight] = []
        var failure: String?
        // One request per target. With an account, by registration or
        // callsign over the whole world: no need to know where it is. Else
        // in a box around where it should be (boxes around far-apart
        // targets together would cover half the world), and by identifier
        // once found.
        for target in targets {
            var filter: (registrations: [String], callsigns: [String])?
            if token != nil {
                if let registration = target.registration {
                    filter = ([registration], [])
                } else if let callsign = target.callsign {
                    filter = ([], [callsign.uppercased()])
                }
            }
            guard let box = filter != nil ? Self.world : Self.box(target) else { continue }
            do {
                flights += try await request(box: box, filter: filter, selected: filter == nil ? known : [], token: token)
            } catch let error as FeedError where error == .unauthenticated {
                queue.sync { self.token = nil }
                Keychain.write("", Self.tokenAccount, of: id)
                failure = "Flightradar24 refused the token"
            } catch {
                failure = error.localizedDescription
            }
        }
        // Everything around the aircraft followed, else the Mac.
        var around: [Flight] = []
        if let span, let center {
            let box = (max(-90, center.latitude - span), min(90, center.latitude + span),
                       center.longitude - span, center.longitude + span)
            do {
                around = try await request(box: box, filter: nil, selected: [], token: token)
            } catch {
                failure = failure ?? error.localizedDescription
            }
        }
        // Your flights, the first time they are found in this run: what the
        // file already holds, completed by Flightradar24's track so far
        // (while Travel was closed), comes first.
        var messages: [NSDictionary] = []
        let fresh = queue.sync { self.unfilled(flights, targets) }
        for (flight, target, record) in fresh {
            let trail = (try? await self.trail(flight.id, token: token)) ?? []
            messages += queue.sync { self.backfill(flight, target, record, trail) }
        }
        messages += queue.sync { self.match(flights, targets) }
        messages += queue.sync { self.others(around, besides: Set(flights.map(\.id))) }
        if !messages.isEmpty {
            let builder = Builder()
            for message in messages { builder.ingest(message: message) }
            onBatch(builder.take())
        }
        let refused = queue.sync { self.loginFailure }
        if let failure = failure ?? refused { onStatus(.failed(failure)) } else { onStatus(.connected) }
    }

    private static func key(_ target: Flightradar24Target) -> String {
        "\(target.registration.map(normalized) ?? "")|\(target.callsign?.uppercased() ?? "")"
    }

    private static func normalized(_ registration: String) -> String {
        registration.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    /// South, north, west, east; nil without an expected position.
    private static func box(_ target: Flightradar24Target) -> (Double, Double, Double, Double)? {
        guard let center = target.expected else { return nil }
        let margin = target.margin
        let south = max(-90, center.latitude - margin), north = min(90, center.latitude + margin)
        let widen = 1 / max(0.2, cos(center.latitude * .pi / 180))
        let west = max(-180, center.longitude - margin * widen), east = min(180, center.longitude + margin * widen)
        return (south, north, west, east)
    }

    private static let world = (-90.0, 90.0, -180.0, 180.0)

    /// The target a flight of the response is, if any.
    private func target(of flight: Flight, in targets: [Flightradar24Target]) -> Flightradar24Target? {
        targets.first { target in
            if found[Self.key(target)] == flight.id { return true }
            if let registration = target.registration, let theirs = flight.registration,
               Self.normalized(registration) == Self.normalized(theirs) { return true }
            if let callsign = target.callsign, callsign.uppercased() == flight.callsign?.uppercased() { return true }
            return false
        }
    }

    /// The address its positions are filed under.
    private static func address(_ flight: Flight, _ target: Flightradar24Target) -> String {
        target.icao24 ?? flight.icao24 ?? "fr24-\(String(flight.id, radix: 16))"
    }

    /// Flights to record not backfilled yet in this run (marked as done).
    private func unfilled(_ flights: [Flight], _ targets: [Flightradar24Target])
        -> [(Flight, Flightradar24Target, Flightradar24Target.Record)] {
        var result: [(Flight, Flightradar24Target, Flightradar24Target.Record)] = []
        for flight in flights where !backfilled.contains(flight.id) {
            guard let target = target(of: flight, in: targets), let record = target.record else { continue }
            backfilled.insert(flight.id)
            result.append((flight, target, record))
        }
        return result
    }

    /// Writes into the flight's file the points of Flightradar24's track
    /// it does not have (none within `trailGap` seconds), in time order,
    /// and returns the whole file as messages.
    private func backfill(_ flight: Flight, _ target: Flightradar24Target, _ record: Flightradar24Target.Record,
                          _ trail: [TrailPoint]) -> [NSDictionary] {
        let url = fileURL(flight.id, record)
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? Self.csvHeader
        var rows = text.split(whereSeparator: \.isNewline).dropFirst().map(String.init)
        let times = rows.compactMap { $0.split(separator: ",").first.flatMap { Self.timeFormat.date(from: String($0)) }?.timeIntervalSince1970 }
            .sorted()
        func covered(_ t: Double) -> Bool {
            var low = 0, high = times.count
            while low < high {
                let mid = (low + high) / 2
                if times[mid] < t { low = mid + 1 } else { high = mid }
            }
            let after = low < times.count ? times[low] - t : .infinity
            let before = low > 0 ? t - times[low - 1] : .infinity
            return min(after, before) <= Self.trailGap
        }
        let id = Self.address(flight, target)
        var added = 0
        for point in trail where !covered(point.t) {
            let message: NSDictionary = [
                "icao24": id, "timestamp": point.t, "latitude": point.latitude, "longitude": point.longitude,
                "altitude": point.altitude, "groundspeed": point.speed, "track": point.track, "vertical_rate": point.verticalRate,
                "callsign": flight.callsign ?? "", "registration": flight.registration ?? "", "typecode": flight.typecode ?? "",
            ]
            if let row = row(message, flightID: flight.id, record: record) {
                rows.append(row)
                added += 1
            }
        }
        if records, added > 0 || !FileManager.default.fileExists(atPath: url.path) {
            // The time comes first, written so that text order is time order.
            rows.sort { $0.prefix(19) < $1.prefix(19) }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data((Self.csvHeader + rows.map { $0 + "\n" }.joined()).utf8).write(to: url, options: .atomic)
        }
        guard let messages = try? Flightradar24.read(url).messages else { return [] }
        for case let message as NSMutableDictionary in messages { message["icao24"] = id }
        if let t = messages.compactMap({ $0["timestamp"] as? Double }).max() { last[flight.id] = max(last[flight.id] ?? -.infinity, t) }
        return messages
    }

    /// Seconds between the file's points beyond which Flightradar24's track
    /// fills in.
    static let trailGap = 30.0

    /// The flights of the response that are targets, as messages; the
    /// targets' identifiers remembered.
    /// The flights of the area that are no target: their new positions.
    private func others(_ flights: [Flight], besides targets: Set<UInt32>) -> [NSDictionary] {
        var messages: [NSDictionary] = []
        var seen = targets
        for flight in flights where seen.insert(flight.id).inserted {
            let after = last[flight.id] ?? -.infinity
            for point in flight.points where point.t > after {
                let message = NSMutableDictionary()
                message["icao24"] = flight.icao24 ?? "fr24-\(String(flight.id, radix: 16))"
                message["timestamp"] = point.t
                message["latitude"] = point.latitude
                message["longitude"] = point.longitude
                message["travel_external"] = true
                if let callsign = flight.callsign { message["callsign"] = callsign }
                if let registration = flight.registration { message["registration"] = registration }
                if let typecode = flight.typecode { message["typecode"] = typecode }
                if point.t == flight.t {
                    message["altitude"] = flight.onGround ? 0 : flight.altitude
                    message["groundspeed"] = flight.speed
                    message["track"] = flight.track
                    if let rate = flight.verticalRate { message["vertical_rate"] = rate }
                    if let squawk = flight.squawk { message["squawk"] = squawk }
                }
                messages.append(message)
            }
            last[flight.id] = max(after, flight.points.map(\.t).max() ?? after)
        }
        return messages
    }

    private func match(_ flights: [Flight], _ targets: [Flightradar24Target]) -> [NSDictionary] {
        var messages: [NSDictionary] = []
        var seen = Set<UInt32>()
        for flight in flights where seen.insert(flight.id).inserted {
            guard let target = target(of: flight, in: targets) else { continue }
            found[Self.key(target)] = flight.id
            let id = Self.address(flight, target)
            var handle: FileHandle?
            if let record = target.record, records {
                handle = file(flight.id, record)
            }
            let after = last[flight.id] ?? -.infinity
            for point in flight.points where point.t > after {
                let message = NSMutableDictionary()
                message["icao24"] = id
                message["timestamp"] = point.t
                message["latitude"] = point.latitude
                message["longitude"] = point.longitude
                message["travel_external"] = true
                if let callsign = flight.callsign { message["callsign"] = callsign }
                if let registration = flight.registration { message["registration"] = registration }
                if let typecode = flight.typecode { message["typecode"] = typecode }
                // Values of the latest point only: the buffer has positions.
                if point.t == flight.t {
                    message["altitude"] = flight.onGround ? 0 : flight.altitude
                    message["groundspeed"] = flight.speed
                    message["track"] = flight.track
                    if let rate = flight.verticalRate { message["vertical_rate"] = rate }
                    if let squawk = flight.squawk { message["squawk"] = squawk }
                }
                messages.append(message)
                if let handle, let row = row(message, flightID: flight.id, record: target.record!) {
                    // At the end, wherever it is now: the file may have been
                    // rewritten meanwhile (by a backfill, by hand).
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: Data((row + "\n").utf8))
                }
            }
            last[flight.id] = max(after, flight.points.map(\.t).max() ?? after)
        }
        // Opened again next time: the file may be replaced meanwhile (the
        // flight's track downloaded from the History, written atomically).
        for handle in files.values { try? handle.close() }
        files = [:]
        return messages
    }

    // MARK: Track files

    static let csvHeader = "timestamp,icao24,latitude,longitude,ground_speed,track,vertical_rate,callsign,squawk,altitude,flight_id,number,origin,destination,registration,typecode\n"

    private func fileURL(_ id: UInt32, _ record: Flightradar24Target.Record) -> URL {
        let day = Self.dayFormat.string(from: Date(timeIntervalSince1970: record.departure))
        let name = [day, record.number, record.origin, record.destination].filter { !$0.isEmpty }.joined(separator: "_")
        return History.folder.appendingPathComponent("flightradar24")
            .appendingPathComponent("\(name)_(\(String(format: "%08x", id))).csv")
    }

    /// The flight's track file, created with its header, or appended to:
    /// then what it already holds is not written again.
    private func file(_ id: UInt32, _ record: Flightradar24Target.Record) -> FileHandle? {
        if let handle = files[id] { return handle }
        let url = fileURL(id, record)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            // Its last time: rows from an earlier run are kept as they are.
            if let row = text.split(whereSeparator: \.isNewline).last, let stamp = row.split(separator: ",").first,
               let date = Self.timeFormat.date(from: String(stamp)) {
                last[id] = max(last[id] ?? -.infinity, date.timeIntervalSince1970)
            }
        } else {
            FileManager.default.createFile(atPath: url.path, contents: Data(Self.csvHeader.utf8))
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        files[id] = handle
        return handle
    }

    /// One line of the track file (without its newline).
    private func row(_ message: NSDictionary, flightID: UInt32, record: Flightradar24Target.Record) -> String? {
        func value(_ key: String) -> String {
            switch message[key] {
            case let number as Double: number.rounded() == number ? String(Int(number)) : String(number)
            case let number as NSNumber: number.stringValue
            case let text as String: text.replacingOccurrences(of: ",", with: " ")
            default: ""
            }
        }
        guard let t = message["timestamp"] as? Double else { return nil }
        return [
            Self.timeFormat.string(from: Date(timeIntervalSince1970: t)), value("icao24"), value("latitude"), value("longitude"),
            value("groundspeed"), value("track"), value("vertical_rate"), value("callsign"), value("squawk"), value("altitude"),
            String(format: "%08x", flightID), record.number, record.origin, record.destination,
            value("registration"), value("typecode"),
        ].joined(separator: ",")
    }

    private static let dayFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMdd"
        return format
    }()

    /// As traffic writes it, to the second (the reader's format); points a
    /// second apart or less keep the latest only on reading, which is fine.
    private static let timeFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return format
    }()

    // MARK: Request

    enum FeedError: LocalizedError, Equatable {
        case http(Int)
        case grpc(Int, String)
        case unauthenticated

        var errorDescription: String? {
            switch self {
            case let .http(code): "Flightradar24: HTTP \(code)"
            case let .grpc(code, message): "Flightradar24: \(message.isEmpty ? "error \(code)" : message)"
            case .unauthenticated: "Flightradar24 refused the token"
            }
        }
    }

    private func request(box: (Double, Double, Double, Double), filter: (registrations: [String], callsigns: [String])?,
                         selected: [UInt32], token: Token?) async throws -> [Flight] {
        // Without an account, at most 4 fields.
        let fields = token == nil ? ["flight", "reg", "route", "type"] : ["flight", "reg", "route", "type", "squawk", "vspeed"]
        let body = Self.liveFeedRequest(box: box, fields: fields, limit: token == nil ? 1500 : 2000, filter: filter, selected: selected)
        return try await call("LiveFeed", body, token: token).flatMap(Self.liveFeedResponse)
    }

    /// The flight's track so far (`FlightDetails`), Flightradar24's
    /// estimates left out.
    private func trail(_ id: UInt32, token: Token?) async throws -> [TrailPoint] {
        var body = ProtoWriter()
        body.fixed32(1, id)
        body.varint(2, 0, always: true) // restriction mode: not visible
        body.varint(3, 1) // verbose
        return try await call("FlightDetails", body.data, token: token).flatMap(Self.trailPoints)
    }

    /// A gRPC-web call: the response's message frames.
    private func call(_ method: String, _ body: Data, token: Token?) async throws -> [[UInt8]] {
        var request = URLRequest(url: Self.endpoint.deletingLastPathComponent().appendingPathComponent(method))
        request.httpMethod = "POST"
        for (field, value) in Self.headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("application/grpc-web+proto", forHTTPHeaderField: "Content-Type")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("grpc-web-javascript/0.1", forHTTPHeaderField: "X-User-Agent")
        request.setValue("1", forHTTPHeaderField: "X-Grpc-Web")
        request.setValue(deviceID, forHTTPHeaderField: "fr24-device-id")
        request.setValue("web-25.061.0929", forHTTPHeaderField: "fr24-platform")
        if let token { request.setValue("Bearer \(token.access)", forHTTPHeaderField: "authorization") }
        // gRPC-web framing: uncompressed flag, big-endian length.
        var framed = Data([0])
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { framed.append(contentsOf: $0) }
        framed.append(body)
        request.httpBody = framed
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        guard http?.statusCode == 200 else { throw FeedError.http(http?.statusCode ?? 0) }
        if let status = (http?.value(forHTTPHeaderField: "grpc-status")).flatMap(Int.init), status != 0 {
            let message = http?.value(forHTTPHeaderField: "grpc-message")?.removingPercentEncoding ?? ""
            throw status == 16 ? FeedError.unauthenticated : FeedError.grpc(status, message)
        }
        var frames: [[UInt8]] = []
        var offset = 0
        let bytes = [UInt8](data)
        while offset + 5 <= bytes.count {
            let flag = bytes[offset]
            let length = bytes[offset + 1 ..< offset + 5].reduce(0) { $0 << 8 | Int($1) }
            let end = min(bytes.count, offset + 5 + length)
            let frame = Array(bytes[offset + 5 ..< end])
            if flag == 0 {
                frames.append(frame)
            } else if let trailer = String(bytes: frame, encoding: .utf8), let status = Self.trailerStatus(trailer), status.code != 0 {
                throw status.code == 16 ? FeedError.unauthenticated : FeedError.grpc(status.code, status.message)
            }
            offset = end
        }
        return frames
    }

    private static func trailerStatus(_ trailer: String) -> (code: Int, message: String)? {
        var code: Int?
        var message = ""
        for line in trailer.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            if parts[0].lowercased() == "grpc-status" { code = Int(parts[1]) }
            if parts[0].lowercased() == "grpc-message" { message = parts[1].removingPercentEncoding ?? parts[1] }
        }
        return code.map { ($0, message) }
    }

    private static let headers = [
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:150.0) Gecko/20100101 Firefox/150.0",
        "Accept-Language": "en-US,en;q=0.5",
        "Origin": "https://www.flightradar24.com",
        "Referer": "https://www.flightradar24.com/",
    ]

    private static func nanoid() -> String {
        let alphabet = Array("useandom-26T198340PX75pxJACKVERYMINDBUSHWOLF_GQZbfghjklqvwyzrict")
        return String((0 ..< 21).map { _ in alphabet[Int.random(in: 0 ..< 64)] })
    }

    // MARK: Account

    struct Token: Sendable {
        var access: String
        var expires: Double

        /// The token kept in the keychain, while valid for another hour.
        static func saved(of id: UUID) -> Token? {
            guard let text = Keychain.read(Flightradar24Feed.tokenAccount, of: id),
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let access = object["access"] as? String, let expires = (object["expires"] as? NSNumber)?.doubleValue,
                  expires > Date().timeIntervalSince1970 + 3600
            else { return nil }
            return Token(access: access, expires: expires)
        }

        func save(of id: UUID) {
            let object: [String: Any] = ["access": access, "expires": expires]
            if let data = try? JSONSerialization.data(withJSONObject: object), let text = String(data: data, encoding: .utf8) {
                Keychain.write(text, Flightradar24Feed.tokenAccount, of: id)
            }
        }
    }

    /// Email and password: the source's, in the keychain.
    static func credentials(of id: UUID) -> (email: String, password: String)? {
        if let text = Keychain.read(credentialsAccount, of: id) {
            let lines = text.split(separator: "\n", maxSplits: 1).map(String.init)
            if lines.count == 2, !lines[0].isEmpty, !lines[1].isEmpty { return (lines[0], lines[1]) }
        }
        return nil
    }

    /// fr24's configuration (no longer read): left for reference.
    private static func fr24Configuration() -> (email: String, password: String)? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        for path in ["Library/Application Support/fr24/fr24.conf", ".config/fr24/fr24.conf"] {
            guard let text = try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) else { continue }
            var values: [String: String] = [:]
            for line in text.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2 { values[parts[0]] = parts[1] }
            }
            if let email = values["username"], let password = values["password"], !email.isEmpty, !password.isEmpty {
                return (email, password)
            }
        }
        return nil
    }

    static func hasCredentials(of id: UUID) -> Bool { credentials(of: id) != nil }

    /// Logs in, at most once per 15 minutes after a refusal; nil: anonymous.
    private func login() async -> Token? {
        guard let (email, password) = Self.credentials(of: id) else { return nil }
        let allowed = queue.sync { Date() >= self.nextLogin }
        guard allowed else { return nil }
        queue.sync { self.nextLogin = Date().addingTimeInterval(900) }
        var request = URLRequest(url: Self.loginEndpoint)
        request.httpMethod = "POST"
        for (field, value) in Self.headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "email", value: email), URLQueryItem(name: "password", value: password)]
        // URLComponents leaves + and & … in values as they are: escape them.
        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        request.httpBody = form.queryItems!.map {
            "\($0.name)=\($0.value!.addingPercentEncoding(withAllowedCharacters: allowedCharacters)!)"
        }.joined(separator: "&").data(using: .utf8)
        guard let (data, response) = try? await session.data(for: request) else {
            // Not reached: tried again at the next round.
            queue.sync { self.nextLogin = .distantPast }
            return nil
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let user = object["userData"] as? [String: Any],
              let access = user["accessToken"] as? String
        else {
            // Kept on the source (red) while it goes on without an account.
            let failure = "Flightradar24 refused the email or password"
            queue.sync { self.loginFailure = failure }
            onStatus(.failed(failure))
            return nil
        }
        queue.sync { self.loginFailure = nil }
        let expires = (user["dateExpires"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 + 86400
        let token = Token(access: access, expires: expires)
        token.save(of: id)
        queue.sync { self.token = token }
        return token
    }

    // MARK: Protobuf

    struct Point {
        var t: Double
        var latitude: Double
        var longitude: Double
    }

    /// The fields of `_common.Flight` used here.
    struct Flight {
        var id: UInt32 = 0
        var latitude = 0.0, longitude = 0.0
        var track = 0.0, altitude = 0.0, speed = 0.0
        var t = 0.0
        var onGround = false
        var callsign: String?
        /// `DataSource`: 4 is Flightradar24's own estimate.
        var source = 0
        var registration: String?
        var typecode: String?
        var squawk: String?
        var verticalRate: Double?
        var icao24: String?
        /// Recent positions, oldest first, then the current one; its
        /// estimates left out.
        var points: [Point] = []
    }

    static func liveFeedRequest(box: (Double, Double, Double, Double), fields: [String], limit: Int,
                                filter: (registrations: [String], callsigns: [String])? = nil, selected: [UInt32] = []) -> Data {
        var bounds = ProtoWriter()
        bounds.float(1, Float(box.1)) // north
        bounds.float(2, Float(box.0)) // south
        bounds.float(3, Float(box.2)) // west
        bounds.float(4, Float(box.3)) // east
        var settings = ProtoWriter()
        settings.packed(1, Array(0 ..< 10)) // every data source
        settings.packed(2, Array(0 ..< 12)) // every service
        settings.varint(3, 3) // traffic type: all
        settings.varint(4, 0, always: true) // only restricted: no
        var mask = ProtoWriter()
        for field in fields { mask.string(1, field) }
        var request = ProtoWriter()
        request.message(1, bounds)
        request.message(2, settings)
        if let filter {
            var filters = ProtoWriter()
            for callsign in filter.callsigns { filters.string(4, callsign) }
            for registration in filter.registrations { filters.string(6, registration) }
            request.message(3, filters)
        }
        request.varint(6, 0, always: true) // stats
        request.varint(7, UInt64(limit))
        request.varint(8, 14400) // maxage
        request.varint(9, 0, always: true) // restriction mode: not visible
        request.message(10, mask)
        if !selected.isEmpty {
            var ids = Data()
            for id in selected { withUnsafeBytes(of: id.littleEndian) { ids.append(contentsOf: $0) } }
            request.bytes(11, ids)
        }
        return request.data
    }

    static func liveFeedResponse(_ bytes: [UInt8]) -> [Flight] {
        var flights: [Flight] = []
        var reader = ProtoReader(bytes)
        while let (field, value) = reader.next() {
            // 1: flights in the box; 3: the selected flights.
            if field == 1 || field == 3, case let .bytes(slice) = value, let flight = flight(Array(slice)) {
                flights.append(flight)
            }
        }
        return flights
    }

    private static func flight(_ bytes: [UInt8]) -> Flight? {
        var flight = Flight()
        var seconds = 0.0, milliseconds = 0.0
        var buffer: [(dlat: Int32, dlon: Int32, ms: UInt64)] = []
        var reader = ProtoReader(bytes)
        while let (field, value) = reader.next() {
            switch (field, value) {
            case let (1, .varint(v)): flight.id = UInt32(truncatingIfNeeded: v)
            case let (2, .fixed32(v)): flight.latitude = Double(Float(bitPattern: v))
            case let (3, .fixed32(v)): flight.longitude = Double(Float(bitPattern: v))
            case let (4, .varint(v)): flight.track = Double(Int32(truncatingIfNeeded: v))
            case let (5, .varint(v)): flight.altitude = Double(Int32(truncatingIfNeeded: v))
            case let (6, .varint(v)): flight.speed = Double(Int32(truncatingIfNeeded: v))
            case let (9, .varint(v)): seconds = Double(v)
            case let (10, .varint(v)): flight.onGround = v != 0
            case let (11, .bytes(s)): flight.callsign = text(s)
            case let (12, .varint(v)): flight.source = Int(v)
            case let (13, .bytes(s)): extra(Array(s), into: &flight)
            case let (14, .bytes(s)):
                var positions = ProtoReader(Array(s))
                while let (f, entry) = positions.next() {
                    guard f == 1, case let .bytes(p) = entry else { continue }
                    var point = ProtoReader(Array(p))
                    var item: (dlat: Int32, dlon: Int32, ms: UInt64) = (0, 0, 0)
                    while let (g, number) = point.next() {
                        guard case let .varint(n) = number else { continue }
                        switch g {
                        case 1: item.dlat = Int32(truncatingIfNeeded: n)
                        case 2: item.dlon = Int32(truncatingIfNeeded: n)
                        case 3: item.ms = n
                        default: break
                        }
                    }
                    buffer.append(item)
                }
            case let (15, .varint(v)): milliseconds = Double(v) / 1000
            default: break
            }
        }
        guard flight.id != 0 else { return nil }
        flight.t = milliseconds > 0 ? milliseconds : seconds
        // Flightradar24's estimates (out of coverage) are not positions.
        guard flight.source != 4 else { return flight }
        // The position buffer: offsets from the current position, in 1e-5
        // degrees, and milliseconds after its time (seen 2 to 10 s; the next
        // request's position falls on them).
        for item in buffer {
            flight.points.append(Point(
                t: flight.t + Double(item.ms) / 1000,
                latitude: flight.latitude + Double(item.dlat) / 1e5,
                longitude: flight.longitude + Double(item.dlon) / 1e5
            ))
        }
        flight.points.append(Point(t: flight.t, latitude: flight.latitude, longitude: flight.longitude))
        flight.points.sort { $0.t < $1.t }
        return flight
    }

    struct TrailPoint {
        var t: Double
        var latitude: Double
        var longitude: Double
        var altitude: Double
        var speed: Double
        var track: Double
        var verticalRate: Double
    }

    /// `FlightDetailsResponse.flight_trail_list` (field 6).
    static func trailPoints(_ bytes: [UInt8]) -> [TrailPoint] {
        var points: [TrailPoint] = []
        var reader = ProtoReader(bytes)
        while let (field, value) = reader.next() {
            guard field == 6, case let .bytes(slice) = value else { continue }
            var point = TrailPoint(t: 0, latitude: 0, longitude: 0, altitude: 0, speed: 0, track: 0, verticalRate: 0)
            var source = 0
            var inner = ProtoReader(Array(slice))
            while let (f, v) = inner.next() {
                switch (f, v) {
                case let (1, .varint(n)): point.t = Double(n)
                case let (2, .fixed32(n)): point.latitude = Double(Float(bitPattern: n))
                case let (3, .fixed32(n)): point.longitude = Double(Float(bitPattern: n))
                case let (4, .varint(n)): point.altitude = Double(Int32(truncatingIfNeeded: n))
                case let (5, .varint(n)): point.speed = Double(n)
                case let (6, .varint(n)): point.track = Double(n)
                case let (7, .varint(n)): point.verticalRate = Double(Int32(truncatingIfNeeded: n))
                case let (8, .varint(n)): source = Int(n)
                default: break
                }
            }
            if point.t > 0, source != 4 { points.append(point) }
        }
        return points.sorted { $0.t < $1.t }
    }

    private static func extra(_ bytes: [UInt8], into flight: inout Flight) {
        var reader = ProtoReader(bytes)
        while let (field, value) = reader.next() {
            switch (field, value) {
            case let (2, .bytes(s)): flight.registration = text(s)
            case let (4, .bytes(s)): flight.typecode = text(s)
            // The four digits read as hexadecimal (0x6307 for 6307).
            case let (5, .varint(v)) where v != 0: flight.squawk = String(format: "%04x", Int(v))
            case let (6, .varint(v)): flight.verticalRate = Double(Int32(truncatingIfNeeded: v))
            case let (14, .varint(v)) where v != 0: flight.icao24 = String(format: "%06x", Int(v))
            default: break
            }
        }
    }

    private static func text(_ bytes: ArraySlice<UInt8>) -> String? {
        let value = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}

/// Protobuf encoding, enough for one request.
struct ProtoWriter {
    private(set) var data = Data()

    private mutating func raw(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }

    private mutating func tag(_ field: Int, _ wire: UInt64) { raw(UInt64(field) << 3 | wire) }

    mutating func varint(_ field: Int, _ value: UInt64, always: Bool = false) {
        guard value != 0 || always else { return }
        tag(field, 0)
        raw(value)
    }

    mutating func fixed32(_ field: Int, _ value: UInt32) {
        tag(field, 5)
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func float(_ field: Int, _ value: Float) {
        tag(field, 5)
        withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func bytes(_ field: Int, _ value: Data) {
        tag(field, 2)
        raw(UInt64(value.count))
        data.append(value)
    }

    mutating func string(_ field: Int, _ value: String) { bytes(field, Data(value.utf8)) }
    mutating func message(_ field: Int, _ value: ProtoWriter) { bytes(field, value.data) }

    mutating func packed(_ field: Int, _ values: [Int]) {
        var inner = ProtoWriter()
        for value in values { inner.raw(UInt64(value)) }
        bytes(field, inner.data)
    }
}

/// Protobuf decoding: fields one by one, unknown ones skipped.
struct ProtoReader {
    enum Value {
        case varint(UInt64)
        case fixed64(UInt64)
        case bytes(ArraySlice<UInt8>)
        case fixed32(UInt32)
    }

    private let bytes: [UInt8]
    private var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    private mutating func raw() -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count, shift < 64 {
            let byte = bytes[offset]
            offset += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return value }
            shift += 7
        }
        return nil
    }

    mutating func next() -> (Int, Value)? {
        guard offset < bytes.count, let key = raw() else { return nil }
        let field = Int(key >> 3)
        switch key & 7 {
        case 0:
            return raw().map { (field, .varint($0)) }
        case 1:
            guard offset + 8 <= bytes.count else { return nil }
            let value = bytes[offset ..< offset + 8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            offset += 8
            return (field, .fixed64(value))
        case 2:
            guard let length = raw(), offset + Int(length) <= bytes.count else { return nil }
            let slice = bytes[offset ..< offset + Int(length)]
            offset += Int(length)
            return (field, .bytes(slice))
        case 5:
            guard offset + 4 <= bytes.count else { return nil }
            let value = bytes[offset ..< offset + 4].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            offset += 4
            return (field, .fixed32(value))
        default:
            return nil
        }
    }
}
