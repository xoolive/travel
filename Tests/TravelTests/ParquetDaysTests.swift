import Foundation
import Testing
@testable import Travel

struct ParquetDaysTests {
    @Test func fileStart() {
        #expect(ParquetDays.start(of: URL(fileURLWithPath: "/x/date=2026-12-31/20261231T101000Z.parquet")) == 1_798_711_800.0)
        #expect(ParquetDays.start(of: URL(fileURLWithPath: "/x/20261231T101000Z-travel1.parquet")) == 1_798_711_800.0)
        #expect(ParquetDays.start(of: URL(fileURLWithPath: "/x/part-0.parquet")) == nil)
    }

    @Test func daysAndWindow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("parquet-days-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for (day, names) in [("2026-12-30", ["20261230T235000Z"]), ("2026-12-31", ["20261231T000000Z", "20261231T001000Z", "20261231T002000Z"])] {
            let folder = root.appendingPathComponent("date=\(day)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in names { try Data([1, 2, 3]).write(to: folder.appendingPathComponent(name + ".parquet")) }
            // Being written: not listed.
            try Data().write(to: folder.appendingPathComponent("20261231T003000Z.parquet.part"))
        }
        let days = ParquetDays.scan(root)
        #expect(days.map(\.id) == ["2026-12-31", "2026-12-30"])
        #expect(days[0].files.count == 3 && days[0].bytes == 9)
        // 23:55 to 00:15: the file running at 23:55 and those starting after.
        let midnight = 1_798_675_200.0
        let files = ParquetDays.files(from: midnight - 300, to: midnight + 900, in: days).map { $0.deletingPathExtension().lastPathComponent }
        #expect(Set(files) == ["20261230T235000Z", "20261231T000000Z", "20261231T001000Z"])
    }
}
