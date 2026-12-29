import Foundation

/// Where the navigation data are and which providers are read: one folder
/// of a fixed name per provider under the root folder (`faa_nasr`…), each
/// of which can be turned off, as some countries of the providers by
/// countries. Kept in the user defaults.
struct ResolverSettings: Codable, Hashable, Sendable {
    enum Provider: String, Codable, CaseIterable, Identifiable, Sendable {
        case eurocontrol, ddr, siaFrance, eaipchina, openAixm, aiploader, nasr, cifp, arcgis, nat, xplane

        var id: String { rawValue }

        var title: String {
            switch self {
            case .eurocontrol: "EUROCONTROL AIXM"
            case .ddr: "EUROCONTROL DDR"
            case .siaFrance: "SIA France"
            case .openAixm: "Open AIXM"
            case .cifp: "FAA CIFP"
            case .arcgis: "FAA ArcGIS"
            case .eaipchina: "AIP data set of China"
            case .aiploader: "aiploader"
            case .nasr: "FAA NASR"
            case .nat: "North Atlantic Tracks"
            case .xplane: "X-Plane"
            }
        }

        /// What is expected at the path.
        var detail: String {
            switch self {
            case .ddr: "Environment files (ENV_PostOPS_AIRAC_2111_….zip), one archive per cycle: the cycles before the AIXM data"
            case .eurocontrol: "One folder per cycle (AIRAC_2612): routes and navaids, and when a VOR was withdrawn"
            case .openAixm: "AIXM 5.1 data sets of the countries: <country>/AIRAC_2613"
            case .siaFrance: "Exports of the SIA (export_xml_bd_sia_*.zip), one folder per date"
            case .cifp: "CIFP_YYMMDD.zip: procedures and navaids of the United States"
            case .arcgis: "Layers of the FAA open data portal, not by cycle"
            case .eaipchina: "One archive per cycle (CN_AIP-DS_*.zip)"
            case .aiploader: "Japan, Korea, Kazakhstan…: <region>/<country>/<date>.tar.zst, or <country>/<date>.tar.zst"
            case .nasr: "28DaySubscription_Effective_*.zip, as traffic downloads them"
            case .nat: "The tracks of the flights, one file per date"
            case .xplane: "A folder or archive of X-Plane navigation data (xplane12-native-2613-r1.zip): only completes the others (frequency, range, declination), and the routes found nowhere else"
            }
        }

        /// The label of the provider's data in `Resolver.sources`.
        var label: String? {
            switch self {
            case .eurocontrol: "eurocontrol_aixm"
            case .ddr: "eurocontrol_ddr"
            case .siaFrance: "sia_france"
            case .openAixm: "open_aixm"
            case .eaipchina: "eaipchina_aixm"
            case .aiploader: "aiploader"
            case .nasr: "faa_nasr"
            case .cifp: "faa_cifp"
            case .arcgis: "faa_arcgis"
            case .xplane: "xplane"
            case .nat: nil
            }
        }

        /// The folder of the AIXM data of a country other than in open AIXM
        /// (`other_aixm/france`), or its former folder (`sia_france`) while
        /// it is still there.
        private static func moved(_ base: URL, _ path: String, from former: String) -> URL {
            let new = base.appendingPathComponent(path)
            let old = base.appendingPathComponent(former)
            let files = FileManager.default
            return !files.fileExists(atPath: new.path) && files.fileExists(atPath: old.path) ? old : new
        }

        /// The provider of a `Resolver.sources` label.
        static func of(label: String) -> Self? { allCases.first { $0.label == label } }

        /// The default path, from the base folder of the AIRAC data.
        func defaultURL(base: URL) -> URL {
            switch self {
            case .eurocontrol: return base.appendingPathComponent("eurocontrol_aixm")
            case .ddr: return base.appendingPathComponent("eurocontrol_ddr")
            case .eaipchina: return Self.moved(base, "other_aixm/china", from: "eaipchina")
            case .aiploader: return base.appendingPathComponent("aiploader")
            case .nasr: return base.appendingPathComponent("faa_nasr")
            case .siaFrance: return Self.moved(base, "other_aixm/france", from: "sia_france")
            case .openAixm: return base.appendingPathComponent("open_aixm")
            case .cifp: return base.appendingPathComponent("faa_cifp")
            case .arcgis: return base.appendingPathComponent("faa_arcgis")
            case .nat: return History.folder.appendingPathComponent("nat")
            case .xplane: return base.appendingPathComponent("xplane")
            }
        }
    }

    /// In the application's cache, where Travel may download some data.
    static let defaultBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Travel/airac")

    /// The folder of the AIRAC data, with one folder per provider.
    var base: String = Self.defaultBase.path
    /// Folders chosen instead of the default ones: only the North Atlantic
    /// Tracks, outside the AIRAC data (the others are ignored).
    var paths: [Provider: String] = [:]
    /// Providers not read.
    var disabled: Set<Provider> = []
    /// A cycle missing: the following one if closer in time (2612 for
    /// 15 November 2026 without 2611), rather than the latest one before.
    var closestCycle: Bool {
        get { closest ?? false }
        set { closest = newValue }
    }
    /// Optional: settings saved before it lack it.
    private var closest: Bool?

    /// The countries left aside, by provider by countries (`aiploader`,
    /// `open_aixm`): the names of their folders (`japan`, `uk`).
    var excludedCountries: [String: Set<String>] {
        get { excluded ?? [:] }
        set { excluded = newValue }
    }
    /// Optional: settings saved before it lack it.
    private var excluded: [String: Set<String>]?

    func isEnabled(_ provider: Provider) -> Bool { !disabled.contains(provider) }

    /// A country of a provider by countries read: the provider on, the
    /// country not left aside.
    func isEnabled(_ provider: Provider, country folder: String) -> Bool {
        isEnabled(provider) && !(provider.label.map { excludedCountries[$0]?.contains(folder) == true } ?? false)
    }

    /// Where the provider's data are, whether it is read or not.
    func url(_ provider: Provider) -> URL {
        // X-Plane's data were once a file, earth_nav.dat: its folder.
        func folder(_ path: String) -> URL {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            return provider == .xplane && url.lastPathComponent.hasSuffix(".dat") ? url.deletingLastPathComponent() : url
        }
        if provider == .nat, let path = paths[.nat], !path.isEmpty { return folder(path) }
        if provider == .xplane, let path = ProcessInfo.processInfo.environment["TRAVEL_EARTH_NAV"] { return folder(path) }
        return provider.defaultURL(base: URL(fileURLWithPath: (base as NSString).expandingTildeInPath))
    }

    /// The path to read, nil when the provider is off or its data missing.
    func readable(_ provider: Provider) -> URL? {
        let url = url(provider)
        return isEnabled(provider) && FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: Persistence

    private static let key = "resolverSettings"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        if let saved = defaults.data(forKey: key).flatMap({ try? JSONDecoder().decode(Self.self, from: $0) }) { return saved }
        // Nothing saved (the tests): `AIRAC_DATA` when set, as thrust's tests.
        var settings = Self()
        if let path = ProcessInfo.processInfo.environment["AIRAC_DATA"], !path.isEmpty { settings.base = path }
        return settings
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }

    /// The settings in use, read by the resolver and the navaids.
    static var current: Self {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let loaded = load()
        cached = loaded
        return loaded
    }

    /// Saves them and makes them the ones in use.
    static func apply(_ settings: Self) {
        settings.save()
        lock.lock()
        cached = settings
        lock.unlock()
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: Self?
}
