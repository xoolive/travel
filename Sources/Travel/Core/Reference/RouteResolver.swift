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
}

/// Flight plan routes resolved by thrust (Rust, through UniFFI), as the
/// resolver of the traffic library: the AIRAC data of several providers
/// (EUROCONTROL, the AIP data set of China), the cycle of each in effect at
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
