import SwiftUI

/// One of the user's flights (Flighty) when its aircraft is not shown: the
/// schedule, where its B2B plan stands, and the plan itself.
struct FlightDetail: View {
    @Bindable var state: AppState
    let flight: OwnFlight

    var body: some View {
        let plan = state.plan(for: flight)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                CloseButton { state.selectedFlightID = nil }
            }
            .padding(.horizontal, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // As for a shown aircraft (TargetDetail): ATC callsign,
                    // flight and cities, address · registration · type.
                    DetailHeader(
                        title: plan?.callsign ?? flight.callsign ?? flight.number,
                        route: DetailHeader.route(number: flight.number, from: flight.origin, to: flight.destination),
                        subtitle: state.aircraftLine(address: plan?.address, registration: plan?.registration ?? flight.tail,
                                                     typecode: plan?.aircraftType ?? flight.aircraftType),
                        date: DetailHeader.date(eobt: plan?.eobt, time: flight.departure, at: flight.origin)
                    )
                    Text(state.dataset == nil ? "No recording shown" : "Aircraft not received yet: no ADS-B data")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let plan {
                        Divider()
                        FlightPlanView(state: state, plan: plan)
                    } else {
                        Divider()
                        OwnFlightView(state: state, flight: flight)
                        if let status = state.planStatus[flight.id] {
                            Text(Self.describe(status))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        // Recent or upcoming flights only: older ones are rarely in
                        // the ATM Lab database, and NM B2B keeps a few days
                        // (the row's menu still offers it).
                        if flight.departure > Date().timeIntervalSince1970 - B2BFetch.liveDays * 86_400 {
                            Button("Fetch Plan from B2B") { Task { await state.fetchPlan(for: flight) } }
                                .disabled(state.planStatus[flight.id]?.phase == .fetching)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    static func describe(_ status: AppState.PlanStatus) -> String {
        switch status.phase {
        case .fetching: "Fetching the plan…"
        case .loaded: "Plan loaded"
        case .notFound: "Not in B2B data yet"
        case .indexesNotReady(let message): "Indexes not ready (\(message)): run atmlab b2b reindex"
        case .failed(let message): "Failed: \(message)"
        }
    }
}

/// A loaded flight plan that is none of the user's flights, when its
/// aircraft is not shown: the plan alone.
struct PlanDetail: View {
    @Bindable var state: AppState
    let plan: FlightPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                CloseButton { state.selectedPlanID = nil }
            }
            .padding(.horizontal, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    DetailHeader(
                        title: plan.callsign,
                        route: DetailHeader.route(number: nil, from: plan.departure, to: plan.destination),
                        subtitle: state.aircraftLine(address: plan.address, registration: plan.registration, typecode: plan.aircraftType),
                        date: DetailHeader.date(eobt: plan.eobt, at: plan.departure)
                    )
                    Text(state.dataset == nil ? "No recording shown" : "Aircraft not in the shown data")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Divider()
                    FlightPlanView(state: state, plan: plan)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

}

/// The top of the side panel for a flight, shown or not: the ATC callsign,
/// "AF7406 | Paris CDG to Toulouse", then address · registration · type.
struct DetailHeader: View {
    let title: String
    let route: Text?
    let subtitle: String
    /// The day of the flight at the departure airport.
    var date: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let route {
                route
                    .font(.title3.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let date {
                Text(date)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    /// "29 June 2024 (Sat.)": the day of the departure, an EOBT ("2024-06-29
    /// 09:50", UTC) or a time in seconds since 1970, in the local time of the
    /// departure airport (Flighty's time zones), else in UTC.
    static func date(eobt: String? = nil, time: Double? = nil, at airport: String) -> String? {
        guard let seconds = eobt.flatMap({ FlightPlan.date($0) }) ?? time else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = Flighty.cities[airport.uppercased()]?.timeZone ?? TimeZone(identifier: "UTC")
        formatter.dateFormat = "d MMMM yyyy (EEE.)"
        return formatter.string(from: Date(timeIntervalSince1970: seconds))
    }

    /// Cities as Flighty names them, the separators dimmed.
    static func route(number: String?, from origin: String, to destination: String) -> Text {
        let cities = Text(Flighty.place(origin)) + Text(" to ").foregroundColor(.secondary) + Text(Flighty.place(destination))
        guard let number else { return cities }
        return Text(number) + Text(" | ").foregroundColor(.secondary) + cities
    }
}
