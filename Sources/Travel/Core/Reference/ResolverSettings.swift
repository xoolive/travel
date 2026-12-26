import Foundation

/// Where the navigation data are and which providers are read: by default
/// one folder per provider under `~/Documents/data/airac`, each of which can
/// point elsewhere or be turned off. Kept in the user defaults.
struct ResolverSettings: Codable, Equatable, Sendable {
    enum Provider: String, Codable, CaseIterable, Identifiable, Sendable {
        case eurocontrol, eaipchina, aiploader, nasr, nat, xplane

        var id: String { rawValue }

        var title: String {
            switch self {
            case .eurocontrol: "EUROCONTROL AIXM"
            case .eaipchina: "AIP data set of China"
            case .aiploader: "aiploader archives"
            case .nasr: "FAA NASR"
            case .nat: "North Atlantic Tracks"
            case .xplane: "X-Plane navaids"
            }
        }

        /// What is expected at the path.
        var detail: String {
            switch self {
            case .eurocontrol: "One folder per cycle (AIRAC_2612): routes, and the navaids' AIRAC status"
            case .eaipchina: "One archive per cycle (CN_AIP-DS_*.zip)"
            case .aiploader: "Japan, Korea, Kazakhstan…: <country>/<date>.tar.zst"
            case .nasr: "28DaySubscription_Effective_*.zip, as traffic downloads them"
            case .nat: "The tracks of the flights, one file per date"
            case .xplane: "earth_nav.dat: frequencies, ranges and declinations of the navaids"
            }
        }

        /// The thrust source family the provider shows up as in `Resolver.sources`.
        var family: String? {
            switch self {
            case .eurocontrol: "eurocontrol"
            case .eaipchina: "eaipchina"
            case .aiploader: "aiploader"
            case .nasr: "faa"
            case .nat, .xplane: nil
            }
        }

        /// A file rather than a folder.
        var isFile: Bool { self == .xplane }

        /// The default path, from the base folder of the AIRAC data.
        func defaultURL(base: URL) -> URL {
            let home = FileManager.default.homeDirectoryForCurrentUser
            switch self {
            case .eurocontrol: return base.appendingPathComponent("eurocontrol_aixm")
            case .eaipchina: return base.appendingPathComponent("eaipchina")
            case .aiploader: return base.appendingPathComponent("aiploader")
            case .nasr: return base.appendingPathComponent("faa_nasr")
            case .nat: return home.appendingPathComponent("Documents/data/travel/nat")
            case .xplane:
                // traffic's copy next to this repository.
                return home.appendingPathComponent("Documents/code/traffic/src/traffic/data/navdata/earth_nav.dat")
            }
        }
    }

    static let defaultBase = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/data/airac")

    /// The folder of the AIRAC data, with one folder per provider.
    var base: String = Self.defaultBase.path
    /// Paths chosen instead of the default ones.
    var paths: [Provider: String] = [:]
    /// Providers not read.
    var disabled: Set<Provider> = []

    func isEnabled(_ provider: Provider) -> Bool { !disabled.contains(provider) }

    /// Where the provider's data are, whether it is read or not.
    func url(_ provider: Provider) -> URL {
        if let path = paths[provider], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        if provider == .xplane, let path = ProcessInfo.processInfo.environment["TRAVEL_EARTH_NAV"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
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
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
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
