import Foundation
import Testing
@testable import Travel

/// jet1090's Parquet output (a folder of files) and tangram's Delta tables.
@Suite struct ParquetTests {
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TravelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Rows of jet1090's schema: positions of `icao24` from `start` (seconds).
    private static func jet1090(_ duck: Parquet.Connection, _ url: URL, icao24: String, start: Int) throws {
        try duck.execute("""
            COPY (
                SELECT make_timestamptz(\(start)::BIGINT * 1000000 + i * 1000000) AS timestamp,
                       from_hex('8d4ca7b5') AS frame, '\(icao24)' AS icao24, 17::TINYINT AS df, '05' AS bds,
                       NULL::VARCHAR AS callsign, '7471' AS squawk, (10000 + i)::INTEGER AS altitude,
                       43.0 + i * 0.01 AS latitude, 1.36 AS longitude,
                       NULL::DOUBLE AS groundspeed, NULL::DOUBLE AS track, NULL::SMALLINT AS ias, NULL::DOUBLE AS mach,
                       [{'rssi': -20.5::FLOAT, 'serial': 15062563530181522537::DECIMAL(20,0)}] AS metadata
                FROM range(10) t(i)
                UNION ALL
                -- An ambiguous Comm-B reply: its fields kept apart.
                SELECT make_timestamptz(\(start)::BIGINT * 1000000 + 500000), NULL, '\(icao24)', 20::TINYINT, '50,60',
                       NULL, NULL, 10000, NULL, NULL, 250.0, 90.0, 251::SMALLINT, 0.45, NULL
            ) TO '\(url.path)' (FORMAT parquet)
            """)
    }

    @Test func jet1090Folder() throws {
        let root = try Self.folder()
        let day = root.appendingPathComponent("date=2026-12-29")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let duck = try Parquet.Connection()
        try Self.jet1090(duck, day.appendingPathComponent("20261229T100000Z.parquet"), icao24: "4ca7b5", start: 1_798_538_400)
        try Self.jet1090(duck, day.appendingPathComponent("20261229T101000Z.parquet"), icao24: "4ca7b5", start: 1_798_539_000)
        // Being written: not read.
        try "not parquet yet".write(to: day.appendingPathComponent("20261229T102000Z.parquet.part"), atomically: true, encoding: .utf8)

        #expect(RecordingLoader.isSupported(root))
        let series = try RecordingLoader.load([root]) { _ in }
        let aircraft = try #require(series.first { $0.id == "4ca7b5" })
        #expect(aircraft.positions.count == 20)
        #expect(aircraft.info.squawk == "7471")
        #expect(aircraft.info.rssi == -20.5)
        #expect(aircraft.positions.first?.t == 1_798_538_400)
    }

    @Test func singleFile() throws {
        let url = try Self.folder().appendingPathComponent("one.parquet")
        try Self.jet1090(try Parquet.Connection(), url, icao24: "39de43", start: 1_798_538_400)
        let series = try RecordingLoader.load([url]) { _ in }
        #expect(series.first { $0.id == "39de43" }?.positions.count == 10)
    }

    /// The messages of a Parquet file written from `select`.
    private static func messages(_ select: String) throws -> [NSDictionary] {
        let url = try folder().appendingPathComponent("rows.parquet")
        try Parquet.Connection().execute("COPY (\(select)) TO '\(url.path)' (FORMAT parquet)")
        var messages: [NSDictionary] = []
        try Parquet.read(url, consume: { messages += $0.messages() }, report: { _ in })
        return messages
    }

    @Test func ambiguousCommBIsSplitIntoRegisters() throws {
        let message = try #require(try Self.messages("""
            SELECT 1.5 AS timestamp, 20::TINYINT AS df, '50,60' AS bds, 251::SMALLINT AS ias,
                   250.0 AS groundspeed, 0.45 AS mach, 10000 AS altitude
            """).first)
        #expect(message["df"] as? String == "20")
        #expect(message["IAS"] == nil)
        #expect(message["altitude"] as? Double == 10000)
        #expect((message["bds60"] as? NSDictionary)?["IAS"] as? Double == 251)
        #expect((message["bds50"] as? NSDictionary)?["groundspeed"] as? Double == 250)
        #expect(message["bds40"] == nil)
    }

    @Test func relayedDF18IsNotAVehicle() throws {
        let tisb = try Self.messages("""
            SELECT * FROM (VALUES (1.0, 18::TINYINT, from_hex('9540')), (2.0, 18::TINYINT, from_hex('9040')),
                                  (3.0, 17::TINYINT, from_hex('8d40'))) t(timestamp, df, frame)
            """).map { $0["tisb"] as? String }
        #expect(tisb == ["TISB_CF5", "ADSB_ES_NT", nil])
    }

    /// tangram's table: squawk an integer (octal digits read as hex),
    /// timestamps without time zone; a file removed by a later commit.
    @Test func deltaTable() throws {
        let table = try Self.folder()
        let log = table.appendingPathComponent("_delta_log")
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: table.appendingPathComponent("date=2026-12-29"), withIntermediateDirectories: true)
        let duck = try Parquet.Connection()
        for (name, icao24) in [("part-a.parquet", "aaaaaa"), ("part-b.parquet", "bbbbbb")] {
            try duck.execute("""
                COPY (
                    SELECT make_timestamp(1798538400000000 + i * 1000000) AS timestamp, '\(icao24)' AS icao24,
                           DATE '2026-12-29' AS date, 17::TINYINT AS df, '05' AS bds, 29809::SMALLINT AS squawk,
                           43.0 + i * 0.01 AS latitude, 1.36 AS longitude, 10000 AS altitude
                    FROM range(5) t(i)
                ) TO '\(table.appendingPathComponent("date=2026-12-29/\(name)").path)' (FORMAT parquet)
                """)
        }
        try """
            {"protocol":{"minReaderVersion":1,"minWriterVersion":2}}
            {"add":{"path":"date%3D2026-12-29/part-a.parquet","size":1,"modificationTime":0,"dataChange":true}}
            {"add":{"path":"date%3D2026-12-29/part-b.parquet","size":1,"modificationTime":0,"dataChange":true}}
            """.write(to: log.appendingPathComponent(String(format: "%020d.json", 0)), atomically: true, encoding: .utf8)
        try """
            {"remove":{"path":"date%3D2026-12-29/part-b.parquet","deletionTimestamp":0,"dataChange":true}}
            """.write(to: log.appendingPathComponent(String(format: "%020d.json", 1)), atomically: true, encoding: .utf8)

        #expect(RecordingLoader.isSupported(table))
        let series = try RecordingLoader.load([table]) { _ in }
        #expect(series.map(\.id) == ["aaaaaa"])
        #expect(series[0].info.squawk == "7471")
        #expect(series[0].positions.first?.t == 1_798_538_400)
    }
}
