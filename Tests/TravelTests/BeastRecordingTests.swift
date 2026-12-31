import Foundation
import Testing
@testable import Travel

/// TRAVEL_RECORDED=<folder written by the hub (ffi test recorded_as_jet1090)>:
/// read back as jet1090's folders are.
struct BeastRecordingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRAVEL_RECORDED"] != nil))
    func hubFolderReadBack() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TRAVEL_RECORDED"]!)
        #expect(RecordingLoader.isSupported(root))
        let series = try RecordingLoader.load([root]) { _ in }
        #expect(series.contains { $0.id == "406b90" && $0.name == "EZY85MH" })
    }
}
