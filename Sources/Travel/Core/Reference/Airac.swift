import Foundation

/// AIRAC cycles, and the zip files of EUROCONTROL AIXM baselines. Flight
/// plan routes are resolved by thrust (`RouteResolver`).
enum Airac {
    /// When a cycle ("1910") takes effect, seconds since 1970 (UTC): every
    /// 28 days from 2 January 2020 (2001), numbered from 01 each year.
    static func start(of cycle: String) -> Double? {
        guard cycle.count == 4, let year = Int(cycle.prefix(2)), let number = Int(cycle.suffix(2)), number >= 1 else { return nil }
        let reference = 1_577_923_200.0, period = 28 * 86_400.0
        var components = DateComponents(year: 2000 + year, month: 1, day: 1)
        components.timeZone = TimeZone(identifier: "UTC")
        guard let january = Calendar(identifier: .gregorian).date(from: components)?.timeIntervalSince1970 else { return nil }
        let first = ((january - reference) / period).rounded(.up)
        return reference + (first + Double(number - 1)) * period
    }

    static func unzip(_ zip: URL, member: String? = nil) -> Data? {
        guard FileManager.default.fileExists(atPath: zip.path) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", zip.path] + (member.map { [$0] } ?? [])
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data.isEmpty ? nil : data
    }
}
