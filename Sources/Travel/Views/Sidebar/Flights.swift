import SwiftUI

/// The user's own flights around now (Flighty), with their B2B plan status,
/// and the flights whose plan is loaded. Clicking one selects its aircraft
/// when it is shown, else opens its card and frames its route.
struct FlightsSection: View {
    @Bindable var state: AppState
    @State private var refreshing = false
    @AppStorage("sidebar.flights.expanded") private var expanded = true

    var body: some View {
        Section {
            SidebarHeader(title: "Flights", expanded: $expanded) {
                if refreshing {
                    ProgressView().controlSize(.mini)
                } else {
                    Button {
                        refreshing = true
                        Task {
                            await state.fetchUpcomingPlans(force: true)
                            refreshing = false
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Read Flighty again and fetch the plans of flights departing within 12 hours")
                }
            }
        
            if expanded {
            ForEach(state.listedFlights, id: \.id) { flight in
                FlightRow(flight: flight, status: state.planStatus[flight.id], plan: state.plan(for: flight),
                          aircraft: state.aircraft(of: flight))
                    .contentShape(Rectangle())
                    .onTapGesture { state.show(flight) }
                    .contextMenu {
                        Button("Fetch Plan Now") { Task { await state.fetchPlan(for: flight) } }
                            .disabled(state.planStatus[flight.id]?.phase == .fetching)
                        Button("Download Plan Again") { Task { await state.fetchPlan(for: flight, refresh: true) } }
                            .disabled(state.planStatus[flight.id]?.phase == .fetching)
                            .help("Delete the saved files and download the plan again from B2B")
                        if let url = state.planStatus[flight.id]?.url {
                            Button("Show Plan in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                        if state.canRemoveFromList(flight) {
                            Divider()
                            Button("Remove from List") { state.removeFromList(flight) }
                        }
                    }
            }
            ForEach(state.otherPlans) { plan in
                PlanRow(plan: plan)
                    .contentShape(Rectangle())
                    .onTapGesture { state.show(plan) }
                    .contextMenu {
                        if let url = plan.url {
                            Button("Show Plan in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                        Divider()
                        Button("Remove") { state.remove(plan) }
                    }
            }
            if state.listedFlights.isEmpty && state.otherPlans.isEmpty {
                Text("No flight within 12 hours")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            }
        }
    }
}

struct FlightRow: View {
    let flight: OwnFlight
    let status: AppState.PlanStatus?
    let plan: FlightPlan?
    let aircraft: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Text(flight.number).fontWeight(.medium)
                Text("\(flight.origin) → \(flight.destination)")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(timing)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                if status?.phase == .fetching {
                    ProgressView().controlSize(.mini)
                }
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(2)
            }
            if let aircraft {
                Label("Received · \(aircraft)", systemImage: "dot.radiowaves.left.and.right")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
        .padding(.vertical, 1)
    }

    /// HH:MMZ, with the day when it is not within a day of now.
    static func utc(_ t: Double) -> String {
        var style = Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        if abs(t - Date().timeIntervalSince1970) > 86400 { style = style.day().month(.abbreviated) }
        return Date(timeIntervalSince1970: t).formatted(style) + "Z"
    }

    private var timing: String {
        let now = Date().timeIntervalSince1970
        if now < flight.departure { return "dep \(Self.utc(flight.offBlock))" }
        if now < flight.arrival { return "arr \(Self.utc(flight.inBlock))" }
        return "landed \(Self.utc(flight.arrival))"
    }

    private var isProblem: Bool {
        switch status?.phase {
        case .indexesNotReady, .failed: true
        default: false
        }
    }

    private var detail: String {
        guard let status else {
            if let plan { return PlanRow.describe(plan) }
            return flight.departure > Date().timeIntervalSince1970 ? "Plan not fetched yet" : "No plan fetched"
        }
        let when = Self.utc(status.date.timeIntervalSince1970)
        switch status.phase {
        case .fetching:
            return "Fetching plan…"
        case .loaded:
            guard let plan = status.plan else { return "Plan loaded · \(when)" }
            let state = plan.flightState.map { $0.replacingOccurrences(of: "_", with: " ").capitalized } ?? "Plan"
            let eobt = plan.eobt.split(separator: " ").last.map(String.init) ?? plan.eobt
            return ([state, "EOBT \(eobt)"] + [plan.aircraftType, plan.registration].compactMap { $0 }
                    + [status.cached ? "saved copy, B2B unavailable · \(when)" : when])
                .joined(separator: " · ")
        case .notFound:
            return "Not in B2B data yet · \(when)"
        case .indexesNotReady(let message):
            return "Indexes not ready (\(message)): run atmlab b2b reindex"
        case .failed(let message):
            return "Failed: \(message)"
        }
    }
}

/// A loaded flight plan that is none of the user's flights.
private struct PlanRow: View {
    let plan: FlightPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Text(plan.callsign).fontWeight(.medium)
                Text("\(plan.departure) → \(plan.destination)")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let eobt = AppState.planDate(plan.eobt) {
                    Text("EOBT \(FlightRow.utc(eobt))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text(Self.describe(plan))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 1)
    }

    /// State, aircraft and registration of a loaded plan.
    static func describe(_ plan: FlightPlan) -> String {
        let state = plan.flightState.map { $0.replacingOccurrences(of: "_", with: " ").capitalized } ?? "Plan"
        return ([state] + [plan.aircraftType, plan.registration].compactMap { $0 } + ["loaded file"]).joined(separator: " · ")
    }
}
