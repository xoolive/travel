import Foundation

/// Flights saved from Flightradar24 (`<yyyyMMdd>_<number>[_<from>_<to>]_(<fr24 id>).csv|json`),
/// read as if jet1090 had decoded them: one message per track point.
///
/// Three formats:
/// - the website's CSV export: `Timestamp,UTC,Callsign,Position,Altitude,Speed,Direction`
///   (or `Latitude,Longitude` in place of `Position`); no address, no airports;
/// - CSV written by Python's traffic: `timestamp,icao24,latitude,…,number,origin,destination`
///   (sometimes after a pandas index column);
/// - the flight details JSON, alone or in the API reply (`result.response.data.flight`).
enum Flightradar24 {
    struct Flight {
        var number: String?
        var callsign: String?
        var origin: String?
        var destination: String?
        var icao24: String?
        var registration: String?
        var typecode: String?
        var messages: [NSDictionary] = []
    }

    enum ReadError: LocalizedError {
        case unknown(String)

        var errorDescription: String? {
            switch self {
            case let .unknown(name): "\(name) is not a Flightradar24 export Travel knows."
            }
        }
    }

    /// Named after a Flightradar24 flight identifier, `…_(2de5dba5).csv`.
    static func isExport(_ url: URL) -> Bool {
        url.lastPathComponent.wholeMatch(of: #/.*_\([0-9a-fA-F]{6,8}\)\.(csv|json)/#) != nil
    }

    /// The Flightradar24 identifier in the file name.
    static func identifier(_ url: URL) -> String? {
        url.lastPathComponent.firstMatch(of: #/\(([0-9a-fA-F]{6,8})\)/#).map { String($0.1).lowercased() }
    }

    /// The aircraft's address; the website's export has none: the flight's
    /// identifier stands for it.
    static func aircraftID(_ flight: Flight, url: URL) -> String {
        flight.icao24?.lowercased() ?? "fr24-\(identifier(url) ?? url.lastPathComponent)"
    }

    static func aircraftID(_ url: URL) throws -> String { try read(url).icao24 ?? "fr24-\(identifier(url) ?? url.lastPathComponent)" }

    static func read(_ url: URL) throws -> Flight {
        let name = url.lastPathComponent
        let data = try Data(contentsOf: url)
        var flight: Flight?
        if name.lowercased().hasSuffix(".json") {
            flight = json(data)
        } else {
            flight = csv(String(decoding: data, as: UTF8.self), url: url)
        }
        guard var flight else { throw ReadError.unknown(name) }
        let id = aircraftID(flight, url: url)
        for case let message as NSMutableDictionary in flight.messages {
            message["icao24"] = id
            // Lower quality than a recording: only fills its gaps.
            message["travel_external"] = true
            if let registration = flight.registration { message["registration"] = registration }
            if let typecode = flight.typecode { message["typecode"] = typecode }
        }
        flight.icao24 = flight.icao24?.lowercased()
        return flight
    }

    // MARK: JSON

    private static func json(_ data: Data) -> Flight? {
        guard var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let wrapped = ((((root["result"] as? [String: Any])?["response"] as? [String: Any])?["data"]
            as? [String: Any])?["flight"]) as? [String: Any] {
            root = wrapped
        }
        guard root["identification"] != nil else { return nil }
        func path(_ keys: String...) -> Any? {
            var value: Any? = root
            for key in keys { value = (value as? [String: Any])?[key] }
            return value
        }
        var flight = Flight()
        flight.number = path("identification", "number", "default") as? String
        flight.callsign = path("identification", "callsign") as? String
        flight.origin = path("airport", "origin", "code", "icao") as? String
        flight.destination = path("airport", "destination", "code", "icao") as? String
        flight.icao24 = path("aircraft", "identification", "modes") as? String
        flight.registration = path("aircraft", "identification", "registration") as? String
        flight.typecode = path("aircraft", "model", "code") as? String
        for case let point as [String: Any] in (root["track"] as? [Any]) ?? [] {
            guard let t = (point["timestamp"] as? NSNumber)?.doubleValue else { continue }
            let message = NSMutableDictionary()
            message["timestamp"] = t
            message["latitude"] = point["latitude"]
            message["longitude"] = point["longitude"]
            message["altitude"] = (point["altitude"] as? [String: Any])?["feet"]
            message["groundspeed"] = (point["speed"] as? [String: Any])?["kts"]
            message["vertical_rate"] = (point["verticalSpeed"] as? [String: Any])?["fpm"]
            message["track"] = point["heading"]
            if let squawk = point["squawk"] as? String, squawk != "0" { message["squawk"] = squawk }
            if let callsign = flight.callsign { message["callsign"] = callsign }
            flight.messages.append(message)
            if let values = ems(point["ems"] as? [String: Any]) { flight.messages.append(values) }
        }
        return flight
    }

    /// Enhanced Mode S values (Comm-B: BDS 4,0, 5,0, 6,0) of a track point
    /// of the playback JSON, at their own time (`ts`, often a few seconds
    /// off the position's), as the channels jet1090's names fill. QNH, FMS
    /// altitude, autopilot modes, wind and temperature have no channel yet.
    private static func ems(_ ems: [String: Any]?) -> NSMutableDictionary? {
        guard let ems, let t = (ems["ts"] as? NSNumber)?.doubleValue else { return nil }
        func number(_ key: String) -> Double? { (ems[key] as? NSNumber)?.doubleValue }
        let message = NSMutableDictionary()
        if let ias = number("ias") { message["IAS"] = ias }
        if let tas = number("tas") { message["TAS"] = tas }
        // Thousandths: 784 for M0.784.
        if let mach = number("mach") { message["Mach"] = mach / 1000 }
        if let mcp = number("mcp"), mcp > 0 { message["selected_mcp"] = mcp }
        if let heading = number("heading") { message["heading"] = heading }
        if let roll = number("rollAngle") { message["roll"] = roll }
        guard message.count > 0 else { return nil }
        message["timestamp"] = t
        return message
    }

    // MARK: CSV

    private static func csv(_ text: String, url: URL) -> Flight? {
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        guard let header = lines.next() else { return nil }
        let columns = fields(header).map { $0.lowercased() }
        func column(_ names: String...) -> Int? { names.lazy.compactMap { columns.firstIndex(of: $0) }.first }
        let time = column("timestamp")
        let utc = column("utc")
        let position = column("position")
        let latitude = column("latitude")
        let longitude = column("longitude")
        let altitude = column("altitude", "baro_altitude")
        let speed = column("speed", "ground_speed")
        let track = column("direction", "track")
        let vertical = column("vertical_rate")
        let callsign = column("callsign")
        let squawk = column("squawk")
        let icao24 = column("icao24")
        guard let time, position != nil || (latitude != nil && longitude != nil) else { return nil }
        // traffic writes "2018-11-26 19:08:46" (UTC); the website seconds since 1970.
        let dates = DateFormatter()
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.timeZone = TimeZone(identifier: "UTC")
        dates.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var flight = Flight()
        while let line = lines.next() {
            let row = fields(line)
            func value(_ index: Int?) -> String? {
                guard let index, row.indices.contains(index) else { return nil }
                let text = row[index].trimmingCharacters(in: .whitespaces)
                return text.isEmpty ? nil : text
            }
            func number(_ index: Int?) -> Double? { value(index).flatMap(Double.init) }
            guard let stamp = value(time),
                  let t = Double(stamp) ?? dates.date(from: String(stamp.prefix(19)))?.timeIntervalSince1970
                  ?? value(utc).flatMap({ ISO8601DateFormatter().date(from: $0)?.timeIntervalSince1970 })
            else { continue }
            var lat = number(latitude), lon = number(longitude)
            if let pair = value(position)?.split(separator: ","), pair.count == 2 {
                lat = Double(pair[0].trimmingCharacters(in: .whitespaces))
                lon = Double(pair[1].trimmingCharacters(in: .whitespaces))
            }
            let message = NSMutableDictionary()
            message["timestamp"] = t
            message["latitude"] = lat
            message["longitude"] = lon
            message["altitude"] = number(altitude)
            message["groundspeed"] = number(speed)
            message["track"] = number(track)
            message["vertical_rate"] = number(vertical)
            if let code = value(squawk), code != "0" { message["squawk"] = code }
            if let name = value(callsign) {
                message["callsign"] = name
                flight.callsign = flight.callsign ?? name
            }
            flight.messages.append(message)
            if flight.icao24 == nil { flight.icao24 = value(icao24) }
            if flight.number == nil { flight.number = value(column("number")) }
            if flight.origin == nil { flight.origin = value(column("origin")) }
            if flight.destination == nil { flight.destination = value(column("destination")) }
        }
        return flight
    }

    /// The fields of a CSV line, with double-quoted fields holding commas.
    private static func fields(_ line: Substring) -> [String] {
        var result: [String] = []
        var current = ""
        var quoted = false
        for character in line {
            switch character {
            case "\"": quoted.toggle()
            case "," where !quoted:
                result.append(current)
                current = ""
            default: current.append(character)
            }
        }
        result.append(current)
        return result
    }
}
