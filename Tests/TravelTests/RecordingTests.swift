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
