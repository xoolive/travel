import Foundation
import Testing
@testable import Travel

struct OwnFlightTests {
    /// A flight entered by hand without number or times, at local midnight.
    private func manual(_ origin: String, _ destination: String, _ departure: Double) -> OwnFlight {
        OwnFlight(number: "", origin: origin, destination: destination,
                  destinationPosition: LatLon(latitude: 0, longitude: 0),
                  departure: departure, arrival: departure)
    }

    @Test func legsOfTheSameDayKeepTheirOwnIdentity() {
        // 26 June 1998 00:00 CEST, at Nice and at Frankfurt alike.
        let t = 898_812_000.0
        let legs = [manual("LFMN", "EDDF", t), manual("EDDF", "ZBAA", t)]
        #expect(Set(legs.map(\.id)).count == 2)
        // The same leg entered twice: Flighty's identifiers tell them apart.
        var twice = [manual("LFMN", "LFPO", t), manual("LFMN", "LFPO", t)]
        twice[0].flightyID = "88ce9171"
        twice[1].flightyID = "fb27bdc3"
        #expect(Set(twice.map(\.id)).count == 2)
    }

    @Test func numberedFlightsKeepTheirIdentity() {
        var flight = manual("LFPG", "RJTT", 1_700_000_000)
        flight.number = "AF274"
        #expect(flight.id == "AF274@1700000000")
    }

    @Test func hongKongBeforeAndAfterChekLapKok() {
        // 4 July 1998 00:00 HKT: Shanghai to Kai Tak.
        let before = manual("ZSSS", "VHHH", 899_481_600).movedAirports()
        #expect(before.destination == "VHHX")
        #expect(abs(before.destinationPosition.longitude - 114.198) < 0.01)
        // 6 July 1998 00:00 HKT: Chek Lap Kok's first day.
        let after = manual("VHHH", "EDDF", 899_654_400).movedAirports()
        #expect(after.origin == "VHHH")
    }

    @Test func athensBeforeSpata() {
        // 4 May 1997: Hellinikon, under ATH as well.
        #expect(Airports.replaced(code: "ATH", at: 862_704_000)?.icao == "LGAT")
        #expect(Airports.replaced(code: "LGAV", at: 1_000_000_000) == nil)
        #expect(Airports.entry(code: "LGAT")?.name == "Athens Hellinikon")
    }
}
