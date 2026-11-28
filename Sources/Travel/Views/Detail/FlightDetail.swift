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
                    VStack(alignment: .leading, spacing: 2) {
                        Text(flight.number)
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                        Text(subtitle(plan))
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("SCHEDULE · FLIGHTY · UTC")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("\(flight.origin) → \(flight.destination)").font(.callout)
                        let t = flight.times
                        ForEach(Self.rows(t), id: \.0) { label, value in
                            HStack(spacing: 6) {
                                Text(label).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
                                Text(value)
                            }
                            .font(.caption.monospacedDigit())
                        }
                        Text("Aircraft not received yet: no ADS-B data")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let status = state.planStatus[flight.id], plan == nil {
                        Text(Self.describe(status))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let plan {
                        Divider()
                        FlightPlanView(state: state, plan: plan)
                    } else {
                        Button("Fetch Plan from B2B") { Task { await state.fetchPlan(for: flight) } }
                            .disabled(state.planStatus[flight.id]?.phase == .fetching)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    private func subtitle(_ plan: FlightPlan?) -> String {
        let callsign = plan?.callsign ?? flight.callsign
        let type = plan?.aircraftType ?? flight.aircraftType
        let tail = flight.tail ?? plan?.registration
        return [callsign, type, tail].compactMap { $0 }.joined(separator: " · ")
    }

    private static let format: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "d MMM HH:mm'Z'"
        return formatter
    }()

    static func utc(_ t: Double) -> String { format.string(from: Date(timeIntervalSince1970: t)) }

    /// Off-block and in-block (gate), take-off and landing (runway): the
    /// actual time, else the estimated one (~), with the schedule when known.
    static func rows(_ t: OwnFlight.Times) -> [(String, String)] {
        func best(_ actual: Double?, _ estimated: Double?, scheduled: Double? = nil) -> String? {
            let value = actual.map { utc($0) } ?? estimated.map { "~" + utc($0) }
            let plan = scheduled.map { "scheduled \(format.string(from: Date(timeIntervalSince1970: $0)).split(separator: " ").last ?? "")" }
            guard let shown = value ?? plan.map({ _ in utc(scheduled!) }) else { return nil }
            return [shown, actual == nil && value != nil ? plan : nil].compactMap { $0 }.joined(separator: " · ")
        }
        return [
            ("Off-block", best(t.offBlockActual, t.offBlockEstimated, scheduled: t.offBlockScheduled)),
            ("Take-off", best(t.takeOffActual, t.takeOffEstimated)),
            ("Landing", best(t.landingActual, t.landingEstimated)),
            ("In-block", best(t.inBlockActual, t.inBlockEstimated, scheduled: t.inBlockScheduled)),
        ].compactMap { label, value in value.map { (label, $0) } }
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
                    VStack(alignment: .leading, spacing: 2) {
                        Text(plan.callsign)
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                        Text(subtitle)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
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

    private var subtitle: String {
        (["\(plan.departure) → \(plan.destination)"] + [plan.aircraftType, plan.registration, plan.address].compactMap { $0 })
            .joined(separator: " · ")
    }
}
