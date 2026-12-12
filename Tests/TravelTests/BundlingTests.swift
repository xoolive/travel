import Foundation
import Testing
@testable import Travel

@Suite struct BundlingTests {
    /// Two parallel trails 20 km apart, 400 km long.
    private func trails(opposite: Bool) -> [[LatLon]] {
        let a = [LatLon(latitude: 45, longitude: 0), LatLon(latitude: 45, longitude: 5)]
        let b = [LatLon(latitude: 45.18, longitude: 0), LatLon(latitude: 45.18, longitude: 5)]
        return [a, opposite ? b.reversed() : b]
    }

    /// Kilometres between the middles of the two trails.
    private func gap(_ result: Bundling.Result) -> Double {
        let a = result.bundled[0][result.bundled[0].count / 2], b = result.bundled[1][result.bundled[1].count / 2]
        let km = Bundling.earthKm * cos(45 * Double.pi / 180)
        return abs(a.y - b.y) * km
    }

    @Test func sameDirectionGathers() {
        let result = Bundling.bundle(trails(opposite: false))
        // 20 km apart at first; two flights only make a weak density.
        #expect(gap(result) < 13)
        #expect(result.maxCount == 2)
    }

    @Test func oppositeDirectionsStayApart() {
        let result = Bundling.bundle(trails(opposite: true))
        #expect(gap(result) > 15)
    }

    @Test func endsStayFixed() {
        let result = Bundling.bundle(trails(opposite: false))
        #expect(result.bundled[0].first == result.seed[0].first)
        #expect(result.bundled[1].last == result.seed[1].last)
    }
}
