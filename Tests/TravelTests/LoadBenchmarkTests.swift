import Foundation
import Testing
@testable import Travel

/// Loading times of real recordings, compared across formats: set
/// TRAVEL_BENCH to paths separated by ":" (each loaded 3 times), and
/// TRAVEL_COMPARE to two paths whose loaded aircraft are compared.
@Suite struct LoadBenchmarkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRAVEL_BENCH"] != nil))
    func loadTimes() throws {
        let paths = ProcessInfo.processInfo.environment["TRAVEL_BENCH"]!.split(separator: ":").map(String.init)
        for path in paths {
            if path.hasSuffix(".parquet") {
                var start = Date()
                var batches: [Parquet.Batch] = []
                try Parquet.read(URL(fileURLWithPath: path), consume: { batches.append($0) }, report: { _ in })
                let read = Date().timeIntervalSince(start)
                start = Date()
                let messages = batches.map { $0.messages().count }.reduce(0, +)
                print("BENCH-STAGES \((path as NSString).lastPathComponent): DuckDB read \(String(format: "%.2f", read)) s, messages (1 core) \(String(format: "%.2f", Date().timeIntervalSince(start))) s, \(messages) rows")
            }
            var times: [Double] = []
            var summary = ""
            for _ in 0..<3 {
                let start = Date()
                let series = try RecordingLoader.load([URL(fileURLWithPath: path)]) { _ in }
                times.append(Date().timeIntervalSince(start))
                summary = Self.summary(series)
            }
            print("BENCH \((path as NSString).lastPathComponent): \(times.map { String(format: "%.2f", $0) }.joined(separator: " ")) s · \(summary)")
        }
    }

    static func summary(_ series: [Series]) -> String {
        let aircraft = series.filter { $0.kind == .aircraft }
        let positions = aircraft.map(\.positions.count).reduce(0, +)
        let vehicles = aircraft.filter(\.info.isVehicle).count
        let samples = aircraft.map { $0.channels.map(\.count).reduce(0, +) }.reduce(0, +)
        return "aircraft \(aircraft.count) vehicles \(vehicles) positions \(positions) samples \(samples)"
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRAVEL_COMPARE"] != nil))
    func sameResult() throws {
        let paths = ProcessInfo.processInfo.environment["TRAVEL_COMPARE"]!.split(separator: ":").map(String.init)
        let a = try RecordingLoader.load([URL(fileURLWithPath: paths[0])]) { _ in }
        let b = try RecordingLoader.load([URL(fileURLWithPath: paths[1])]) { _ in }
        let byID = Dictionary(uniqueKeysWithValues: b.map { ($0.id, $0) })
        var differences: [String] = []
        for x in a {
            guard let y = byID[x.id] else { differences.append("\(x.id) only in A"); continue }
            if x.positions.count != y.positions.count { differences.append("\(x.id) positions \(x.positions.count) vs \(y.positions.count)") }
            for (n, channel) in Channel.allCases.enumerated() where x.channels[n].count != y.channels[n].count {
                differences.append("\(x.id) \(channel) \(x.channels[n].count) vs \(y.channels[n].count)")
            }
            if x.name != y.name { differences.append("\(x.id) callsign \(x.name ?? "-") vs \(y.name ?? "-")") }
            if x.info.squawk != y.info.squawk { differences.append("\(x.id) squawk \(x.info.squawk ?? "-") vs \(y.info.squawk ?? "-")") }
            if x.info.isVehicle != y.info.isVehicle { differences.append("\(x.id) vehicle \(x.info.isVehicle) vs \(y.info.isVehicle)") }
            if x.info.rssi != y.info.rssi { differences.append("\(x.id) rssi \(x.info.rssi ?? 0) vs \(y.info.rssi ?? 0)") }
            if x.replies.count != y.replies.count { differences.append("\(x.id) replies \(x.replies.count) vs \(y.replies.count)") }
        }
        for y in b where !a.contains(where: { $0.id == y.id }) { differences.append("\(y.id) only in B") }
        print("COMPARE \(differences.count) differences")
        for line in differences.prefix(60) { print("COMPARE \(line)") }
    }
}
