import Foundation
import Testing
@testable import Travel

/// The latest GFS file saved (skipped without one): its 250 hPa level read,
/// contrails where the criterion says.
struct AtmosphereFieldTests {
    @Test(.enabled(if: !GFS.saved().isEmpty))
    func savedLevel() throws {
        let step = try #require(GFS.saved().max { $0.valid < $1.valid })
        let field = try #require(AtmosphereField.read(step, hPa: 250))
        var counts = [0, 0, 0]
        var coldest = 400.0, warmest = 0.0
        let criterion = Contrails.Criterion(pressure: 25_000)
        for latitude in stride(from: -80.0, through: 80, by: 2) {
            for longitude in stride(from: -180.0, to: 180, by: 2) {
                let t = field.sample(latitude: latitude, longitude: longitude).temperature
                coldest = min(coldest, t); warmest = max(warmest, t)
                counts[field.contrail(latitude: latitude, longitude: longitude, criterion: criterion).rawValue] += 1
            }
        }
        print("250 hPa", step.valid, "T", coldest - 273.15, warmest - 273.15, "none/short/persistent", counts)
        #expect(coldest > 180 && warmest < 260)
        #expect(counts[1] > 0 && counts[2] > 0)
    }
}
