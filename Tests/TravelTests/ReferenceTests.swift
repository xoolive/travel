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
