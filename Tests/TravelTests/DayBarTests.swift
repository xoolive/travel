import Foundation
import Testing
@testable import Travel

/// The day's bar following the present: no jump at midnight.
@Suite struct DayBarTests {
    /// 2027-01-01 00:00 UTC.
    let midnight = 1_798_761_600.0

    @Test func liveRangeSlidesThroughMidnight() {
        // Received since 22:00 the day before; every second from 23:00 to 01:00.
        let first = midnight - 7200
        var previous = DayBar.liveRange(now: midnight - 3600, first: first)
        for now in stride(from: midnight - 3599, through: midnight + 3600, by: 1) {
            let range = DayBar.liveRange(now: now, first: first)
            // The present inside, an hour from the right end.
            #expect(range.contains(now))
            #expect(range.upperBound - now == 3600)
            // Both ends move by at most the second gone by.
            #expect(abs(range.lowerBound - previous.lowerBound) <= 1)
            #expect(abs(range.upperBound - previous.upperBound - 1) < 1e-9)
            previous = range
        }
    }

    @Test func liveRangeKeepsADayAtMost() {
        let range = DayBar.liveRange(now: midnight + 3 * 86_400, first: midnight)
        #expect(range.upperBound - range.lowerBound == 86_400 + 3600)
        // Nothing received yet: an hour either side of now.
        #expect(DayBar.liveRange(now: midnight, first: midnight) == (midnight - 3600)...(midnight + 3600))
    }

    @Test func midnightIsLabelledByItsDate() {
        #expect(DayBar.label(midnight) == "Jan 1")
        #expect(DayBar.label(midnight - 1800) == "23:30")
        #expect(DayBar.label(midnight + 900) == "00:15")
        #expect(DayBar.midnight(midnight + 86_399) == midnight)
    }

    /// The files of a time across midnight: the one begun before it.
    @Test func filesAcrossMidnight() {
        let root = URL(fileURLWithPath: "/tmp")
        let before = ParquetDays.Day(id: "2026-12-31", start: midnight - 86_400,
                                     files: [root.appendingPathComponent("20261231T235500Z.parquet")], bytes: 0)
        let after = ParquetDays.Day(id: "2027-01-01", start: midnight,
                                    files: [root.appendingPathComponent("20270101T000500Z.parquet")], bytes: 0)
        let files = ParquetDays.files(from: midnight, to: midnight + 1800, in: [after, before])
        #expect(Set(files.map(\.lastPathComponent)) == ["20261231T235500Z.parquet", "20270101T000500Z.parquet"])
    }
}
