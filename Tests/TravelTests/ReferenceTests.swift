import Foundation
import Testing
@testable import Travel

@Suite struct AirportLayoutTests {
    private func way(_ ref: String, _ points: [(Double, Double)]) -> String {
        let geometry = points.map { #"{"lat":\#($0.0),"lon":\#($0.1)}"# }.joined(separator: ",")
        return #"{"type":"way","tags":{"aeroway":"runway","ref":"\#(ref)"},"geometry":[\#(geometry)]}"#
    }

    /// KSAN's runway is mapped in two ways: one label at each real end.
    @Test func runwayInSeveralWays() throws {
        let json = #"{"elements":[\#(way("09/27", [(32.7360, -117.2100), (32.7340, -117.2000)])),\#(way("09/27", [(32.7340, -117.2000), (32.7320, -117.1900)]))]}"#
        let layout = try #require(AirportLayout.parse(Data(json.utf8), icao: "KSAN"))
        #expect(layout.runways.count == 2)
        let west = try #require(layout.runways.first { $0.name == "09" })
        let east = try #require(layout.runways.first { $0.name == "27" })
        #expect(west.position.longitude == -117.21)
        #expect(east.position.longitude == -117.19)
    }

    /// EDDF 18 is used one way only: one label, at its threshold.
    @Test func oneWayRunway() throws {
        let json = #"{"elements":[\#(way("18", [(50.0300, 8.5300), (49.9900, 8.5300)]))]}"#
        let layout = try #require(AirportLayout.parse(Data(json.utf8), icao: "EDDF"))
        #expect(layout.runways.map(\.name) == ["18"])
        #expect(layout.runways.first?.position.latitude == 50.03)
    }
}

@Suite struct FlightPlanTests {
    /// A publish/subscribe message from NM B2B (eventType TTE).
    @Test func publishSubscribeMessage() throws {
        let url = try temporaryFile("20230111_AA44169421_LFBO_EHAM.json", """
            {"_id": 1673420660.0, "eventType": "TTE", "flightData": {
              "flightId": {"id": "AA44169421", "keys": {"aircraftId": "KLM62E", "aerodromeOfDeparture": "LFBO",
                "aerodromeOfDestination": "EHAM", "estimatedOffBlockTime": "2023-01-11 05:00"}},
              "icaoRoute": "N0440F360 FISTO UN872 ROXOG", "aircraftAddress": "484165"}}
            """)
        #expect(FlightPlan.isPlan(url))
        let plan = try #require(FlightPlan.load(url))
        #expect(plan.callsign == "KLM62E")
        #expect(plan.departure == "LFBO")
        #expect(plan.destination == "EHAM")
        #expect(plan.eobt == "2023-01-11 05:00")
        #expect(plan.address == "484165")
    }

    /// A fix by its first letters (AIRAC data on this computer only): NARAK,
    /// for ⌘G.
    @Test func fixByPrefix() throws {
        guard FileManager.default.fileExists(atPath: AiracData.eurocontrol.path) else { return }
        let fixes = try RouteResolver.shared.fixes(prefix: "NARA", when: nil)
        #expect(fixes.contains { $0.code == "NARAK" }, "\(fixes.map(\.code))")
    }

    /// The country of a point, by the borders of Natural Earth; none at sea.
    @Test func countryOfAPoint() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/countries-50m.json")
        let borders = try #require(CountryBorders(url: url))
        #expect(borders.country(at: LatLon(latitude: 43.604, longitude: 1.444))?.a3 == "FRA")
        #expect(borders.country(at: LatLon(latitude: 46.52, longitude: 6.63))?.name == "Switzerland")
        // Lesotho, inside South Africa: a hole of South Africa
        #expect(borders.country(at: LatLon(latitude: -29.5, longitude: 28.2))?.a3 == "LSO")
        #expect(borders.country(at: LatLon(latitude: 45, longitude: -35)) == nil)
    }

    /// Coordinates pasted in ⌘G, in their usual forms.
    @Test func coordinatesPasted() throws {
        let toulouse = LatLon(latitude: 43.604, longitude: 1.444)
        func near(_ text: String, _ expected: LatLon, _ tolerance: Double = 1e-3) -> Bool {
            guard let p = CoordinatesText.parse(text) else { return false }
            return abs(p.latitude - expected.latitude) < tolerance && abs(p.longitude - expected.longitude) < tolerance
        }
        #expect(near("43.604, 1.444", toulouse))
        #expect(near("43.604 1.444", toulouse))
        #expect(near("43,604 1,444", toulouse))
        #expect(near("43.604,1.444", toulouse))
        #expect(near("43°36'14.4\"N 1°26'38.4\"E", toulouse))
        #expect(near("N 43°36.24' E 001°26.64'", toulouse))
        #expect(near("433614N0012638E", toulouse))
        #expect(near("43 36 14.4 N 1 26 38.4 E", toulouse))
        #expect(near("1°26'38.4\"E 43°36'14.4\"N", toulouse))
        let sydney = LatLon(latitude: -33.9, longitude: 151.2)
        #expect(near("-33.9 151.2", sydney))
        #expect(near("33.9S 151.2E", sydney))
        #expect(near("43°36'N 1°26'O", LatLon(latitude: 43.6, longitude: -26.0 / 60 - 1)))
        // not coordinates
        for text in ["TOU20", "LFBO", "NEW", "43.6", "95 10", "43 61 N 1 0 E", "N43 N1"] {
            #expect(CoordinatesText.parse(text) == nil, "\(text)")
        }
    }

    /// The names of the flight information regions.
    @Test func firNames() {
        #expect(CountryBorders.firName("GANDER FLIGHT INFORMATION REGION") == "Gander FIR")
        #expect(CountryBorders.firName("MIAMI FIR / UIR") == "Miami FIR")
        #expect(CountryBorders.firName("WASHINGTON") == "Washington FIR")
        #expect(CountryBorders.firName("OAKLAND OCEANIC FIR") == "Oakland Oceanic FIR")
    }

    /// The names of the AIRAC data, in title case.
    @Test func titleCase() {
        #expect("NICE HOPITAL L'ARCHET 2".titleCased == "Nice Hopital L'Archet 2")
        #expect("SAINT-ETIENNE BOUTHEON".titleCased == "Saint-Etienne Boutheon")
        #expect("AIRMAN'S FIELD".titleCased == "Airman's Field")
    }

    /// Paris to Tokyo through China (AIRAC data on this computer only): the
    /// airways of China are expanded, on the archive in effect at the EOBT
    /// merged with the EUROCONTROL data.
    @Test func routeThroughChina() throws {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/data/travel/b2b/2026/20261115_AA89675273_LFPG_RJTT.flight.json")
        guard FileManager.default.fileExists(atPath: AiracData.eaipchina.path),
              let plan = FlightPlan.load(url) else { return }
        let names = plan.resolved().points.map(\.name)
        let likmi = try #require(names.firstIndex(of: "LIKMI"))
        let dko = try #require(names.firstIndex(of: "DKO"))
        // W270 from LIKMI to DKO, not a straight leg
        #expect(dko - likmi > 2)
        // the SID from Charles de Gaulle, and the route to Japan (the
        // airports at the ends come from the app's resources, not here)
        #expect(names.first == "LFPG")
        #expect(names.contains("XAC"))
    }
}

@Suite struct GeoTests {
    @Test func distance() {
        // Toulouse to Paris CDG, about 630 km.
        let d = Geo.distance(LatLon(latitude: 43.6293, longitude: 1.3678), LatLon(latitude: 49.0097, longitude: 2.5479))
        #expect(abs(d - 607_000) < 30_000)
    }

    @Test @MainActor func radioHorizon() {
        // 1.23 × (√35000 + √0) NM, about 230 NM.
        let range = AppState.radioHorizon(0, 35_000) / 1852
        #expect(abs(range - 230) < 1)
    }
}

@Suite struct HistoryFilterTests {
    private let years = [
        History.Year(year: 2026, entries: [
            History.Entry(id: "a", date: 0, title: "KL1300", origin: "LFBO", destination: "EHAM", fromFlighty: true, files: [],
                          callsigns: ["KLM62E"]),
            History.Entry(id: "b", date: 0, title: "KL1309", origin: "EHAM", destination: "LFBO", fromFlighty: true, files: []),
        ]),
        History.Year(year: 2019, entries: [
            History.Entry(id: "c", date: 0, title: "AF292", origin: "LFPG", destination: "RJBB", fromFlighty: true, files: []),
        ]),
        History.Year(year: 2018, entries: [
            History.Entry(id: "d", date: 0, title: "SK1234", origin: "ESSL", destination: "ESSA", fromFlighty: true, files: []),
        ]),
    ]

    private func ids(_ query: String) -> [String] { History.filter(years, query).flatMap(\.entries).map(\.id) }

    @Test func airport() { #expect(ids("lfbo") == ["a", "b"]) }
    @Test func route() { #expect(ids("EHAM-LFBO") == ["b"]) }
    @Test func flightNumber() { #expect(ids("AF29") == ["c"]) }
    @Test func emptyYearsAreLeftOut() { #expect(History.filter(years, "RJBB").map(\.year) == [2019]) }
    @Test func nothingTyped() { #expect(ids(" ") == ["a", "b", "c", "d"]) }
    @Test func icaoPrefix() {
        #expect(ids("LF") == ["a", "b", "c"])
        #expect(ids("es") == ["d"])
    }
    @Test func routeByPrefixes() { #expect(ids("LF-EH") == ["a"]) }
    @Test func callsign() { #expect(ids("KLM62") == ["a"]) }
}
