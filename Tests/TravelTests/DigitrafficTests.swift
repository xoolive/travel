import Foundation
import Testing
@testable import Travel

struct DigitrafficTests {
    @Test func packets() {
        let connect = DigitrafficFeed.connectPacket(client: "t", keepAlive: 30)
        #expect([UInt8](connect) == [0x10, 13, 0, 4, 77, 81, 84, 84, 4, 2, 0, 30, 0, 1, 116])
        let parsed = DigitrafficFeed.packet(in: connect + Data([0xD0]))
        #expect(parsed?.type == 1 && parsed?.length == 15)
        #expect(DigitrafficFeed.packet(in: connect.prefix(10)) == nil)
    }

    @Test func location() {
        let payload = #"{"time":1767196800,"sog":12.3,"cog":45.6,"navStat":0,"rot":0,"posAcc":true,"raim":false,"heading":511,"lon":24.95,"lat":60.16}"#
        let message = DigitrafficFeed.message(topic: "vessels-v2/230123456/location", payload: Data(payload.utf8))
        #expect(message?["mmsi"] as? NSNumber == 230123456)
        #expect(message?["latitude"] as? Double == 60.16 && message?["speed"] as? Double == 12.3)
        #expect(message?["heading"] == nil)  // 511: not available
        #expect(message?["status"] as? String == "Under way using engine")
    }

    @Test func metadata() {
        let payload = #"{"timestamp":1767196800123,"destination":"FI HEL ","name":"VIKING GRACE","draught":68,"eta":0,"posType":1,"refA":1,"refB":1,"refC":1,"refD":1,"callSign":"OJPO","imo":9606900,"type":60}"#
        let message = DigitrafficFeed.message(topic: "vessels-v2/230629000/metadata", payload: Data(payload.utf8))
        #expect(message?["timestamp"] as? Double == 1767196800.123)
        #expect(message?["shipname"] as? String == "VIKING GRACE" && message?["destination"] as? String == "FI HEL")
        #expect(message?["ship_type"] as? String == "Passenger")
        #expect(DigitrafficFeed.message(topic: "vessels-v2/status", payload: Data("{}".utf8)) == nil)
    }

    /// TRAVEL_DIGITRAFFIC=1: the broker for 10 s.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRAVEL_DIGITRAFFIC"] != nil))
    func live() async {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var ships = Set<String>()
            var positions = 0
            var statuses: [LiveFeed.Status] = []
        }
        let box = Box()
        let feed = DigitrafficFeed(onStatus: { status in box.lock.withLock { box.statuses.append(status) } },
                                   onBatch: { batch in
                                       box.lock.withLock {
                                           for series in batch { box.ships.insert(series.id); box.positions += series.positions.count }
                                       }
                                   })
        feed.start()
        try? await Task.sleep(for: .seconds(10))
        feed.stop()
        let (ships, positions, statuses) = box.lock.withLock { (box.ships.count, box.positions, box.statuses) }
        print("Digitraffic: \(ships) ships, \(positions) positions, \(statuses)")
        #expect(statuses.contains(.connected))
        #expect(ships > 10)
    }
}
