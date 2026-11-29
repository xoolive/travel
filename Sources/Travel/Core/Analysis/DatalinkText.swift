import Foundation

/// One line of a decoded datalink application, as tangram's datalink
/// summaries show it (`tangram_datalink/summary/Cpdlc.vue` and `Adsc.vue`,
/// ported as they are): a short label (`uplink #23`, `report`) and the
/// phrase, whose values are told apart from the template's text.
struct DatalinkLine: Sendable, Equatable {
    struct Part: Sendable, Equatable {
        var text: String
        /// A value filled into the template (FL280), not its fixed text.
        var isValue = false
    }

    var meta: String
    var parts: [Part]

    var text: String { parts.map(\.text).joined() }
}

/// Renders the ARINC 622 applications decoded by datalink (the `arinc622`
/// object of its JSON output): CPDLC elements filled from their bodies,
/// ADS-C tags one line each.
enum DatalinkText {
    /// The lines of an `arinc622` object. `fromAircraft`: when datalink gives
    /// both an uplink and a downlink reading (direction unknown to it), the
    /// one matching who sent it; tangram shows both.
    static func lines(_ arinc: NSDictionary, fromAircraft: Bool?) -> [DatalinkLine] {
        guard let payload = arinc["payload"] as? NSDictionary else { return [] }
        if arinc["imi"] as? String == "DIS", let reason = payload["adsc_disconnect"] as? String {
            return [line("disconnect", label(reason))]
        }
        if let cpdlc = payload["cpdlc"] as? NSDictionary { return Cpdlc.rows(cpdlc, fromAircraft: fromAircraft) }
        if let tags = payload["adsc"] as? [Any] { return Adsc.rows(tags) }
        return []
    }

    static func line(_ meta: String, _ detail: String) -> DatalinkLine {
        DatalinkLine(meta: meta, parts: [.init(text: detail)])
    }

    static func label(_ value: String) -> String { value.replacingOccurrences(of: "_", with: " ") }

    /// Numbers as JavaScript prints them: 280, 0.5.
    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }

    static func fixed(_ value: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", value) }

    static func double(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }
}

// MARK: CPDLC (Cpdlc.vue)

extension DatalinkText {
    enum Cpdlc {
        static func controlLabel(_ kind: String) -> String {
            switch kind {
            case "connect_request": "connect request"
            case "connect_confirm": "connect confirm"
            case "disconnect_request": "disconnect request"
            default: label(kind)
            }
        }

        static func primitive(_ value: Any?) -> String? {
            switch value {
            case nil, is NSNull: return nil
            case let text as String: return text
            case let number as NSNumber:
                if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
                return DatalinkText.number(number.doubleValue)
            default: return nil
            }
        }

        static func formatTime(_ value: NSDictionary) -> String? {
            guard let hour = double(value["hour"]), let minute = double(value["minute"]) else { return nil }
            let second = double(value["second"])
            return String(format: "%02d%02d", Int(hour), Int(minute)) + (second.map { String(format: "%02d", Int($0)) } ?? "") + "Z"
        }

        static func formatVariant(_ kind: String, _ data: Any?) -> String? {
            let direct = primitive(data)
            let value = double(data)
            func with(_ suffix: String) -> String? { direct.map { "\($0)\(suffix)" } }
            switch kind {
            case "flight_level": return direct.map { "FL\($0)" }
            case "flight_level_metric": return direct.map { "FL\($0)m" }
            case "qnh_feet", "qfe_feet", "gnss_feet": return with(" ft")
            case "qnh_meters", "qfe_meters", "gnss_meters": return with(" m")
            case "icao", "designation", "name", "fix_name", "navaid", "airport": return direct
            case "hf_khz": return with(" kHz")
            case "vhf_khz": return value.map { fixed($0 / 1000, 3) + " MHz" } ?? direct
            case "indicated_knots", "true_knots", "ground_knots": return with(" kt")
            case "indicated_kmh", "true_kmh", "ground_kmh": return with(" km/h")
            case "mach", "mach_large": return value.map { "M" + fixed($0 / 100, 2) } ?? direct
            case "nm", "nautical_miles": return with(" nm")
            case "km", "kilometers": return with(" km")
            case "feet_per_minute": return with(" fpm")
            case "meters_per_minute": return with(" m/min")
            case "in_hg_hundredths": return value.map { fixed($0 / 100, 2) + " inHg" } ?? direct
            case "hecto_pascals": return with(" hPa")
            case "magnetic": return with("°M")
            case "true": return with("°T")
            case "latitude_longitude":
                guard let data = data as? NSDictionary else { return direct }
                guard let latitude = double(data["latitude"]), let longitude = double(data["longitude"]) else { return nil }
                return "\(fixed(latitude, 2))° \(fixed(longitude, 2))°"
            default:
                return direct ?? "\(label(kind)) \(formatValue(data))"
            }
        }

        static func formatValue(_ value: Any?) -> String {
            if let direct = primitive(value) { return direct }
            if let array = value as? [Any] { return array.map(formatValue).joined(separator: " / ") }
            guard let object = value as? NSDictionary else { return "—" }
            if let time = formatTime(object) { return time }
            let entries = object.compactMap { key, value in (key as? String).map { ($0, value) } }
            if entries.count == 1 {
                let (kind, data) = entries[0]
                return formatVariant(kind, data) ?? label(kind)
            }
            // JavaScript keeps the keys' order; JSON objects arrive unordered here.
            return entries.sorted { $0.0 < $1.0 }.map { "\(label($0.0)) \(formatValue($0.1))" }.joined(separator: " · ")
        }

        static func resolveSlot(_ element: NSDictionary, _ slot: String) -> Any? {
            guard let body = element["body"] as? NSDictionary, body.count == 1,
                  let kind = body.allKeys.first as? String else { return nil }
            let data = body[kind]
            if kind == slot { return data }
            return (data as? NSDictionary)?[slot]
        }

        static func render(_ element: NSDictionary) -> [DatalinkLine.Part] {
            let fragments = element["fragments"] as? [NSDictionary] ?? []
            guard !fragments.isEmpty else {
                let name = element["catalog_name"] as? String
                return [.init(text: name?.isEmpty == false ? name! : "element \(primitive(element["id"]) ?? "?")")]
            }
            return fragments.map { fragment in
                if let text = fragment["text"] as? String { return .init(text: text) }
                let slot = fragment["value"] as? String ?? ""
                let value = resolveSlot(element, slot)
                return .init(text: value == nil ? "\(label(slot))?" : formatValue(value), isValue: true)
            }
        }

        static func sideRows(_ side: Any?, _ direction: String) -> [DatalinkLine] {
            let elements = (side as? NSDictionary)?["elements"] as? [NSDictionary] ?? []
            return elements.map { element in
                let additional = (element["is_additional"] as? Bool) == true
                return DatalinkLine(meta: "\(controlLabel(direction)) \(additional ? "+" : "#")\(primitive(element["id"]) ?? "?")",
                                    parts: render(element))
            }
        }

        static func rows(_ payload: NSDictionary, fromAircraft: Bool?) -> [DatalinkLine] {
            var out: [DatalinkLine] = []
            let both = payload["downlink"] != nil && payload["uplink"] != nil
            if payload["downlink"] != nil, !both || fromAircraft != false {
                out += sideRows(payload["downlink"], "downlink")
            }
            if payload["uplink"] != nil, !both || fromAircraft != true {
                out += sideRows(payload["uplink"], "uplink")
            }
            let control = payload["control"]
            if let control = control as? NSDictionary {
                let kind = control["connect_request"] != nil ? "connect_request" : "connect_confirm"
                if let message = (control[kind] as? NSDictionary)?["message"] {
                    out += sideRows(message, kind)
                }
                if out.isEmpty { out.append(line("control", controlLabel(kind))) }
            } else if let control = control as? String, out.isEmpty {
                out.append(line("control", controlLabel(control)))
            }
            return out
        }
    }
}

// MARK: ADS-C projected intent

extension DatalinkText {
    /// Where an ADS-C report says the aircraft is going: from the reported
    /// position, each intermediate projected intent point is a leg from the
    /// previous point (a distance along a true track: the first one leads to
    /// the predicted route's next waypoint), then the fixed projected point.
    /// Without intent, the predicted route (next, next+1). Empty otherwise.
    static func intent(_ arinc: NSDictionary) -> [LatLon] {
        guard let tags = (arinc["payload"] as? NSDictionary)?["adsc"] as? [Any],
              let report = tags.lazy.compactMap(Adsc.positionReport).first,
              let latitude = double(report["latitude"]), let longitude = double(report["longitude"]) else { return [] }
        let start = LatLon(latitude: latitude, longitude: longitude)
        var path = [start]
        var fixed: LatLon?
        for case let tag as NSDictionary in tags {
            if let leg = tag["intermediate_projection"] as? NSDictionary,
               let distance = double(leg["distance_nm"]), let track = double(leg["track_degrees"]) {
                path.append(Geo.destination(path[path.count - 1], bearing: track, distance: distance * 1852))
            }
            if let point = tag["fixed_projection"] as? NSDictionary,
               let latitude = double(point["latitude"]), let longitude = double(point["longitude"]) {
                fixed = LatLon(latitude: latitude, longitude: longitude)
            }
        }
        if let fixed { path.append(fixed) }
        if path.count > 1 { return path }
        // The predicted route instead.
        guard let route = tags.lazy.compactMap({ ($0 as? NSDictionary)?["predicted_route"] as? NSDictionary }).first,
              let nextLatitude = double(route["next_latitude"]), let nextLongitude = double(route["next_longitude"])
        else { return [] }
        path.append(LatLon(latitude: nextLatitude, longitude: nextLongitude))
        if let latitude = double(route["next_next_latitude"]), let longitude = double(route["next_next_longitude"]) {
            path.append(LatLon(latitude: latitude, longitude: longitude))
        }
        return path
    }
}

// MARK: ADS-C (Adsc.vue)

extension DatalinkText {
    enum Adsc {
        static let flightLevelMinFeet = 10_000.0

        static func formatAltitude(_ feet: Double) -> String {
            feet < flightLevelMinFeet ? "\(Int(feet.rounded())) ft" : "FL\(Int((feet / 100).rounded()))"
        }

        static func formatSigned(_ value: Double, _ suffix: String) -> String {
            "\(value > 0 ? "+" : "")\(Int(value.rounded()))\(suffix)"
        }

        static func position(_ report: NSDictionary) -> String {
            guard let latitude = double(report["latitude"]), let longitude = double(report["longitude"]) else { return "position?" }
            return (["\(fixed(latitude, 2))° \(fixed(longitude, 2))°", double(report["altitude_ft"]).map(formatAltitude)]
                .compactMap { $0 }).joined(separator: " ")
        }

        static func formatEta(_ secondsPastHour: Double, _ reference: Double?) -> String {
            guard let reference else {
                let normalized = ((Int(secondsPastHour.rounded()) % 3600) + 3600) % 3600
                return String(format: "ETA :%02d:%02d", normalized / 60, normalized % 60)
            }
            let delta = (secondsPastHour.truncatingRemainder(dividingBy: 3600) - reference.truncatingRemainder(dividingBy: 3600) + 3600)
                .truncatingRemainder(dividingBy: 3600)
            return "+\(Int((delta / 60).rounded()))m"
        }

        static func reportMeta(_ report: NSDictionary) -> String {
            let bits = [
                primitive(report["position_accuracy_code"]).map { "pac \($0)" },
                (report["nav_redundancy_ok"] as? Bool) == false ? "nav degraded" : nil,
                (report["tcas_ok"] as? Bool) == false ? "tcas off" : nil,
            ].compactMap { $0 }
            return bits.isEmpty ? "" : " (\(bits.joined(separator: ", ")))"
        }

        static func primitive(_ value: Any?) -> String? { Cpdlc.primitive(value) }

        static func routePoint(_ latitude: Double, _ longitude: Double, _ altitude: Double?, _ eta: Double?, _ reference: Double?) -> String {
            ["\(fixed(latitude, 2))° \(fixed(longitude, 2))°", altitude.map(formatAltitude), eta.map { formatEta($0, reference) }]
                .compactMap { $0 }.joined(separator: " ")
        }

        static func routeRows(_ route: NSDictionary, _ reference: Double?) -> [DatalinkLine] {
            var rows: [DatalinkLine] = []
            if let latitude = double(route["next_latitude"]), let longitude = double(route["next_longitude"]) {
                rows.append(line("next", routePoint(latitude, longitude, double(route["next_altitude_ft"]),
                                                    double(route["next_eta_seconds"]), reference)))
            }
            if let latitude = double(route["next_next_latitude"]), let longitude = double(route["next_next_longitude"]) {
                rows.append(line("next+1", routePoint(latitude, longitude, double(route["next_next_altitude_ft"]), nil, nil)))
            }
            return rows
        }

        static func earthReference(_ value: NSDictionary) -> String {
            let parts = [
                (value["track_invalid"] as? Bool) == true ? nil : double(value["true_track_degrees"]).map { "\(Int($0.rounded()))°" },
                double(value["ground_speed_kt"]).map { "\(Int($0.rounded())) kt" },
                double(value["vertical_speed_ft_per_min"]).flatMap { $0 == 0 ? nil : formatSigned($0, " fpm") },
            ].compactMap { $0 }
            return parts.isEmpty ? "track data" : "track \(parts.joined(separator: " "))"
        }

        static func airReference(_ value: NSDictionary) -> String {
            let parts = [
                (value["heading_invalid"] as? Bool) == true ? nil : double(value["true_heading_degrees"]).map { "\(Int($0.rounded()))°" },
                double(value["mach"]).map { "M" + fixed($0, 3) },
                double(value["vertical_speed_ft_per_min"]).flatMap { $0 == 0 ? nil : formatSigned($0, " fpm") },
            ].compactMap { $0 }
            return parts.isEmpty ? "heading data" : "heading \(parts.joined(separator: " "))"
        }

        static func meteo(_ value: NSDictionary) -> String {
            var wind: String?
            if let speed = double(value["wind_speed_kt"]), let direction = double(value["wind_direction_true_degrees"]),
               (value["wind_direction_invalid"] as? Bool) != true {
                wind = "wind \(Int(direction.rounded()))°/\(Int(speed.rounded())) kt"
            }
            let parts = [wind, double(value["temperature_c"]).map { formatSigned($0, "°C") }].compactMap { $0 }
            return parts.isEmpty ? "meteo data" : parts.joined(separator: " ")
        }

        static func group(_ group: Any) -> String {
            if group as? String == "waypoint_change" { return "waypoint change" }
            guard let group = group as? NSDictionary else { return "?" }
            if group["flight_id"] != nil { return "flight id" }
            if group["predicted_route"] != nil { return "route" }
            if group["earth_reference_data"] != nil { return "earth ref" }
            if group["air_reference_data"] != nil { return "air ref" }
            if group["meteo_data"] != nil { return "meteo" }
            if group["airframe_id"] != nil { return "airframe" }
            if let change = group["lateral_deviation_change"] as? NSDictionary {
                return "lat dev >\(primitive(change["threshold_nm"]) ?? "?") nm"
            }
            if let change = group["vertical_speed_change"] as? NSDictionary {
                return "vs \(double(change["threshold_ft_per_min"]).map { formatSigned($0, " fpm") } ?? "?")"
            }
            if let range = group["altitude_range"] as? NSDictionary {
                return "alt \(double(range["floor_ft"]).map(formatAltitude) ?? "?")-\(double(range["ceiling_ft"]).map(formatAltitude) ?? "?")"
            }
            let intent = group["aircraft_intent_data"] as? NSDictionary
            return "intent +\(primitive(intent?["projection_time_mins"]) ?? "?")m"
        }

        static func contractFeatures(_ groups: Any?) -> String? {
            let labels = (groups as? [Any] ?? []).map(group)
            return labels.isEmpty ? nil : "request \(labels.joined(separator: ", "))"
        }

        static func contractRows(_ tag: NSDictionary) -> [DatalinkLine] {
            if let data = tag["event_contract_request"] as? NSDictionary {
                return [line("event contract", ["#\(primitive(data["contract_number"]) ?? "?")", contractFeatures(data["events"])]
                    .compactMap { $0 }.joined(separator: " · "))]
            }
            let periodic = tag["periodic_contract_request"] as? NSDictionary
            guard let data = periodic ?? tag["emergency_periodic_contract_request"] as? NSDictionary else { return [] }
            return [line(periodic != nil ? "periodic contract" : "emergency contract",
                         ["#\(primitive(data["contract_number"]) ?? "?")", "every \(primitive(data["report_interval_secs"]) ?? "?")s",
                          contractFeatures(data["requested_groups"])].compactMap { $0 }.joined(separator: " · "))]
        }

        static func enumLabel(_ value: Any?) -> String {
            if let text = value as? String { return label(text) }
            let unknown = (value as? NSDictionary)?["unknown"] as? NSDictionary
            if let code = unknown?["code"] { return "unknown (code \(primitive(code) ?? "?"))" }
            return "unknown (tag \(primitive(unknown?["tag"]) ?? "?"))"
        }

        static func noncompliance(_ value: NSDictionary) -> String {
            let groups = (value["groups"] as? [NSDictionary] ?? []).map { enumLabel($0["noncompliant_tag"]) }
            let text = ["request #\(primitive(value["contract_request_number"]) ?? "?")", groups.isEmpty ? nil : groups.joined(separator: ", ")]
                .compactMap { $0 }.joined(separator: " · ")
            return text.isEmpty ? "contract cannot be satisfied" : text
        }

        static let positionTags = [
            ("basic_report", "report"), ("emergency_basic_report", "emergency"),
            ("lateral_deviation_change_event", "lat dev"), ("vertical_rate_change_event", "vs event"),
            ("altitude_range_event", "alt range"), ("waypoint_change_event", "waypoint"),
        ]

        static func positionReport(_ tag: Any) -> NSDictionary? {
            guard let tag = tag as? NSDictionary else { return nil }
            return positionTags.lazy.compactMap { tag[$0.0] as? NSDictionary }.first
        }

        static func rows(for tag: Any, reference: Double?) -> [DatalinkLine] {
            if tag as? String == "cancel_emergency_mode" { return [line("emergency", "cancel emergency mode")] }
            if tag as? String == "cancel_all_contracts" { return [line("cancel", "all contracts")] }
            guard let tag = tag as? NSDictionary else { return [] }
            if let data = tag["acknowledgement"] as? NSDictionary {
                return [line("ack", "contract #\(primitive(data["contract_number"]) ?? "?")")]
            }
            if let data = tag["negative_acknowledgement"] as? NSDictionary {
                return [line("nak", "request #\(primitive(data["contract_request_number"]) ?? "?") · \(enumLabel(data["reason"]))")]
            }
            if let data = tag["noncompliance_notification"] as? NSDictionary {
                return [line("noncompliance", noncompliance(data))]
            }
            for (key, meta) in positionTags {
                if let report = tag[key] as? NSDictionary { return [line(meta, position(report) + reportMeta(report))] }
            }
            if let data = tag["flight_id"] as? NSDictionary { return [line("flight", primitive(data["callsign"]) ?? "?")] }
            if let route = tag["predicted_route"] as? NSDictionary { return routeRows(route, reference) }
            if let data = tag["earth_reference_data"] as? NSDictionary { return [line("earth", earthReference(data))] }
            if let data = tag["air_reference_data"] as? NSDictionary { return [line("air", airReference(data))] }
            if let data = tag["meteo_data"] as? NSDictionary { return [line("meteo", meteo(data))] }
            if let data = tag["airframe_id"] as? NSDictionary { return [line("airframe", "icao24 \(primitive(data["icao24"]) ?? "?")")] }
            if tag["intermediate_projection"] != nil { return [line("intent", "intermediate projected intent")] }
            if tag["fixed_projection"] != nil { return [line("intent", "fixed projected intent")] }
            if let data = tag["cancel_contract"] as? NSDictionary {
                return [line("cancel", "contract #\(primitive(data["contract_number"]) ?? "?")")]
            }
            return contractRows(tag)
        }

        static func rows(_ tags: [Any]) -> [DatalinkLine] {
            let reference = tags.lazy.compactMap { positionReport($0).flatMap { double($0["timestamp_seconds_past_hour"]) } }.first
            return tags.flatMap { rows(for: $0, reference: reference) }
        }
    }
}
