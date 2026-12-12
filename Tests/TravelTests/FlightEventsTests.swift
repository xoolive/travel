import Foundation
import Testing
@testable import Travel

struct FlightEventsTests {
    /// Three turns of a 3 NM circle at 220 kt: one holding of about three turns.
    @Test func circlesAreAHolding() {
        let centre = LatLon(latitude: 43.6, longitude: 1.4)
        var fixes: [FlightEvents.Fix] = []
        // Straight in, then the circles, then straight out.
        for k in 0..<60 {
            fixes.append(.init(t: Double(k) * 5, position: Geo.destination(centre, bearing: 270, distance: 60_000 - Double(k) * 565),
                               altitude: 10_000, track: 90, surface: false))
        }
        let start = fixes.last!.t
        let radius = 5_556.0, period = 2 * .pi * radius / (220 * 0.5144)
        for k in 1...Int(3 * period / 5) {
            let t = Double(k) * 5, angle = t / period * 360
            fixes.append(.init(t: start + t, position: Geo.destination(centre, bearing: angle, distance: radius),
                               altitude: 10_000, track: nil, surface: false))
        }
        let holdings = FlightEvents.detect(fixes, origin: nil, destination: nil).filter { $0.kind == .holding }
        #expect(holdings.count == 1)
        #expect(abs((holdings.first?.value ?? 0) - 3) < 0.5)
    }

    /// A straight flight: none.
    @Test func straightIsNoHolding() {
        let fixes = (0..<500).map { k in
            FlightEvents.Fix(t: Double(k) * 5, position: LatLon(latitude: 43, longitude: 1 + Double(k) * 0.005),
                             altitude: 30_000, track: 90, surface: false)
        }
        #expect(FlightEvents.detect(fixes, origin: nil, destination: nil).isEmpty)
    }
}
