import Foundation
import ThrustFFI

/// Where the AIRAC data are: the folders of the settings (by default one
/// per provider under the root folder of the settings).
enum AiracData {
    static var eurocontrol: URL { ResolverSettings.current.url(.eurocontrol) }
    static var eaipchina: URL { ResolverSettings.current.url(.eaipchina) }
    static var aiploader: URL { ResolverSettings.current.url(.aiploader) }
    static var nasr: URL { ResolverSettings.current.url(.nasr) }
    static var nat: URL { ResolverSettings.current.url(.nat) }
}

/// Flight plan routes resolved by thrust (Rust, through UniFFI), as the
/// resolver of the traffic library: the AIRAC data of several providers
/// (EUROCONTROL, the AIP data set of China, the archives of aiploader, the
/// FAA NASR) and the North Atlantic Tracks of the date, the cycle of each in effect at
/// the date of the flight (or the closest one available), merged so that a
/// route crossing them is resolved. A cycle is read when first needed (well
/// under a second for an archive of China, a few seconds for EUROCONTROL),
/// then kept for the session.
enum RouteResolver {
    /// The resolver of the current settings, made again when they change.
    static var shared: Resolver {
        lock.lock()
        defer { lock.unlock() }
        if let resolver { return resolver }
        let made = make(ResolverSettings.current)
        resolver = made
        return made
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var resolver: Resolver?

    /// The data read again on the next route: the settings changed.
    static func reload() {
        lock.lock()
        resolver = nil
        lock.unlock()
    }

    private static func make(_ settings: ResolverSettings) -> Resolver {
        let resolver = Resolver()
        if let url = settings.readable(.eurocontrol) { resolver.eurocontrol(path: url.path) }
        if let url = settings.readable(.ddr) { resolver.eurocontrolDdr(path: url.path) }
        if let url = settings.readable(.eaipchina) { resolver.eaipchina(path: url.path) }
        if let url = settings.readable(.aiploader) { resolver.aiploader(path: url.path) }
        if let url = settings.readable(.nasr) { resolver.nasr(path: url.path) }
        if let url = settings.readable(.siaFrance) { resolver.siaFrance(path: url.path) }
        if let url = settings.readable(.openAixm) { resolver.openAixm(path: url.path) }
        if let url = settings.readable(.cifp) { resolver.cifp(path: url.path) }
        if let url = settings.readable(.arcgis) { resolver.arcgis(path: url.path) }
        if let url = settings.readable(.xplane) { resolver.xplane(path: url.path) }
        if let url = settings.readable(.nat) { resolver.nat(path: url.path) }
        for (label, countries) in settings.excludedCountries {
            resolver.excludeCountries(label: label, countries: countries.sorted())
        }
        resolver.closestCycle(closest: settings.closestCycle)
        return resolver
    }

    /// The segments of a field 15 route, on the data in effect at `when`
    /// (seconds since 1970); empty without data.
    static func route(_ route: String, origin: String?, destination: String?, when: Double?) -> [Segment] {
        (try? shared.parseRoute(route: route, origin: origin, destination: destination, when: when)) ?? []
    }

    /// The data of each provider for a date: cycle and path.
    static func sources(when: Double?) -> [Source] {
        (try? shared.sources(when: when)) ?? []
    }
}

extension Point {
    var position: LatLon { LatLon(latitude: latitude, longitude: longitude) }
}
