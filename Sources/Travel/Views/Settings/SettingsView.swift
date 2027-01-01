import AppKit
import SwiftUI
import ThrustFFI

/// Travel ▸ Settings… (⌘,): the aircraft database, the navigation data the
/// resolver reads, the folder of the history, the map.
struct SettingsView: View {
    @Bindable var state: AppState

    var body: some View {
        TabView {
            AircraftDatabaseSettings(state: state)
                .tabItem { Label("Aircraft", systemImage: "airplane") }
            ResolverSettingsView(state: state)
                .tabItem { Label("Resolver", systemImage: "map") }
            HistorySettings(state: state)
                .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
            MapSettings(state: state)
                .tabItem { Label("Map", systemImage: "globe") }
        }
        .frame(width: 620)
        .preferredColorScheme(.dark)
    }
}

// MARK: History

/// Where the past trips are read from, and where Travel records.
struct HistorySettings: View {
    let state: AppState
    @AppStorage(History.parquetMinutesKey) private var minutes = 10
    @AppStorage(AppState.liveDetailsMinutesKey) private var detailsMinutes = AppState.liveDefaults[AppState.liveDetailsMinutesKey]!
    @AppStorage(AppState.liveKeepHoursKey) private var keepHours = AppState.liveDefaults[AppState.liveKeepHoursKey]!
    @AppStorage(AppState.liveMemoryKey) private var memory = AppState.liveDefaults[AppState.liveMemoryKey]!
    /// The folder set here, empty for the default (redraws the view).
    @State private var path = UserDefaults.standard.string(forKey: History.folderKey) ?? ""

    var body: some View {
        let folder = History.folder
        Form {
            Section {
                HStack {
                    PathRow(url: folder, exists: FileManager.default.fileExists(atPath: folder.path))
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                        .disabled(!FileManager.default.fileExists(atPath: folder.path))
                    Button("Choose Folder…") {
                        if let url = choose(folder: true, message: "Choose the root folder of the trips' data") {
                            set(url.path)
                        }
                    }
                }
            } header: {
                Text("Data root folder")
            }
            Section("Record") {
                Picker("Parquet file length", selection: $minutes) {
                    ForEach([1, 5, 10, 15, 30, 60], id: \.self) { Text("\($0) min").tag($0) }
                }
                .onChange(of: minutes) { state.updateBeastRecording() }
            }
            Section("Live data in memory") {
                Picker("Every message", selection: $detailsMinutes) {
                    Text("Always").tag(0)
                    ForEach([15, 30, 60, 120, 360], id: \.self) { Text($0 < 60 ? "\($0) min" : "\($0 / 60) h").tag($0) }
                }
                Picker("Positions", selection: $keepHours) {
                    Text("Always").tag(0)
                    ForEach([1, 6, 12, 24, 48], id: \.self) { Text("\($0) h").tag($0) }
                }
                Picker("At most", selection: $memory) {
                    Text("No limit").tag(0)
                    ForEach([300, 500, 700, 1000, 2000], id: \.self) { Text($0 < 1000 ? "\($0) MB" : "\($0 / 1000) GB").tag($0) }
                }
            }
            .onChange(of: detailsMinutes) { state.applyLiveLimits() }
            .onChange(of: keepHours) { state.applyLiveLimits() }
            .onChange(of: memory) { state.applyLiveLimits() }
        }
        .formStyle(.grouped)
    }

    /// The folder kept (the default one: nothing kept), the history read
    /// again.
    private func set(_ newPath: String) {
        let newPath = newPath == History.defaultFolder.path ? "" : newPath
        if newPath.isEmpty {
            UserDefaults.standard.removeObject(forKey: History.folderKey)
        } else {
            UserDefaults.standard.set(newPath, forKey: History.folderKey)
        }
        path = newPath
        state.scanHistory()
    }
}

// MARK: Map

/// What the map shows beyond the layers of its menu.
struct MapSettings: View {
    @Bindable var state: AppState

    var body: some View {
        Form {
            Section {
                Toggle("Non-commercial airports", isOn: $state.showsNonCommercialAirports)
                    .help("The airports without an IATA code, without airline traffic")
                Toggle("Closed airports", isOn: $state.showsClosedAirports)
                Toggle("Heliports", isOn: $state.showsHeliports)
                Toggle("Glide slope DMEs", isOn: $state.showsILSDMEs)
            } header: {
                Text("Airports")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 8)
    }
}

// MARK: Aircraft database

/// Where registrations and types come from: a list of sources in order, the
/// first knowing a field winning; each with its count, its date, and a
/// refresh when Travel can (BaseStation, or a file with a command).
struct AircraftDatabaseSettings: View {
    @Bindable var state: AppState

    private var sources: [AircraftDatabase.Source] { state.databaseSources }

    var body: some View {
        Form {
            Section {
                ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                    DatabaseSourceRow(state: state, source: source, index: index, count: sources.count,
                                      change: change)
                }
                HStack {
                    Menu {
                        Button("File…") { chooseDatabase(for: state) }
                        Button("BaseStation (jetvision.de)") { change { $0.append(.basestation) } }
                            .disabled(sources.contains { $0.kind == .basestation })
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Add a source: a file (CSV, .csv.gz, BaseStation .sqb), or the BaseStation database of jetvision.de")
                    Spacer()
                }
            } header: {
                Text("Aircraft database")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 8)
    }

    private func change(_ edit: (inout [AircraftDatabase.Source]) -> Void) {
        var changed = sources
        edit(&changed)
        state.setDatabaseSources(changed)
    }
}

/// One source of the aircraft database: its name and path, its count and
/// date, its buttons (refresh, order, remove), and for a file the command
/// that refreshes it.
private struct DatabaseSourceRow: View {
    @Bindable var state: AppState
    let source: AircraftDatabase.Source
    let index: Int
    let count: Int
    let change: ((inout [AircraftDatabase.Source]) -> Void) -> Void
    @State private var command = ""

    private var part: AircraftTable? { state.database.part(source) }
    private var problem: String? { part.flatMap { $0.problem.isEmpty ? nil : $0.problem } }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(source.label).fontWeight(.medium)
                Spacer()
                order
            }
            HStack(alignment: .firstTextBaseline) {
                Text((source.url.path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(problem == nil ? Color.secondary : Color.red)
                    .help(problem ?? source.url.path)
                Spacer()
                Text(summary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .center, spacing: 6) {
                if source.kind == .file {
                    TextField("", text: $command, prompt: Text("refresh command, run in the file's folder"))
                        .textFieldStyle(.plain)
                        .font(.caption.monospaced())
                        .onSubmit(save)
                    Spacer()
                } else {
                    Spacer()
                    Text("download from jetvision.de")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                refresh
            }
        }
        .padding(.vertical, 2)
        .onAppear { command = source.refresh ?? "" }
        .onDisappear(perform: save)
    }

    /// "499,186 aircraft · 12 Nov 2026"
    private var summary: String {
        guard problem == nil, let count = part?.count else { return problem == nil ? "" : "unreadable" }
        return (["\(count.formatted()) aircraft"] + [part?.modified?.formatted(date: .abbreviated, time: .omitted)].compactMap { $0 })
            .joined(separator: " · ")
    }

    @ViewBuilder private var refresh: some View {
        if state.refreshingDatabases.contains(source.id) {
            ProgressView().controlSize(.small).frame(width: 20)
        } else {
            Button { state.refreshDatabase(source) } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .disabled(!source.refreshable)
                .help(source.kind == .basestation ? "Download again from jetvision.de"
                      : source.refreshable ? "Run: \(source.refresh ?? "")" : "No refresh command")
        }
    }

    private var order: some View {
        HStack(spacing: 2) {
            Button { change { $0.swapAt(index, index - 1) } } label: { Image(systemName: "chevron.up") }
                .disabled(index == 0)
                .help("Read before")
            Button { change { $0.swapAt(index, index + 1) } } label: { Image(systemName: "chevron.down") }
                .disabled(index == count - 1)
                .help("Read after")
            Button { change { $0.removeAll { $0.id == source.id } } } label: { Image(systemName: "minus.circle") }
                .help("Remove")
        }
        .buttonStyle(.borderless)
    }

    private func save() {
        let value = command.trimmingCharacters(in: .whitespaces)
        guard source.kind == .file, (source.refresh ?? "") != value else { return }
        change { sources in
            if let i = sources.firstIndex(where: { $0.id == source.id }) { sources[i].refresh = value.isEmpty ? nil : value }
        }
    }
}

/// A path, shortened with `~`, in red when nothing is there.
struct PathRow: View {
    let url: URL
    let exists: Bool

    var body: some View {
        Text((url.path as NSString).abbreviatingWithTildeInPath)
            .font(.caption.monospaced())
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(exists ? Color.primary : Color.red)
            .textSelection(.enabled)
            .help(exists ? url.path : "\(url.path): not found")
    }
}

@MainActor
func choose(folder: Bool, message: String) -> URL? {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = folder
    panel.canChooseFiles = !folder
    panel.message = message
    return panel.runModal() == .OK ? panel.url : nil
}
