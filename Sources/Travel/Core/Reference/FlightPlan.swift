import Foundation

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

    enum Source: String, Sendable {
        /// The EUROCONTROL AIXM baseline, or coordinates in the plan.
        case airac
        /// X-Plane's airways (`XPlaneAirways`): older data.
        case xplane
        /// The local procedures file (`Procedures`), typed in from an AIP.
        case local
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
}

extension FlightPlan {
    /// The route of field 15 as points; see `resolved()`.
    func waypoints() -> [Waypoint] { resolved().points }

    /// The route of field 15 as points, resolved against the AIRAC data
    /// (Airac): departure airport, its SID, named points (each nearest the
    /// previous one: names repeat worldwide), airways expanded along their
    /// segments, coordinates, the STAR, destination airport. What the data
    /// does not know is skipped, which gives a straight leg.
    ///
    /// Field 15 is not filed again when ATC gives another SID or STAR: the
    /// one B2B gives (A-CDM departure procedure, NM arrival procedure)
    /// replaces it, and the filed one is returned in `replaced`.
    func resolved() -> PlanRoute {
        let airac = Airac.index()
        var result: [Waypoint] = []
        func add(_ name: String, _ position: LatLon, _ source: Waypoint.Source = .airac) {
            if result.last.map({ $0.position != position }) ?? true {
                result.append(Waypoint(name: name, position: position, source: source))
            }
        }
        if let start = airport(departure, airac) { add(departure, start) }

        // Elements of field 15, without speed/level groups and DCT.
        var elements = route.split(separator: " ").map { String($0.split(separator: "/").first ?? $0) }
        if let first = elements.first, first.wholeMatch(of: #/[NKM]\d{3,4}[FASM]\d{3,4}/#) != nil { elements.removeFirst() }
        elements.removeAll { $0 == "DCT" }

        // The SID and STAR from B2B, when they differ from field 15's and
        // can be drawn.
        var replaced: [[Waypoint]] = []
        var filedSID: String?, filedSTAR: String?
        if let sid = times.sid, let first = elements.first, sid != first,
           !departureProcedure(sid, to: elements.dropFirst().first ?? first, airac).isEmpty {
            let filed = departureProcedure(first, to: elements.dropFirst().first, airac)
            if filed.isEmpty {
                elements.insert(sid, at: 0)
            } else {
                filedSID = first
                elements[0] = sid
                let start = filed.first?.name == departure ? nil : airport(departure, airac)
                replaced.append((start.map { [Waypoint(name: departure, position: $0)] } ?? []) + filed)
            }
        }
        if let star = times.star, let last = elements.last, star != last,
           !arrivalProcedure(star, from: nil, airac).isEmpty {
            let before = elements.count >= 2 ? elements[elements.count - 2] : nil
            let filed = arrivalProcedure(last, from: before, airac)
            if filed.isEmpty {
                elements.append(star)
            } else {
                filedSTAR = last
                elements[elements.count - 1] = star
                let end = filed.last?.name == destination ? nil : airport(destination, airac)
                replaced.append(filed + (end.map { [Waypoint(name: destination, position: $0)] } ?? []))
            }
        }

        var pendingAirway: String?
        for (n, token) in elements.enumerated() {
            let here = result.last?.position
            if n == 0 {
                let points = departureProcedure(token, to: elements.dropFirst().first, airac)
                if !points.isEmpty {
                    // SID: from the airport to the next route point.
                    for point in points { add(point.name, point.position, point.source) }
                    continue
                }
            }
            if n == elements.count - 1 {
                let points = arrivalProcedure(token, from: result.last?.name, airac)
                if !points.isEmpty {
                    for point in points { add(point.name, point.position, point.source) }
                    continue
                }
            }
            if let position = Self.coordinates(token) {
                add(token, position)
                continue
            }
            if let airac, airac.0.airways[token] != nil {
                pendingAirway = token
                continue
            }
            // Not in the AIRAC data: X-Plane's airways, when it has one.
            if airac?.1[token] == nil, XPlaneAirways.has(token) {
                pendingAirway = token
                continue
            }
            guard let airac, let ids = airac.1[token], let here else { continue }
            let target = ids.compactMap { id in airac.0.points[id].map { (id, $0) } }
                .min { Geo.distance($0.1.position, here) < Geo.distance($1.1.position, here) }
            guard let target else { continue }
            if let airway = pendingAirway, let from = result.last?.name {
                if airac.0.airways[airway] != nil,
                   let path = Self.along(airway, from: from, near: here, to: target.0, airac.0) {
                    for point in path { add(point.name, point.position) }
                } else if let last = result.last,
                          let fixes = XPlaneAirways.between(airway, from: last, to: Waypoint(name: token, position: target.1.position)) {
                    for fix in fixes { add(fix.name, fix.position, .xplane) }
                }
            }
            pendingAirway = nil
            add(token, target.1.position)
        }
        if let end = airport(destination, airac) { add(destination, end) }
        return PlanRoute(points: result, replaced: replaced, filedSID: filedSID, filedSTAR: filedSTAR)
    }

    /// The points of a SID up to the route point `to` (or to its end when it
    /// does not reach it: a SID given by ATC may end elsewhere); empty when
    /// `token` is not a SID of the departure airport.
    private func departureProcedure(_ token: String, to next: String?, _ airac: (AiracIndex, [String: [String]])?) -> [Waypoint] {
        if let airac, let legs = Self.procedure(token, at: departure, in: airac.0.departures) {
            var points = Self.walk(legs, airac.0, to: next)
            if points.isEmpty { points = Self.walk(legs, airac.0) }
            return points.map { Waypoint(name: $0.name, position: $0.position) }
        }
        if let fixes = Procedures.departure(token, at: departure, to: next) {
            return fixes.map { Waypoint(name: $0.name, position: $0.position, source: .local) }
        }
        return []
    }

    /// The points of a STAR from the route point `from` (or from its start
    /// when it does not begin there); empty when `token` is not a STAR of the
    /// destination.
    private func arrivalProcedure(_ token: String, from previous: String?, _ airac: (AiracIndex, [String: [String]])?) -> [Waypoint] {
        if let airac, let legs = Self.procedure(token, at: destination, in: airac.0.arrivals) {
            var points = Self.walk(legs, airac.0, from: previous)
            if points.isEmpty { points = Self.walk(legs, airac.0) }
            return points.map { Waypoint(name: $0.name, position: $0.position) }
        }
        if let fixes = Procedures.arrival(token, at: destination, from: previous) {
            return fixes.map { Waypoint(name: $0.name, position: $0.position, source: .local) }
        }
        return []
    }

    private func airport(_ code: String, _ airac: (AiracIndex, [String: [String]])?) -> LatLon? {
        airac?.1[code]?.compactMap { airac?.0.points[$0] }.first?.position ?? Airports.position(of: code)
    }

    /// The legs of a SID or STAR (LANVI7A at LFPG). When the AIRAC data is
    /// older or newer than the plan, the revision number differs (LANVI6A):
    /// the same point and suffix letter with another number is taken.
    private static func procedure(_ designator: String, at airport: String, in table: [String: [[String]]]) -> [[String]]? {
        if let legs = table["\(designator)@\(airport)"] { return legs }
        guard let match = designator.wholeMatch(of: #/([A-Z]{2,5})\d([A-Z]?)/#) else { return nil }
        let candidates = table.keys.filter { key in
            guard let m = key.wholeMatch(of: #/([A-Z]{2,5})\d([A-Z]?)@([A-Z0-9]{4})/#) else { return false }
            return m.1 == match.1 && m.2 == match.2 && m.3 == airport
        }
        return candidates.sorted().last.flatMap { table[$0] }
    }

    /// Points of an airway strictly between the point named `from` (nearest
    /// `near`) and the point `to`, along its segments (either direction).
    private static func along(_ airway: String, from: String, near: LatLon, to: String, _ index: AiracIndex) -> [AiracIndex.Point]? {
        guard let segments = index.airways[airway] else { return nil }
        var graph: [String: [String]] = [:]
        for s in segments where s.count == 2 {
            graph[s[0], default: []].append(s[1])
            graph[s[1], default: []].append(s[0])
        }
        let starts = graph.keys.filter { index.points[$0]?.name == from }
            .sorted { Geo.distance(index.points[$0]!.position, near) < Geo.distance(index.points[$1]!.position, near) }
        guard let start = starts.first else { return nil }
        let targetName = index.points[to]?.name
        var previous: [String: String] = [start: start]
        var queue = [start]
        while !queue.isEmpty {
            let node = queue.removeFirst()
            if node == to || index.points[node]?.name == targetName, node != start {
                var path: [String] = []
                var cursor = previous[node]!
                while cursor != start { path.append(cursor); cursor = previous[cursor]! }
                return path.reversed().compactMap { index.points[$0] }
            }
            for next in graph[node] ?? [] where previous[next] == nil {
                previous[next] = node
                queue.append(next)
            }
        }
        return nil
    }

    /// Points of a procedure, following its legs: a SID from where it starts
    /// to the point named `to`, a STAR from the point named `from` to its end.
    private static func walk(_ legs: [[String]], _ index: AiracIndex, to: String? = nil, from: String? = nil) -> [AiracIndex.Point] {
        var next: [String: [String]] = [:]
        var incoming = Set<String>()
        for leg in legs where leg.count == 2 {
            next[leg[0], default: []].append(leg[1])
            incoming.insert(leg[1])
        }
        let sources = from.map { name in next.keys.filter { index.points[$0]?.name == name } }
            ?? next.keys.filter { !incoming.contains($0) }
        for source in sources.sorted() {
            var previous: [String: String] = [source: source]
            var queue = [source]
            var end: String?
            while !queue.isEmpty {
                let node = queue.removeFirst()
                if let to, index.points[node]?.name == to { end = node; break }
                if to == nil, next[node] == nil { end = node; break }
                for n in next[node] ?? [] where previous[n] == nil {
                    previous[n] = node
                    queue.append(n)
                }
            }
            guard let end else { continue }
            var path = [end]
            var cursor = end
            while cursor != source { cursor = previous[cursor]!; path.append(cursor) }
            return path.reversed().compactMap { index.points[$0] }
        }
        return []
    }

    /// 46N001E, 4620N00105E.
    private static func coordinates(_ token: String) -> LatLon? {
        guard let match = token.wholeMatch(of: #/(\d{2})(\d{2})?([NS])(\d{3})(\d{2})?([EW])/#) else { return nil }
        let lat = Double(match.1)! + (match.2.flatMap { Double($0) } ?? 0) / 60
        let lon = Double(match.4)! + (match.5.flatMap { Double($0) } ?? 0) / 60
        return LatLon(latitude: match.3 == "S" ? -lat : lat, longitude: match.6 == "W" ? -lon : lon)
    }
}
