import Foundation
import ThrustFFI

/// A filed flight plan from a B2B `.flight.json` file (as collected for each
/// flight), shown with the aircraft it names, live or in a recording.
struct FlightPlan: Sendable, Equatable, Identifiable {
    var callsign: String
    /// ICAO 24-bit address, lowercase, when the plan carries it.
    var address: String?
    var departure: String
    var destination: String
    /// Estimated off-block time, UTC, as written in the plan.
    var eobt: String
    var aircraftType: String?
    var registration: String?
    /// ICAO field 15: speed, level and route.
    var route: String
    /// B2B flight state: FILED, TACT_ACTIVATED, TERMINATED…
    var flightState: String?
    /// Off-block, take-off and arrival times, UTC "yyyy-MM-dd HH:mm":
    /// estimated, calculated (slot, when regulated) and actual.
    var times = Times()
    /// The most penalising ATFM regulation, if any.
    var regulation: Regulation?
    var exemptFromRegulations = false
    /// Changes of the regulation over the flight's life, oldest first.
    var regulationHistory: [RegulationChange] = []
    /// What NM says of the flight's regulations, saved in the file by
    /// atmlab (ATM Lab's Mongo, else NM B2B at download), by id. Nil: the
    /// file does not say (ask NM B2B); an id mapped to nil: not found.
    var regulationDetails: [String: B2BFetch.RegulationInfo?]?
    /// Every CTOT NM gave the flight, oldest first (the first, when it was
    /// regulated; then each revision, the regulation the same or not).
    var ctotHistory: [CTOTChange] = []
    /// The file it was read from.
    var url: URL?

    struct Times: Sendable, Equatable {
        var etot: String?
        var eta: String?
        var cobt: String?
        var ctot: String?
        var cta: String?
        var aobt: String?
        var atot: String?
        var ata: String?
        /// Target take-off time from the departure airport (A-CDM).
        var ttot: String?
        /// From the arrival airport: scheduled in-block time, and in-block
        /// time (actual once `inBlocked`, else estimated).
        var sibt: String?
        var inBlock: String?
        var inBlocked = false
        /// Arrival runway, stand and terminal, when the airport gives them,
        /// and the STAR.
        var arrivalRunway: String?
        var stand: String?
        var terminal: String?
        var star: String?
        /// From an A-CDM departure airport: target off-block and start-up
        /// approval times, runway, stand, terminal; and the SID.
        var tobt: String?
        var tsat: String?
        var departureRunway: String?
        var departureStand: String?
        var departureTerminal: String?
        var sid: String?
    }

    struct Regulation: Sendable, Equatable {
        var id: String
        /// Where it applies: an airspace or an aerodrome.
        var location: String?
        /// Minutes.
        var delay: Int?
        var others: Bool
        /// Every regulation affecting the flight, the most penalising first.
        var all: [Affecting] = []
    }

    struct Affecting: Sendable, Equatable {
        var id: String
        var location: String?
        /// The traffic volume regulated (LFBOARR), when NM gives it.
        var trafficVolume: String?
    }

    struct RegulationChange: Sendable, Equatable {
        /// When NM changed it, "yyyy-MM-dd HH:mm:ss".
        var at: String
        var from: String?
        var to: String?
        var ctot: String?
    }

    struct CTOTChange: Sendable, Equatable {
        /// When NM gave it, "yyyy-MM-dd HH:mm:ss".
        var at: String
        /// Nil: the slot was cancelled.
        var ctot: String?
    }

    var id: String { "\(callsign) \(eobt)" }

    /// atmlab exports (`….flight.json`) and replies saved from NM B2B by
    /// pyb2b's TUI or atmlab's fallback (`20261121_PO00474340_LFPG_LFBO.json`;
    /// the `_v0118.json` copies of older versions are left out).
    static func isPlan(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if name.lowercased().hasSuffix(".flight.json") { return true }
        return name.wholeMatch(of: #/\d{8}_[A-Z0-9]+_[A-Z0-9]{4}_[A-Z0-9]{4}\.json/#) != nil
    }

    static func load(_ url: URL) -> FlightPlan? {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let flight: [String: Any]
        let identity: [String: Any]
        if let saved = root["identity"] as? [String: Any] {
            identity = saved
            flight = (root["final"] as? [String: Any])?["flightData"] as? [String: Any] ?? [:]
        } else if let live = (root["data"] as? [String: Any])?["flight"] as? [String: Any]
                    // A publish/subscribe message (eventType TTE, GAI…): the
                    // flight as it was when the message was sent.
                    ?? root["flightData"] as? [String: Any],
                  let keys = (live["flightId"] as? [String: Any])?["keys"] as? [String: Any] {
            // A reply from NM B2B: the flight as it is now, no history.
            flight = live
            identity = [
                "callsign": keys["aircraftId"] as? String ?? "",
                "departure": keys["aerodromeOfDeparture"] as? String ?? "",
                "destination": keys["aerodromeOfDestination"] as? String ?? "",
                "eobt": keys["estimatedOffBlockTime"] as? String ?? "",
            ]
        } else {
            return nil
        }
        guard let route = flight["icaoRoute"] as? String, !route.isEmpty else { return nil }
        // {"KL1L29M": {"final": {...}, "history": [...]}, "EHYR19N": null}
        let regulationDetails: [String: B2BFetch.RegulationInfo?]? = (root["regulations"] as? [String: Any]).map { saved in
            saved.mapValues { entry -> B2BFetch.RegulationInfo? in
                guard let final = (entry as? [String: Any])?["final"],
                      let data = try? JSONSerialization.data(withJSONObject: final)
                else { return nil }
                return try? JSONDecoder().decode(B2BFetch.RegulationInfo.self, from: data)
            }
        }
        // The address is a hexadecimal string now, an integer in older files.
        let address: String? = switch flight["aircraftAddress"] {
        case let text as String: text.lowercased()
        case let number as NSNumber: String(format: "%06d", number.intValue)
        default: nil
        }
        func text(_ key: String) -> String? { (flight[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        var times = Times(
            etot: text("estimatedTakeOffTime"), eta: text("estimatedTimeOfArrival"),
            cobt: text("calculatedOffBlockTime"), ctot: text("calculatedTakeOffTime"),
            cta: text("calculatedTimeOfArrival"),
            aobt: text("actualOffBlockTime"), atot: text("actualTakeOffTime"), ata: text("actualTimeOfArrival"),
            ttot: ((flight["cdm"] as? [String: Any])?["info"] as? [String: Any])?["atcTargetTakeOffTime"] as? String
        )
        if let arrival = flight["arrivalInformation"] as? [String: Any] {
            func value(_ key: String) -> String? { (arrival[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            times.sibt = value("scheduledInBlockTime")
            times.inBlock = value("inBlockTime")
            times.inBlocked = value("flightStatusInbound") == "IBK"
            times.arrivalRunway = value("arrivalRunway")
            times.stand = value("arrivalApronStand")
            times.terminal = value("arrivalTerminal")
            times.star = (arrival["nmArrivalProcedure"] as? [String: Any])?["id"] as? String
        }
        if let cdm = (flight["cdm"] as? [String: Any])?["info"] as? [String: Any] {
            func value(_ key: String) -> String? { (cdm[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            times.tobt = value("targetOffBlockTime")
            times.tsat = value("targetStartupApprovalTime")
            times.departureRunway = value("departureRunway")
            times.departureStand = value("departureApronStand")
            times.departureTerminal = value("departureTerminal")
            times.sid = (cdm["departureProc"] as? [String: Any])?["id"] as? String
        }
        if times.sid == nil {
            times.sid = ((flight["currentDepartureTaxiTimeAndProcedure"] as? [String: Any])?["terminalProcedure"]
                as? [String: Any])?["id"] as? String
        }
        // One entry is an object, several a list (XML turned into JSON).
        func entries(_ value: Any?) -> [[String: Any]] {
            if let list = value as? [[String: Any]] { return list }
            if let one = value as? [String: Any] { return [one] }
            return []
        }
        func referenceLocation(_ entry: [String: Any]) -> String? {
            entry.first { $0.key.hasPrefix("referenceLocation") }.flatMap { ($0.value as? [String: Any])?["id"] as? String }
        }
        var volumes: [String: String] = [:]
        for item in entries((flight["atfcmMeasureLocations"] as? [String: Any])?["item"]) {
            guard let location = item["FlightAtfcmRegulationLocation"] as? [String: Any],
                  let id = location["regulationId"] as? String,
                  let volume = (location["trafficVolumeLocationInfo"] as? [String: Any])?["trafficVolumeId"] as? String
            else { continue }
            volumes[id] = volume
        }
        var affecting: [Affecting] = entries(flight["regulationLocations"]).compactMap { entry in
            guard let id = entry["regulationId"] as? String else { return nil }
            return Affecting(id: id, location: referenceLocation(entry), trafficVolume: volumes[id])
        }
        var regulation: Regulation?
        if let id = text("mostPenalisingRegulation") {
            if !affecting.contains(where: { $0.id == id }) {
                affecting.insert(Affecting(id: id, location: nil, trafficVolume: volumes[id]), at: 0)
            }
            affecting = affecting.filter { $0.id == id } + affecting.filter { $0.id != id }
            let location = affecting.first { $0.id == id }?.location
            // "0012": hours and minutes.
            let delay = text("delay").flatMap { value -> Int? in
                guard value.count == 4, let h = Int(value.prefix(2)), let m = Int(value.suffix(2)) else { return nil }
                return h * 60 + m
            }
            let others = flight["hasOtherRegulations"] as? Bool
                ?? ((flight["hasOtherRegulations"] as? String) == "true")
            regulation = Regulation(id: id, location: location, delay: delay,
                                    others: others || affecting.count > 1, all: affecting)
        }
        // The timeline keeps every change NM made to the flight.
        var history: [RegulationChange] = []
        var ctots: [CTOTChange] = []
        for entry in root["timeline"] as? [[String: Any]] ?? [] {
            let at = String((entry["timestamp"] as? String ?? "").prefix(19))
            if let initial = entry["initial"] as? [String: Any], let ctot = initial["ctot"] as? String {
                ctots.append(CTOTChange(at: at, ctot: ctot))
            }
            if let change = (entry["changes"] as? [String: Any])?["ctot"] as? [String: Any] {
                ctots.append(CTOTChange(at: at, ctot: change["to"] as? String))
            }
            // Regulated from the first version: the initial state, not a change.
            if let initial = entry["initial"] as? [String: Any], let to = initial["regulation"] as? String {
                history.append(RegulationChange(
                    at: String((entry["timestamp"] as? String ?? "").prefix(19)),
                    from: nil, to: to, ctot: initial["ctot"] as? String
                ))
            }
            guard let changes = entry["changes"] as? [String: Any],
                  let change = changes["regulation"] as? [String: Any] else { continue }
            let ctot = (changes["ctot"] as? [String: Any])?["to"] as? String
            history.append(RegulationChange(
                at: String((entry["timestamp"] as? String ?? "").prefix(19)),
                from: change["from"] as? String, to: change["to"] as? String, ctot: ctot
            ))
        }
        return FlightPlan(
            callsign: (identity["callsign"] as? String ?? "").uppercased(),
            address: address,
            departure: identity["departure"] as? String ?? "",
            destination: identity["destination"] as? String ?? "",
            eobt: identity["eobt"] as? String ?? "",
            aircraftType: flight["aircraftType"] as? String,
            registration: flight["filedRegistrationMark"] as? String,
            route: route,
            flightState: flight["flightState"] as? String,
            times: times,
            regulation: regulation,
            exemptFromRegulations: flight["exemptedFromRegulations"] as? Bool ?? false,
            regulationHistory: history,
            regulationDetails: regulationDetails,
            ctotHistory: ctots,
            url: url
        )
    }
}

/// A waypoint of a flight plan, placed on the map.
struct Waypoint: Sendable, Equatable {
    var name: String
    var position: LatLon
    var source: Source = .airac
    /// False when the leg to this point is a straight line standing for what
    /// the data do not know (an airway or a track not found, points left
    /// out): drawn dotted.
    var resolved = true
    /// The field 15 of the leg to this point: the filed point before, the
    /// airway or track, the filed point after (OTBOR N147 TRK), or the two
    /// points of a direct leg; empty when unknown (the airports).
    var leg: [String] = []

    enum Source: String, Sendable {
        /// The AIRAC data (thrust: EUROCONTROL, China, aiploader, FAA NASR),
        /// or coordinates in the plan.
        case airac
        /// X-Plane's airways (`XPlaneAirways`): older data.
        case xplane
    }
}

/// A flight plan placed on the map: its route, and the SID or STAR of field
/// 15 that B2B replaced with another (kept to be drawn apart).
struct PlanRoute: Sendable, Equatable {
    var points: [Waypoint] = []
    /// The filed procedures replaced, each with the airport at its end.
    var replaced: [[Waypoint]] = []
    /// The filed SID and STAR replaced, by name.
    var filedSID: String?
    var filedSTAR: String?

    /// The route in stretches of resolved legs, and of legs drawn straight
    /// for want of data (dotted), each from the point before.
    var stretches: (resolved: [[LatLon]], unresolved: [[LatLon]]) {
        var resolved: [[LatLon]] = [], unresolved: [[LatLon]] = []
        for (a, b) in zip(points, points.dropFirst()) {
            if b.resolved {
                if resolved.last?.last == a.position { resolved[resolved.count - 1].append(b.position) } else { resolved.append([a.position, b.position]) }
            } else {
                if unresolved.last?.last == a.position { unresolved[unresolved.count - 1].append(b.position) } else { unresolved.append([a.position, b.position]) }
            }
        }
        return (resolved, unresolved)
    }
}

extension FlightPlan {
    /// The route of field 15 as points; see `resolved()`.
    func waypoints() -> [Waypoint] { resolved().points }

    /// The route of field 15 as points, resolved by thrust (`RouteResolver`)
    /// on the AIRAC data in effect at the EOBT (EUROCONTROL, China,
    /// aiploader, FAA NASR, North Atlantic Tracks): departure airport, its
    /// SID, points, airways expanded along their segments, coordinates, the
    /// STAR, destination airport. What the data do not know is skipped,
    /// which gives a straight leg, dotted on the map; an airway they do not
    /// know is taken from X-Plane's airways (older data).
    ///
    /// Field 15 is not filed again when ATC gives another SID or STAR: the
    /// one B2B gives (A-CDM departure procedure, NM arrival procedure)
    /// replaces it, and the filed one is returned in `replaced`.
    func resolved() -> PlanRoute {
        let when = Self.date(eobt)
        var result: [Waypoint] = []
        func add(_ name: String, _ position: LatLon, _ source: Waypoint.Source = .airac, resolved: Bool = true,
                 leg: [String] = []) {
            if result.last.map({ $0.position != position }) ?? true {
                result.append(Waypoint(name: name, position: position, source: source, resolved: resolved, leg: leg))
            }
        }
        if let start = Airports.position(of: departure) { add(departure, start) }

        // Elements of field 15, without speed/level groups and DCT.
        var elements = route.split(separator: " ").map { String($0.split(separator: "/").first ?? $0) }
        if let first = elements.first, first.wholeMatch(of: #/[NKM]\d{3,4}[FASM]\d{3,4}/#) != nil { elements.removeFirst() }
        elements.removeAll { $0 == "DCT" }

        // The SID and STAR from B2B, when they differ from field 15's and
        // can be drawn.
        var replaced: [[Waypoint]] = []
        var filedSID: String?, filedSTAR: String?
        if let sid = times.sid, let first = elements.first, sid != first,
           !departureProcedure(sid, to: elements.dropFirst().first ?? first, when).isEmpty {
            let filed = departureProcedure(first, to: elements.dropFirst().first, when)
            if filed.isEmpty {
                elements.insert(sid, at: 0)
            } else {
                filedSID = first
                elements[0] = sid
                let start = filed.first?.name == departure ? nil : Airports.position(of: departure)
                replaced.append((start.map { [Waypoint(name: departure, position: $0)] } ?? []) + filed)
            }
        }
        if let star = times.star, let last = elements.last, star != last,
           !arrivalProcedure(star, from: last, when).isEmpty {
            let before = elements.count >= 2 ? elements[elements.count - 2] : nil
            let filed = arrivalProcedure(last, from: before, when)
            if filed.isEmpty {
                elements.append(star)
            } else {
                filedSTAR = last
                elements[elements.count - 1] = star
                let end = filed.last?.name == destination ? nil : Airports.position(of: destination)
                replaced.append(filed + (end.map { [Waypoint(name: destination, position: $0)] } ?? []))
            }
        }

        let segments = elements.isEmpty ? [] : RouteResolver.route(
            elements.joined(separator: " "), origin: departure, destination: destination, when: when
        )
        let named = Set(segments.compactMap(\.name))

        // Filed points the data do not know before the first segment or after
        // the last one (a SID or STAR not published, XORLO ROCKT2 at CYUL):
        // the legs from and to the airports are straight lines, dotted.
        func known(_ element: String?, _ segment: Segment?) -> Bool {
            guard let element, let segment else { return true }
            return [segment.name, segment.start.name, segment.end.name].contains(element)
        }
        let skippedFirst = !known(elements.first, segments.first)
        let skippedLast = !known(elements.last, segments.last)
        if skippedFirst, let first = segments.first {
            add(first.start.name ?? "", first.start.position, resolved: false)
        }

        // The field 15 of each segment, in order: around its airway or track
        // (OTBOR N147 TRK), else the filed points of a direct leg.
        var cursor = 0
        func leg(of segment: Segment) -> [String] {
            func around(_ k: Int) -> [String] {
                cursor = k
                return [k > 0 ? elements[k - 1] : nil, elements[k], k + 1 < elements.count ? elements[k + 1] : nil]
                    .compactMap { $0 }
            }
            if let name = segment.name, let k = elements[cursor...].firstIndex(of: name) { return around(k) }
            if let end = segment.end.name, let k = elements[cursor...].firstIndex(of: end) {
                cursor = k
                return [k > 0 ? elements[k - 1] : nil, end].compactMap { $0 }
            }
            return []
        }

        for segment in segments {
            let leg = leg(of: segment)
            add(segment.start.name ?? "", segment.start.position)
            // An airway the data do not know: X-Plane's, when it has it;
            // otherwise a straight line, dotted.
            var resolved = segment.resolved
            if segment.name == nil, let from = result.last,
               let airway = Self.airway(between: segment.start.name, and: segment.end.name, in: elements),
               let fixes = XPlaneAirways.between(
                   airway, from: from, to: Waypoint(name: segment.end.name ?? "", position: segment.end.position)
               ) {
                for fix in fixes { add(fix.name, fix.position, .xplane, leg: leg) }
                resolved = true
            }
            add(segment.end.name ?? "", segment.end.position, resolved: resolved, leg: leg)
        }
        if let end = Airports.position(of: destination) { add(destination, end, resolved: !skippedLast) }
        return PlanRoute(points: result, replaced: replaced, filedSID: filedSID, filedSTAR: filedSTAR)
    }

    /// The EOBT ("2026-11-15 13:20", UTC) in seconds since 1970, which
    /// selects the AIRAC cycles; nil (the latest data) when unreadable.
    static func date(_ eobt: String) -> Double? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: String(eobt.prefix(16)))?.timeIntervalSince1970
    }

    /// The airway filed between two consecutive points of the route (`A
    /// UL612 B`), if any.
    static func airway(between start: String?, and end: String?, in elements: [String]) -> String? {
        guard let start, let end, elements.count >= 3 else { return nil }
        for k in 0..<(elements.count - 2) where elements[k] == start && elements[k + 2] == end {
            let token = elements[k + 1]
            if XPlaneAirways.has(token) { return token }
        }
        return nil
    }

    /// The points of a SID up to the route point `to` (or to its end when it
    /// does not reach it: a SID given by ATC may end elsewhere); empty when
    /// `token` is not a SID of the departure airport.
    private func departureProcedure(_ token: String, to next: String?, _ when: Double?) -> [Waypoint] {
        let route = [token, next].compactMap { $0 }.joined(separator: " ")
        let segments = RouteResolver.route(route, origin: departure, destination: nil, when: when)
            .filter { $0.name == token }
        if let first = segments.first {
            return ([first.start] + segments.map(\.end)).map { Waypoint(name: $0.name ?? "", position: $0.position) }
        }
        return []
    }

    /// The points of a STAR from the route point `from` (or from its start
    /// when it does not begin there); empty when `token` is not a STAR of the
    /// destination.
    private func arrivalProcedure(_ token: String, from previous: String?, _ when: Double?) -> [Waypoint] {
        let route = [previous, token].compactMap { $0 }.joined(separator: " ")
        let segments = RouteResolver.route(route, origin: nil, destination: destination, when: when)
            .filter { $0.name == token }
        if let first = segments.first {
            return ([first.start] + segments.map(\.end)).map { Waypoint(name: $0.name ?? "", position: $0.position) }
        }
        return []
    }
}
