import CDuckDB
import Foundation

/// Reads ADS-B messages kept in Parquet, through DuckDB: a file, a folder
/// of files (jet1090's `--output-parquet`: `date=2026-12-29/….parquet`, one
/// every 10 minutes), or a Delta Lake table (tangram_history: the files
/// its `_delta_log` keeps). Columns read in batches of rows, each turned
/// into the messages jet1090 would have written on other cores.
enum Parquet {
    enum ReadError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case let .failed(message): message
            }
        }
    }

    /// A `.parquet` file, or a folder holding some (or a Delta table).
    static func isSupported(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "parquet" { return true }
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &folder), folder.boolValue else { return false }
        return isDelta(url) || !files(in: url).isEmpty
    }

    static func isDelta(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent("_delta_log").path)
    }

    /// The Parquet files under a folder, in name order (time order for
    /// jet1090); not those being written (`.parquet.part`).
    static func files(in folder: URL) -> [URL] {
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles]) else { return [] }
        return walk.compactMap { $0 as? URL }
            .filter { $0.pathExtension.lowercased() == "parquet" }
            .sorted { $0.path < $1.path }
    }

    /// The files of a Delta table now: those added and not removed since,
    /// from the last checkpoint and the commits after it.
    static func deltaFiles(_ table: URL, query: (String) throws -> [String]) throws -> [URL] {
        let log = table.appendingPathComponent("_delta_log")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: log.path)) ?? []
        var active: [String] = []
        var since = -1
        if let data = try? Data(contentsOf: log.appendingPathComponent("_last_checkpoint")),
           let last = try? JSONSerialization.jsonObject(with: data) as? NSDictionary,
           let version = (last["version"] as? NSNumber)?.intValue {
            let prefix = String(format: "%020d.checkpoint", version)
            let parts = names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".parquet") }.sorted()
            if !parts.isEmpty {
                let list = parts.map { "'\(sql(log.appendingPathComponent($0).path))'" }.joined(separator: ", ")
                active = try query("SELECT add.path FROM read_parquet([\(list)]) WHERE add IS NOT NULL")
                since = version
            }
        }
        var kept = Set(active)
        var order = active
        let commits = names.filter { $0.hasSuffix(".json") && Int($0.dropLast(5)) != nil }
            .compactMap { name in Int(name.dropLast(5)).map { ($0, name) } }
            .filter { $0.0 > since }
            .sorted { $0.0 < $1.0 }
        for (_, name) in commits {
            guard let text = try? String(contentsOf: log.appendingPathComponent(name), encoding: .utf8) else {
                throw ReadError.failed("Cannot read the Delta log \(name).")
            }
            for line in text.split(separator: "\n") {
                guard let action = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? NSDictionary else { continue }
                if let path = (action["add"] as? NSDictionary)?["path"] as? String, !kept.contains(path) {
                    kept.insert(path)
                    order.append(path)
                }
                if let path = (action["remove"] as? NSDictionary)?["path"] as? String { kept.remove(path) }
            }
        }
        return order.filter(kept.contains).map { path in
            // Relative paths are percent-encoded (`date=2026-12-29/part-….parquet`).
            if let absolute = URL(string: path), absolute.scheme == "file" { return absolute }
            return table.appendingPathComponent(path.removingPercentEncoding ?? path)
        }
    }

    /// Blocking: every message, in batches given to `consume` in order.
    /// `filter`: an SQL condition on the rows kept (nil: all); `light`:
    /// only `lightColumns`; `parallel`: the rows computed on every core
    /// before they are streamed (DuckDB streams from one).
    static func read(_ url: URL, filter: String? = nil, light: Bool = false, parallel: Bool = false,
                     consume: (Batch) -> Void, report: (Double) -> Void) throws {
        let duck = try Connection()
        var folder: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &folder)
        let files: [URL]
        if !folder.boolValue {
            files = [url]
        } else if isDelta(url) {
            files = try deltaFiles(url, query: duck.strings)
        } else {
            files = self.files(in: url)
        }
        guard !files.isEmpty else { throw RecordingLoader.LoadError.empty }
        // A file at a time: the progress, and files of other schemas
        // (tangram's, jet1090's) side by side.
        for (n, file) in files.enumerated() {
            try Task.checkCancellation()
            let one = "read_parquet('\(sql(file.path))')"
            let columns = try duck.columns(of: one)
            let query = "SELECT \(select(columns, light: light)) FROM \(one)" + (filter.map { " WHERE \($0)" } ?? "")
            if parallel {
                // Computed on every core first, then streamed out.
                try duck.execute("CREATE OR REPLACE TEMP TABLE rows AS \(query)")
                try duck.batches("SELECT * FROM rows", consume: consume)
            } else {
                try duck.batches(query, consume: consume)
            }
            report(Double(n + 1) / Double(files.count))
        }
    }

    /// The text columns of a batch, then the numbers (as `Batch` has them).
    static let texts = ["icao24", "bds", "callsign", "squawk", "frame", "tisb"]
    /// Numbers, with the key jet1090's JSON gives them.
    static let numbers: [(column: String, key: String)] = [
        ("timestamp", "timestamp"), ("df", "df"), ("rssi", "rssi"),
        ("altitude", "altitude"), ("latitude", "latitude"), ("longitude", "longitude"),
        ("vertical_rate", "vertical_rate"), ("nacp", "NACp"),
        ("groundspeed", "groundspeed"), ("track", "track"), ("roll", "roll"), ("tas", "TAS"),
        ("heading", "heading"), ("ias", "IAS"), ("mach", "Mach"),
        ("vrate_barometric", "vrate_barometric"), ("vrate_inertial", "vrate_inertial"),
        ("selected_altitude", "selected_altitude"), ("selected_altitude_fms", "selected_fms"),
    ]
    static let textIndex = Dictionary(uniqueKeysWithValues: texts.enumerated().map { ($0.element, $0.offset) })
    /// By the key in jet1090's JSON (and the column name).
    static let numberIndex: [String: Int] = {
        var index: [String: Int] = [:]
        for (n, (column, key)) in numbers.enumerated() {
            index[key] = n
            index[column] = index[column] ?? n
        }
        return index
    }()
    /// Columns that belong to a Comm-B register (apart when ambiguous).
    static let commBColumns = Set(registers.flatMap { $0.fields.map { numberIndex[$0.column]! } })

    /// One row, read as jet1090's message (`Builder.ingest(batch:)`).
    struct Row: AircraftMessage {
        let batch: Batch
        let row: Int
        /// The registers of an ambiguous Comm-B reply ("50,60"), else nil.
        private let ambiguous: String?

        init(batch: Batch, row: Int) {
            self.batch = batch
            self.row = row
            let bds = Parquet.textIndex["bds"]!
            // A String only for the few ambiguous replies.
            let comma = batch.ranges[bds][row].map { batch.text[bds][$0].contains(UInt8(ascii: ",")) } ?? false
            ambiguous = comma ? batch.text(bds, row) : nil
        }

        private func value(_ n: Int) -> Double? {
            let value = batch.number[n][row]
            return value.isNaN ? nil : value
        }

        func number(_ key: String) -> Double? {
            guard let n = Parquet.numberIndex[key], key != "timestamp", key != "df", key != "rssi" else { return nil }
            if ambiguous != nil, Parquet.commBColumns.contains(n) { return nil }
            return value(n)
        }

        func text(_ key: String) -> String? {
            guard let n = Parquet.textIndex[key], let value = batch.text(n, row) else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }

        struct Register: MessageFields {
            let row: Row
            let fields: [(column: String, key: String)]

            func number(_ key: String) -> Double? {
                guard let field = fields.first(where: { $0.key == key }), let n = Parquet.numberIndex[field.column] else { return nil }
                return row.value(n)
            }

            func text(_ key: String) -> String? { nil }
        }

        func register(_ key: String) -> Register? {
            guard let ambiguous, key.hasPrefix("bds"), let entry = Parquet.registers.first(where: { "bds" + $0.bds == key }),
                  ambiguous.contains(entry.bds) else { return nil }
            return Register(row: self, fields: entry.fields)
        }

        var hasRegisters: Bool { ambiguous != nil }
        var df: Int? { value(Parquet.numberIndex["df"]!).map { Int($0) } }
        var rssi: Double? { value(Parquet.numberIndex["rssi"]!) }
        var interrogator: String? { nil }
        var isExternal: Bool { false }

        var isSurface: Bool {
            guard let range = batch.ranges[Parquet.textIndex["bds"]!][row] else { return false }
            return batch.text[Parquet.textIndex["bds"]!][range].elementsEqual("06".utf8)
        }
    }

    /// The Comm-B registers' fields (columns), and their keys inside the
    /// register when the reply was ambiguous (`bds` "50,60").
    static let registers: [(bds: String, fields: [(column: String, key: String)])] = [
        ("40", [("selected_altitude", "selected_mcp"), ("selected_altitude_fms", "selected_fms")]),
        ("50", [("roll", "roll"), ("track", "track"), ("groundspeed", "groundspeed"), ("tas", "TAS")]),
        ("60", [("heading", "heading"), ("ias", "IAS"), ("mach", "Mach"),
                ("vrate_barometric", "vrate_barometric"), ("vrate_inertial", "vrate_inertial")]),
    ]

    /// The columns of a batch, from what the file has: texts, then numbers
    /// as doubles (NULL where the file has no such column).
    /// What the map needs: the rest NULL (the strongest reception, the
    /// frames and Comm-B registers, long to read).
    static let lightColumns: Set<String> = ["icao24", "callsign", "squawk", "tisb", "timestamp", "altitude",
                                            "latitude", "longitude", "groundspeed", "track", "vertical_rate", "df"]

    /// The rows the map needs: positions, callsigns, velocities.
    static let mapRows = "latitude IS NOT NULL OR callsign IS NOT NULL OR groundspeed IS NOT NULL"

    static func select(_ columns: [String: String], light: Bool = false) -> String {
        let columns = light ? columns.filter { lightColumns.contains($0.key) } : columns
        func has(_ name: String) -> Bool { columns[name] != nil }
        var items: [String] = []
        for name in texts {
            switch name {
            // Only all-call replies need it (the interrogator).
            case "frame": items.append(has("frame") ? "CASE WHEN df = 11 THEN lower(hex(frame)) END" : "NULL")
            // tangram: the transponder's octal digits in an integer, shown in hexadecimal.
            case "squawk": items.append(columns["squawk"].map { $0 == "VARCHAR" ? "squawk" : "printf('%04x', squawk)" } ?? "NULL")
            // DF18 sent by the target itself (CF 0, 1) or relayed (TIS-B,
            // ADS-R): from the frame in files without the column.
            case "tisb":
                let cf = "(('0x' || substr(hex(frame), 2, 1))::INTEGER & 7)"
                items.append(has("tisb") ? "tisb"
                    : has("frame") ? "CASE WHEN df = 18 THEN CASE WHEN \(cf) <= 1 THEN 'ADSB_ES_NT' ELSE 'TISB_CF' || \(cf) END END"
                    : "NULL")
            default: items.append(has(name) ? "\"\(name)\"::VARCHAR" : "NULL")
            }
        }
        for (name, _) in numbers {
            switch name {
            case "timestamp":
                items.append(columns["timestamp"].map { $0.hasPrefix("TIMESTAMP") ? "epoch_us(\"timestamp\") / 1e6" : "\"timestamp\"::DOUBLE" } ?? "NULL")
            // The strongest reception among receivers.
            case "rssi":
                let has = columns["metadata"]?.contains("rssi") ?? false
                items.append(has ? "list_max(list_transform(metadata, lambda m: m.rssi))::VARCHAR::DOUBLE" : "NULL")
            default: items.append(has(name) ? "\"\(name)\"::DOUBLE" : "NULL")
            }
        }
        return items.enumerated().map { "\($0.element) AS c\($0.offset)" }.joined(separator: ", ")
    }

    /// Rows copied out of DuckDB: turned into messages on another core.
    struct Batch: Sendable {
        var count = 0
        /// Per text column: the bytes of its values, one after the other,
        /// with each row's range (nil: NULL).
        var text: [[UInt8]] = Array(repeating: [], count: Parquet.texts.count)
        var ranges: [[Range<Int>?]] = Array(repeating: [], count: Parquet.texts.count)
        /// Per number column (NaN: NULL).
        var number: [[Double]] = Array(repeating: [], count: Parquet.numbers.count)

        func text(_ column: Int, _ row: Int) -> String? {
            guard let range = ranges[column][row] else { return nil }
            return String(decoding: text[column][range], as: UTF8.self)
        }

        /// The rows as jet1090's JSON messages.
        func messages() -> [NSDictionary] {
            let bds = Parquet.texts.firstIndex(of: "bds")!
            let numberIndex = Dictionary(uniqueKeysWithValues: Parquet.numbers.enumerated().map { ($0.element.column, $0.offset) })
            let commB = Set(Parquet.registers.flatMap { $0.fields.map(\.column) })
            return (0..<count).map { row in
                let message = NSMutableDictionary()
                for (n, key) in Parquet.texts.enumerated() {
                    if let value = text(n, row) { message[key] = value }
                }
                let registers = text(bds, row)
                let ambiguous = registers?.contains(",") ?? false
                for (n, (column, key)) in Parquet.numbers.enumerated() {
                    let value = number[n][row]
                    guard !value.isNaN, !(ambiguous && commB.contains(column)) else { continue }
                    switch column {
                    case "df": message["df"] = String(Int(value))
                    case "rssi": message["metadata"] = [["rssi": value]]
                    default: message[key] = value
                    }
                }
                if ambiguous, let registers {
                    for (code, fields) in Parquet.registers where registers.contains(code) {
                        let register = NSMutableDictionary()
                        for (column, key) in fields {
                            if let n = numberIndex[column], !number[n][row].isNaN { register[key] = number[n][row] }
                        }
                        message["bds\(code)"] = register
                    }
                }
                return message
            }
        }
    }

    /// A string inside single quotes.
    private static func sql(_ text: String) -> String { text.replacingOccurrences(of: "'", with: "''") }

    /// An in-memory DuckDB.
    final class Connection {
        private var database: duckdb_database?
        private var connection: duckdb_connection?

        init() throws {
            guard duckdb_open(nil, &database) == DuckDBSuccess, duckdb_connect(database, &connection) == DuckDBSuccess else {
                duckdb_close(&database)
                throw ReadError.failed("DuckDB could not start.")
            }
        }

        deinit {
            duckdb_disconnect(&connection)
            duckdb_close(&database)
        }

        /// Runs `sql`, giving each chunk of the result to `body`.
        private func run(_ sql: String, _ body: (duckdb_data_chunk) throws -> Void) throws {
            var result = duckdb_result()
            defer { duckdb_destroy_result(&result) }
            guard duckdb_query(connection, sql, &result) == DuckDBSuccess else {
                let message = duckdb_result_error(&result).map { String(cString: $0) } ?? "DuckDB failed."
                throw ReadError.failed(message)
            }
            while let next = duckdb_fetch_chunk(result) {
                var chunk: duckdb_data_chunk? = next
                defer { duckdb_destroy_data_chunk(&chunk) }
                try body(next)
            }
        }

        /// The first column of each row, as text (nil skipped).
        private func texts(_ chunk: duckdb_data_chunk, column: idx_t = 0, _ each: (UnsafeRawBufferPointer) -> Void) {
            let vector = duckdb_data_chunk_get_vector(chunk, column)
            let validity = duckdb_vector_get_validity(vector)
            guard let data = duckdb_vector_get_data(vector)?.assumingMemoryBound(to: duckdb_string_t.self) else { return }
            for row in 0..<duckdb_data_chunk_get_size(chunk) where validity == nil || duckdb_validity_row_is_valid(validity, row) {
                var string = data[Int(row)]
                let length = Int(duckdb_string_t_length(string))
                guard let bytes = duckdb_string_t_data(&string) else { continue }
                each(UnsafeRawBufferPointer(start: bytes, count: length))
            }
        }

        /// Runs a statement (tests: writing Parquet files).
        func execute(_ sql: String) throws { try run(sql) { _ in } }

        func strings(_ sql: String) throws -> [String] {
            var found: [String] = []
            try run(sql) { chunk in
                texts(chunk) { found.append(String(decoding: $0, as: UTF8.self)) }
            }
            return found
        }

        /// Column names and DuckDB types.
        func columns(of source: String) throws -> [String: String] {
            var names: [String] = [], types: [String] = []
            try run("SELECT column_name, column_type FROM (DESCRIBE SELECT * FROM \(source))") { chunk in
                texts(chunk, column: 0) { names.append(String(decoding: $0, as: UTF8.self)) }
                texts(chunk, column: 1) { types.append(String(decoding: $0, as: UTF8.self)) }
            }
            return Dictionary(zip(names, types), uniquingKeysWith: { a, _ in a })
        }

        /// The rows of `sql` (the columns of `select`), streamed, in
        /// batches of about 64 000 rows.
        func batches(_ sql: String, consume: (Batch) -> Void) throws {
            var prepared: duckdb_prepared_statement?
            defer { duckdb_destroy_prepare(&prepared) }
            guard duckdb_prepare(connection, sql, &prepared) == DuckDBSuccess else {
                throw ReadError.failed(duckdb_prepare_error(prepared).map { String(cString: $0) } ?? "DuckDB failed.")
            }
            var pending: duckdb_pending_result?
            defer { duckdb_destroy_pending(&pending) }
            var result = duckdb_result()
            defer { duckdb_destroy_result(&result) }
            guard duckdb_pending_prepared_streaming(prepared, &pending) == DuckDBSuccess,
                  duckdb_execute_pending(pending, &result) == DuckDBSuccess else {
                throw ReadError.failed(duckdb_pending_error(pending).map { String(cString: $0) } ?? "DuckDB failed.")
            }
            let texts = Parquet.texts.count
            var batch = Batch()
            while let next = duckdb_fetch_chunk(result) {
                var chunk: duckdb_data_chunk? = next
                defer { duckdb_destroy_data_chunk(&chunk) }
                try Task.checkCancellation()
                let rows = Int(duckdb_data_chunk_get_size(next))
                for column in 0..<texts {
                    let vector = duckdb_data_chunk_get_vector(next, idx_t(column))
                    let validity = duckdb_vector_get_validity(vector)
                    let data = duckdb_vector_get_data(vector)!.assumingMemoryBound(to: duckdb_string_t.self)
                    for row in 0..<rows {
                        guard validity == nil || duckdb_validity_row_is_valid(validity, idx_t(row)) else {
                            batch.ranges[column].append(nil)
                            continue
                        }
                        var string = data[row]
                        let length = Int(duckdb_string_t_length(string))
                        let start = batch.text[column].count
                        if let bytes = duckdb_string_t_data(&string) {
                            batch.text[column].append(contentsOf: UnsafeRawBufferPointer(start: bytes, count: length))
                        }
                        batch.ranges[column].append(start..<batch.text[column].count)
                    }
                }
                for n in 0..<Parquet.numbers.count {
                    let vector = duckdb_data_chunk_get_vector(next, idx_t(texts + n))
                    let validity = duckdb_vector_get_validity(vector)
                    let data = duckdb_vector_get_data(vector)!.assumingMemoryBound(to: Double.self)
                    for row in 0..<rows {
                        let valid = validity == nil || duckdb_validity_row_is_valid(validity, idx_t(row))
                        batch.number[n].append(valid ? data[row] : .nan)
                    }
                }
                batch.count += rows
                if batch.count >= 1 << 16 {
                    consume(batch)
                    batch = Batch()
                }
            }
            if batch.count > 0 { consume(batch) }
        }
    }
}
