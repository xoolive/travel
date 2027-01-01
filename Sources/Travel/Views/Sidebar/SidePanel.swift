import SwiftUI

/// The floating panel: sources, or the selected target with its plots.
struct SidePanel: View {
    @Bindable var state: AppState
    @Binding var showSources: Bool

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 10)
            if let id = state.selectedID {
                TargetDetail(state: state, id: id)
            } else if let flight = state.listedFlights.first(where: { $0.id == state.selectedFlightID })
                        ?? state.ownFlights.first(where: { $0.id == state.selectedFlightID }) {
                FlightDetail(state: state, flight: flight)
            } else if let plan = state.flightPlans.first(where: { $0.id == state.selectedPlanID }) {
                PlanDetail(state: state, plan: plan)
            } else {
                HStack {
                    Text("Sources")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    CloseButton { showSources = false }
                }
                .padding(.horizontal, 16)
                SourceList(state: state)
            }
        }
        .floatingPanel()
    }
}

struct CloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .help("Close")
    }
}

/// Where data comes from: live sources and recordings.
/// Selecting several recordings shows them together.
struct SourceList: View {
    @Bindable var state: AppState
    @AppStorage("sidebar.live.expanded") private var liveExpanded = true
    @AppStorage("sidebar.recordings.expanded") private var recordingsExpanded = true
    /// The Beast groups folded, by name, separated by commas.
    @AppStorage("sidebar.live.collapsedGroups") private var collapsedGroupsText = ""

    private var collapsedGroups: Set<String> {
        Set(collapsedGroupsText.split(separator: ",").map(String.init))
    }

    private func expandedBinding(_ group: BeastGroup) -> Binding<Bool> {
        Binding(get: { !collapsedGroups.contains(group.rawValue) }, set: { expanded in
            var groups = collapsedGroups
            if expanded { groups.remove(group.rawValue) } else { groups.insert(group.rawValue) }
            collapsedGroupsText = groups.sorted().joined(separator: ",")
        })
    }

    var body: some View {
        List(selection: $state.selection) {
            FlightsSection(state: state)

            Section {
                SidebarHeader(title: "Live", expanded: $liveExpanded) {
                    Button {
                        state.isRecordingLive.toggle()
                    } label: {
                        Image(systemName: state.isRecordingLive ? "record.circle.fill" : "record.circle")
                            .foregroundStyle(state.isRecordingLive ? Color.red : Color.primary)
                    }
                    .buttonStyle(.borderless)
                    .help(state.isRecordingLive ? "Stop recording" : "Record the receivers (Parquet, \(History.displayFolder)/parquet)")
                    Button {
                        state.sourceDraft = LiveSource.template
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .help("Add a live source")
                }
            
                if liveExpanded {
                let ungrouped = state.shownLiveSources.filter { BeastGroup(of: $0) == nil }
                ForEach(ungrouped) { source in
                    LiveRow(state: state, source: source) { state.sourceDraft = source }
                        .tag(AppState.tag(source))
                }
                .onMove { state.moveLiveSources(ungrouped, from: $0, to: $1) }
                ForEach(BeastGroup.allCases) { group in
                    let members = state.shownLiveSources.filter { BeastGroup(of: $0) == group }
                    if !members.isEmpty {
                        BeastGroupRow(state: state, group: group, members: members, expanded: expandedBinding(group))
                        if !collapsedGroups.contains(group.rawValue) {
                            ForEach(members) { source in
                                LiveRow(state: state, source: source) { state.sourceDraft = source }
                                    .tag(AppState.tag(source))
                                    .padding(.leading, 12)
                            }
                            .onMove { state.moveLiveSources(members, from: $0, to: $1) }
                        }
                    }
                }
                if state.shownLiveSources.isEmpty {
                    Text("No live source")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                }
            }

            Section {
                SidebarHeader(title: "Recordings", expanded: $recordingsExpanded) { EmptyView() }
            
                if recordingsExpanded {
                ForEach(state.recordingGroups) { group in
                    RecordingCard(state: state, group: group)
                }
                // Radials decoded by voracious: shown on the map together,
                // one card at a time.
                ForEach(state.vorSessions) { session in
                    VorSessionRow(session: session, selected: session.id == state.selectedVorSession,
                                  decoding: state.decoding.contains(session.url.path),
                                  stop: { state.stopDecoding(sessionsOf: session.url) })
                        .contentShape(Rectangle())
                        .onTapGesture {
                            state.selectVorSession(state.selectedVorSession == session.id ? nil : session.id)
                        }
                        .help(session.url.path)
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([session.url]) }
                            if state.decoding.contains(session.url.path) {
                                Button("Stop Decoding") { state.stopDecoding(sessionsOf: session.url) }
                            }
                            Button("Remove") { state.removeVorSession(session.id) }
                        }
                }
                if state.sources.isEmpty && state.vorSessions.isEmpty {
                    Text("No recording")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                }
            }

            HistorySection(state: state)
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .sheet(item: $state.sourceDraft) { source in
            LiveSourceEditor(
                state: state,
                source: source,
                isNew: !state.liveSources.contains { $0.id == source.id },
                onSave: { state.save($0) }
            )
        }
        .safeAreaInset(edge: .bottom) {
            if state.dataset != nil {
                Text(summary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(12)
            }
        }
    }

    private var summary: String {
        let aircraft = state.panelEntities.reduce(0) { $0 + ($1.kind == .aircraft && !$1.interrogatedOnly ? 1 : 0) }
        let interrogated = state.panelEntities.reduce(0) { $0 + ($1.interrogatedOnly && !$1.seldomInterrogated ? 1 : 0) }
        let ships = state.panelEntities.reduce(0) { $0 + ($1.kind == .ship ? 1 : 0) }
        return "\(aircraft) aircraft · \(ships) ships" + (interrogated > 0 ? " · \(interrogated) TCAS targets" : "")
    }
}

/// A sidebar section title, as the section's first row: its disclosure
/// chevron always shown and its buttons at a fixed place, legible on the
/// panel's material.
struct SidebarHeader<Trailing: View>: View {
    /// From the panel's edge to the buttons: shared with the rows' buttons
    /// (start, stop) so that they line up.
    static var trailingInset: CGFloat { 8 }

    let title: String
    @Binding var expanded: Bool
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 4) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 10)
                    Text(title)
                        .font(.callout.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Collapse" : "Expand")
            Spacer()
            // A fixed width: the button and its progress indicator take the same place.
            trailing().frame(width: 18)
        }
        // An ordinary row, not a section header: the sidebar gives headers a
        // disclosure button of its own on hover, which moved this one.
        .padding(.top, 4)
        .padding(.trailing, Self.trailingInset)
    }
}

/// A voracious session in the Recordings section: station, frequency, radial.
struct VorSessionRow: View {
    let session: VorSession
    let selected: Bool
    /// Its recording (or SDR) is being decoded: a spinner, and a stop button.
    var decoding = false
    var stop: () -> Void = {}

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            if let navaid = session.navaid {
                Image(nsImage: NavaidSymbol.image(for: navaid, label: false, selected: false))
            } else {
                Image(systemName: "hexagon").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(session.navaid?.ident ?? session.ident ?? "VOR").fontWeight(.medium)
                    if let frequency = session.frequency {
                        Text(String(format: "%.2f MHz", frequency)).foregroundStyle(.secondary)
                    }
                    if let radial = session.radial {
                        Spacer(minLength: 4)
                        Text(String(format: "%.1f°", radial.median)).monospacedDigit()
                    }
                }
                Text(subtitle)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if decoding {
                Spacer(minLength: 4)
                ProgressView()
                    .controlSize(.mini)
                Button(action: stop) {
                    Image(systemName: "stop.fill")
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .help(session.url.path.hasPrefix("/sdr/") ? "Stop receiving" : "Stop decoding \(session.url.lastPathComponent)")
            }
        }
        .padding(.vertical, 1)
        .padding(.horizontal, 4)
        .background(selected ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 5))
    }

    private var subtitle: String {
        var parts: [String] = []
        if let start = session.start {
            parts.append(Date(timeIntervalSince1970: start).formatted(
                Date.FormatStyle(timeZone: .gmt).year().month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) + "Z")
        }
        parts.append("\(session.valid.count)/\(session.observations.count) radials")
        if session.navaid != nil, !session.confirmed { parts.append("not confirmed") }
        return parts.joined(separator: " · ")
    }
}

/// The recordings of one trip: its flight, route and day as in History,
/// and a badge per source that switches it on or off. Clicking the card
/// shows the trip.
struct RecordingCard: View {
    @Bindable var state: AppState
    let group: RecordingGroup

    private var ids: Set<String> { Set(group.items.map(\.id)) }

    private func badge(_ provenance: Provenance, _ items: [SourceItem]) -> some View {
        let on = !shown.isEmpty && items.allSatisfy { shown.contains($0.id) }
        let state = on ? " (shown; click to hide)" : " (click to show)"
        let files = items.map(\.url.lastPathComponent).joined(separator: "\n")
        return Button {
            self.state.toggle(items, in: group)
        } label: {
            SourceBadge(provenance: provenance, on: on)
        }
        .buttonStyle(.plain)
        .help(provenance.help + state + "\n" + files)
    }

    private var planBadge: some View {
        let on = !Set(group.plans).isSubset(of: state.hiddenPlans)
        return Button {
            state.togglePlans(of: group)
        } label: {
            SourceBadge(provenance: .plan, on: on)
        }
        .buttonStyle(.plain)
        .help(Provenance.plan.help + (on ? " (on the map; click to hide)" : " (click to draw it)"))
    }
    private var shown: Set<String> { state.selection.intersection(ids) }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if !group.title.isEmpty {
                    Text(group.title).fontWeight(.medium).lineLimit(1)
                }
                if let route = group.route {
                    Text(route).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let date = group.date {
                    Text(Date(timeIntervalSince1970: date)
                        .formatted(Date.FormatStyle(timeZone: group.timeZone ?? TimeZone(identifier: "UTC")!)
                            .day().month(.abbreviated).year()))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            FlowLayout {
                ForEach(group.provenances, id: \.provenance) { source in
                    badge(source.provenance, source.items)
                }
                // The trip's flight plan: drawn on the map or not.
                if !group.plans.isEmpty { planBadge }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(shown.isEmpty ? Color.clear : Color.accentColor.opacity(0.18),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { state.showGroup(group) }
        .help(group.items.map(\.url.path).joined(separator: "\n"))
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(group.items.map(\.url)) }
            Button("Remove") { state.remove(group) }
        }
    }
}

/// The Beast receivers of one kind of address, listed together.
enum BeastGroup: String, CaseIterable, Identifiable {
    /// Online services: Airframes.io, Flightradar24, SeRo, Digitraffic.
    case services = "Services"
    case tcp = "TCP"
    case websocket = "WebSocket"
    case udp = "UDP"

    var id: String { rawValue }

    init?(of source: LiveSource) {
        if [.airframes, .flightradar24, .sero, .digitraffic].contains(source.service) {
            self = .services
            return
        }
        guard source.service == .beast else { return nil }
        let address = source.address.trimmingCharacters(in: .whitespaces)
        if address.hasPrefix("ws://") || address.hasPrefix("wss://") {
            self = .websocket
        } else if address.hasPrefix("udp://") {
            self = .udp
        } else {
            self = .tcp
        }
    }
}

/// A group's header: folds it, says how many receive, starts or stops them all.
struct BeastGroupRow: View {
    @Bindable var state: AppState
    let group: BeastGroup
    let members: [LiveSource]
    @Binding var expanded: Bool

    var body: some View {
        let running = members.filter(state.isRunning)
        let connected = members.filter { state.status(of: $0) == .connected }
        SidebarHeader(title: group.rawValue, expanded: $expanded) {
            // Services are started one by one.
            if group != .services {
            Button {
                if running.isEmpty { members.forEach(state.start) } else { running.forEach(state.stop) }
            } label: {
                Image(systemName: running.isEmpty ? "play.fill" : "stop.fill")
            }
            .buttonStyle(.borderless)
            .help(running.isEmpty ? "Start every \(group.rawValue) receiver" : "Stop the \(group.rawValue) receivers")
            }
        }
        .overlay(alignment: .trailing) {
            Text(running.isEmpty ? "\(members.count)" : "\(connected.count)/\(members.count)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.trailing, group == .services ? 8 : 34)
                .allowsHitTesting(false)
        }
    }
}
