import Foundation
import Testing
@testable import Travel

struct ContrailsTests {
    /// Schumann (1996): about −42 °C in saturated air at 250 hPa for η = 0.3.
    @Test func threshold() {
        let g = Contrails.slope(pressure: 25_000, efficiency: 0.3)
        #expect(abs(g - 1.64) < 0.02)
        let schumann = -46.46 + 9.43 * log(g - 0.053) + 0.72 * pow(log(g - 0.053), 2) + 273.15
        #expect(abs(Contrails.maximumThreshold(slope: g) - schumann) < 0.5)
    }

    @Test func kinds() {
        let p = 25_000.0
        func kind(_ celsius: Double, iceRH: Double) -> Contrails.Kind {
            let t = celsius + 273.15
            return Contrails.kind(temperature: t, vapourPressure: iceRH / 100 * Contrails.saturationIce(t), pressure: p)
        }
        #expect(kind(-30, iceRH: 100) == .none)
        #expect(kind(-60, iceRH: 30) == .shortLived)
        #expect(kind(-60, iceRH: 110) == .persistent)
        // Dry air needs a colder atmosphere than saturated air.
        #expect(kind(-43, iceRH: 0) == .none)
    }

    /// Below −20 °C, GFS's humidity is over ice.
    @Test func gfsHumidity() {
        let t = 223.15
        #expect(abs(Contrails.vapourPressure(temperature: t, gfsHumidity: 100) - Contrails.saturationIce(t)) < 1e-9)
    }
}
