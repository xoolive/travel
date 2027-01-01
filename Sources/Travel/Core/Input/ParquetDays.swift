import Foundation

/// The days of the receivers' recordings (`<history>/parquet/date=…/`,
/// as jet1090 writes them): what the History shows under Data, and the
/// traffic around a trip.
enum ParquetDays {
    struct Day: Identifiable, Hashable, Sendable {
        /// "2026-12-31".
        let id: String
        /// Midnight UTC, seconds since 1970.
        let start: Double
        /// In time order.
        let files: [URL]
        let bytes: Int64
        /// When each file was last written (its end), by path.
        var ends: [String: Double] = [:]

        var folder: URL? { files.first?.deletingLastPathComponent() }

        /// When a file's messages end: when it was last written, else
        /// `fileLength` after its start.
        func end(of file: URL) -> Double? {
            ends[file.path] ?? ParquetDays.start(of: file).map { $0 + ParquetDays.fileLength }
        }
    }

    /// Every day with a complete file, latest first.
    static func scan(_ root: URL = History.parquetFolder) -> [Day] {
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return folders.compactMap { folder -> Day? in
            let name = folder.lastPathComponent
            guard name.hasPrefix("date="), let start = dayStart(String(name.dropFirst(5))) else { return nil }
            let files = Parquet.files(in: folder)
            guard !files.isEmpty else { return nil }
            var bytes = Int64(0)
            var ends: [String: Double] = [:]
            for url in files {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                bytes += Int64(values?.fileSize ?? 0)
                ends[url.path] = values?.contentModificationDate?.timeIntervalSince1970
            }
            return Day(id: String(name.dropFirst(5)), start: start, files: files, bytes: bytes, ends: ends)
        }
        .sorted { $0.start > $1.start }
    }

    private static func dayStart(_ text: String) -> Double? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))?.timeIntervalSince1970
    }

    /// When a file starts, from its name (`20261231T101000Z…`).
    static func start(of file: URL) -> Double? {
        let name = file.lastPathComponent
        guard name.count >= 16 else { return nil }
        let stamp = String(name.prefix(16))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.date(from: stamp)?.timeIntervalSince1970
    }

    /// How long a file lasts when its end is not known (Travel's default;
    /// Settings ▸ Record sets it, and a file stops with the recording).
    static let fileLength = 600.0

    /// The files holding messages between two times: those starting
    /// within, and the one before when it runs into the start (not one
    /// of hours before, the receiver stopped in between).
    static func files(from: Double, to: Double, in days: [Day]) -> [URL] {
        let all = days.filter { $0.start < to && $0.start + 86_400 > from - 3600 }
            .flatMap { day in day.files.map { (day, $0) } }
            .compactMap { day, url in start(of: url).map { (url, $0, day.end(of: url) ?? $0 + fileLength) } }
            .sorted { $0.1 < $1.1 }
        let before = all.last { $0.1 <= from }.flatMap { $0.2 > from ? $0 : nil }
        return all.filter { $0.1 > from && $0.1 < to }.map(\.0) + (before.map { [$0.0] } ?? [])
    }

    /// Aircraft heard that day (distinct addresses).
    static func aircraft(_ day: Day) throws -> Int {
        let list = day.files.map { "'" + $0.path.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ", ")
        let found = try Parquet.Connection().strings("SELECT count(DISTINCT icao24)::VARCHAR FROM read_parquet([\(list)], union_by_name = true)")
        return found.first.flatMap { Int($0) } ?? 0
    }
}
