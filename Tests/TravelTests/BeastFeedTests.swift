import Foundation
import Testing
@testable import Travel

@Suite struct BeastFeedTests {
    @Test func sourceAndPosition() {
        let source = LiveSource(url: "ws://localhost:9876/1234")
        #expect(source?.service == .beast)
        #expect(source?.address == "ws://localhost:9876/1234")
        let toulouse = try? #require(BeastFeed.position("43.63, 1.37"))
        #expect(toulouse?.latitude == 43.63)
        #expect(BeastFeed.position("") == nil)
    }

    @Test func townOfAReverseGeocoding() {
        let json: [String: Any] = ["name": "Rue X", "address": ["village": "Emmen", "county": "Luzern", "country": "Suisse", "country_code": "ch"]]
        #expect(PlaceNames.town(in: json) == "Emmen, Suisse")
        #expect(PlaceNames.town(in: ["name": "Somewhere"]) == "Somewhere")
        #expect(PlaceNames.town(in: [:]) == nil)
    }

    @Test func pastedSeroToken() {
        #expect(SeroFeed.cleaned(" \"abc-123\" ") == "abc-123")
        #expect(SeroFeed.cleaned("sero.token = \"abc-123\"") == "abc-123")
        #expect(SeroFeed.cleaned("abc-123\n") == "abc-123")
    }

    /// TRAVEL_BEAST: real addresses (separated by spaces), received
    /// together for 15 s.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRAVEL_BEAST"] != nil))
    func live() async throws {
        let address = ProcessInfo.processInfo.environment["TRAVEL_BEAST"]!
        let batches = Batches()
        let statuses = Batches()
        let hub = BeastHubClient { batches.add($0) }
        let feeds = address.split(separator: " ").map { address in
            BeastFeed(hub: hub, source: LiveSource(name: "Beast", address: String(address), channels: "", service: .beast),
                      reference: LatLon(latitude: 43.6, longitude: 1.36), onStatus: { statuses.add("\($0)") })
        }
        feeds.forEach { $0.start() }
        try await Task.sleep(for: .seconds(15))
        feeds.forEach { $0.stop() }
        let series = batches.series
        let ids = Set(series.map(\.id))
        let positions = series.map(\.positions.count).reduce(0, +)
        print("BEAST statuses \(statuses.texts.suffix(3)) · aircraft \(ids.count) · positions \(positions)")
        #expect(!ids.isEmpty)
    }

    private final class Batches: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var series: [Series] = []
        private(set) var texts: [String] = []
        func add(_ batch: [Series]) { lock.withLock { series += batch } }
        func add(_ text: String) { lock.withLock { texts.append(text) } }
    }
}
