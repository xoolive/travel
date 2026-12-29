import Foundation
import Testing
@testable import Travel

/// The traces kept in DuckDB: read again when a file changes in place or
/// what is looked for changes; read errors never kept.
@Suite struct HistoryTracesCacheTests {
    /// A recording of these aircraft, each flying north from `latitude`.
    private static func recording(_ aircraft: [(id: String, latitude: Double)]) -> String {
        var lines: [String] = []
        for t in 0..<20 {
            for (id, latitude) in aircraft {
                lines.append(#"{"timestamp":\#(1_788_430_000 + t * 10),"icao24":"\#(id)","df":"17","bds":"05","altitude":15000,"latitude":\#(latitude + Double(t) * 1e-2),"longitude":2.0}"#)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func store() -> TraceStore {
        TraceStore(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("TravelTests-\(UUID().uuidString)/traces.duckdb"))
    }

    private static func request(_ url: URL, address: String) -> HistoryTraces.Request {
        HistoryTraces.Request(id: "trip", files: [History.File(url: url, kind: .adsb)], address: address, callsigns: [])
    }

    @Test func repairedRecordingIsReadAgain() throws {
        let store = Self.store()
        let url = try temporaryFile("rec.jsonl", Self.recording([("aaaaaa", 43)]))
        let request = Self.request(url, address: "bbbbbb")
        #expect(HistoryTraces.trace(request, store: store) == nil)
        // Kept as "no trace" for these files.
        #expect(store.trace(trip: "trip", files: HistoryTraces.key(request, files: request.files), version: HistoryTraces.version) != nil)

        try Self.recording([("aaaaaa", 43), ("bbbbbb", 45)]).write(to: url, atomically: true, encoding: .utf8)
        let trace = try #require(HistoryTraces.trace(request, store: store))
        #expect(abs(trace.points[0].latitude - 45) < 1e-9)
    }

    @Test func changedRecordingReplacesKeptTrace() throws {
        let store = Self.store()
        let url = try temporaryFile("rec.jsonl", Self.recording([("bbbbbb", 43)]))
        let request = Self.request(url, address: "bbbbbb")
        let first = try #require(HistoryTraces.trace(request, store: store))
        #expect(abs(first.points[0].latitude - 43) < 1e-9)

        try Self.recording([("bbbbbb", 50)]).write(to: url, atomically: true, encoding: .utf8)
        let second = try #require(HistoryTraces.trace(request, store: store))
        #expect(abs(second.points[0].latitude - 50) < 1e-9)
    }

    @Test func changedCriteriaAreReadAgain() throws {
        let store = Self.store()
        let url = try temporaryFile("rec.jsonl", Self.recording([("aaaaaa", 43), ("bbbbbb", 45)]))
        let first = try #require(HistoryTraces.trace(Self.request(url, address: "aaaaaa"), store: store))
        #expect(abs(first.points[0].latitude - 43) < 1e-9)
        let second = try #require(HistoryTraces.trace(Self.request(url, address: "bbbbbb"), store: store))
        #expect(abs(second.points[0].latitude - 45) < 1e-9)
    }

    @Test func readErrorsAreNotKept() throws {
        let store = Self.store()
        let url = try temporaryFile("rec.jsonl", Self.recording([("bbbbbb", 43)]))
        let request = Self.request(url, address: "bbbbbb")
        let failing: HistoryTraces.Loader = { _ in throw RecordingLoader.LoadError.unreadable("rec.jsonl") }
        #expect(HistoryTraces.trace(request, store: store, load: failing) == nil)
        #expect(store.trace(trip: "trip", files: HistoryTraces.key(request, files: request.files), version: HistoryTraces.version) == nil)
        #expect(HistoryTraces.trace(request, store: store) != nil)
    }

    @Test func emptyRecordingIsKeptAsNoTrace() throws {
        let store = Self.store()
        let url = try temporaryFile("rec.jsonl", "{\"foo\": 1}\n")
        let request = Self.request(url, address: "bbbbbb")
        #expect(HistoryTraces.trace(request, store: store) == nil)
        let kept = store.trace(trip: "trip", files: HistoryTraces.key(request, files: request.files), version: HistoryTraces.version)
        #expect(kept != nil)
    }
}
