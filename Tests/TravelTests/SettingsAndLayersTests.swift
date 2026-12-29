import Foundation
import Testing
@testable import Travel

struct SettingsAndLayersTests {
    @Test func providersDefaultToTheirFolderUnderTheBase() {
        var settings = ResolverSettings()
        settings.base = "/data/airac"
        #expect(settings.url(.eurocontrol).path == "/data/airac/eurocontrol_aixm")
        #expect(settings.url(.nasr).path == "/data/airac/faa_nasr")
        #expect(settings.url(.siaFrance).path == "/data/airac/other_aixm/france")
        #expect(settings.url(.eaipchina).path == "/data/airac/other_aixm/china")
        // fixed folders, but the North Atlantic Tracks
        settings.paths[.nasr] = "/elsewhere/nasr"
        #expect(settings.url(.nasr).path == "/data/airac/faa_nasr")
        settings.paths[.nat] = "/elsewhere/nat"
        #expect(settings.url(.nat).path == "/elsewhere/nat")
        settings.excludedCountries["aiploader"] = ["japan"]
        #expect(!settings.isEnabled(.aiploader, country: "japan"))
        #expect(settings.isEnabled(.aiploader, country: "korea"))
        settings.disabled.insert(.eaipchina)
        #expect(!settings.isEnabled(.eaipchina))
        #expect(settings.readable(.eaipchina) == nil)
    }

    @Test func settingsSurviveTheUserDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "travel-tests-\(UUID().uuidString)"))
        var settings = ResolverSettings()
        settings.paths[.xplane] = "/x/earth_nav.dat"
        settings.disabled = [.nat]
        settings.excludedCountries["open_aixm"] = ["uk"]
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

    @Test func codesOfTheAIPs() {
        #expect(Airports.isCode("LFBO"))
        #expect(Airports.isCode("LF0153"))
        #expect(!Airports.isCode("0153"))
        #expect(!Airports.isCode("TLS"))
        #expect(!Airports.isCode("LF-153"))
    }

    @Test func airportsOnAtLaunchNavaidsOff() {
        let layers = AppState.MapLayers()
        #expect(layers.airports)
        #expect(!layers.navaids)
    }
}

@Suite struct AiracInventoryTests {
    @Test func cycleDates() {
        let day = { (c: String) in AiracInventory.effective(c).map { Date.ISO8601FormatStyle().year().month().day().format($0) } }
        #expect(day("1901") == "2019-01-03")
        #expect(day("2601") == "2026-01-22")
        #expect(day("2613") == "2026-12-24")
        #expect(day("2614") == nil)
    }

    @Test func cyclesOfDates() {
        #expect(AiracInventory.label("2026-12-24") == "2613")
        #expect(AiracInventory.label("2026-12-23") == "2613")
        #expect(AiracInventory.label("2026-11-26") == "2612")
        #expect(AiracInventory.label("2027-01-21") == "2701")
        #expect(AiracInventory.label("2026-12-10") == "2026-12-10")
        let day = try! Date.ISO8601FormatStyle().year().month().day().parse("2026-12-27")
        #expect(AiracInventory.cycles(around: day) == ["2613", "2701"])
    }

    /// The folders of this computer (skipped without `AIRAC_DATA`).
    @Test func countries() {
        guard let path = ProcessInfo.processInfo.environment["AIRAC_DATA"] else { return }
        var settings = ResolverSettings()
        settings.base = path
        let inventory = AiracInventory(settings: settings)
        #expect(inventory.eurocontrolCycles.contains("2611"))
        let france = inventory.countries.first { $0.name == "France" }
        #expect(france?.entries.map(\.source).sorted() == ["SIA", "aiploader"])
        #expect(inventory.countries.contains { $0.name == "United Kingdom" && $0.entries.first?.provider == .openAixm })
        #expect(inventory.countries.first { $0.name == "United Kingdom" }?.flag == "🇬🇧")
        let region = { (name: String) in inventory.countries.first { $0.name == name }?.region }
        #expect(region("Japan") == .apac)
        #expect(region("France") == .eur)
        #expect(region("Kazakhstan") == .eur)
        #expect(region("United Arab Emirates") == .mid)
        #expect(region("Oman") == .mid)
        #expect(inventory.countries.allSatisfy { $0.code != nil }, "\(inventory.countries.filter { $0.code == nil }.map(\.name))")
        #expect(inventory.ddrCycles.contains("1903"))
        // aiploader/mid/emirates
        #expect(inventory.countries.contains { $0.code == "AE" && $0.entries.contains { $0.provider == .aiploader } },
                "\(inventory.countries(of: [.aiploader]).map(\.name))")
        #expect(inventory.nasrCycles.contains("2613"))
        #expect(inventory.cifpCycles == ["2612", "2613"])
        // xplane11_native_1901.zip, xplane12-native-2613-r1.zip
        #expect(inventory.xplaneCycles == ["1901", "2613"])
        #expect(inventory.arcgisLayers.contains("airports"))
        #expect(inventory.countries.first { $0.name == "China" }?.entries.first { $0.provider == .eaipchina }?.editions.first == "2701")
    }
}
