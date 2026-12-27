import Foundation
import Testing
import ThrustFFI

/// The navaids of thrust through its Swift bindings, on the AIRAC data in
/// ~/Documents/data/airac (skipped without it): the SIA first, X-Plane
/// completing it.
struct ThrustNavaidsTests {
    private static let base = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/data/airac")

    @Test(.enabled(if: FileManager.default.fileExists(atPath: base.appendingPathComponent("sia_france").path)
        && FileManager.default.fileExists(atPath: base.appendingPathComponent("xplane").path)))
    func cgnIsADmeWithTheElevationOfXPlane() throws {
        let resolver = Resolver()
        resolver.siaFrance(path: Self.base.appendingPathComponent("sia_france").path)
        resolver.xplane(path: Self.base.appendingPathComponent("xplane").path)
        let navaids = try resolver.navaids(when: nil)
        let cgn = try #require(navaids.first { $0.code == "CGN" && $0.type == "DME" })
        #expect(cgn.channel == "82Y")
        #expect(abs((cgn.frequency ?? 0) - 113.55) < 1e-6)
        #expect(cgn.elevation == 385)
        #expect(cgn.range == 25)
        #expect(!navaids.contains { $0.code == "PGS" && $0.type == "VOR/DME" && abs($0.latitude - 49) < 0.1 })
    }
}
