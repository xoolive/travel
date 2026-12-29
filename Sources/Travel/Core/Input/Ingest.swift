import Foundation

/// Turns decoded JSON lines from jet1090 (Mode S / ADS-B) and ship162 (AIS)
/// into per-target series. Used for both files and live feeds.
/// Not thread-safe: use one builder per thread.
final class Builder {
    private static let aircraftChannels: [(String, Channel)] = [
        ("altitude", .altitude),
        ("selected_altitude", .selectedAltitude),
        ("selected_mcp", .selectedAltitude),
        ("groundspeed", .groundspeed),
        ("IAS", .ias),
        ("TAS", .tas),
        ("Mach", .mach),
        ("vertical_rate", .verticalRate),
        ("vrate_barometric", .vrateBarometric),
        ("vrate_inertial", .vrateInertial),
        ("track", .track),
        ("heading", .heading),
        ("roll", .roll),
        ("NACp", .nacp),
    ]
    private static let commB = ["bds40", "bds50", "bds60"]
    private static let shipChannels: [(String, Channel)] = [
        ("speed", .groundspeed),
        ("course", .track),
        ("heading", .heading),
    ]

    private var series: [Series] = []
    private var index: [String: Int] = [:]

    /// Returns what was collected so far and starts afresh.
    func take() -> [Series] {
        defer {
            series = []
            index = [:]
        }
        return series
    }

    func merge(_ batch: [Series]) {
        for item in batch {
            if let i = index[item.id] {
                series[i].append(item)
            } else {
                index[item.id] = series.count
                series.append(item)
            }
        }
    }

    /// Ingests a block of complete lines.
    func ingest(block: UnsafeRawBufferPointer) {
        guard let base = block.baseAddress else { return }
        var start = 0
        while start < block.count {
            let end: Int
            if let newline = memchr(base + start, 0x0A, block.count - start) {
                end = base.distance(to: UnsafeRawPointer(newline))
            } else {
                end = block.count
            }
            ingest(line: UnsafeRawBufferPointer(rebasing: block[start..<end]))
            start = end + 1
        }
    }

    func ingest(line: UnsafeRawBufferPointer) {
        guard line.count > 2, let base = line.baseAddress else { return }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)
        guard let message = try? JSONSerialization.jsonObject(with: data) as? NSDictionary else { return }
        ingest(message: message)
    }

    /// One decoded message, as a JSON line holds it.
    func ingest(message: NSDictionary) {
        guard let t = number(message, "timestamp") else { return }
        if let format = message["uf"] as? String {
            uplink(message, format: Int(format) ?? -1, t: t)
        } else if message["bearer"] is String {
            datalink(message, t: t)
        } else if let mmsi = message["mmsi"] as? NSNumber {
            ship(message, id: String(mmsi.int64Value), t: t)
        } else if let icao24 = message["icao24"] as? String {
            aircraft(message, id: icao24, t: t)
        }
    }

    private func slot(_ id: String, _ kind: Kind) -> Int {
        if let i = index[id] { return i }
        index[id] = series.count
        series.append(Series(id: id, kind: kind))
        return series.count - 1
    }

    private func number(_ dictionary: NSDictionary, _ key: String) -> Double? {
        (dictionary[key] as? NSNumber)?.doubleValue
    }

    private func text(_ dictionary: NSDictionary, _ key: String) -> String? {
        guard let value = (dictionary[key] as? String)?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty
        else { return nil }
        return value
    }

    private func aircraft(_ message: NSDictionary, id: String, t: Double) {
        aircraft(JSONMessage(dictionary: message), id: id, t: t)
    }

    /// The rows of Parquet columns (`Parquet.Batch`), read as jet1090's
    /// messages without building them.
    func ingest(batch: Parquet.Batch) {
        let time = Parquet.numberIndex["timestamp"]!
        let icao24 = Parquet.textIndex["icao24"]!
        var ids: [ArraySlice<UInt8>: String] = [:]
        for row in 0..<batch.count {
            let t = batch.number[time][row]
            guard !t.isNaN, let range = batch.ranges[icao24][row] else { continue }
            // Few aircraft, many rows: their addresses made once.
            let bytes = batch.text[icao24][range]
            let id = ids[bytes] ?? {
                let id = String(decoding: bytes, as: UTF8.self)
                ids[bytes] = id
                return id
            }()
            aircraft(Parquet.Row(batch: batch, row: row), id: id, t: t)
        }
    }

    private func aircraft<M: AircraftMessage>(_ message: M, id: String, t: Double) {
        let i = slot(id, .aircraft)
        series[i].activity.append(t)

        let callsign = message.text("callsign") ?? message.register("bds20")?.text("callsign")
        if let callsign, !callsign.contains("#") { series[i].name = callsign }
        if let squawk = message.text("squawk") { series[i].info.squawk = squawk }
        // Set by readers of other sources (Flightradar24), not by jet1090.
        if let registration = message.text("registration") { series[i].info.registration = registration }
        if let typecode = message.text("typecode") { series[i].info.typecode = typecode }
        let df = message.df
        // DF18 sent by the target itself (ADS-B without transponder): a
        // ground vehicle. TIS-B and ADS-R are aircraft relayed by the ground
        // (OpenSky's downloads have them).
        if df == 18, message.text("tisb")?.hasPrefix("ADSB_ES_NT") ?? true {
            series[i].info.isVehicle = true
        }
        // The strongest reception of this message, among receivers.
        if let level = message.rssi { series[i].info.rssi = level }
        // An all-call reply names the interrogator that asked for it.
        if df == 11, let code = message.interrogator ?? message.text("frame").flatMap(Self.allCallCode) {
            series[i].replies.append(InterrogatorReply(t: t, code: code))
        }

        // Another source (Flightradar24): kept apart until the recording's
        // gaps are known (Series.fillGaps).
        if message.isExternal {
            if let latitude = message.number("latitude"), let longitude = message.number("longitude") {
                series[i].external.append(Position(t: t, latitude: latitude, longitude: longitude, external: true))
            }
            for (key, channel) in Self.aircraftChannels {
                if let value = message.number(key) {
                    series[i].externalChannels[channel.rawValue, default: []].append(Sample(t: t, v: value))
                }
            }
            return
        }

        let surface = message.isSurface
        if let latitude = message.number("latitude"), let longitude = message.number("longitude") {
            series[i].positions.append(Position(t: t, latitude: latitude, longitude: longitude, surface: surface))
            // Surface position messages carry no altitude.
            if surface {
                series[i].channels[Channel.altitude.rawValue].append(Sample(t: t, v: 0))
            }
        }

        for (key, channel) in Self.aircraftChannels {
            if let value = message.number(key) {
                series[i].channels[channel.rawValue].append(Sample(t: t, v: value))
            }
        }
        // PROVISIONAL (see ~/bds50_60.md): this belongs in the decoder
        // (rs1090 Comm-B sanitising), not here. A reply the decoder could
        // read as several registers: keep the one reading that agrees with
        // what the aircraft broadcasts (ADS-B), none when that does not
        // settle it.
        guard message.hasRegisters else { return }
        let registers = Self.commB.compactMap { key in message.register(key).map { (key, $0) } }
        guard !registers.isEmpty else { return }
        let altitude = message.number("altitude")
        var kept = registers.filter { key, register in
            key != "bds60" || Self.plausibleSpeeds(register, altitude: altitude)
        }
        if kept.count > 1 {
            let speed = latest(.groundspeed, of: i, at: t)
            let track = latest(.track, of: i, at: t)
            kept = kept.filter { key, register in
                Self.agrees(key, register, groundspeed: speed, track: track, altitude: altitude)
            }
            if kept.count > 1 { kept = [] }
        }
        for (_, register) in kept {
            for (key, channel) in Self.aircraftChannels {
                if let value = register.number(key) {
                    series[i].channels[channel.rawValue].append(Sample(t: t, v: value))
                }
            }
        }
    }

    /// The latest value of a channel within 30 s before `t`.
    private func latest(_ channel: Channel, of i: Int, at t: Double) -> Double? {
        guard let sample = series[i].channels[channel.rawValue].last(where: { $0.t <= t }), t - sample.t <= 30 else { return nil }
        return sample.v
    }

    /// PROVISIONAL (see ~/bds50_60.md). Whether one reading of an ambiguous
    /// Comm-B reply agrees with the aircraft's own ADS-B ground speed and
    /// track.
    static func agrees<R: MessageFields>(_ key: String, _ register: R, groundspeed: Double?, track: Double?, altitude: Double?) -> Bool {
        func value(_ name: String) -> Double? { register.number(name) }
        func angle(_ a: Double, _ b: Double) -> Double { abs((a - b + 540).truncatingRemainder(dividingBy: 360) - 180) }
        switch key {
        case "bds50":
            if let gs = value("groundspeed"), let groundspeed, abs(gs - groundspeed) > 30 { return false }
            if let trk = value("track"), let track, angle(trk, track) > 15 { return false }
            return value("groundspeed") != nil || value("track") != nil
        case "bds60":
            if let heading = value("heading"), let track, angle(heading, track) > 40 { return false }
            return value("IAS") != nil || value("Mach") != nil
        case "bds40":
            guard let selected = value("selected_mcp") ?? value("selected_fms") else { return false }
            return selected.truncatingRemainder(dividingBy: 100) == 0 && (0...51_000).contains(selected)
        default:
            return false
        }
    }

    /// PROVISIONAL (see ~/bds50_60.md), to move into the decoder. A BDS 6,0
    /// reply whose Mach does not match its own IAS at the reply's altitude
    /// (standard atmosphere, within 0.05) is another register taken for 6,0:
    /// seen during climbs and descents, where the registers' contents overlap
    /// most.
    static func plausibleSpeeds<R: MessageFields>(_ register: R, altitude: Double?) -> Bool {
        guard let ias = register.number("IAS"),
              let mach = register.number("Mach"),
              let altitude, ias > 0 else { return true }
        let h = altitude * 0.3048
        let p = h < 11_000 ? 101_325 * pow(1 - 2.25577e-5 * h, 5.25588) : 22_632 * exp(-(h - 11_000) / 6341.6)
        let cas = ias * 0.514444
        let qc = 101_325 * (pow(1 + 0.2 * pow(cas / 340.294, 2), 3.5) - 1)
        let expected = sqrt(5 * (pow(qc / p + 1, 2.0 / 7) - 1))
        return abs(expected - mach) <= 0.05
    }

    /// Interrogations carry the target address in their parity; "ffffff"
    /// is the broadcast address of all-calls. A series created here has no
    /// activity: it only shows once the aircraft itself is heard.
    private func uplink(_ message: NSDictionary, format: Int, t: Double) {
        var target = message["icao24"] as? String
        let kind = message["kind"] as? String
        // ACAS broadcasts carry their sender in `icao24` now (with
        // `address_role: "sender"`), in `mid` before. Resolution messages
        // keep the addressed target in `icao24`.
        if format == 16, kind != "resolution", message["address_role"] == nil,
           let sender = message["mid"] as? String {
            target = sender
        }
        guard let target, target != "ffffff" else { return }
        let origin: Uplink.Origin
        switch format {
        case 0: origin = .acas
        case 16: origin = kind == "resolution" ? .resolution : .acas
        case 24: origin = .elm
        default: origin = .radar(Self.interrogator(message["interrogator"]))
        }
        let i = slot(target, .aircraft)
        series[i].uplinks.append(Uplink(t: t, uplinkFormat: format, origin: origin, register: text(message, "bds")))
    }

    /// The interrogator code of a DF 11 reply, from its frame: the parity
    /// field minus the CRC of the rest (0–15 → II, 17–79 → SI 1–63), for
    /// recordings made before jet1090 exported it. Only the first 56 bits
    /// count: some receivers store DF 11 frames 112 bits long.
    static func allCallCode(_ frame: String) -> String? {
        guard frame.count >= 14, let value = UInt64(frame.prefix(14), radix: 16) else { return nil }
        let data = UInt32(truncatingIfNeeded: value >> 24)
        var remainder: UInt32 = 0
        for bit in (0..<32).reversed() {
            remainder = (remainder << 1) | ((data >> UInt32(bit)) & 1)
            if remainder & 0x100_0000 != 0 { remainder ^= 0x1FF_F409 }
        }
        for _ in 0..<24 {
            remainder <<= 1
            if remainder & 0x100_0000 != 0 { remainder ^= 0x1FF_F409 }
        }
        let syndrome = Int(remainder ^ UInt32(truncatingIfNeeded: value & 0xFF_FFFF))
        switch syndrome {
        case 0..<16: return "II\(syndrome)"
        case 17...79: return "SI\(syndrome - 16)"
        default: return nil
        }
    }

    /// II and SI codes, written `"SI12"` now and `{"type": "SI", "value": 12}`
    /// in earlier jet1090 output; `SI0` and `invalid` are not allocated codes.
    static func interrogator(_ value: Any?) -> String? {
        var code = value as? String
        if let object = value as? NSDictionary, let type = object["type"] as? String,
           let number = object["value"] as? NSNumber {
            code = type + number.stringValue
        }
        guard let code, code != "SI0", code.hasPrefix("II") || code.hasPrefix("SI") else { return nil }
        return code
    }

    /// Reads the three layouts datalink has written: flat (current, with
    /// `icao24`, `direction` and the layers side by side), and the earlier
    /// `{"message": {"avlc": …}}` and `{"message": {"kind": "avlc", "data": …}}`.
    private func datalink(_ message: NSDictionary, t: Double) {
        if let airframes = message["airframes"] as? NSDictionary {
            relayed(message, airframes, t: t)
            return
        }
        // Airframes.io events in the earlier layout (datalink 0.3): the
        // aircraft under `aircraft`, the event under `message.airframes`.
        if let airframes = (message["message"] as? NSDictionary)?["airframes"] as? NSDictionary {
            let flat = NSMutableDictionary(dictionary: message)
            if let aircraft = message["aircraft"] as? NSDictionary {
                flat["icao24"] = aircraft["icao24"]
                flat["registration"] = aircraft["registration"]
            }
            relayed(flat, airframes, t: t)
            return
        }
        if let squitter = message["squitter"] as? NSDictionary {
            self.squitter(squitter, t: t)
        }
        let body = message["message"] as? NSDictionary
        guard let avlc = message["avlc"] as? NSDictionary ?? body.flatMap({ Self.layer($0, "avlc") })
        else {
            if let acars = message["acars"] as? NSDictionary { vhfAcars(message, acars, t: t) }
            return
        }
        let source = avlc["src"] as? NSDictionary
        let destination = avlc["dst"] as? NSDictionary
        let fromAircraft = (message["direction"] as? String).map { $0 == "downlink" }
            ?? (source?["addr_type"] as? String == "aircraft")
        let aircraft = message["icao24"] as? String
            ?? (message["aircraft"] as? NSDictionary)?["icao24"] as? String
            ?? (fromAircraft ? source : destination)?["icao24"] as? String
        guard let aircraft else { return }
        let station = message["station"] as? String ?? (fromAircraft ? destination : source)?["icao24"] as? String
        let hertz = ((message["metadata"] as? NSArray)?.firstObject as? NSDictionary)?["channel_hz"] as? NSNumber
            ?? (message["receiver"] as? NSDictionary)?["channel_hz"] as? NSNumber
        let channel = hertz.map { $0.doubleValue / 1e6 }

        // Layers carried by the frame: beside `avlc` now, in its payload before.
        let payload = avlc["payload"] as? NSDictionary
        func carried(_ name: String) -> NSDictionary? {
            message[name] as? NSDictionary ?? payload.flatMap { Self.layer($0, name) }
        }

        // The innermost known layer names the message.
        var summary = "Frame"
        var text: String?
        if let acars = carried("acars") {
            let label = acars["label"] as? String ?? ""
            summary = "ACARS \(label)".trimmingCharacters(in: .whitespaces)
            text = (acars["msg_text"] ?? acars["text"] ?? acars["message"]) as? String
        } else if let x25 = carried("x25") {
            summary = "X.25 " + (x25["packet_type"] as? String ?? "packet")
        } else if carried("xid") != nil {
            summary = "XID"
        } else if let payload {
            summary = ((payload["kind"] ?? payload.allKeys.first) as? String)?.uppercased() ?? summary
        } else if let control = avlc["lcf"] as? String {
            // Flat layouts name the frame type, with its function beside it.
            if let function = (avlc["sfunc"] ?? avlc["mfunc"] ?? avlc["ufunc"]) as? String {
                summary = Self.spaced(function)
            } else {
                summary = ["S": "Supervisory", "I": "Information", "U": "Unnumbered"][control] ?? "Frame"
            }
        } else if let control = avlc["lcf"] as? NSDictionary {
            if let supervisory = control["S"] as? NSDictionary {
                summary = (supervisory["sfunc"] as? String).map(Self.spaced) ?? "Supervisory"
            } else if control["I"] != nil {
                summary = "Information"
            } else if let unnumbered = control["U"] as? NSDictionary {
                summary = (unnumbered["mfunc"] as? String).map(Self.spaced) ?? "Unnumbered"
            }
        }

        let arinc = message["arinc622"] as? NSDictionary
        if let arinc { summary += " · " + Self.application(arinc) }
        // `station_latitude` and `station_longitude` now; coordinates at the
        // end of `station_name` in earlier output.
        var stationPosition: LatLon?
        if let latitude = number(message, "station_latitude"), let longitude = number(message, "station_longitude") {
            stationPosition = LatLon(latitude: latitude, longitude: longitude)
        } else if let name = self.text(message, "station_name") {
            // Coordinates in the name in earlier output, or an airport code.
            stationPosition = Self.coordinates(in: name) ?? Airports.position(of: name)
        }
        if let station, let name = self.text(message, "station_name"), let place = stationPosition {
            let full = self.text(message, "station_full_name")
            groundStation(StationReport(
                t: t, key: station, code: name.split(separator: " ").first.map(String.init) ?? station.uppercased(),
                position: place,
                details: (["VDL2", station.uppercased(), name.contains(" ") ? name : nil, full].compactMap { $0 }).joined(separator: " · ")
            ))
        }

        let i = slot(aircraft, .aircraft)
        series[i].datalink.append(DatalinkMessage(
            t: t, channel: channel, station: station,
            stationName: self.text(message, "station_name") ?? arinc.flatMap { self.text($0, "atsu_address") },
            stationPosition: stationPosition,
            fromAircraft: fromAircraft, summary: summary, text: text,
            lines: arinc.map { DatalinkText.lines($0, fromAircraft: fromAircraft) } ?? [],
            intent: arinc.map(DatalinkText.intent) ?? []
        ))
        let reported = arinc.map { adsc($0, into: i, t: t) } ?? false
        kinematics(message, into: i, t: t, position: !reported)
    }

    /// Classic VHF ACARS (`datalink vhf`): no VDL2 envelope, and the aircraft
    /// named by its registration only, unless an address comes along.
    private func vhfAcars(_ message: NSDictionary, _ acars: NSDictionary, t: Double) {
        let registration = (message["registration"] ?? acars["registration"] ?? acars["reg"]) as? String
        let id: String
        if let address = message["icao24"] as? String {
            id = address
        } else if let registration {
            let cleaned = registration.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            guard !cleaned.isEmpty else { return }
            id = Series.registrationPrefix + cleaned.uppercased()
        } else {
            return
        }
        let hertz = ((message["metadata"] as? NSArray)?.firstObject as? NSDictionary)?["channel_hz"] as? NSNumber
        let fromAircraft = (message["direction"] as? String).map { $0 == "downlink" } ?? true
        let label = acars["label"] as? String ?? ""
        let i = slot(id, .aircraft)
        series[i].datalink.append(DatalinkMessage(
            t: t, channel: hertz.map { $0.doubleValue / 1e6 }, station: nil, stationName: nil, stationPosition: nil,
            fromAircraft: fromAircraft,
            summary: "ACARS \(label)".trimmingCharacters(in: .whitespaces),
            text: (acars["msg_text"] ?? acars["text"] ?? acars["message"]) as? String
        ))
    }

    private func groundStation(_ report: StationReport) {
        series[slot(Series.groundStations, .aircraft)].stations.append(report)
    }

    /// An ACARS squitter (label SQ), as decoded by datalink: the station
    /// code, its airport and, from version 2, where it is.
    private func squitter(_ squitter: NSDictionary, t: Double) {
        guard let station = text(squitter, "station"),
              let latitude = number(squitter, "latitude"), let longitude = number(squitter, "longitude"),
              abs(latitude) <= 90, abs(longitude) <= 180
        else { return }
        let provider = text(squitter, "provider")
        let frequency = number(squitter, "frequency_mhz").map { String(format: "%.3f MHz", $0) }
        let details = [provider, text(squitter, "link"), frequency, "station \(station)"].compactMap { $0 }
        groundStation(StationReport(
            t: t, key: [provider, station].compactMap { $0 }.joined(separator: " "),
            code: text(squitter, "airport") ?? station,
            position: LatLon(latitude: latitude, longitude: longitude),
            details: "ACARS squitter · " + details.joined(separator: " · ")
        ))
    }

    /// Reads `43°36'N 001°24'E`, as written at the end of station names.
    private static func coordinates(in name: String) -> LatLon? {
        let pattern = #/(\d+)°(\d+)'([NS])\s+(\d+)°(\d+)'([EW])/#
        guard let match = name.firstMatch(of: pattern),
              let latD = Double(match.1), let latM = Double(match.2),
              let lonD = Double(match.4), let lonM = Double(match.5)
        else { return nil }
        let latitude = (latD + latM / 60) * (match.3 == "S" ? -1 : 1)
        let longitude = (lonD + lonM / 60) * (match.6 == "W" ? -1 : 1)
        return LatLon(latitude: latitude, longitude: longitude)
    }

    /// The application of an ARINC 622 message, from its interline message identifier.
    private static func application(_ arinc: NSDictionary) -> String {
        let imi = arinc["imi"] as? String ?? ""
        let names = ["ADS": "ADS-C", "DIS": "ADS-C disconnect", "AT1": "CPDLC", "CR1": "CPDLC logon",
                     "CC1": "CPDLC connect", "DR1": "CPDLC disconnect", "AB1": "AOC"]
        return names[imi] ?? "ARINC 622 \(imi)"
    }

    private static let positionReports = [
        "basic_report", "emergency_basic_report", "lateral_deviation_change_event",
        "vertical_rate_change_event", "altitude_range_event", "waypoint_change_event",
    ]

    /// Reads the tags of an ADS-C report (`arinc622.payload.adsc`); returns
    /// whether it gave a position.
    private func adsc(_ arinc: NSDictionary, into i: Int, t: Double) -> Bool {
        guard let tags = (arinc["payload"] as? NSDictionary)?["adsc"] as? NSArray else { return false }
        var found = false
        // Reports are stamped in seconds past the hour, before reception.
        var at = t
        for case let tag as NSDictionary in tags {
            if let callsign = (tag["flight_id"] as? NSDictionary).flatMap({ text($0, "callsign") }) {
                series[i].name = callsign
            }
            // Event and emergency reports share the layout of the basic report.
            if let basic = Self.positionReports.lazy.compactMap({ tag[$0] as? NSDictionary }).first,
               let latitude = number(basic, "latitude"), let longitude = number(basic, "longitude"),
               abs(latitude) <= 90, abs(longitude) <= 180 {
                if let seconds = number(basic, "timestamp_seconds_past_hour") {
                    var stamp = (t / 3600).rounded(.down) * 3600 + seconds
                    if stamp > t + 60 { stamp -= 3600 }
                    if t - stamp < 3600 { at = stamp }
                }
                series[i].reported.append(Position(t: at, latitude: latitude, longitude: longitude))
                series[i].activity.append(at)
                if let altitude = number(basic, "altitude_ft") {
                    series[i].channels[Channel.altitude.rawValue].append(Sample(t: at, v: altitude))
                }
                found = true
            }
            if let earth = tag["earth_reference_data"] as? NSDictionary {
                collect(earth, [("true_track_degrees", .track), ("ground_speed_kt", .groundspeed),
                                ("vertical_speed_ft_per_min", .verticalRate)], into: i, t: at)
            }
            if let air = tag["air_reference_data"] as? NSDictionary {
                collect(air, [("true_heading_degrees", .heading), ("mach", .mach)], into: i, t: at)
            }
        }
        return found
    }

    /// A message relayed from Airframes.io, on any bearer (VDL2, VHF ACARS,
    /// HFDL…). Its `kinematics` give a coarse position of the aircraft.
    private func relayed(_ message: NSDictionary, _ airframes: NSDictionary, t: Double) {
        let payload = airframes["payload"] as? NSDictionary ?? [:]
        // Squitters are broadcast by ground stations: no aircraft involved.
        if let squitter = (airframes["app"] as? NSDictionary)?["squitter"] as? NSDictionary {
            self.squitter(squitter, t: t)
            return
        }
        let source = airframes["src"] as? NSDictionary
        let destination = airframes["dst"] as? NSDictionary
        let fromHex = (payload["from_hex"] as? String)?.lowercased()
        let toHex = (payload["to_hex"] as? String)?.lowercased()
        guard let aircraft = (message["icao24"] as? String)?.lowercased()
                ?? (payload["airframe"] as? NSDictionary).flatMap({ ($0["icao"] as? String)?.lowercased() })
        else { return }
        let fromAircraft: Bool
        switch (source?["addr_type"] as? String, payload["link_direction"] as? String) {
        case ("aircraft", _), (_, "downlink"): fromAircraft = true
        case ("ground_station", _), (_, "uplink"): fromAircraft = false
        default: fromAircraft = toHex != aircraft
        }
        let station = (fromAircraft ? destination : source)?["icao24"] as? String ?? (fromAircraft ? toHex : fromHex)

        let bearer = (message["bearer"] as? String).flatMap { $0 == "unknown" ? nil : $0.uppercased() }
        let label = (payload["label"] as? String)?.trimmingCharacters(in: .whitespaces)
        var summary = ["ACARS", label].compactMap { $0 }.joined(separator: " ")
        // The decoded application, such as atis_request, when it is not plain text.
        let application = airframes["app"] as? NSDictionary
        let arinc = application?["arinc622"] as? NSDictionary
        if let arinc {
            summary += " · " + Self.application(arinc)
        } else if let app = application?.allKeys.first as? String, app != "text" {
            summary += " · " + app.replacingOccurrences(of: "_", with: " ").capitalized(with: nil)
        }
        if let bearer, !["VDL2", "ACARS", "DECODED"].contains(bearer) { summary = "\(bearer) \(summary)" }

        let i = slot(aircraft, .aircraft)
        series[i].relayedCount += 1
        if let registration = text(message, "registration") ?? text(payload, "tail"), series[i].info.registration == nil {
            series[i].info.registration = registration
        }
        // Airframes gives the ground station's address only: placed from
        // datalink's VDL2 station table when it knows it.
        let known = GroundStations.station(station)
        series[i].datalink.append(DatalinkMessage(
            t: t, channel: number(payload, "frequency"), station: station,
            stationName: arinc.flatMap { text($0, "atsu_address") } ?? known?.name,
            stationPosition: known?.position,
            fromAircraft: fromAircraft, summary: summary, text: text(payload, "text"),
            lines: arinc.map { DatalinkText.lines($0, fromAircraft: fromAircraft) } ?? [],
            intent: arinc.map(DatalinkText.intent) ?? []
        ))
        // An ADS-C report is more precise and more recent than what
        // `kinematics` holds, which Airframes.io flight tracking overrides.
        let reported = arinc.map { adsc($0, into: i, t: t) } ?? false
        kinematics(message, into: i, t: t, position: !reported)
    }

    /// Where the aircraft reported itself, in a datalink message: ADS-C and
    /// CPDLC position reports, AOC and label 32 positions, VDL2 XID, HFDL,
    /// or Airframes.io flight tracking (`airframes_flight`, coarse).
    private func kinematics(_ message: NSDictionary, into i: Int, t: Double, position wanted: Bool = true) {
        guard let kinematics = message["kinematics"] as? NSDictionary else { return }
        let origin = kinematics["derived_from"] as? String
        // Squitters give the position of the ground station.
        guard origin != "squitter", wanted else { return }
        if let position = kinematics["position"] as? NSDictionary,
           let latitude = number(position, "latitude"), let longitude = number(position, "longitude"),
           abs(latitude) <= 90, abs(longitude) <= 180, latitude != 0 || longitude != 0 {
            series[i].reported.append(Position(t: t, latitude: latitude, longitude: longitude))
            series[i].activity.append(t)
        }
        if let track = number(kinematics, "track") {
            series[i].channels[Channel.track.rawValue].append(Sample(t: t, v: track))
        }
        // Airframes.io tracking altitudes are sometimes ten times too large.
        if origin != "airframes_flight", let altitude = number(kinematics, "altitude_ft"), (-2000...60000).contains(altitude) {
            series[i].channels[Channel.altitude.rawValue].append(Sample(t: t, v: altitude))
        }
        if let speed = number(kinematics, "ground_speed_knots") {
            series[i].channels[Channel.groundspeed.rawValue].append(Sample(t: t, v: speed))
        }
    }

    /// A protocol layer, written `{"avlc": {…}}` now and
    /// `{"kind": "avlc", "data": {…}}` in older recordings.
    private static func layer(_ container: NSDictionary, _ name: String) -> NSDictionary? {
        if let layer = container[name] as? NSDictionary { return layer }
        if container["kind"] as? String == name { return container["data"] as? NSDictionary }
        return nil
    }

    /// "ReceiveReady" becomes "Receive ready".
    private static func spaced(_ name: String) -> String {
        var result = ""
        for character in name {
            if character.isUppercase, !result.isEmpty { result.append(" ") }
            result.append(result.isEmpty ? character : Character(character.lowercased()))
        }
        return result
    }

    private func ship(_ message: NSDictionary, id: String, t: Double) {
        let i = slot(id, .ship)
        series[i].activity.append(t)

        if let name = text(message, "shipname") ?? text(message, "name") { series[i].name = name }
        var info = Info()
        info.radioCallsign = text(message, "callsign")
        info.shipType = text(message, "ship_type") ?? text(message, "mmsi_type").flatMap { $0 == "Ship" ? nil : $0 }
        info.destination = text(message, "destination")
        info.status = text(message, "status")
        info.flag = text(message, "flag")
        info.country = text(message, "country")
        series[i].info.merge(info)

        if let latitude = number(message, "latitude"), let longitude = number(message, "longitude"),
           abs(latitude) <= 90, abs(longitude) <= 180 {
            series[i].positions.append(Position(t: t, latitude: latitude, longitude: longitude))
        }
        collect(message, Self.shipChannels, into: i, t: t)
    }

    private func collect(_ dictionary: NSDictionary, _ keys: [(String, Channel)], into i: Int, t: Double) {
        for (key, channel) in keys {
            if let value = number(dictionary, key) {
                series[i].channels[channel.rawValue].append(Sample(t: t, v: value))
            }
        }
    }
}

/// Values of a message (or of one of its Comm-B registers) by jet1090's keys.
protocol MessageFields {
    func number(_ key: String) -> Double?
    /// Trimmed, nil when empty.
    func text(_ key: String) -> String?
}

/// What `Builder` reads of an aircraft's message.
protocol AircraftMessage: MessageFields {
    associatedtype Register: MessageFields
    /// Comm-B registers given apart (`bds20`, `bds40`…).
    func register(_ key: String) -> Register?
    /// Whether some register may be given apart.
    var hasRegisters: Bool { get }
    var df: Int? { get }
    /// The strongest reception among receivers.
    var rssi: Double? { get }
    /// The interrogator jet1090 named (DF11).
    var interrogator: String? { get }
    /// From another source (Flightradar24).
    var isExternal: Bool { get }
    /// A surface position (BDS 0,6).
    var isSurface: Bool { get }
}

/// A JSON line's object.
struct JSONMessage: AircraftMessage {
    let dictionary: NSDictionary

    func number(_ key: String) -> Double? { (dictionary[key] as? NSNumber)?.doubleValue }

    func text(_ key: String) -> String? {
        guard let value = (dictionary[key] as? String)?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        return value
    }

    func register(_ key: String) -> JSONMessage? { (dictionary[key] as? NSDictionary).map(JSONMessage.init) }
    var hasRegisters: Bool { true }
    var df: Int? { (dictionary["df"] as? String).flatMap { Int($0) } }

    var rssi: Double? {
        guard let metadata = dictionary["metadata"] as? NSArray else { return nil }
        return metadata.compactMap { (($0 as? NSDictionary)?["rssi"] as? NSNumber)?.doubleValue }.max()
    }

    var interrogator: String? { Builder.interrogator(dictionary["interrogator"]) }
    var isExternal: Bool { dictionary["travel_external"] != nil }
    var isSurface: Bool { dictionary["bds"] as? String == "06" }
}
