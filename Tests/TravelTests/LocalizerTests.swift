import Foundation
import Testing
@testable import Travel

struct LocalizerTests {
    /// Arlanda's runway 26, as earth_nav.dat gives it.
    let esa = Localizer.parse("4  59.657944444   17.932333333      125    11010    18  90255.875  ESA ESSA ES 26 ILS-cat-I")!

    @Test func row() {
        #expect(esa.ident == "ESA" && esa.airport == "ESSA" && esa.runway == "26")
        #expect(abs(esa.frequency - 110.10) < 1e-9)
        #expect(abs(esa.course - 255.875) < 1e-9)
    }

    @Test func halfSector() {
        var localizer = esa
        #expect(localizer.halfSector == 3)  // threshold unknown
        // 3.6 km from the threshold: atan(105 / 3600) ≈ 1.67°.
        localizer.threshold = Geo.destination(localizer.position, bearing: localizer.course + 180, distance: 3_600)
        #expect(abs(localizer.halfSector - 1.67) < 0.01)
    }

    @Test func sides() {
        var localizer = esa
        localizer.threshold = Geo.destination(localizer.position, bearing: localizer.course + 180, distance: 3_600)
        // Left of the centre line on the approach: clockwise from the antenna's back course.
        let left = LocalizerCone(localizer, reading: .init(time: 0, ddm: 0.0775, side: .left, valid: true))
        guard case let .cone(bearing, _, _, spreadKnown) = left.shape else { Issue.record("no cone"); return }
        #expect(abs(bearing - (75.875 + localizer.halfSector / 2)) < 1e-6)
        #expect(!spreadKnown)
        let beyond = LocalizerCone(localizer, reading: .init(time: 0, ddm: -0.2, side: .right, valid: true))
        guard case let .side(from, to) = beyond.shape else { Issue.record("no side"); return }
        #expect(abs(from - (75.875 - localizer.halfSector)) < 1e-6 && abs(to - (75.875 - 35)) < 1e-6)
        #expect(LocalizerCone(localizer, reading: .init(time: 0, ddm: 0.3, side: .unknown, valid: false)).shape == nil)
    }

    @Test func channels() {
        #expect(Localizer.isChannel(109.30) && Localizer.isChannel(111.755) && Localizer.isChannel(108.15))
        #expect(!Localizer.isChannel(113.60) && !Localizer.isChannel(108.20) && !Localizer.isChannel(117.95))
    }

    @Test func voraciousLine() {
        let line = #"{"timestamp":1774843936.1,"frequency_mhz":109.3,"ddm":-0.202,"ddm_estimated":false,"side":"Right","valid":true,"signal_quality":{"snr_90hz_db":20,"snr_150hz_db":18,"ddm_std":0.004}}"#
        let json = try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
        let reading = LocalizerReading(json: json)
        #expect(reading?.side == .right && reading?.ddm == -0.202 && reading?.ddmSpread == 0.004)
    }
}
