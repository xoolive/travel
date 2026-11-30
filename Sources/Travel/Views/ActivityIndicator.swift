import SwiftUI

/// Beside the map controls: a spinner while downloads run (B2B plans,
/// OpenStreetMap layouts), a warning once one failed. Hovering it lists
/// what runs and what failed, with the errors.
struct ActivityIndicator: View {
    let state: AppState
    @State private var hovered = false
    @State private var listHovered = false
    @State private var pointerInside = false

    private var running: [AppState.Activity] { state.activities.filter { $0.ended == nil } }
    private var failed: [AppState.Activity] { state.activities.filter { $0.error != nil } }

    var body: some View {
        let running = running, failed = failed
        if !running.isEmpty || !failed.isEmpty {
            HStack(spacing: 4) {
                if !running.isEmpty {
                    ProgressView().controlSize(.small)
                    if running.count > 1 {
                        Text("\(running.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if !failed.isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.body)
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 4)
            .frame(height: 24)
            .contentShape(Rectangle())
            .onHover { inside in
                pointerInside = inside
                if inside {
                    hovered = true
                    return
                }
                // Time to reach the list, which keeps it open while hovered.
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    if !pointerInside { hovered = false }
                }
            }
            .popover(isPresented: Binding(get: { hovered || listHovered }, set: { if !$0 { hovered = false; listHovered = false } }),
                     arrowEdge: .bottom) {
                list(running: running, failed: failed)
                    .onHover { listHovered = $0 }
            }
        }
    }

    private func list(running: [AppState.Activity], failed: [AppState.Activity]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !running.isEmpty {
                Text("In progress").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(running) { activity in
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(activity.title)
                        Spacer(minLength: 8)
                        Text(activity.started, style: .timer)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !failed.isEmpty {
                if !running.isEmpty { Divider() }
                HStack {
                    Text("Failed").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear") { state.clearFailedActivities() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                ForEach(failed.reversed()) { activity in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text(activity.title)
                            Spacer(minLength: 8)
                            Text((activity.ended ?? activity.started).formatted(date: .omitted, time: .shortened))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(activity.error ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .font(.callout)
        .padding(12)
        .frame(width: 380)
    }
}
