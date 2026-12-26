import Foundation
import Testing
@testable import Travel

struct SettingsAndLayersTests {
    @Test func providersDefaultToTheirFolderUnderTheBase() {
        var settings = ResolverSettings()
        settings.base = "/data/airac"
        #expect(settings.url(.eurocontrol).path == "/data/airac/eurocontrol_aixm")
        #expect(settings.url(.nasr).path == "/data/airac/faa_nasr")
        settings.paths[.nasr] = "/elsewhere/nasr"
        #expect(settings.url(.nasr).path == "/elsewhere/nasr")
        settings.disabled.insert(.eaipchina)
        #expect(!settings.isEnabled(.eaipchina))
        #expect(settings.readable(.eaipchina) == nil)
    }

    @Test func settingsSurviveTheUserDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "travel-tests-\(UUID().uuidString)"))
        var settings = ResolverSettings()
        settings.paths[.xplane] = "/x/earth_nav.dat"
        settings.disabled = [.nat]
        settings.save(to: defaults)
        #expect(ResolverSettings.load(from: defaults) == settings)
    }

    @Test func largerAirportsShowFromFurtherAway() {
        typealias Tier = MapAirport.Tier
        #expect(Tier(runway: 13_000, served: true) == .large)
        #expect(Tier(runway: 13_000, served: false) == .major)
        #expect(Tier(runway: 6_000, served: true) == .served)
        #expect(Tier(runway: nil, served: false) == .minor)
        let tiers: [Tier] = [.large, .major, .served, .minor]
        #expect(zip(tiers, tiers.dropFirst()).allSatisfy { $0.shownBelow > $1.shownBelow })
    }

    @Test func airportsOnAtLaunchNavaidsOff() {
        let layers = AppState.MapLayers()
        #expect(layers.airports)
        #expect(!layers.navaids)
    }
}
