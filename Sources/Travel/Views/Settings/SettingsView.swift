import AppKit
import SwiftUI
import ThrustFFI

/// Travel ▸ Settings… (⌘,): the aircraft database, and the navigation data
/// the resolver reads.
struct SettingsView: View {
    @Bindable var state: AppState

    var body: some View {
        TabView {
            AircraftDatabaseSettings(state: state)
                .tabItem { Label("Aircraft Database", systemImage: "airplane") }
            ResolverSettingsView(state: state)
                .tabItem { Label("Resolver", systemImage: "map") }
        }
        .frame(width: 620)
        .preferredColorScheme(.dark)
    }
}

// MARK: Aircraft database

/// Where registrations and types come from: jet1090's database or a file.
struct AircraftDatabaseSettings: View {
    @Bindable var state: AppState

    private var isJet1090: Bool { state.database.source == .jet1090 }

    var body: some View {
        Form {
            Section {
                Picker("Source", selection: Binding(
                    get: { isJet1090 },
                    set: { jet1090 in
                        if jet1090 { state.useDatabase(.jet1090) } else { chooseDatabase(for: state) }
                    }
                )) {
                    Text("jet1090 database").tag(true)
                    Text("A file…").tag(false)
                }
                .pickerStyle(.radioGroup)
                PathRow(url: state.database.source.url, exists: state.database.problem.isEmpty)
                HStack {
                    Spacer()
                    Button("Choose File…") { chooseDatabase(for: state) }
                }
            } footer: {
                Text("A CSV table (icao24, registration, typecode), .csv.gz, or a BaseStation .sqb database. jet1090 downloads its own into ~/Library/Caches/jet1090.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Status") {
                if !state.database.problem.isEmpty {
                    Label(state.database.problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else {
                    LabeledContent("Aircraft", value: state.database.count.map { $0.formatted() } ?? "—")
                    if let modified = state.database.modified {
                        LabeledContent("Updated", value: modified.formatted(date: .abbreviated, time: .shortened))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 8)
    }
}

// MARK: Resolver

/// The providers of navigation data: where each is, whether it is read, and
/// the cycle in effect today.
struct ResolverSettingsView: View {
    @Bindable var state: AppState
    @State private var sources: [String: Source] = [:]

    private var settings: ResolverSettings { state.resolverSettings }

    private func update(_ change: (inout ResolverSettings) -> Void) {
        var settings = settings
        change(&settings)
        state.applyResolverSettings(settings)
    }

    var body: some View {
        Form {
            Section {
                PathRow(url: URL(fileURLWithPath: (settings.base as NSString).expandingTildeInPath),
                        exists: FileManager.default.fileExists(atPath: (settings.base as NSString).expandingTildeInPath))
                HStack {
                    Spacer()
                    Button("Default") { update { $0.base = ResolverSettings.defaultBase.path } }
                        .disabled(settings.base == ResolverSettings.defaultBase.path)
                    Button("Choose Folder…") {
                        if let url = choose(folder: true, message: "Choose the folder of the AIRAC data, with one folder per provider") {
                            update { $0.base = url.path }
                        }
                    }
                }
            } header: {
                Text("AIRAC data")
            } footer: {
                Text("Each provider below is a folder in it, unless chosen elsewhere.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                ForEach(ResolverSettings.Provider.allCases) { provider in
                    ProviderRow(provider: provider, settings: settings,
                                source: provider.family.flatMap { sources[$0] },
                                update: update)
                }
            } header: {
                Text("Providers")
            } footer: {
                Text("Routes are resolved on the cycle in effect at the date of each flight; the most recent official source wins, X-Plane only completes what it lacks. Changes apply at once.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 8)
        .task(id: settings) {
            let now = Date().timeIntervalSince1970
            let found = await Task.detached(priority: .utility) { RouteResolver.sources(when: now) }.value
            sources = Dictionary(found.map { ($0.family, $0) }) { first, _ in first }
        }
    }
}

/// One provider: on or off, its path, the cycle in effect today.
private struct ProviderRow: View {
    let provider: ResolverSettings.Provider
    let settings: ResolverSettings
    let source: Source?
    let update: ((inout ResolverSettings) -> Void) -> Void

    private var url: URL { settings.url(provider) }
    private var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Toggle(provider.title, isOn: Binding(
                    get: { settings.isEnabled(provider) },
                    set: { on in update { if on { $0.disabled.remove(provider) } else { $0.disabled.insert(provider) } } }
                ))
                Spacer()
                Text(status)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(source == nil && settings.isEnabled(provider) && provider.family != nil ? Color.orange : Color.secondary)
            }
            Text(provider.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                PathRow(url: url, exists: exists)
                Spacer()
                if settings.paths[provider] != nil {
                    Button("Default") { update { $0.paths[provider] = nil } }
                        .controlSize(.small)
                }
                Button("Choose…") {
                    if let chosen = choose(folder: !provider.isFile, message: "Choose the data of \(provider.title)") {
                        update { $0.paths[provider] = chosen.path }
                    }
                }
                .controlSize(.small)
            }
        }
        .opacity(settings.isEnabled(provider) ? 1 : 0.5)
        .padding(.vertical, 2)
    }

    /// "AIRAC 2612", "2026-11-26 (closest)", "missing", "off".
    private var status: String {
        guard settings.isEnabled(provider) else { return "off" }
        guard exists else { return "missing" }
        guard provider.family != nil else { return "" }
        guard let source else { return "no data" }
        let cycle = source.airac.map { $0.count == 4 ? "AIRAC \($0)" : $0 } ?? source.label
        return source.exact ? cycle : "\(cycle) (closest)"
    }
}

/// A path, shortened with `~`, in red when nothing is there.
private struct PathRow: View {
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
private func choose(folder: Bool, message: String) -> URL? {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = folder
    panel.canChooseFiles = !folder
    panel.message = message
    return panel.runModal() == .OK ? panel.url : nil
}
