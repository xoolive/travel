import AppKit
import SwiftUI
import ThrustFFI

/// Settings ▸ Resolver: the root folder of the AIRAC data and the rule for
/// a missing cycle, then the providers by origin (EUROCONTROL, the FAA, the
/// national AIPs, X-Plane, the North Atlantic Tracks), one line each, which
/// unfolds into what their folders hold: the cycles by year, the countries.
struct ResolverSettingsView: View {
    @Bindable var state: AppState
    @State private var inUse: Set<String> = []
    @State private var inventory = AiracInventory()
    @State private var unfolded: Set<ProviderGroup> = []
    /// Made again after a download.
    @State private var scan = 0

    private var settings: ResolverSettings { state.resolverSettings }

    private func update(_ change: (inout ResolverSettings) -> Void) {
        var settings = settings
        change(&settings)
        state.applyResolverSettings(settings)
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    PathRow(url: settings.baseURL, exists: FileManager.default.fileExists(atPath: settings.baseURL.path))
                    Spacer()
                    Button("Default") { update { $0.base = ResolverSettings.defaultBase.path } }
                        .disabled(settings.base == ResolverSettings.defaultBase.path)
                    Button("Choose Folder…") {
                        if let url = choose(folder: true, message: "Choose the folder of the AIRAC data, with one folder per provider") {
                            update { $0.base = url.path }
                        }
                    }
                }
                Picker("Missing cycle: use", selection: Binding(
                    get: { settings.closestCycle },
                    set: { closest in update { $0.closestCycle = closest } }
                )) {
                    Text("Latest earlier data").tag(false)
                    Text("Closest data, earlier or later").tag(true)
                }
                .help("Without the cycle in effect (2611): the latest one before it (2606), or the closest in time (2612)")
            } header: {
                Text("AIRAC data root folder")
            }
            Section {
                ForEach(ProviderGroup.allCases) { group in
                    GroupRow(group: group, settings: settings, inventory: inventory,
                             unfolded: Binding(
                                get: { unfolded.contains(group) },
                                set: { if $0 { unfolded.insert(group) } else { unfolded.remove(group) } }
                             ),
                             update: update,
                             downloaded: {
                                 state.reloadResolverData()
                                 scan += 1
                             })
                    if unfolded.contains(group) {
                        GroupDetails(group: group, settings: settings, inventory: inventory, inUse: inUse, update: update,
                                     downloaded: {
                                         state.reloadResolverData()
                                         scan += 1
                                     })
                            .padding(.leading, 20)
                    }
                }
            } header: {
                Text("Providers")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 8)
        .task(id: "\(scan) \(settings.hashValue)") {
            let now = Date().timeIntervalSince1970
            let settings = settings
            let (found, scanned) = await Task.detached(priority: .utility) {
                (RouteResolver.sources(when: now), AiracInventory(settings: settings))
            }.value
            // the cycles in use today: 2613, and the countries' dates
            inUse = Set(found.flatMap { source -> [String] in
                guard let airac = source.airac else { return [] }
                return airac.split(separator: ",").map { item in
                    let edition = item.split(separator: " ").last.map(String.init) ?? ""
                    return AiracInventory.label(edition)
                }
            })
            inventory = scanned
        }
    }
}

extension ResolverSettings {
    var baseURL: URL { URL(fileURLWithPath: (base as NSString).expandingTildeInPath) }
}

// MARK: Groups

/// The providers by origin.
enum ProviderGroup: String, CaseIterable, Identifiable {
    case eurocontrol, faa, national, xplane, nat

    var id: String { rawValue }

    var title: String {
        switch self {
        case .eurocontrol: "EUROCONTROL"
        case .faa: "United States (FAA)"
        case .national: "National AIPs"
        case .xplane: "X-Plane"
        case .nat: "North Atlantic Tracks"
        }
    }

    var providers: [ResolverSettings.Provider] {
        switch self {
        case .eurocontrol: [.eurocontrol, .ddr]
        case .faa: [.nasr, .cifp, .arcgis]
        case .national: [.siaFrance, .eaipchina, .openAixm, .aiploader]
        case .xplane: [.xplane]
        case .nat: [.nat]
        }
    }

    /// One line: "10 cycles", "31 countries", "8 days".
    func summary(inventory: AiracInventory, settings: ResolverSettings) -> String {
        guard providers.contains(where: settings.isEnabled) else { return "off" }
        switch self {
        case .eurocontrol: return Self.count(Set(inventory.eurocontrolCycles + inventory.ddrCycles).count, "cycle")
        case .faa: return Self.count(Set(inventory.nasrCycles + inventory.cifpCycles).count, "cycle")
        case .national:
            let countries = inventory.countries.filter { country in
                country.entries.contains { settings.isEnabled($0.provider, country: $0.folder) }
            }
            return Self.count(countries.count, "country", plural: "countries")
        case .xplane: return Self.count(inventory.xplaneCycles.count, "cycle")
        case .nat: return Self.count(inventory.natDates.count, "day")
        }
    }

    /// "4 cycles", "missing" for none.
    static func count(_ count: Int, _ noun: String, plural: String? = nil) -> String {
        count == 0 ? "missing" : "\(count) \(count == 1 ? noun : plural ?? noun + "s")"
    }

    static func isProblem(_ text: String) -> Bool { text == "missing" }
}

/// A group: on or off (all its providers), its summary, its buttons, a
/// chevron to unfold it.
private struct GroupRow: View {
    let group: ProviderGroup
    let settings: ResolverSettings
    let inventory: AiracInventory
    @Binding var unfolded: Bool
    let update: ((inout ResolverSettings) -> Void) -> Void
    let downloaded: () -> Void
    @State private var downloading = false
    @State private var failure: String?

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(group.title)
            Spacer()
            let summary = group.summary(inventory: inventory, settings: settings)
            Text(failure ?? summary)
                .font(.caption.monospacedDigit())
                .foregroundStyle(failure != nil || ProviderGroup.isProblem(summary) ? Color.orange : Color.secondary)
            RowEnd(isOn: Binding(
                get: { group.providers.contains(where: settings.isEnabled) },
                set: { on in
                    update { settings in
                        for provider in group.providers {
                            if on { settings.disabled.remove(provider) } else { settings.disabled.insert(provider) }
                        }
                    }
                }
            ), unfolded: $unfolded) {
                if group == .faa {
                    if downloading {
                        ProgressView().controlSize(.small)
                    } else {
                        Button { download() } label: { Image(systemName: "arrow.down.circle") }
                            .buttonStyle(.borderless)
                            .help("Download the NASR subscription and the CIFP of the cycle in effect and of the next one")
                    }
                }
            } folder: {
                Button {
                    let folder = group == .nat ? settings.url(.nat) : group.providers.count > 1 ? settings.baseURL : settings.url(group.providers[0])
                    NSWorkspace.shared.open(FileManager.default.fileExists(atPath: folder.path) ? folder : settings.baseURL)
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Show the folder in the Finder")
            }
        }
    }

    private func download() {
        downloading = true
        failure = nil
        let settings = settings
        Task {
            do {
                let written = try await FaaDownloads.latest(settings: settings)
                if !written.isEmpty { downloaded() }
            } catch {
                failure = "download failed"
            }
            downloading = false
        }
    }
}

// MARK: Details

/// A group unfolded: what its folders hold.
private struct GroupDetails: View {
    let group: ProviderGroup
    let settings: ResolverSettings
    let inventory: AiracInventory
    let inUse: Set<String>
    let update: ((inout ResolverSettings) -> Void) -> Void
    @State private var tab = Tab.aixm
    @State private var unfolded: Set<ResolverSettings.Provider> = []
    /// "downloading", "download failed".
    @State private var arcgisStatus: String?
    let downloaded: () -> Void

    enum Tab: String, CaseIterable { case aixm = "AIXM", aiploader = "aiploader" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch group {
            case .eurocontrol, .faa:
                ForEach(group.providers) { provider in
                    subprovider(provider)
                }
            case .national:
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                switch tab {
                case .aixm:
                    ByContinent(countries: inventory.countries(of: [.siaFrance, .eaipchina, .openAixm]),
                                settings: settings, inUse: inUse, update: update)
                case .aiploader:
                    ByContinent(countries: inventory.countries(of: [.aiploader]),
                                settings: settings, inUse: inUse, update: update)
                }
            case .xplane:
                ByYear(title: nil, folder: settings.url(.xplane), items: inventory.xplaneCycles, inUse: inUse)
            case .nat:
                HStack {
                    PathRow(url: settings.url(.nat), exists: FileManager.default.fileExists(atPath: settings.url(.nat).path))
                    Spacer()
                    if settings.paths[.nat] != nil {
                        Button("Default") { update { $0.paths[.nat] = nil } }
                            .controlSize(.small)
                    }
                    Button("Choose Folder…") {
                        if let chosen = choose(folder: true, message: "Choose the folder of the North Atlantic Tracks, one file per date") {
                            update { $0.paths[.nat] = chosen.path }
                        }
                    }
                    .controlSize(.small)
                }
                ByYear(title: nil, folder: nil, items: inventory.natDates, inUse: [])
            }
        }
        .padding(.vertical, 4)
    }

    private func downloadArcgis() {
        arcgisStatus = "downloading"
        let settings = settings
        Task {
            do {
                _ = try await FaaDownloads.arcgis(settings: settings)
                arcgisStatus = nil
                downloaded()
            } catch {
                arcgisStatus = "download failed"
            }
        }
    }

    /// A provider of EUROCONTROL or of the FAA: on or off, its count,
    /// unfolded into its cycles (or the layers of ArcGIS, with a button to
    /// download them again).
    private func subprovider(_ provider: ResolverSettings.Provider) -> some View {
        let items: [String] = switch provider {
        case .eurocontrol: inventory.eurocontrolCycles
        case .ddr: inventory.ddrCycles
        case .nasr: inventory.nasrCycles
        case .cifp: inventory.cifpCycles
        default: inventory.arcgisLayers
        }
        let summary = provider == .arcgis
            ? ProviderGroup.count(items.count, "layer") + (inventory.arcgisUpdated.map { " · \($0)" } ?? "")
            : ProviderGroup.count(items.count, "cycle")
        let status = provider == .arcgis ? arcgisStatus ?? summary : summary
        let open = unfolded.contains(provider)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Text(provider.title)
                Spacer()
                Text(status)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ProviderGroup.isProblem(status) || status == "download failed" ? Color.orange : Color.secondary)
                RowEnd(isOn: Binding(
                    get: { settings.isEnabled(provider) },
                    set: { on in update { if on { $0.disabled.remove(provider) } else { $0.disabled.insert(provider) } } }
                ), unfolded: Binding(
                    get: { open },
                    set: { if $0 { unfolded.insert(provider) } else { unfolded.remove(provider) } }
                )) {
                    if provider == .arcgis {
                        if arcgisStatus == "downloading" {
                            ProgressView().controlSize(.small)
                        } else {
                            Button { downloadArcgis() } label: { Image(systemName: "arrow.down.circle") }
                                .buttonStyle(.borderless)
                                .help("Download the layers of the open data portal of the FAA again (some hundreds of MB)")
                        }
                    }
                } folder: {
                    EmptyView()
                }
            }
            if open {
                if provider == .arcgis {
                    FolderName(url: settings.url(provider))
                    Text(items.joined(separator: " · "))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    ByYear(title: nil, folder: settings.url(provider), items: items, inUse: inUse)
                }
            }
        }
        .opacity(settings.isEnabled(provider) ? 1 : 0.5)
    }
}

/// The end of a row, the same in all: the buttons of the row (download,
/// folder) in slots of fixed width, the switch, the chevron, so that the
/// switches line up at the right.
private struct RowEnd<Action: View, Folder: View>: View {
    @Binding var isOn: Bool
    var unfolded: Binding<Bool>?
    @ViewBuilder var action: () -> Action
    @ViewBuilder var folder: () -> Folder

    var body: some View {
        HStack(spacing: 8) {
            action().frame(width: 20)
            folder().frame(width: 20)
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
            if let unfolded {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { unfolded.wrappedValue.toggle() }
                } label: {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(unfolded.wrappedValue ? 90 : 0))
                        .frame(width: 16)
                }
                .buttonStyle(.borderless)
            } else {
                Color.clear.frame(width: 16, height: 1)
            }
        }
    }
}

extension RowEnd where Action == EmptyView, Folder == EmptyView {
    init(isOn: Binding<Bool>, unfolded: Binding<Bool>?) {
        self.init(isOn: isOn, unfolded: unfolded, action: { EmptyView() }, folder: { EmptyView() })
    }
}

/// The name of a folder under the root ("faa_nasr/"), in red when missing.
private struct FolderName: View {
    let url: URL

    var body: some View {
        let exists = FileManager.default.fileExists(atPath: url.path)
        Text(url.lastPathComponent + "/")
            .font(.caption.monospaced())
            .foregroundStyle(exists ? Color.secondary : Color.red)
            .help(exists ? url.path : "\(url.path): not found")
    }
}

/// "2026  2606 · 2611 · 2612 · 2613", one line a year, the latest first;
/// the cycles in use in bold.
private struct ByYear: View {
    let title: String?
    let folder: URL?
    let items: [String]
    let inUse: Set<String>

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                if let title { Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                if let folder { FolderName(url: folder) }
            }
            let years = Dictionary(grouping: items, by: AiracInventory.year)
            ForEach(years.keys.sorted(by: >), id: \.self) { year in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(year).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    (years[year] ?? []).sorted().enumerated().reduce(Text("")) { line, pair in
                        let (index, item) = pair
                        return line + Text(index == 0 ? "" : " · ")
                            + Text(AiracInventory.short(item)).fontWeight(inUse.contains(item) ? .bold : .regular)
                    }
                    .font(.caption.monospacedDigit())
                }
            }
        }
    }
}

/// The countries by ICAO region, each with its flag, a box to leave it aside,
/// and its editions.
private struct ByContinent: View {
    let countries: [AiracInventory.Country]
    let settings: ResolverSettings
    let inUse: Set<String>
    let update: ((inout ResolverSettings) -> Void) -> Void

    var body: some View {
        let continents = Dictionary(grouping: countries, by: \.region)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(continents.keys.sorted(), id: \.self) { continent in
                VStack(alignment: .leading, spacing: 2) {
                    Text(continent.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(continents[continent] ?? []) { country in
                        row(country)
                    }
                }
            }
        }
    }

    private func isOn(_ country: AiracInventory.Country) -> Bool {
        country.entries.contains { settings.isEnabled($0.provider, country: $0.folder) }
    }

    private func row(_ country: AiracInventory.Country) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(country.flag)
            Text(country.name)
            Spacer()
            country.entries.enumerated().reduce(Text("")) { line, pair in
                let (position, entry) = pair
                let separator = Text(position == 0 ? "" : "   ")
                let editions = entry.editions.prefix(4).enumerated().reduce(Text("")) { text, pair in
                    let (index, edition) = pair
                    return text + Text(index == 0 ? "" : " · ")
                        + Text(AiracInventory.label(edition)).fontWeight(inUse.contains(AiracInventory.label(edition)) ? .bold : .regular)
                }
                let more = entry.editions.count > 4 ? Text(" +\(entry.editions.count - 4)") : Text("")
                return line + separator + Text(entry.source + " ").foregroundStyle(.tertiary) + editions + more
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .help(country.entries.map { "\($0.source): \($0.editions.joined(separator: ", "))" }.joined(separator: "\n"))
            RowEnd(isOn: Binding(
                get: { isOn(country) },
                set: { on in
                    update { settings in
                        for entry in country.entries {
                            if let label = entry.provider.label, entry.byCountry {
                                if on {
                                    settings.excludedCountries[label]?.remove(entry.folder)
                                    settings.disabled.remove(entry.provider)
                                } else {
                                    settings.excludedCountries[label, default: []].insert(entry.folder)
                                }
                            } else if on {
                                settings.disabled.remove(entry.provider)
                            } else {
                                settings.disabled.insert(entry.provider)
                            }
                        }
                    }
                }
            ), unfolded: nil)
        }
        .opacity(isOn(country) ? 1 : 0.5)
    }
}

// MARK: Inventory

/// What the folders of the settings hold: the cycles of EUROCONTROL (AIXM
/// and DDR), of the FAA and of X-Plane, the days of the North Atlantic
/// Tracks, and by country the editions of the national AIPs (the SIA for
/// France, the AIP data set of China, open AIXM, aiploader). Blocking:
/// built off the main thread.
/// The regions of ICAO (its regional offices), in the order shown.
enum IcaoRegion: Int, CaseIterable, Comparable, Sendable {
    case eur, mid, apac, afi, nam, car, sam, other

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .eur: "Europe and North Atlantic (EUR/NAT)"
        case .mid: "Middle East (MID)"
        case .apac: "Asia and Pacific (APAC)"
        case .afi: "Africa and Indian Ocean (AFI)"
        case .nam: "North America (NAM)"
        case .car: "Caribbean and Central America (CAR)"
        case .sam: "South America (SAM)"
        case .other: "Other"
        }
    }
}

struct AiracInventory: Sendable {
    struct Entry: Sendable, Hashable {
        /// "SIA", "eAIP", "AIXM", "aiploader".
        var source: String
        var provider: ResolverSettings.Provider
        /// The folder of the country ("japan"), for the providers by country.
        var folder: String
        /// Cycles (2613) or dates (2026-12-10), the latest first.
        var editions: [String]

        /// Left aside by country (aiploader, open AIXM), else with its
        /// provider (the SIA, China).
        var byCountry: Bool { provider == .aiploader || provider == .openAixm }
    }

    struct Country: Sendable, Identifiable {
        var name: String
        /// ISO 3166 code, when known.
        var code: String?
        var entries: [Entry]
        var id: String { name }

        /// 🇫🇷, from the ISO code.
        var flag: String {
            guard let code, code.count == 2 else { return "🏳️" }
            return String(String.UnicodeScalarView(code.uppercased().unicodeScalars.compactMap { UnicodeScalar(127_397 + $0.value) }))
        }

        /// The ICAO region of the country (from its continent and
        /// subcontinent): EUR/NAT for Europe and Central Asia, MID for the
        /// Gulf and Egypt, APAC for the rest of Asia and Oceania…
        var region: IcaoRegion {
            guard let code else { return .other }
            let region = Locale.Region(code)
            let sub = region.containingRegion?.identifier
            switch region.continent?.identifier {
            case "150": return .eur
            case "142":
                if sub == "143" || ["GE", "AM", "AZ", "TR", "CY", "IL"].contains(code) { return .eur }
                if sub == "145" || code == "IR" { return .mid }
                return .apac
            case "009": return .apac
            case "002": return ["EG", "LY", "SD"].contains(code) ? .mid : .afi
            case "019":
                if sub == "021" || code == "MX" { return code == "GL" ? .eur : .nam }
                return sub == "005" ? .sam : .car
            default: return .other
            }
        }
    }

    var eurocontrolCycles: [String] = []
    /// The cycles of the DDR files of EUROCONTROL (environment files).
    var ddrCycles: [String] = []
    var nasrCycles: [String] = []
    var cifpCycles: [String] = []
    /// The layers of the open data of the FAA ("airports"), and when they
    /// were last written.
    var arcgisLayers: [String] = []
    var arcgisUpdated: String?
    var xplaneCycles: [String] = []
    /// The days of the North Atlantic Tracks (2025-09-14).
    var natDates: [String] = []
    var countries: [Country] = []

    init() {}

    /// The countries having editions of these providers, with only those.
    func countries(of providers: [ResolverSettings.Provider]) -> [Country] {
        countries.compactMap { country in
            var country = country
            country.entries = country.entries.filter { providers.contains($0.provider) }
            return country.entries.isEmpty ? nil : country
        }
    }

    init(settings: ResolverSettings) {
        let files = FileManager.default
        func children(_ url: URL) -> [URL] {
            ((try? files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
                .filter { !$0.lastPathComponent.hasPrefix(".") }
        }
        func isFolder(_ url: URL) -> Bool {
            var folder: ObjCBool = false
            return files.fileExists(atPath: url.path, isDirectory: &folder) && folder.boolValue
        }
        func firstMatch(_ text: String, _ pattern: String) -> String? {
            text.range(of: pattern, options: .regularExpression).map { String(text[$0]) }
        }
        func names(_ provider: ResolverSettings.Provider) -> [String] { children(settings.url(provider)).map(\.lastPathComponent) }
        func unique(_ items: [String]) -> [String] { Array(Set(items)).sorted() }

        eurocontrolCycles = unique(children(settings.url(.eurocontrol)).compactMap { url in
            let name = url.lastPathComponent
            return name.hasPrefix("AIRAC_") && isFolder(url) ? String(name.dropFirst(6)) : nil
        })
        // DDR: ENV_PostOPS_AIRAC_2111_….zip, "ENV PostOPS AIRAC 1903 ….zip"
        ddrCycles = unique(children(settings.baseURL.appendingPathComponent("eurocontrol_ddr")).compactMap { url in
            firstMatch(url.lastPathComponent, #"AIRAC[ _]\d{4}"#).map { String($0.suffix(4)) }
        })
        // 28DaySubscription_Effective_2026-12-24.zip
        nasrCycles = unique(names(.nasr).compactMap { firstMatch($0, #"\d{4}-\d{2}-\d{2}"#).map(Self.label) })
        // CIFP_261224.zip
        cifpCycles = unique(names(.cifp).compactMap { name in
            firstMatch(name, #"CIFP_\d{6}"#).map { match in
                let digits = match.suffix(6)
                return Self.label("20\(digits.prefix(2))-\(digits.dropFirst(2).prefix(2))-\(digits.suffix(2))")
            }
        })
        // faa_airports.json.zst
        let layers = children(settings.url(.arcgis)).filter { $0.lastPathComponent.contains(".json") }
        arcgisLayers = unique(layers.map { url in
            String(url.lastPathComponent.split(separator: ".")[0]).replacingOccurrences(of: "faa_", with: "")
        })
        arcgisUpdated = layers
            .compactMap { try? files.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
            .max()
            .map { Date.ISO8601FormatStyle().year().month().day().format($0) }
        // xplane11_native_1901.zip, xplane12-native-2613-r1.zip (Navigraph,
        // a revision after the cycle), or a folder named after its cycle
        xplaneCycles = unique(names(.xplane).compactMap { name in
            firstMatch(name, #"(?<!\d)\d{4}(?=([-_][rR]\d+)?(\.zip)?$)"#)
        })
        natDates = unique(names(.nat).compactMap { firstMatch($0, #"^\d{4}-\d{2}-\d{2}"#) })

        var byCountry: [String: [Entry]] = [:]
        // aiploader: <region>/<country>/<date>.tar.zst, or <country>/<date>.tar.zst
        func aiploader(_ folder: URL, depth: Int) {
            let dates = children(folder).map(\.lastPathComponent).filter { $0.hasSuffix(".tar.zst") }
            if !dates.isEmpty, depth > 0 {
                let name = folder.lastPathComponent
                byCountry[name.lowercased(), default: []].append(Entry(
                    source: "aiploader", provider: .aiploader, folder: name,
                    editions: dates.map { String($0.dropLast(8)) }.sorted(by: >)
                ))
            } else if depth < 2 {
                for child in children(folder) where isFolder(child) { aiploader(child, depth: depth + 1) }
            }
        }
        aiploader(settings.url(.aiploader), depth: 0)
        // The SIA: one folder per date (20261126), or the exports themselves.
        let sia = names(.siaFrance).compactMap { name -> String? in
            if let date = firstMatch(name, #"\d{4}-\d{2}-\d{2}"#) { return date }
            guard name.count == 8, name.allSatisfy(\.isNumber) else { return nil }
            return "\(name.prefix(4))-\(name.dropFirst(4).prefix(2))-\(name.suffix(2))"
        }
        if !sia.isEmpty {
            byCountry["france", default: []].append(Entry(
                source: "SIA", provider: .siaFrance, folder: "france", editions: unique(sia.map(Self.label)).reversed()
            ))
        }
        // China: CN_AIP-DS_EFF…_AIRAC2613_V0.zip
        let china = names(.eaipchina).compactMap { name in firstMatch(name, #"AIRAC\d{4}"#).map { String($0.dropFirst(5)) } }
        if !china.isEmpty {
            byCountry["china", default: []].append(Entry(
                source: "eAIP", provider: .eaipchina, folder: "china", editions: unique(china).reversed()
            ))
        }
        // open AIXM: <country>/AIRAC_2613
        for country in children(settings.url(.openAixm)) where isFolder(country) {
            let cycles = children(country).map(\.lastPathComponent).filter { $0.hasPrefix("AIRAC_") }.map { String($0.dropFirst(6)) }
            byCountry[country.lastPathComponent.lowercased(), default: []].append(Entry(
                source: "AIXM", provider: .openAixm, folder: country.lastPathComponent, editions: unique(cycles).reversed()
            ))
        }
        countries = byCountry.map { folder, entries in
            let code = Self.regionCode(folder)
            return Country(name: Self.countryName(folder, code: code), code: code, entries: entries)
        }.sorted { $0.name < $1.name }
    }

    private static let aliases = [
        "uk": "GB", "usa": "US", "uae": "AE", "emirates": "AE", "korea": "KR", "south-korea": "KR", "north-korea": "KP",
        "bosnia": "BA", "turkey": "TR", "china": "CN", "hong-kong": "HK", "taiwan": "TW", "macau": "MO", "czech-republic": "CZ", "russia": "RU", "vietnam": "VN", "laos": "LA",
    ]

    /// The ISO code of a folder named after a country ("north-macedonia": MK).
    static func regionCode(_ folder: String) -> String? {
        let folder = folder.lowercased()
        if let code = aliases[folder] { return code }
        let wanted = folder.replacingOccurrences(of: "-", with: " ")
        let english = Locale(identifier: "en_GB")
        return Locale.Region.isoRegions.first { region in
            region.identifier.count == 2
                && english.localizedString(forRegionCode: region.identifier)?.lowercased()
                    .replacingOccurrences(of: "&", with: "and") == wanted
        }?.identifier
    }

    /// The English name of the country, else its folder capitalized.
    static func countryName(_ folder: String, code: String? = nil) -> String {
        // "China mainland" in recent systems: China.
        if let code, let name = Locale(identifier: "en_GB").localizedString(forRegionCode: code) {
            return code == "CN" ? "China" : name
        }
        return folder.split(separator: "-").map { $0.capitalized }.joined(separator: " ")
    }

    // MARK: Cycles

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    /// 1901 starts on 2019-01-03; the cycles follow every 28 days.
    private static let origin = Date(timeIntervalSince1970: 1_546_473_600)

    /// When an AIRAC cycle starts (2613: 2026-12-24).
    static func effective(_ cycle: String) -> Date? {
        guard cycle.count == 4, let yy = Int(cycle.prefix(2)), let number = Int(cycle.suffix(2)), number >= 1 else { return nil }
        let year = 2000 + yy
        guard year >= 2019 else { return nil }
        var date = origin
        // the first cycle of the year wanted
        while calendar.component(.year, from: date) < year { date = date.addingTimeInterval(28 * 86400) }
        let start = date.addingTimeInterval(Double(number - 1) * 28 * 86400)
        return calendar.component(.year, from: start) == year ? start : nil
    }

    /// The cycle starting at a date, within a day (the AIP of China and
    /// Korea are dated of the eve: 2026-12-23 for 2613).
    static func cycle(starting date: Date) -> String? {
        let days = (date.timeIntervalSince(origin) / 86400).rounded()
        let index = (days / 28).rounded()
        guard index >= 0, abs(days - index * 28) <= 1 else { return nil }
        return cycle(index: Int(index))
    }

    /// The cycle in effect at a date, then the next one.
    static func cycles(around date: Date) -> [String] {
        let index = Int((date.timeIntervalSince(origin) / 86400 / 28).rounded(.down))
        return [cycle(index: index), cycle(index: index + 1)].compactMap { $0 }
    }

    private static func cycle(index: Int) -> String? {
        guard index >= 0 else { return nil }
        let start = origin.addingTimeInterval(Double(index) * 28 * 86400)
        let year = calendar.component(.year, from: start)
        let day = calendar.ordinality(of: .day, in: .year, for: start) ?? 1
        return String(format: "%02d%02d", year % 100, (day - 1) / 28 + 1)
    }

    /// A date of an edition ("2026-11-26") as its cycle ("2612") when it
    /// starts one, else as is.
    static func label(_ edition: String) -> String {
        guard edition.count == 10, let date = try? Date.ISO8601FormatStyle().year().month().day().parse(edition) else { return edition }
        return cycle(starting: date) ?? edition
    }

    /// The year of a cycle (2613: 2026) or of a date.
    static func year(_ item: String) -> String { item.count == 4 ? "20" + item.prefix(2) : String(item.prefix(4)) }

    /// In a line of its year: the cycle, or the day of a date ("09-14").
    static func short(_ item: String) -> String { item.count == 10 ? String(item.dropFirst(5)) : item }
}
