import Foundation
import SQLite3
import zlib

/// Registration and type of aircraft by ICAO 24-bit address, from several
/// sources in order: the first that knows a field wins.
@MainActor
final class AircraftDatabase {
    struct Record: Sendable {
        var registration: String?
        var typecode: String?
    }

    /// One source: the BaseStation database of jetvision.de that Travel
    /// keeps in its cache, or a file of the user's, which a command may
    /// refresh (`atmlab aircraft dump`).
    struct Source: Codable, Hashable, Identifiable, Sendable {
        enum Kind: String, Codable, Sendable { case basestation, file }

        var id = UUID()
        var kind: Kind
        /// The file, for a `.file` source.
        var path: String?
        /// A shell command run in the file's folder to refresh it.
        var refresh: String?

        static let basestation = Source(kind: .basestation)
        static func file(_ url: URL) -> Source { Source(kind: .file, path: url.path) }

        /// Where jetvision.de publishes it.
        static let basestationURL = URL(string: "https://jetvision.de/resources/sqb_databases/basestation.zip")!

        var url: URL {
            switch kind {
            case .basestation:
                FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Travel/basestation.sqb")
            case .file: URL(fileURLWithPath: ((path ?? "") as NSString).expandingTildeInPath)
            }
        }

        var label: String {
            switch kind {
            case .basestation: "BaseStation (jetvision.de)"
            case .file: url.lastPathComponent
            }
        }

        /// Whether Travel can refresh it.
        var refreshable: Bool { kind == .basestation || !(refresh ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// The sources in order, each opened.
    let parts: [AircraftTable]

    /// CSV tables must be read first with `AircraftTable.readTable`, off the
    /// main thread, and passed in by source.
    init(sources: [Source], tables: [UUID: [String: Record]] = [:]) {
        parts = sources.map { AircraftTable(source: $0, table: tables[$0.id]) }
    }

    func part(_ source: Source) -> AircraftTable? { parts.first { $0.source.id == source.id } }

    func lookup(_ icao24: String) -> Record? {
        var record = Record()
        for part in parts {
            guard let found = part.lookup(icao24) else { continue }
            record.registration = record.registration ?? found.registration
            record.typecode = record.typecode ?? found.typecode
            if record.registration != nil, record.typecode != nil { break }
        }
        return record
    }

    /// The ICAO address of a registration such as F-HEPK, if a source knows it.
    func address(ofRegistration registration: String) -> String? {
        for part in parts { if let found = part.address(ofRegistration: registration) { return found } }
        return nil
    }

    nonisolated static func isTable(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".csv") || name.hasSuffix(".csv.gz")
    }

    /// Downloads jetvision.de's database into Travel's cache. Blocking.
    nonisolated static func downloadBasestation() throws {
        let target = Source.basestation.url
        let folder = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try Data(contentsOf: Source.basestationURL)
        let zip = folder.appendingPathComponent("basestation.zip")
        try data.write(to: zip)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, folder.path], in: folder)
        try? FileManager.default.removeItem(at: zip)
        guard FileManager.default.fileExists(atPath: target.path) else {
            throw RefreshError("basestation.zip holds no basestation.sqb")
        }
    }

    /// Runs the source's command in its file's folder. Blocking.
    nonisolated static func runRefresh(_ source: Source) throws {
        guard let command = source.refresh, !command.isEmpty else { return }
        try run("/bin/zsh", ["-lc", command], in: source.url.deletingLastPathComponent())
    }

    struct RefreshError: LocalizedError {
        var message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    nonisolated private static func run(_ tool: String, _ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RefreshError(text.split(separator: "\n").last.map(String.init) ?? "\(tool) failed (\(process.terminationStatus))")
        }
    }
}

/// One source of the aircraft database: a BaseStation `.sqb` database or a
/// `.csv` or `.csv.gz` table with `icao24`, `registration` and `typecode`
/// columns.
@MainActor
final class AircraftTable {
    typealias Record = AircraftDatabase.Record
    typealias Source = AircraftDatabase.Source

    let source: Source
    /// Empty when the database is usable.
    private(set) var problem = ""

    private var table: [String: Record] = [:]
    private var connection: OpaquePointer?
    private var statement: OpaquePointer?

    /// Opens a SQLite database at once; a CSV table must be read first with
    /// `Self.readTable`, off the main thread, and passed in.
    init(source: Source, table: [String: Record]? = nil) {
        self.source = source
        let path = source.url.path
        guard FileManager.default.isReadableFile(atPath: path) else {
            problem = "\(source.label) not found"
            return
        }
        if let table {
            self.table = table
            count = table.count
            if table.isEmpty { problem = "No aircraft found in \(source.label)" }
        } else if sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil) != SQLITE_OK
            || sqlite3_prepare_v2(
                connection, "SELECT Registration, ICAOTypeCode FROM Aircraft WHERE ModeS = ?1", -1, &statement, nil
            ) != SQLITE_OK {
            problem = "Cannot read \(source.label)"
            statement = nil
        } else {
            var counting: OpaquePointer?
            if sqlite3_prepare_v2(connection, "SELECT count(*) FROM Aircraft", -1, &counting, nil) == SQLITE_OK,
               sqlite3_step(counting) == SQLITE_ROW {
                count = Int(sqlite3_column_int64(counting, 0))
            }
            sqlite3_finalize(counting)
        }
    }

    /// How many aircraft it knows, when it could be read.
    private(set) var count: Int?

    /// When its file last changed.
    var modified: Date? {
        try? source.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    deinit {
        sqlite3_finalize(byRegistration)
        sqlite3_finalize(statement)
        sqlite3_close(connection)
    }

    func lookup(_ icao24: String) -> Record? {
        if let known = table[icao24] { return known }
        guard let statement else { return nil }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_reset(statement)
        sqlite3_bind_text(statement, 1, icao24.uppercased(), -1, transient)
        var record = Record()
        if sqlite3_step(statement) == SQLITE_ROW {
            record.registration = Self.text(statement, 0)
            record.typecode = Self.text(statement, 1)?.uppercased()
        }
        // Remembered, found or not.
        table[icao24] = record
        return record
    }

    private var reverse: [String: String]?
    private var byRegistration: OpaquePointer?
    private var addresses: [String: String?] = [:]

    /// The ICAO address of a registration such as F-HEPK, if the database knows it.
    func address(ofRegistration registration: String) -> String? {
        let key = registration.uppercased().replacingOccurrences(of: "-", with: "")
        if let known = addresses[key] { return known }
        var found: String?
        if let connection {
            if byRegistration == nil {
                sqlite3_prepare_v2(
                    connection, "SELECT ModeS FROM Aircraft WHERE replace(upper(Registration), '-', '') = ?1 LIMIT 1",
                    -1, &byRegistration, nil
                )
            }
            if let byRegistration {
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                sqlite3_reset(byRegistration)
                sqlite3_bind_text(byRegistration, 1, key, -1, transient)
                if sqlite3_step(byRegistration) == SQLITE_ROW {
                    found = Self.text(byRegistration, 0)?.lowercased()
                }
            }
        } else {
            if reverse == nil {
                var map: [String: String] = [:]
                for (icao, record) in table {
                    if let r = record.registration { map[r.uppercased().replacingOccurrences(of: "-", with: "")] = icao }
                }
                reverse = map
            }
            found = reverse?[key]
        }
        addresses[key] = found
        return found
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let bytes = sqlite3_column_text(statement, column) else { return nil }
        let value = String(cString: bytes).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// Reads a CSV table, gzip-compressed or not. Blocking.
    nonisolated static func readTable(_ url: URL) -> [String: Record] {
        guard let file = gzopen(url.path, "rb") else { return [:] }
        defer { gzclose(file) }
        var buffer = [CChar](repeating: 0, count: 1 << 16)
        func nextLine() -> String? {
            guard gzgets(file, &buffer, Int32(buffer.count)) != nil else { return nil }
            return String(cString: buffer).trimmingCharacters(in: .newlines)
        }

        guard let header = nextLine()?.lowercased().split(separator: ",", omittingEmptySubsequences: false),
              let icao = header.firstIndex(of: "icao24")
        else { return [:] }
        let registration = header.firstIndex(of: "registration")
        let typecode = header.firstIndex(of: "typecode")
        // Later columns may contain quoted commas; only the leading ones are read.
        let needed = max(icao, registration ?? 0, typecode ?? 0)

        var table: [String: Record] = [:]
        while let line = nextLine() {
            let fields = line.split(separator: ",", maxSplits: needed + 1, omittingEmptySubsequences: false)
            guard fields.count > needed else { continue }
            func field(_ index: Int?) -> String? {
                guard let index else { return nil }
                let value = fields[index].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                return value.isEmpty ? nil : value
            }
            guard let id = field(icao)?.lowercased() else { continue }
            let record = Record(registration: field(registration), typecode: field(typecode)?.uppercased())
            if record.registration != nil || record.typecode != nil { table[id] = record }
        }
        return table
    }
}
