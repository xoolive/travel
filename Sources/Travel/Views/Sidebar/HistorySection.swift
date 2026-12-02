import SwiftUI

/// Past trips, by year: Flighty's own flights and the data folder's files.
/// Collapsed at first; scanned the first time it is opened. Clicking a trip
/// opens what Travel can read of it.
struct HistorySection: View {
    @Bindable var state: AppState
    @AppStorage("sidebar.history.expanded") private var expanded = false
    @State private var openYears: Set<Int> = []

    var body: some View {
        Section {
            SidebarHeader(title: "History", expanded: $expanded) {
                if state.isScanningHistory {
                    ProgressView().controlSize(.mini)
                } else if expanded {
                    Button {
                        state.scanHistory()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Read Flighty and \(History.folder.path) again")
                }
            }

            if expanded {
                if let years = state.history {
                    ForEach(years) { year in
                        yearRow(year)
                        if openYears.contains(year.year) {
                            ForEach(year.entries) { entry in
                                HistoryRow(entry: entry)
                                    .contentShape(Rectangle())
                                    .onTapGesture { state.open(entry) }
                                    .contextMenu {
                                        if !entry.files.isEmpty {
                                            Button("Show in Finder") {
                                                NSWorkspace.shared.activateFileViewerSelecting(entry.files.map(\.url))
                                            }
                                        }
                                    }
                            }
                        }
                    }
                    if years.isEmpty {
                        Text("No flight in Flighty, nothing in \(History.folder.path)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Reading Flighty and the data folder…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: expanded, initial: true) { _, open in
            if open, state.history == nil { state.scanHistory() }
        }
    }

    private func yearRow(_ year: History.Year) -> some View {
        let isOpen = openYears.contains(year.year)
        let gaps = year.entries.filter { !$0.problems.isEmpty }.count
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                if isOpen { openYears.remove(year.year) } else { openYears.insert(year.year) }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 10)
                Text(String(year.year)).fontWeight(.medium)
                Spacer()
                Text("\(year.entries.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if gaps > 0 {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .help("\(gaps) trips with files Travel cannot read")
                }
            }
            .padding(.leading, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct HistoryRow: View {
    let entry: History.Entry


    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                if !entry.title.isEmpty {
                    Text(entry.title).fontWeight(.medium).lineLimit(1)
                }
                if let origin = entry.origin, let destination = entry.destination {
                    Text("\(origin) → \(destination)").foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                // The local day at departure, as Flighty shows it.
                Text(Date(timeIntervalSince1970: entry.date)
                    .formatted(Date.FormatStyle(timeZone: entry.calendar.timeZone).day().month(.abbreviated)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                if entry.files.isEmpty {
                    Text("Flighty only").foregroundStyle(.tertiary)
                } else {
                    if !entry.fromFlighty {
                        Text("not in Flighty").foregroundStyle(.tertiary)
                    }
                    ForEach(kinds, id: \.kind) { item in
                        Text(item.kind.rawValue)
                            .foregroundStyle(item.readable ? Color.secondary : Color.orange)
                    }
                }
            }
            .font(.caption)
        }
        .padding(.leading, 20)
        .opacity(entry.readable.isEmpty ? 0.6 : 1)
        .help(help)
    }

    /// Each kind of file once: readable if one of them is.
    private var kinds: [(kind: History.File.Kind, readable: Bool)] {
        var seen: [History.File.Kind: Bool] = [:]
        for file in entry.files { seen[file.kind, default: false] = seen[file.kind, default: false] || file.isReadable }
        return seen.sorted { $0.key.order < $1.key.order }.map { ($0.key, $0.value) }
    }

    private var help: String {
        guard !entry.files.isEmpty else { return "In Flighty; no file in the data folder" }
        return entry.files.map { file in
            file.url.lastPathComponent + (file.problem.map { " — \($0)" } ?? "")
        }.joined(separator: "\n")
    }
}
