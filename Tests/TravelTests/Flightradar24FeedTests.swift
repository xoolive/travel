import Foundation
import Testing
@testable import Travel

@Suite struct Flightradar24FeedTests {
    /// The request carries the box, the field mask and the selected flights.
    @Test func requestEncodesBoxFieldsAndSelection() {
        let data = Flightradar24Feed.liveFeedRequest(box: (43, 44, 1, 2), fields: ["flight", "reg"], limit: 2000, selected: [0x42e0b6a9])
        var reader = ProtoReader([UInt8](data))
        var fields: [Int: ProtoReader.Value] = [:]
        while let (field, value) = reader.next() { fields[field] = value }
        guard case let .bytes(bounds)? = fields[1] else { Issue.record("no bounds"); return }
        var b = ProtoReader(Array(bounds))
        var box: [Int: Float] = [:]
        while let (field, value) = b.next() { if case let .fixed32(v) = value { box[field] = Float(bitPattern: v) } }
        #expect(box == [1: 44, 2: 43, 3: 1, 4: 2])
        guard case let .varint(limit)? = fields[7] else { Issue.record("no limit"); return }
        #expect(limit == 2000)
        guard case let .bytes(ids)? = fields[11] else { Issue.record("no selection"); return }
        #expect(Array(ids) == [0xa9, 0xb6, 0xe0, 0x42])
    }

    /// Registrations and callsigns go in the filter (fields 6 and 4).
    @Test func requestEncodesFilter() {
        let data = Flightradar24Feed.liveFeedRequest(box: (-90, 90, -180, 180), fields: [], limit: 2000,
                                                     filter: (["EI-ENT"], ["RYR3018"]))
        var reader = ProtoReader([UInt8](data))
        var filter: ArraySlice<UInt8>?
        while let (field, value) = reader.next() { if field == 3, case let .bytes(b) = value { filter = b } }
        var inner = ProtoReader(Array(filter ?? []))
        var found: [Int: String] = [:]
        while let (field, value) = inner.next() { if case let .bytes(b) = value { found[field] = String(decoding: b, as: UTF8.self) } }
        #expect(found == [4: "RYR3018", 6: "EI-ENT"])
    }

    /// A flight with its position buffer and extra information decodes into
    /// points in time order.
    @Test func responseDecodesFlightAndBuffer() {
        var extra = ProtoWriter()
        extra.string(2, "PH-BGQ")
        extra.string(4, "B737")
        extra.varint(5, 0x7700)
        var buffer = ProtoWriter()
        var recent = ProtoWriter()
        recent.varint(1, UInt64(bitPattern: Int64(-100)))
        recent.varint(2, 50)
        recent.varint(3, 4000)
        buffer.message(1, recent)
        var flight = ProtoWriter()
        flight.varint(1, 0x42e0b6a9)
        flight.float(2, 43.5)
        flight.float(3, 1.25)
        flight.varint(5, 35000)
        flight.string(11, "KLM36T")
        flight.message(13, extra)
        flight.message(14, buffer)
        flight.varint(15, 1_765_000_000_000)
        var response = ProtoWriter()
        response.message(1, flight)
        let flights = Flightradar24Feed.liveFeedResponse([UInt8](response.data))
        #expect(flights.count == 1)
        let f = flights[0]
        #expect(f.id == 0x42e0b6a9)
        #expect(f.registration == "PH-BGQ")
        #expect(f.callsign == "KLM36T")
        #expect(f.squawk == "7700")
        #expect(f.points.count == 2)
        #expect(f.points.map(\.t) == [1_765_000_000, 1_765_000_004])
        #expect(abs(f.points[1].latitude - 43.499) < 1e-4)
    }

    /// FlightDetails' track: its points in time order, estimates left out.
    @Test func trailDecodes() {
        func point(_ t: UInt64, _ source: UInt64) -> ProtoWriter {
            var p = ProtoWriter()
            p.varint(1, t)
            p.float(2, 51.8)
            p.float(3, -8.5)
            p.varint(4, 3000)
            p.varint(8, source)
            return p
        }
        var response = ProtoWriter()
        response.message(6, point(1_797_003_800, 0))
        response.message(6, point(1_797_003_700, 0))
        response.message(6, point(1_797_003_900, 4))
        let trail = Flightradar24Feed.trailPoints([UInt8](response.data))
        #expect(trail.map(\.t) == [1_797_003_700, 1_797_003_800])
        #expect(trail[0].altitude == 3000)
    }

    /// Live, Flightradar24's points show where nothing is heard, not where
    /// the receiver hears the aircraft.
    @Test func liveGapsAreFilled() {
        var series = Series(id: "484cb7", kind: .aircraft)
        for t in stride(from: 0.0, through: 100, by: 1) {
            series.positions.append(Position(t: t, latitude: 43, longitude: 1))
        }
        series.external = [Position(t: 50, latitude: 43, longitude: 1, external: true),
                           Position(t: 200, latitude: 44, longitude: 1, external: true)]
        series.fillGapsLive()
        #expect(series.positions.filter(\.external).map(\.t) == [200])
        // Sent again: not added twice.
        series.fillGapsLive()
        #expect(series.positions.filter(\.external).count == 1)
        series.external.append(Position(t: 240, latitude: 44.2, longitude: 1, external: true))
        series.fillGapsLive()
        #expect(series.positions.filter(\.external).map(\.t) == [200, 240])
    }

    /// Where both have a position, the other source's is compared: the
    /// offset becomes a channel, and the far points are kept apart.
    @Test func disagreementIsKept() {
        var series = Series(id: "39c424", kind: .aircraft)
        for t in stride(from: 0.0, through: 100, by: 1) {
            series.positions.append(Position(t: t, latitude: 45, longitude: 25))
        }
        // One agreeing, one 0.5° (30 NM) north, one beyond the recording.
        series.external = [Position(t: 10, latitude: 45, longitude: 25, external: true),
                           Position(t: 60, latitude: 45.5, longitude: 25, external: true),
                           Position(t: 300, latitude: 46, longitude: 25, external: true)]
        series.fillGaps()
        let offsets = series.channels[Channel.externalOffset.rawValue]
        #expect(offsets.map(\.t) == [10, 60])
        #expect(abs(offsets[1].v - 30) < 0.5)
        #expect(series.alternate.map(\.t) == [60])
        #expect(series.positions.filter(\.external).map(\.t) == [300])
    }

    /// The playback JSON's EMS values become messages of their own, at
    /// their own time, with jet1090's names.
    @Test func playbackEmsIsRead() throws {
        let json = #"""
        {"identification": {"id": "42f10606", "number": {"default": "AF1095"}, "callsign": "HOP1095"},
         "aircraft": {"identification": {"modes": "398603", "registration": "F-HBQD"}, "model": {"code": "E190"}},
         "track": [{"latitude": 50.9, "longitude": -1.4, "altitude": {"feet": 35000}, "speed": {"kts": 448},
                    "verticalSpeed": {"fpm": 0}, "heading": 101, "squawk": "6307", "timestamp": 1797006000,
                    "ems": {"ts": 1797005995, "ias": 265, "tas": 448, "mach": 784, "mcp": 35008, "rollAngle": -1.5,
                            "heading": 98, "qnh": 1013}}]}
        """#
        let url = try temporaryFile("20261211_AF1095_EICK_LFPG_(42f10606).json", json)
        let flight = try Flightradar24.read(url)
        #expect(flight.messages.count == 2)
        let ems = flight.messages[1]
        #expect(ems["timestamp"] as? Double == 1_797_005_995)
        #expect(ems["Mach"] as? Double == 0.784)
        #expect(ems["selected_mcp"] as? Double == 35008)
        #expect(ems["roll"] as? Double == -1.5)
        #expect(ems["icao24"] as? String == "398603")
        #expect(ems["travel_external"] as? Bool == true)
    }
}
