import CDuckDB
import Foundation

/// The trajectories of past trips, simplified, in a DuckDB file
/// (`~/Library/Caches/travel/traces.duckdb`): one row per trip in `trips`,
/// with the file it was read from (its path under the data folder) and the
/// key of what it was read from (the files with their size and modification
/// time, and the criteria), and its points in `points`. Read again when
/// that key or the simplification changes. Without DuckDB (another Travel has
/// the file open), nothing is kept.
final class TraceStore: @unchecked Sendable {
    static let shared = TraceStore(url: url)

    struct Trace: Sendable {
        var points: [LatLon]
        /// Feet; nil where unknown.
        var altitudes: [Double?]
        /// From a surface position (BDS 0,6): taxiing, kept as received.
        var ground: [Bool]
        /// Seconds since 1970.
        var times: [Double]
        /// Runways, go-arounds, holdings.
        var events: [FlightEvent] = []

        init(points: [LatLon] = [], altitudes: [Double?] = [], ground: [Bool]? = nil, times: [Double]? = nil,
             events: [FlightEvent] = []) {
            self.points = points
            self.altitudes = altitudes
            self.ground = ground ?? Array(repeating: false, count: points.count)
            self.times = times ?? Array(repeating: 0, count: points.count)
            self.events = events
        }
    }

    static let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("travel/traces.duckdb")

    private let lock = NSLock()
    private var database: duckdb_database?
    private var connection: duckdb_connection?

    /// A store in this file (tests: a temporary one).
    init(url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var database: duckdb_database?
        guard duckdb_open(url.path, &database) == DuckDBSuccess else { return }
        var connection: duckdb_connection?
        guard duckdb_connect(database, &connection) == DuckDBSuccess else {
            duckdb_close(&database)
            return
        }
        self.database = database
        self.connection = connection
        execute("""
            CREATE TABLE IF NOT EXISTS trips (
                trip VARCHAR PRIMARY KEY,
                file VARCHAR,      -- what the trajectory was read from, under the data folder
                files VARCHAR,     -- the key: files (path, size, mtime) and criteria, one per line
                version INTEGER,   -- of the simplification
                points INTEGER,
                read_at TIMESTAMP DEFAULT current_timestamp
            )
            """)
        execute("""
            CREATE TABLE IF NOT EXISTS points (
                trip VARCHAR,
                seq INTEGER,
                latitude DOUBLE,
                longitude DOUBLE,
                altitude DOUBLE,   -- feet
                ground BOOLEAN     -- a surface position (BDS 0,6), not simplified
            )
            """)
        execute("ALTER TABLE points ADD COLUMN IF NOT EXISTS ground BOOLEAN")
        execute("ALTER TABLE points ADD COLUMN IF NOT EXISTS t DOUBLE")
        execute("""
            CREATE TABLE IF NOT EXISTS events (
                trip VARCHAR,
                kind VARCHAR,      -- takeoff, landing, go_around, holding
                airport VARCHAR,   -- ICAO
                runway VARCHAR,
                t_start DOUBLE,    -- seconds since 1970; takeoff: wheels off, landing: over the threshold (t_end)
                t_end DOUBLE,
                latitude DOUBLE,   -- the threshold, or the middle of a holding
                longitude DOUBLE,
                value DOUBLE       -- go-around: lowest altitude (ft); holding: turns
            )
            """)
    }

    deinit {
        duckdb_disconnect(&connection)
        duckdb_close(&database)
    }

    @discardableResult
    private func execute(_ sql: String) -> Bool {
        var result = duckdb_result()
        defer { duckdb_destroy_result(&result) }
        return duckdb_query(connection, sql, &result) == DuckDBSuccess
    }

    /// The trip's trajectory if kept for these files and this version:
    /// `.some(nil)` when it was found to have none.
    func trace(trip: String, files: String, version: Int) -> Trace?? {
        lock.withLock {
            guard connection != nil else { return nil }
            var statement: duckdb_prepared_statement?
            defer { duckdb_destroy_prepare(&statement) }
            guard duckdb_prepare(connection, "SELECT points FROM trips WHERE trip = $1 AND files = $2 AND version = $3", &statement) == DuckDBSuccess
            else { return nil }
            duckdb_bind_varchar(statement, 1, trip)
            duckdb_bind_varchar(statement, 2, files)
            duckdb_bind_int32(statement, 3, Int32(version))
            var result = duckdb_result()
            defer { duckdb_destroy_result(&result) }
            guard duckdb_execute_prepared(statement, &result) == DuckDBSuccess, duckdb_row_count(&result) == 1 else { return nil }
            if duckdb_value_int64(&result, 0, 0) == 0 { return .some(nil) }

            var points: duckdb_prepared_statement?
            defer { duckdb_destroy_prepare(&points) }
            guard duckdb_prepare(connection, "SELECT latitude, longitude, altitude, coalesce(ground, false), coalesce(t, 0) FROM points WHERE trip = $1 ORDER BY seq", &points) == DuckDBSuccess
            else { return nil }
            duckdb_bind_varchar(points, 1, trip)
            var rows = duckdb_result()
            defer { duckdb_destroy_result(&rows) }
            guard duckdb_execute_prepared(points, &rows) == DuckDBSuccess else { return nil }
            let count = duckdb_row_count(&rows)
            var trace = Trace()
            trace.points.reserveCapacity(Int(count))
            for row in 0..<count {
                trace.points.append(LatLon(latitude: duckdb_value_double(&rows, 0, row), longitude: duckdb_value_double(&rows, 1, row)))
                trace.altitudes.append(duckdb_value_is_null(&rows, 2, row) ? nil : duckdb_value_double(&rows, 2, row))
                trace.ground.append(duckdb_value_boolean(&rows, 3, row))
                trace.times.append(duckdb_value_double(&rows, 4, row))
            }
            trace.events = events(trip: trip)
            return .some(trace)
        }
    }

    /// The trip's events (lock held).
    private func events(trip: String) -> [FlightEvent] {
        var statement: duckdb_prepared_statement?
        defer { duckdb_destroy_prepare(&statement) }
        guard duckdb_prepare(connection, """
            SELECT kind, airport, runway, t_start, t_end, latitude, longitude, value
            FROM events WHERE trip = $1 ORDER BY t_start
            """, &statement) == DuckDBSuccess else { return [] }
        duckdb_bind_varchar(statement, 1, trip)
        var rows = duckdb_result()
        defer { duckdb_destroy_result(&rows) }
        guard duckdb_execute_prepared(statement, &rows) == DuckDBSuccess else { return [] }
        func text(_ column: idx_t, _ row: idx_t) -> String? {
            guard !duckdb_value_is_null(&rows, column, row), let value = duckdb_value_varchar(&rows, column, row) else { return nil }
            defer { duckdb_free(value) }
            return String(cString: value)
        }
        return (0..<duckdb_row_count(&rows)).compactMap { row in
            guard let kind = text(0, row).flatMap(FlightEvent.Kind.init(rawValue:)) else { return nil }
            return FlightEvent(kind: kind, airport: text(1, row), runway: text(2, row),
                               start: duckdb_value_double(&rows, 3, row), end: duckdb_value_double(&rows, 4, row),
                               position: LatLon(latitude: duckdb_value_double(&rows, 5, row), longitude: duckdb_value_double(&rows, 6, row)),
                               value: duckdb_value_is_null(&rows, 7, row) ? nil : duckdb_value_double(&rows, 7, row))
        }
    }

    /// Keeps the trip's trajectory (nil: it has none), in place of any older.
    func store(trip: String, file: String?, files: String, version: Int, trace: Trace?) {
        lock.withLock {
            guard connection != nil else { return }
            execute("BEGIN TRANSACTION")
            for table in ["trips", "points", "events"] {
                var statement: duckdb_prepared_statement?
                if duckdb_prepare(connection, "DELETE FROM \(table) WHERE trip = $1", &statement) == DuckDBSuccess {
                    duckdb_bind_varchar(statement, 1, trip)
                    var result = duckdb_result()
                    duckdb_execute_prepared(statement, &result)
                    duckdb_destroy_result(&result)
                }
                duckdb_destroy_prepare(&statement)
            }
            var appender: duckdb_appender?
            if duckdb_appender_create(connection, nil, "trips", &appender) == DuckDBSuccess {
                duckdb_append_varchar(appender, trip)
                if let file { duckdb_append_varchar(appender, file) } else { duckdb_append_null(appender) }
                duckdb_append_varchar(appender, files)
                duckdb_append_int32(appender, Int32(version))
                duckdb_append_int32(appender, Int32(trace?.points.count ?? 0))
                duckdb_append_timestamp(appender, duckdb_timestamp(micros: Int64(Date().timeIntervalSince1970 * 1_000_000)))
                duckdb_appender_end_row(appender)
            }
            duckdb_appender_destroy(&appender)
            if let trace, duckdb_appender_create(connection, nil, "points", &appender) == DuckDBSuccess {
                for (n, point) in trace.points.enumerated() {
                    duckdb_append_varchar(appender, trip)
                    duckdb_append_int32(appender, Int32(n))
                    duckdb_append_double(appender, point.latitude)
                    duckdb_append_double(appender, point.longitude)
                    if let altitude = trace.altitudes[n] { duckdb_append_double(appender, altitude) } else { duckdb_append_null(appender) }
                    duckdb_append_bool(appender, trace.ground[n])
                    duckdb_append_double(appender, trace.times[n])
                    duckdb_appender_end_row(appender)
                }
                duckdb_appender_destroy(&appender)
            }
            if let trace, !trace.events.isEmpty, duckdb_appender_create(connection, nil, "events", &appender) == DuckDBSuccess {
                for event in trace.events {
                    duckdb_append_varchar(appender, trip)
                    duckdb_append_varchar(appender, event.kind.rawValue)
                    if let airport = event.airport { duckdb_append_varchar(appender, airport) } else { duckdb_append_null(appender) }
                    if let runway = event.runway { duckdb_append_varchar(appender, runway) } else { duckdb_append_null(appender) }
                    duckdb_append_double(appender, event.start)
                    duckdb_append_double(appender, event.end)
                    duckdb_append_double(appender, event.position.latitude)
                    duckdb_append_double(appender, event.position.longitude)
                    if let value = event.value { duckdb_append_double(appender, value) } else { duckdb_append_null(appender) }
                    duckdb_appender_end_row(appender)
                }
                duckdb_appender_destroy(&appender)
            }
            execute("COMMIT")
        }
    }
}
