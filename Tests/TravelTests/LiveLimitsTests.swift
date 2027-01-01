import Foundation
import Testing
@testable import Travel

/// What live data the memory limits let go.
@MainActor
@Suite struct LiveLimitsTests {
    /// Two hours heard every second, a position every second, an altitude
    /// every second and an interrogation every 5 s.
    func dataset() -> (Dataset, Double) {
        let t0 = 1_798_761_600.0
        var item = Series(id: "abcdef", kind: .aircraft)
        for s in 0..<7200 {
            let t = t0 + Double(s)
            item.activity.append(t)
            item.positions.append(Position(t: t, latitude: 43 + Double(s) / 7200, longitude: 1))
            item.channels[Channel.altitude.rawValue].append(Sample(t: t, v: 30_000))
            if s % 5 == 0 { item.replies.append(InterrogatorReply(t: t, code: "II05")) }
        }
        let dataset = Dataset(name: "Live", isLive: true, database: nil)
        dataset.merge([item])
        return (dataset, t0)
    }

    @Test func detailsThinnedBeforeTheirLimit() throws {
        let (dataset, t0) = dataset()
        #expect(dataset.forget(before: nil, detailsBefore: t0 + 3600))
        let item = try #require(dataset.series.first)
        // Positions whole; a time heard and an altitude every 10 s the first hour.
        #expect(item.positions.count == 7200)
        #expect(item.activity.count == 360 + 3600)
        #expect(item.channels[Channel.altitude.rawValue].count == 360 + 3600)
        #expect(item.replies.count == 720)
        #expect(item.replies.allSatisfy { $0.t >= t0 + 3600 })
        // Still shown in the thinned hour.
        #expect(dataset.entities(at: t0 + 1800).contains { $0.id == "abcdef" })
        // Again: nothing more goes.
        #expect(!dataset.forget(before: nil, detailsBefore: t0 + 3600))
    }

    @Test func everythingGoesBeforeItsLimit() throws {
        let (dataset, t0) = dataset()
        #expect(dataset.forget(before: t0 + 5400, detailsBefore: nil))
        let item = try #require(dataset.series.first)
        #expect(item.positions.count == 1800)
        #expect(dataset.start == t0 + 5400)
        #expect(dataset.entities(at: t0 + 6000).contains { $0.id == "abcdef" })
        // All of it: the aircraft too.
        #expect(dataset.forget(before: t0 + 7200, detailsBefore: nil))
        #expect(dataset.series.isEmpty)
    }

    /// What the memory limit counts goes down as data goes.
    @Test func estimateFollowsWhatIsKept() {
        let (dataset, t0) = dataset()
        let whole = dataset.estimatedBytes
        dataset.forget(before: nil, detailsBefore: t0 + 7200)
        let thinned = dataset.estimatedBytes
        dataset.forget(before: t0 + 3600, detailsBefore: nil)
        #expect(thinned < whole * 2 / 3)
        #expect(dataset.estimatedBytes < thinned * 2 / 3)
    }
}
