import Foundation
import ThrustFFI

/// Where the AIRAC data are, for now in fixed folders under
/// `~/Documents/data/airac`: one per provider.
enum AiracData {
    static let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/data/airac")
    /// EUROCONTROL AIXM, one folder per cycle (`AIRAC_2612`).
    static let eurocontrol = base.appendingPathComponent("eurocontrol_aixm")
    /// The AIP data set of China, one archive per cycle (`CN_AIP-DS_*.zip`).
    static let eaipchina = base.appendingPathComponent("eaipchina")
    /// The archives of aiploader (Japan, Korea, Kazakhstan, Uzbekistan,
    /// Turkmenistan): `<country>/<date>.tar.zst`.
    static let aiploader = base.appendingPathComponent("aiploader")
    /// FAA NASR subscription files (`28DaySubscription_Effective_*.zip`), as
    /// downloaded by traffic.
    static let nasr = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/traffic/nasr")
    /// The North Atlantic Tracks of the flights, one file per date.
    static let nat = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/data/travel/nat")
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
    static let shared: Resolver = {
        let resolver = Resolver()
        let manager = FileManager.default
        if manager.fileExists(atPath: AiracData.eurocontrol.path) {
            resolver.eurocontrol(path: AiracData.eurocontrol.path)
        }
        if manager.fileExists(atPath: AiracData.eaipchina.path) {
            resolver.eaipchina(path: AiracData.eaipchina.path)
        }
        if manager.fileExists(atPath: AiracData.aiploader.path) {
            resolver.aiploader(path: AiracData.aiploader.path)
        }
        if manager.fileExists(atPath: AiracData.nasr.path) {
            resolver.nasr(path: AiracData.nasr.path)
        }
        if manager.fileExists(atPath: AiracData.nat.path) {
            resolver.nat(path: AiracData.nat.path)
        }
        return resolver
    }()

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
