import Foundation
import Testing
@testable import Travel

/// A temporary file holding `text`, removed with the directory at the end.
func temporaryFile(_ name: String, _ text: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TravelTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    try text.write(to: url, atomically: true, encoding: .utf8)
    return url
}

@Suite struct RecordingTests {
    /// Enough lines for several 4 MB blocks: the pipeline parses them on
    /// several cores and must merge them back in time order.
    @Test func blocksAreMergedInTimeOrder() throws {
        var lines: [String] = []
        for n in 0..<120_000 {
            let id = n % 2 == 0 ? "3c6444" : "4ca7b5"
            lines.append(#"{"timestamp":\#(1_700_000_000 + Double(n) * 0.5),"icao24":"\#(id)","df":"17","bds":"05","altitude":\#(10_000 + n % 1000),"latitude":\#(43.0 + Double(n) * 1e-5),"longitude":1.36,"padding":"\#(String(repeating: "x", count: 20))"}"#)
        }
        let url = try temporaryFile("blocks.jsonl", lines.joined(separator: "\n") + "\n")
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int > 8 << 20)
        let series = try RecordingLoader.load([url]) { _ in }
        #expect(series.count == 2)
        for item in series {
            #expect(item.positions.count == 60_000)
            #expect(zip(item.positions, item.positions.dropFirst()).allSatisfy { $0.t <= $1.t })
        }
    }

    @Test func emptyRecordingIsAnError() throws {
        let url = try temporaryFile("empty.jsonl", "{\"foo\": 1}\n")
        #expect(throws: (any Error).self) { try RecordingLoader.load([url]) { _ in } }
    }
}

@Suite struct Flightradar24Tests {
    @Test func websiteExport() throws {
        let url = try temporaryFile("20170710_KL1300_LFBO_EHAM_(e07cea3).csv", """
            Timestamp,UTC,Callsign,Position,Altitude,Speed,Direction
            1499666400,2017-07-10T06:00:00Z,KLM1300,"43.63,1.37",0,10,140
            1499666460,2017-07-10T06:01:00Z,KLM1300,"43.64,1.38",1200,150,320
            """)
        #expect(Flightradar24.isExport(url))
        let flight = try Flightradar24.read(url)
        #expect(flight.messages.count == 2)
        #expect(flight.callsign == "KLM1300")
        // No address in this export: the flight's identifier stands for it.
        #expect(try Flightradar24.aircraftID(url) == "fr24-e07cea3")
        #expect(flight.messages[1]["latitude"] as? Double == 43.64)
    }

    @Test func trafficExport() throws {
        let url = try temporaryFile("20181126_TP499_LFBO_LPPT_(1eade674).csv", """
            ,timestamp,icao24,latitude,longitude,ground_speed,track,vertical_rate,callsign,squawk,altitude,flight_id,number,origin,destination
            0,2018-11-26 19:08:46,49520f,43.644478,1.350848,126,324,2880,TAP499,0,2355,1eade674,TP499,LFBO,LPPT
            """)
        let flight = try Flightradar24.read(url)
        #expect(flight.icao24 == "49520f")
        #expect(flight.number == "TP499")
        #expect(flight.origin == "LFBO")
        #expect(flight.destination == "LPPT")
        #expect(flight.messages.first?["timestamp"] as? Double == 1_543_259_326)
    }
}

@Suite struct ExternalSourceTests {
    /// Flightradar24 fills before, after and in the gaps of a recording,
    /// never where the recording has positions.
    @Test func flightradar24FillsGapsOnly() throws {
        var recorded: [String] = []
        // Recorded: 0–100 s and 300–400 s, every second.
        for t in Array(0...100) + Array(300...400) {
            recorded.append(#"{"timestamp":\#(1_788_430_000 + t),"icao24":"4601f6","df":"17","bds":"05","altitude":15000,"latitude":\#(60 + Double(t) * 1e-4),"longitude":25.0}"#)
        }
        let recording = try temporaryFile("rec.jsonl", recorded.joined(separator: "\n") + "\n")
        // Flightradar24: every 10 s from -50 to 500 s.
        let points = stride(from: -50, through: 500, by: 10).map { t in
            #"{"latitude":\#(60.5 + Double(t) * 1e-4),"longitude":25.5,"altitude":{"feet":14000},"speed":{"kts":250},"verticalSpeed":{"fpm":0},"heading":180,"squawk":"0","timestamp":\#(1_788_430_000 + t)}"#
        }.joined(separator: ",")
        let fr24 = try temporaryFile("20260903_AY1047_EFHK_EETU_(417c6ef2).json", """
            {"identification":{"id":"417c6ef2","number":{"default":"AY1047"},"callsign":"FIN8NP"},
             "aircraft":{"identification":{"modes":"4601F6","registration":"OH-ATI"},"model":{"code":"AT75"}},
             "airport":{"origin":{"code":{"icao":"EFHK"}},"destination":{"code":{"icao":"EETU"}}},
             "track":[\(points)]}
            """)
        let series = try RecordingLoader.load([recording, fr24]) { _ in }
        let aircraft = try #require(series.first { $0.id == "4601f6" })
        let external = aircraft.positions.filter(\.external).map { Int($0.t - 1_788_430_000) }
        // More than 30 s from any recorded position only.
        #expect(external == [-50, -40, 140, 150, 160, 170, 180, 190, 200, 210, 220, 230, 240, 250, 260, 440, 450, 460, 470, 480, 490, 500])
        #expect(aircraft.positions.filter { !$0.external }.count == 202)
        #expect(zip(aircraft.positions, aircraft.positions.dropFirst()).allSatisfy { $0.t <= $1.t })
    }
}

@Suite struct ExternalDelayTests {
    /// Flightradar24 times 20 s late: measured on the climb, taken off.
    @Test func delayIsMeasuredOnAltitude() {
        var series = Series(id: "484cc3", kind: .aircraft)
        let altitude = Channel.altitude.rawValue
        // Recorded (Mode S only): climbing 2,000 ft a minute, then level.
        for t in stride(from: 0.0, through: 1800, by: 2) {
            series.channels[altitude].append(Sample(t: t, v: min(1500 + t * 33.3, 36_000)))
        }
        // Flightradar24: the same profile, stamped 20 s late, every 15 s.
        for t in stride(from: 0.0, through: 1800, by: 15) {
            series.externalChannels[altitude, default: []].append(Sample(t: t + 20, v: min(1500 + t * 33.3, 36_000)))
            series.external.append(Position(t: t + 20, latitude: 52, longitude: 4.7, external: true))
        }
        #expect(series.measureExternalDelay() == 20)
        series.fillGaps()
        #expect(series.externalDelay == 20)
        // No recorded position: every Flightradar24 point is kept, on time.
        #expect(series.positions.first?.t == 0)
    }

    /// Without recorded altitudes nothing is shifted.
    @Test func noAltitudeNoShift() {
        var series = Series(id: "abc123", kind: .aircraft)
        series.external = [Position(t: 100, latitude: 1, longitude: 1, external: true)]
        series.fillGaps()
        #expect(series.externalDelay == nil)
        #expect(series.positions.map(\.t) == [100])
    }
}

@Suite struct DatalinkListingTests {
    /// A VDL2 frame received here, without position: its aircraft is listed
    /// (unplaced) for minutes, as messages come minutes apart.
    @Test @MainActor func aircraftHeardOnlyOnDatalinkIsListed() {
        let line = #"{"avlc":{"dst":{"addr_type":"ground_station","icao24":"2610a5"},"fcs_ok":true,"lcf":"I","nr":1,"ns":1,"poll":false,"role":"Command","src":{"addr_type":"aircraft","icao24":"484b2a"}},"bearer":"vdl2","direction":"downlink","frame":"94","icao24":"484b2a","metadata":[{"channel_hz":136775000,"source_class":"iq","source_id":"sdr"}],"station":"2610a5","timestamp":1796552381.369395,"x25":{"packet_type":"Unknown(0x0b)"}}"#
        let builder = Builder()
        var bytes = Array(line.utf8)
        bytes.withUnsafeBytes { builder.ingest(line: $0) }
        let dataset = Dataset(name: "Live", isLive: true, database: nil)
        dataset.merge(builder.take())
        let t = 1796552381.369395
        let later = dataset.entities(at: t + 300).first { $0.id == "484b2a" }
        #expect(later?.datalinkCount == 1)
        #expect(later?.latitude == nil)
        #expect(dataset.entities(at: t + 1000).allSatisfy { $0.id != "484b2a" })
    }
}

@Suite struct UplinkListingTests {
    /// One interrogation received on the ground: its address is listed with
    /// the interrogations (not as a TCAS target) for minutes.
    @Test @MainActor func aircraftInterrogatedOnceIsListed() {
        let line = #"{"timestamp":1796562793.4790826,"frame":"00000000780372","uf":"0","rl":false,"aq":false,"icao24":"440170","metadata":[{"rssi":-46.69,"confidence":0.955}]}"#
        let builder = Builder()
        var bytes = Array(line.utf8)
        bytes.withUnsafeBytes { builder.ingest(line: $0) }
        let dataset = Dataset(name: "Live", isLive: true, database: nil)
        dataset.merge(builder.take())
        #expect(dataset.hasUplinks)
        let t = 1796562793.4790826
        let later = dataset.entities(at: t + 200).first { $0.id == "440170" }
        #expect(later?.uplinkCount == 1)
        #expect(later?.seldomInterrogated == true)
        #expect(later?.lastUplink?.originLabel == "TCAS")
        #expect(dataset.entities(at: t + 400).allSatisfy { $0.id != "440170" })
    }
}

@Suite struct SelfPublishedTests {
    /// What Travel publishes is left out once by its own Redis source.
    @Test func ownMessagesAreTakenOnce() {
        let line = #"{"timestamp":1.5,"uf":"0","icao24":"abcdef"}"#
        SelfPublished.shared.record(line)
        var bytes = Array(line.utf8)
        #expect(bytes.withUnsafeBytes { SelfPublished.shared.take($0) })
        #expect(!bytes.withUnsafeBytes { SelfPublished.shared.take($0) })
        bytes[2] = UInt8(ascii: "T")
        #expect(!bytes.withUnsafeBytes { SelfPublished.shared.take($0) })
    }
}
