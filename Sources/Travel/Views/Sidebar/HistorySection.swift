import SwiftUI

/// Past trips, by year: Flighty's own flights and the data folder's files.
/// Collapsed at first; scanned the first time it is opened. Clicking a trip
/// opens what Travel can read of it.
struct HistorySection: View {
    @Bindable var state: AppState
    @AppStorage("sidebar.history.expanded") private var expanded = false
    @State private var openYears: Set<Int> = []
    @State private var showsMapSettings = false
    @State private var showsAISRename = false
    @State private var aisTripToRename: History.Entry?
    @State private var aisTitle = ""

    var body: some View {
        let query = state.historyQuery
        Section {
            SidebarHeader(title: "History", expanded: $expanded) {
                if state.isScanningHistory {
                    ProgressView().controlSize(.mini)
                } else if expanded {
                    // The trips of the filter (all without one) bundled on
                    // the map; clicked again, taken off.
                    if let all = state.history {
                        Button {
                            if state.historyMap != nil {
                                state.closeHistoryMap()
                            } else {
                                let filtering = !query.trimmingCharacters(in: .whitespaces).isEmpty
                                state.showHistoryMap(all, aroundHere: !filtering)
                            }
                        } label: {
                            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                .foregroundStyle(state.historyMap != nil ? Color.accentColor : Color.primary)
                        }
                        .buttonStyle(.borderless)
                        .help(state.historyMap != nil ? "Take the trips off the map"
                              : query.trimmingCharacters(in: .whitespaces).isEmpty ? "All the trips on the map, bundled"
                              : "The matching trips on the map, bundled")
                    }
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
                if let all = state.history {
                    let years = History.filter(all, query)
                    let filtering = !query.trimmingCharacters(in: .whitespaces).isEmpty
                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease")
                        TextField("Airport, route, year or AIS",
                                  text: Binding(get: { state.historyQuery }, set: state.setHistoryQuery))
                            .textFieldStyle(.plain)
                            .help("Examples: TLS 2006, TLS 2024–2026, TLS CDG (both ways), TLS → CDG, AIS Bordeaux")
                        if filtering {
                            Text("\(years.reduce(0) { $0 + $1.entries.count })")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Button {
                                state.setHistoryQuery("")
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Show all trips")
                        }
                    }
                    // Discreet: dimmed, a size below the rows.
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)
                    if state.historyMap != nil || state.historyMapStatus != nil {
                        HStack(spacing: 4) {
                            Image(systemName: "map")
                            Text(state.historyMapStatus ?? "")
                                .lineLimit(1)
                            Spacer()
                            Button {
                                showsMapSettings.toggle()
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                            }
                            .buttonStyle(.borderless)
                            .help("Bundling and drawing settings")
                            .popover(isPresented: $showsMapSettings, arrowEdge: .trailing) {
                                HistoryMapSettingsView(settings: $state.historyMapSettings)
                            }
                            Button {
                                state.closeHistoryMap()
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.borderless)
                            .help("Take the trips off the map")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 6)
                    }
                    ForEach(years) { year in
                        yearRow(year, filtering: filtering)
                        // While filtering, the matching trips are shown at once.
                        if filtering || openYears.contains(year.year) {
                            ForEach(year.entries) { entry in
                                HistoryRow(entry: entry)
                                    .contentShape(Rectangle())
                                    .onTapGesture { state.open(entry) }
                                    .contextMenu {
                                        if entry.isAIS {
                                            Button("Rename AIS Trip…") {
                                                aisTripToRename = entry
                                                aisTitle = entry.displayTitle
                                                showsAISRename = true
                                            }
                                        }
                                        if !entry.files.isEmpty {
                                            Button("Show in Finder") {
                                                NSWorkspace.shared.activateFileViewerSelecting(entry.files.map(\.url))
                                            }
                                        }
                                    }
                            }
                        }
                    }
                    if years.isEmpty, filtering {
                        Text("No trip matches")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if years.isEmpty {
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
        .alert("Rename AIS Trip", isPresented: $showsAISRename, presenting: aisTripToRename) { entry in
            TextField("Trip name", text: $aisTitle)
            Button("Save") { state.renameAISTrip(entry, to: aisTitle) }
            if entry.customTitle != nil {
                Button("Restore Original Name") { state.renameAISTrip(entry, to: "") }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The name is saved in Travel. Recording files are not renamed.")
        }
        .onChange(of: expanded, initial: true) { _, open in
            if open, state.history == nil { state.scanHistory() }
        }
    }

    private func yearRow(_ year: History.Year, filtering: Bool) -> some View {
        let isOpen = filtering || openYears.contains(year.year)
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
                // Cancelled: struck through, not flown.
                if !entry.displayTitle.isEmpty {
                    Text(entry.displayTitle).fontWeight(.medium).lineLimit(1).strikethrough(entry.isCancelled)
                }
                if let origin = entry.origin, let destination = entry.destination {
                    Text("\(origin) → \(destination)").foregroundStyle(.secondary).strikethrough(entry.isCancelled)
                }
                Spacer(minLength: 4)
                // The local day at departure, as Flighty shows it.
                Text(Date(timeIntervalSince1970: entry.date)
                    .formatted(Date.FormatStyle(timeZone: entry.calendar.timeZone).day().month(.abbreviated)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                if entry.isCancelled {
                    Text("Cancelled")
                        .foregroundStyle(.red)
                        .padding(.horizontal, 4)
                        .background(Color.red.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                }
                if entry.files.isEmpty {
                    Text("Flighty only").foregroundStyle(.tertiary)
                } else {
                    if !entry.fromFlighty, !entry.isAIS {
                        Text("not in Flighty").foregroundStyle(.tertiary)
                    }
                    FlowLayout {
                        ForEach(kinds, id: \.provenance) { item in
                            SourceBadge(provenance: item.provenance, readable: item.readable)
                                .help(item.provenance.help)
                        }
                    }
                }
            }
            .font(.caption)
        }
        .padding(.leading, 20)
        .opacity(entry.readable.isEmpty ? 0.6 : 1)
        .help(help)
    }

    /// Each provenance once: readable if one of its files is.
    private var kinds: [(provenance: Provenance, readable: Bool)] {
        var seen: [Provenance: Bool] = [:]
        for file in entry.files { seen[file.provenance, default: false] = seen[file.provenance, default: false] || file.isReadable }
        return seen.sorted { $0.key.order < $1.key.order }.map { ($0.key, $0.value) }
    }

    private var help: String {
        guard !entry.files.isEmpty else { return "In Flighty; no file in the data folder" }
        return entry.files.map { file in
            file.url.lastPathComponent + (file.problem.map { " — \($0)" } ?? "")
        }.joined(separator: "\n")
    }
}
