import Charts
import SwiftUI

/// The filed flight plan of an aircraft, from B2B: departure and arrival
/// cards with their times, the regulation affecting it, ICAO field 15; and
/// a button to download it again.
struct FlightPlanView: View {
    @Bindable var state: AppState
    let plan: FlightPlan

    @ViewBuilder
    private func trackButton(_ source: TrackFetch.Source, label: String, enabled: Bool, help: String) -> some View {
        if state.trackFetching.contains("\(plan.id) \(source.rawValue)") {
            ProgressView().controlSize(.mini)
        } else {
            Button {
                Task { await state.fetchTrack(plan, from: source) }
            } label: {
                Label(label, systemImage: "arrow.down.circle")
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .disabled(!enabled)
            .help(help)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("FLIGHT PLAN · UTC")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .help("All times UTC; +1 means the next day after the EOBT. ETOA is the filed arrival time, never updated; ATOA is NM's current arrival time, shown with ~ until the flight ends, then the actual one.")
                Spacer()
                // Once it has left: its trajectory, when no antenna recorded it.
                if let request = state.trackRequest(plan), request.start <= Date().timeIntervalSince1970 {
                    trackButton(.flightradar24, label: "FR24", enabled: request.number != nil || request.registration != nil,
                                help: "Download the trajectory from Flightradar24 (logged in: a point every 30 s or so)")
                    trackButton(.opensky, label: "OpenSky", enabled: request.icao24 != nil,
                                help: "Download every ADS-B message OpenSky received for the flight, ground included (the last hour may be missing: OpenSky ingests by the hour)")
                }
                if state.planRefreshing.contains(plan.id) {
                    ProgressView().controlSize(.mini)
                } else {
                    Button {
                        Task { await state.refreshPlan(plan) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("Download the flight plan again from B2B (the saved copy is kept if B2B cannot be reached)")
                }
            }
            if let note = state.planRefreshNote[plan.id] {
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
            if let note = state.trackNote[plan.id] {
                Text(note).font(.caption2).foregroundStyle(note.contains("failed") ? .orange : .secondary)
            }

            HStack(alignment: .top, spacing: 6) {
                AirportCard(code: plan.departure, rows: departureRows + departurePlace,
                            onSelect: { state.focus(airport: plan.departure) },
                            onStand: { state.focus(stand: $0, at: plan.departure) })
                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                AirportCard(code: plan.destination, rows: arrivalRows + arrivalPlace,
                            onSelect: { state.focus(airport: plan.destination) },
                            onStand: { state.focus(stand: $0, at: plan.destination) })
            }

            regulationView

            Text(Self.route(plan.route, bold: state.hoveredLeg?.plan == plan.id ? state.hoveredLeg?.leg ?? [] : []))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
        }
    }

    /// Field 15, the part of a leg hovered on the map in bold: its tokens,
    /// without speed and level groups (TRK/K0894S1070 is TRK) nor DCT, in a
    /// row (OTBOR N147 TRK).
    static func route(_ route: String, bold leg: [String]) -> AttributedString {
        let tokens = route.components(separatedBy: " ")
        var highlighted: ClosedRange<Int>?
        if !leg.isEmpty {
            let named = tokens.indices.filter { tokens[$0] != "DCT" && !tokens[$0].isEmpty }
            let bases = named.map { String(tokens[$0].split(separator: "/").first ?? "") }
            if bases.count >= leg.count,
               let start = (0...(bases.count - leg.count)).first(where: { Array(bases[$0..<$0 + leg.count]) == leg }) {
                highlighted = named[start]...named[start + leg.count - 1]
            }
        }
        var result = AttributedString()
        for (i, token) in tokens.enumerated() {
            var part = AttributedString(i == 0 ? token : " " + token)
            if let highlighted, highlighted.contains(i) {
                part = AttributedString(i == 0 || i == highlighted.lowerBound ? token : " " + token)
                if i == highlighted.lowerBound, i > 0 { result += AttributedString(" ") }
                part.font = .caption.monospaced().bold()
                part.foregroundColor = .primary
            }
            result += part
        }
        return result
    }

    /// Estimated, calculated (slot) and actual times at departure.
    private var departureRows: [AirportCard.Row] {
        let t = plan.times
        return [
            .init("EOBT", plan.eobt, reference: plan.eobt),
            .init("COBT", t.cobt, reference: plan.eobt, highlight: true),
            .init("TOBT", t.tobt, reference: plan.eobt),
            .init("TSAT", t.tsat, reference: plan.eobt),
            .init("ETOT", t.etot, reference: plan.eobt),
            .init("CTOT", t.ctot, reference: plan.eobt, highlight: true),
            .init("TTOT", t.ttot, reference: plan.eobt),
            .init("AOBT", t.aobt, reference: plan.eobt, actual: true),
            .init("ATOT", t.atot, reference: plan.eobt, actual: true),
        ].filter { $0.value != nil }
    }

    /// B2B's "estimated" arrival is the filed one, never updated; its
    /// "actual" arrival is NM's current estimate until the flight ends.
    private var arrivalRows: [AirportCard.Row] {
        let t = plan.times
        let landed = plan.flightState == "TERMINATED"
        return [
            .init("ETOA", t.eta, reference: plan.eobt),
            .init("CTOA", t.cta, reference: plan.eobt, highlight: true),
            .init(landed ? "ATOA" : "ATOA~", t.ata, reference: plan.eobt, actual: landed),
            .init("SIBT", t.sibt, reference: plan.eobt),
            .init(t.inBlocked ? "AIBT" : "EIBT", t.inBlock, reference: plan.eobt, actual: t.inBlocked),
        ].filter { $0.value != nil }
    }

    /// Procedure, runway and stand, as B2B and the airports give them (the
    /// stand may still change after the last update). A procedure that
    /// replaced the filed one comes with the filed one, in green.
    private var arrivalPlace: [AirportCard.Row] {
        let t = plan.times
        return Self.place("STAR", t.star, filed: state.planRoutes[plan.id]?.filedSTAR, runway: t.arrivalRunway, stand: t.stand)
    }

    private var departurePlace: [AirportCard.Row] {
        let t = plan.times
        return Self.place("SID", t.sid, filed: state.planRoutes[plan.id]?.filedSID, runway: t.departureRunway, stand: t.departureStand)
    }

    private static func place(_ kind: String, _ procedure: String?, filed: String?, runway: String?, stand: String?) -> [AirportCard.Row] {
        [
            .text(kind, procedure),
            .text("filed", filed, filed: true),  // dimmed, as the filed route on the map
            .text("RWY", runway),
            .text("Stand", stand),
        ].filter { $0.value != nil }
    }

    /// "Weather", "ATC capacity" from WEATHER, ATC_CAPACITY.
    private static func words(_ code: String) -> String {
        let text = code.replacingOccurrences(of: "_", with: " ").lowercased()
        return ["atc", "atfm"].reduce(text.prefix(1).uppercased() + text.dropFirst()) {
            $0.replacingOccurrences(of: $1, with: $1.uppercased(), options: .caseInsensitive)
        }
    }

    /// What NM says of a regulation: saved in the file, else asked (the most
    /// penalising one).
    private func details(_ id: String) -> B2BFetch.RegulationInfo? {
        plan.regulationDetails?[id] ?? state.regulationInfo["\(id) \(plan.eobt.prefix(10))"]
    }

    private func regulationInfoView(_ info: B2BFetch.RegulationInfo) -> some View {
        let clock = { (t: String?) in t.map { AirportCard.Row.clock($0, reference: plan.eobt) } ?? "?" }
        return VStack(alignment: .leading, spacing: 1) {
            Text([info.reason.map(Self.words), info.remark].compactMap { $0 }.joined(separator: ": "))
                .font(.caption.weight(.medium))
            Text([info.description, info.type.map(Self.words), "\(clock(info.wef))–\(clock(info.unt))"]
                    .compactMap { $0 }.joined(separator: " · "))
                .font(.caption2)
                .foregroundStyle(.secondary)
            if !info.rates.isEmpty {
                Text("Rate " + info.rates.map { rate in
                    "\(clock(rate.wef)) \(rate.rate.map { "\($0)/h" } ?? "?")"
                }.joined(separator: " · "))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    /// The regulation's changes and the CTOTs NM gave, oldest first:
    /// "23:17 none → EHAMA07E", "23:17 CTOT 05:30", "23:32 CTOT 05:34 → 05:49".
    private var timeline: [String] {
        let clock = { (t: String) in AirportCard.Row.clock(t, reference: plan.eobt) }
        var lines: [(at: String, order: Int, text: String)] = plan.regulationHistory.map { change in
            (change.at, 0, "\(clock(change.at)) \(change.from ?? "none") → \(change.to ?? "none")"
                + (plan.ctotHistory.isEmpty ? change.ctot.map { " · CTOT \(clock($0))" } ?? "" : ""))
        }
        var previous: String?
        for change in plan.ctotHistory {
            let text = switch (previous, change.ctot) {
            case (nil, let ctot?): "CTOT \(clock(ctot))"
            case (let from?, let ctot?): "CTOT \(clock(from)) → \(clock(ctot))"
            case (_, nil): "CTOT cancelled"
            }
            lines.append((change.at, 1, "\(clock(change.at)) \(text)"))
            previous = change.ctot
        }
        return lines.sorted { ($0.at, $0.order) < ($1.at, $1.order) }.map(\.text)
    }

    @ViewBuilder
    private var regulationView: some View {
        if let regulation = plan.regulation {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Regulation \(regulation.id)").fontWeight(.medium)
                    if let location = regulation.location { Text("· \(location)").foregroundStyle(.secondary) }
                }
                .font(.callout)
                Text([
                    regulation.delay.map { "ATFM delay \($0) min" },
                    plan.times.ctot.map { "CTOT \(AirportCard.Row.clock($0, reference: plan.eobt))" },
                ].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if regulation.all.count > 1 || regulation.all.first?.trafficVolume != nil {
                    // Each with why, as NM gives it (saved by atmlab, else asked).
                    ForEach(Array(regulation.all.enumerated()), id: \.offset) { n, affecting in
                        Text([affecting.id, affecting.location, affecting.trafficVolume.map { "TV \($0)" }]
                                .compactMap { $0 }.joined(separator: " · ")
                             + (n == 0 ? " (most penalising)" : ""))
                            .font(.caption2.monospaced())
                            .foregroundStyle(n == 0 ? .primary : .secondary)
                        if let info = details(affecting.id) { regulationInfoView(info) }
                    }
                } else {
                    if regulation.others {
                        Text("Other regulations too").font(.caption2).foregroundStyle(.secondary)
                    }
                    if let info = details(regulation.id) { regulationInfoView(info) }
                }
                // The regulation's changes and every CTOT, in time order.
                ForEach(Array(timeline.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .task(id: regulation.id) {
                // Saved in the file: NM is not asked again.
                guard plan.regulationDetails == nil else { return }
                // NM keeps a few days only: older flights are not asked.
                guard let eobt = FlightPlan.date(plan.eobt),
                      eobt > Date().timeIntervalSince1970 - B2BFetch.liveDays * 86_400 else { return }
                await state.loadRegulation(regulation.id, day: String(plan.eobt.prefix(10)))
            }
        } else if plan.exemptFromRegulations {
            Label("Exempt from regulations", systemImage: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if !plan.regulationHistory.isEmpty {
            Label("No regulation now (\(plan.regulationHistory.count) earlier)", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// One airport of a flight: "LFBO | TLS" and its times.
struct AirportCard: View {
    struct Row: Identifiable {
        let label: String
        let value: String?
        let reference: String
        var highlight = false
        var actual = false
        /// A name (procedure, runway, stand), not a time.
        var isText = false
        /// The filed procedure that B2B's replaced: dimmed, as on the map.
        var filed = false
        var id: String { label }
        /// A stand, or a gate (often the stand): clicking it centres the map there.
        var isStand: Bool { label == "Stand" || label == "Gate" }

        static func text(_ label: String, _ value: String?, filed: Bool = false) -> Row {
            var row = Row(label, value, reference: "")
            row.isText = true
            row.filed = filed
            return row
        }

        init(_ label: String, _ value: String?, reference: String, highlight: Bool = false, actual: Bool = false) {
            self.label = label
            self.value = value
            self.reference = reference
            self.highlight = highlight
            self.actual = actual
        }

        /// "2026-11-21 04:26" → "04:26+1" against the EOBT's day.
        static func clock(_ value: String, reference: String) -> String {
            let day = value.prefix(10), referenceDay = reference.prefix(10)
            let time = value.dropFirst(11).prefix(5)
            guard day != referenceDay, let d1 = Self.date(String(day)), let d0 = Self.date(String(referenceDay)) else {
                return String(time)
            }
            let days = Int((d1.timeIntervalSince(d0) / 86_400).rounded())
            return "\(time)\(days >= 0 ? "+" : "")\(days)"
        }

        private static let dayFormat: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter
        }()

        private static func date(_ day: String) -> Date? { dayFormat.date(from: day) }
    }

    let code: String
    let rows: [Row]
    /// Clicking the card zooms on the airport; clicking the stand, on the stand.
    var onSelect: (() -> Void)?
    var onStand: ((String) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(code).fontWeight(.semibold)
                if let iata = Airports.iata(of: code) {
                    Text("|").foregroundStyle(.tertiary)
                    Text(iata).foregroundStyle(.secondary)
                }
            }
            .font(.callout.monospaced())
            ForEach(rows) { row in
                HStack(spacing: 6) {
                    Text(row.label)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .leading)
                    Text(row.value.map { row.isText ? $0 : Row.clock($0, reference: row.reference) } ?? "")
                        .foregroundStyle(row.filed ? AnyShapeStyle(.secondary) : row.highlight ? AnyShapeStyle(.orange)
                            : row.actual || row.isText ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .fontWeight(row.actual ? .medium : .regular)
                        .lineLimit(1)
                }
                .font(.caption.monospacedDigit())
                .contentShape(Rectangle())
                .onTapGesture {
                    if row.isStand, let stand = row.value, let onStand { onStand(stand) } else { onSelect?() }
                }
                .help(row.isStand ? "Centre the map on \(row.label.lowercased()) \(row.value ?? "")" : "Zoom on \(code)")
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onTapGesture { onSelect?() }
        .help("Zoom on \(code)")
    }
}

/// The selected aircraft or ship: current state and plots over time.
struct TargetDetail: View {
    @Bindable var state: AppState
    let id: String

    var body: some View {
        let entity = state.panelSelected
        let kind = entity?.kind ?? state.dataset?.kind(of: id) ?? .aircraft
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                // The only way to deselect: clicking the map does not.
                CloseButton { state.selectedID = nil }
            }
            .padding(.horizontal, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Not received now: the last callsign heard, else the plan's.
                    DetailHeader(
                        title: entity?.label ?? state.dataset?.name(of: id)
                            ?? state.flightPlan(for: id, callsign: nil)?.callsign ?? id.uppercased(),
                        route: route(entity),
                        subtitle: subtitle(entity),
                        date: date(entity)
                    )

                    if let entity {
                        fields(entity)
                        if entity.externalPosition {
                            Label("From Flightradar24: not in the recording here"
                                  + (entity.externalDelay.map { ", \(Int($0)) s delay corrected" } ?? ""),
                                  systemImage: "antenna.radiowaves.left.and.right.slash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if state.showsAurora, let grid = state.aurora, entity.kind == .aircraft,
                           let latitude = entity.latitude, let longitude = entity.longitude {
                            AuroraLine(
                                grid: grid, position: LatLon(latitude: latitude, longitude: longitude),
                                weather: state.spaceWeather,
                                now: state.panelTime > 0 ? state.panelTime : Date().timeIntervalSince1970
                            )
                        }
                    } else {
                        Text("Not received at this time")
                            .foregroundStyle(.secondary)
                    }

                    if let plan = state.flightPlan(for: id, callsign: entity?.name ?? state.dataset?.name(of: id)) {
                        Divider()
                        FlightPlanView(state: state, plan: plan)
                    } else if id == state.mineID, let flight = state.mineFlight {
                        // No B2B plan (outside Europe): what Flighty knows.
                        Divider()
                        OwnFlightView(state: state, flight: flight)
                    }

                    Divider()
                    PlotStack(state: state, id: id, kind: kind)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    /// The flight number (Flighty's) and its cities, "AF7406 | Paris CDG to
    /// Toulouse": the user's flight, else the B2B plan's airports.
    private func route(_ entity: Entity?) -> Text? {
        let number: String?
        let origin: String
        let destination: String
        if id == state.mineID, let flight = state.mineFlight {
            (number, origin, destination) = (flight.number, flight.origin, flight.destination)
        } else if let plan = state.flightPlan(for: id, callsign: entity?.name ?? state.dataset?.name(of: id)) {
            (number, origin, destination) = (nil, plan.departure, plan.destination)
        } else {
            return nil
        }
        return DetailHeader.route(number: number, from: origin, to: destination)
    }

    /// The day of the user's flight, else of the plan.
    private func date(_ entity: Entity?) -> String? {
        if id == state.mineID, let flight = state.mineFlight {
            return DetailHeader.date(time: flight.departure, at: flight.origin)
        }
        guard let plan = state.flightPlan(for: id, callsign: entity?.name ?? state.dataset?.name(of: id)) else { return nil }
        return DetailHeader.date(eobt: plan.eobt, at: plan.departure)
    }

    private func subtitle(_ entity: Entity?) -> String {
        // An aircraft: as the flight and plan cards write it.
        if (entity?.kind ?? .aircraft) == .aircraft {
            let own = id == state.mineID ? state.mineFlight : nil
            let plan = entity == nil ? state.flightPlan(for: id, callsign: nil) : nil
            return state.aircraftLine(address: id, registration: entity?.info.registration ?? plan?.registration ?? own?.tail,
                                      typecode: entity?.info.typecode ?? plan?.aircraftType ?? own?.aircraftType)
        }
        var parts = [id.uppercased()]
        if let entity, entity.kind == .aircraft {
            // Flighty's when the database does not know the aircraft (Flightradar24 tracks).
            let own = id == state.mineID ? state.mineFlight : nil
            parts.append(contentsOf: [entity.info.registration ?? own?.tail, entity.info.typecode ?? own?.aircraftType].compactMap { $0 })
        }
        if entity == nil, let plan = state.flightPlan(for: id, callsign: nil) {
            parts.append(contentsOf: [plan.registration, plan.aircraftType].compactMap { $0 })
        }
        if let entity, entity.kind == .ship, let country = entity.info.country {
            parts.append(country)
        }
        let text = parts.joined(separator: " · ")
        return entity?.info.flag.map { "\($0) \(text)" } ?? text
    }

    @ViewBuilder
    private func fields(_ entity: Entity) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 10) {
            if entity.kind == .aircraft {
                GridRow {
                    field("Altitude", entity[.altitude].map { "\(Int($0).formatted()) ft" })
                    field("Ground speed", entity[.groundspeed].map { "\(Int($0)) kt" })
                }
                GridRow {
                    field("Vertical rate", entity[.verticalRate].map { "\(Int($0).formatted()) ft/min" })
                    field("Track", entity[.track].map(degrees))
                }
                GridRow {
                    field("Squawk", entity.info.squawk)
                    field("Mach", entity[.mach].map { String(format: "%.2f", $0) })
                }
            } else {
                GridRow {
                    field("Speed", entity[.groundspeed].map { String(format: "%.1f kn", $0) })
                    field("Course", entity[.track].map(degrees))
                }
                GridRow {
                    field("Type", entity.info.shipType)
                    field("Destination", entity.info.destination)
                }
                GridRow {
                    field("Status", entity.info.status)
                        .gridCellColumns(2)
                }
            }
        }
    }

    private func degrees(_ value: Double) -> String {
        String(format: "%03d°", Int(value.rounded()) % 360)
    }

    private func field(_ label: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value ?? "—")
                .font(.title3.monospacedDigit().weight(.medium))
                .lineLimit(1)
        }
    }
}

/// The aurora forecast where the aircraft is, and the strongest nearby.
struct AuroraLine: View {
    let grid: AuroraGrid
    let position: LatLon
    var weather: SpaceWeather?
    var now: Double

    var body: some View {
        let here = grid.value(at: position)
        let near = grid.strongest(around: position)
        let valid = Date(timeIntervalSince1970: grid.forecast)
            .formatted(Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        VStack(alignment: .leading, spacing: 2) {
            Text("AURORA · FORECAST FOR \(valid)Z")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Image(systemName: "sparkles").foregroundStyle(here >= 30 ? .yellow : here >= 10 ? .green : .secondary)
                Text("\(here) % here" + (near.map { $0.value > here ? " · \($0.value) % within 500 km \(Self.compass($0.bearing))" : "" } ?? ""))
                    .font(.callout.monospacedDigit())
            }
            Text(Self.meaning(max(here, near?.value ?? 0)))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let weather {
                SpaceWeatherView(weather: weather, now: now, magneticLatitude: Aurora.magneticLatitude(position))
                    .padding(.top, 6)
            }
        }
    }

    static func compass(_ bearing: Double) -> String {
        let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return names[Int(((bearing + 22.5).truncatingRemainder(dividingBy: 360)) / 45) % 8]
    }

    /// OVATION gives the probability of seeing an aurora, not its brightness.
    static func meaning(_ percent: Int) -> String {
        switch percent {
        case ..<10: "Unlikely to be seen"
        case ..<25: "A faint glow at best, low on the horizon"
        case ..<50: "Possible, best on a camera"
        default: "Likely visible"
        }
    }
}

/// Kp over two days (3-hour blocks, observed and forecast, with the
/// 1-minute estimate), where the oval's edge stands against the aircraft,
/// and the solar wind's Bz over the last 6 hours.
struct SpaceWeatherView: View {
    let weather: SpaceWeather
    let now: Double
    let magneticLatitude: Double

    var body: some View {
        let kp = weather.kp(at: now)
        VStack(alignment: .leading, spacing: 4) {
            if let kp {
                let edge = Aurora.ovalEdge(kp: kp)
                Text(String(format: "Kp %.1f → oval edge about %.0f° magnetic; you are at %.0f°: %@",
                            kp, edge, magneticLatitude, Self.position(magneticLatitude, edge: edge)))
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            kpChart
            if !recentBz.isEmpty { bzChart }
        }
    }

    private var start: Date { Date(timeIntervalSince1970: now - 86_400) }
    private var end: Date { Date(timeIntervalSince1970: now + 86_400) }

    private var kpChart: some View {
        Chart {
            ForEach(weather.kp3h.filter { $0.t + 10_800 > now - 86_400 && $0.t < now + 86_400 }, id: \.t) { block in
                BarMark(
                    xStart: .value("Start", Date(timeIntervalSince1970: block.t)),
                    xEnd: .value("End", Date(timeIntervalSince1970: block.t + 10_800)),
                    y: .value("Kp", block.kp)
                )
                .foregroundStyle(Self.color(block.kp).opacity(block.kind == .predicted ? 0.4 : 0.85))
            }
            ForEach(weather.kp1m.filter { $0.t > now - 86_400 && $0.t <= now }, id: \.t) { sample in
                LineMark(x: .value("Time", Date(timeIntervalSince1970: sample.t)), y: .value("Kp", sample.v))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            RuleMark(x: .value("Now", Date(timeIntervalSince1970: now)))
                .foregroundStyle(.secondary)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
        }
        .chartXScale(domain: start...end)
        .chartYScale(domain: 0...9)
        .chartYAxis { AxisMarks(values: [0, 3, 5, 7, 9]) }
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: 12)) { _ in
                AxisGridLine()
                AxisValueLabel(format: Self.hour, centered: false)
            }
        }
        .frame(height: 70)
        .overlay(alignment: .topLeading) {
            Text("KP · 24 h back, 24 h ahead").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var recentBz: [Sample] { weather.bz.filter { $0.t > now - 6 * 3600 && $0.t <= now } }

    private var bzChart: some View {
        let speed = SpaceWeather.latest(weather.speed, at: now)
        let bz = SpaceWeather.latest(weather.bz, at: now)
        return VStack(alignment: .leading, spacing: 2) {
            Text("SOLAR WIND AT L1 · BZ, 6 h" + (bz.map { String(format: " · now %+.1f nT", $0) } ?? "")
                 + (speed.map { String(format: " · %.0f km/s", $0) } ?? ""))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Chart {
                ForEach(recentBz, id: \.t) { sample in
                    AreaMark(x: .value("Time", Date(timeIntervalSince1970: sample.t)), y: .value("Bz", min(0, sample.v)))
                        .foregroundStyle(.red.opacity(0.5))
                    LineMark(x: .value("Time", Date(timeIntervalSince1970: sample.t)), y: .value("Bz", sample.v))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                }
                RuleMark(y: .value("Zero", 0)).foregroundStyle(.secondary)
            }
            .chartXScale(domain: Date(timeIntervalSince1970: now - 6 * 3600)...Date(timeIntervalSince1970: now))
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: Self.hour)
                }
            }
            .frame(height: 50)
            Text("Southward Bz (red) held for tens of minutes, with a fast wind, brings aurora within about an hour.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static let hour = Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted))

    /// Green when quiet, yellow from Kp 4 (active), red from Kp 5 (storm).
    static func color(_ kp: Double) -> Color {
        kp >= 5 ? .red : kp >= 4 ? .yellow : .green
    }

    /// Where the aircraft is relative to the oval, which spans roughly from
    /// its equatorward edge to about 10° poleward on the night side.
    static func position(_ magneticLatitude: Double, edge: Double) -> String {
        if magneticLatitude < edge - 2 { return "south of the oval" }
        if magneticLatitude <= edge + 10 { return "under the oval" }
        return "poleward of it"
    }
}

/// The user's flight as Flighty knows it, for flights without a B2B plan:
/// departure and arrival cards with gate and runway times, as B2B names
/// them (ATOA is the landing), and gates.
struct OwnFlightView: View {
    @Bindable var state: AppState
    let flight: OwnFlight

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(flight.isDateOnly ? "FLIGHT · FLIGHTY" : "FLIGHT · FLIGHTY · UTC")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .help("Times from Flighty, UTC: scheduled (S), estimated (E) and actual (A); +1 means the next day after the scheduled off-block.")
            HStack(alignment: .top, spacing: 6) {
                AirportCard(code: flight.origin, rows: departureRows,
                            onSelect: { state.focus(airport: flight.origin) },
                            onStand: { state.focus(stand: $0, at: flight.origin) })
                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                AirportCard(code: flight.destination, rows: arrivalRows,
                            onSelect: { state.focus(airport: flight.destination) },
                            onStand: { state.focus(stand: $0, at: flight.destination) })
            }
        }
    }

    private var reference: String { Self.string(flight.times.offBlockScheduled ?? flight.offBlock) ?? "" }

    /// The actual time, else the estimated one.
    private func best(_ name: String, _ actual: Double?, _ estimated: Double?) -> AirportCard.Row {
        if let actual { return .init("A" + name, Self.string(actual), reference: reference, actual: true) }
        return .init("E" + name, Self.string(estimated), reference: reference)
    }

    private var departureRows: [AirportCard.Row] {
        let t = flight.times
        // A date only: its local midnight is no time of the flight.
        if flight.isDateOnly, let zone = flight.originTimeZone, let scheduled = t.offBlockScheduled {
            let day = Date(timeIntervalSince1970: scheduled).formatted(Date.FormatStyle(timeZone: zone).day().month(.abbreviated).year())
            return ([.text("Date", day), .text("Gate", flight.departureGate)] as [AirportCard.Row]).filter { $0.value != nil }
        }
        return ([
            .init("SOBT", Self.string(t.offBlockScheduled), reference: reference),
            best("OBT", t.offBlockActual, t.offBlockEstimated),
            best("TOT", t.takeOffActual, t.takeOffEstimated),
            .text("Gate", flight.departureGate),
        ] as [AirportCard.Row]).filter { $0.value != nil }
    }

    private var arrivalRows: [AirportCard.Row] {
        let t = flight.times
        return ([
            best("TOA", t.landingActual, t.landingEstimated),
            .init("SIBT", Self.string(t.inBlockScheduled), reference: reference),
            best("IBT", t.inBlockActual, t.inBlockEstimated),
            .text("Gate", flight.arrivalGate),
        ] as [AirportCard.Row]).filter { $0.value != nil }
    }

    private static let format: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    /// As B2B's times are written, which the cards read.
    private static func string(_ t: Double?) -> String? {
        t.map { format.string(from: Date(timeIntervalSince1970: $0)) }
    }
}
