import Foundation
import Testing
@testable import Travel

@Suite @MainActor struct HistoryMapTests {
    private static let trace = TraceStore.Trace(points: [
        LatLon(latitude: 45, longitude: 0), LatLon(latitude: 45, longitude: 2),
    ])

    private func trip(_ id: String) -> History.Entry {
        History.Entry(id: id, date: 1_700_000_000, title: id, fromFlighty: false, files: [])
    }

    @Test func radiusChangesDuringLoadUseLatestSettingsWithoutCancellingIt() async throws {
        let reading = Pause()
        let bundling = BundlingProbe()
        let trace = Self.trace
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { _ in await reading.hold(); return trace },
            bundle: { await bundling.bundle($0, settings: $1) }))
        defer { Task { await reading.release() } }

        state.showHistoryMap([trip("first")])
        let load = try #require(state.historyMapLoadTask)
        await reading.waitUntilHeld()
        state.historyMapSettings.bundling.radius = 55
        state.historyMapSettings.bundling.radius = 75

        #expect(!load.isCancelled)
        #expect(state.historyMapBundleTask == nil)
        #expect(state.historyMapStatus == "Reading trajectories · 0/1")
        await reading.release()
        await state.waitForHistoryMap()

        #expect(state.historyMap?.traces == [trace.points])
        #expect(state.historyMap?.traced != nil)
        #expect(state.historyMap?.settings.bundling.radius == 75)
        #expect(await bundling.radii == [75])
        #expect(state.historyMapLoadTask == nil)
        #expect(state.historyMapBundleTask == nil)
    }

    @Test func closingMapRejectsALateTraceAndProgress() async throws {
        let reading = Pause()
        let trace = Self.trace
        let bundling = BundlingProbe()
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { _ in await reading.hold(); return trace },
            bundle: { await bundling.bundle($0, settings: $1) }))
        defer { Task { await reading.release() } }

        state.showHistoryMap([trip("first")])
        let load = try #require(state.historyMapLoadTask)
        await reading.waitUntilHeld()
        state.closeHistoryMap()
        await reading.release()
        await load.value

        #expect(load.isCancelled)
        #expect(state.historyMap == nil)
        #expect(state.historyMapStatus == nil)
        #expect(state.historyMapParts.isEmpty)
        #expect(await bundling.radii.isEmpty)
    }

    @Test func drawingChangesDoNotInvalidateAnInFlightBundle() async throws {
        let bundling = Pause()
        let trace = Self.trace
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { _ in trace },
            bundle: { traces, settings in
                await bundling.hold()
                return Bundling.bundle(traces, settings: settings)
            }))
        defer { Task { await bundling.release() } }

        state.showHistoryMap([trip("first")])
        await state.historyMapLoadTask?.value
        let bundle = try #require(state.historyMapBundleTask)
        await bundling.waitUntilHeld()
        state.historyMapSettings.colorCap = 12
        await bundling.release()
        await bundle.value

        #expect(!bundle.isCancelled)
        #expect(state.historyMap?.settings.colorCap == 12)
        #expect(state.historyMap?.traced != nil)
        #expect(state.historyMapBundleTask == nil)
    }

    @Test func oldBundleCannotReplaceNewMap() async throws {
        let oldBundle = Pause()
        let original = Self.trace
        let replacement = TraceStore.Trace(points: [
            LatLon(latitude: 48, longitude: 2), LatLon(latitude: 48, longitude: 4),
        ])
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { $0.id == "first" ? original : replacement },
            bundle: { traces, settings in
                if traces == [original.points] { await oldBundle.hold() }
                return Bundling.bundle(traces, settings: settings)
            }))
        defer { Task { await oldBundle.release() } }

        state.showHistoryMap([trip("first")])
        await state.historyMapLoadTask?.value
        let stale = try #require(state.historyMapBundleTask)
        await oldBundle.waitUntilHeld()
        state.showHistoryMap([trip("replacement")])
        await state.waitForHistoryMap()
        let currentID = try #require(state.historyMap?.id)
        await oldBundle.release()
        await stale.value

        #expect(stale.isCancelled)
        #expect(state.historyMap?.id == currentID)
        #expect(state.historyMap?.lines.map(\.id) == ["replacement"])
        #expect(state.historyMap?.traces == [replacement.points])
    }

    @Test func activeMapRebundlesTheLatestSearchAndSurvivesAnEmptyResult() async throws {
        let first = Self.trace
        let second = TraceStore.Trace(points: [
            LatLon(latitude: 48, longitude: 2), LatLon(latitude: 48, longitude: 4),
        ])
        let bundling = BundlingProbe()
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { $0.id == "AF12" ? first : second },
            bundle: { await bundling.bundle($0, settings: $1) }))
        let entries = [trip("AF12"), trip("KLM34")]
        let years = [History.Year(year: 2023, entries: entries)]

        state.showHistoryMap(entries)
        await state.waitForHistoryMap()
        #expect(state.historyMap?.traced?.seed.count == 2)

        state.filterHistoryMap(years, query: "AF")
        let intermediate = try #require(state.historyMapLoadTask)
        state.filterHistoryMap(years, query: "KLM")
        await state.waitForHistoryMap()
        #expect(intermediate.isCancelled)
        #expect(state.historyMap?.lines.map(\.id) == ["KLM34"])
        #expect(state.historyMap?.traces == [second.points])
        #expect(state.historyMap?.traced?.seed.count == 1)

        state.filterHistoryMap(years, query: "no match")
        await state.waitForHistoryMap()
        #expect(state.historyMap?.trips == 0)
        #expect(state.historyMap?.traced == nil)
        #expect(state.historyMapStatus == "No matching trips")

        state.filterHistoryMap(years, query: "")
        await state.waitForHistoryMap()
        #expect(state.historyMap?.lines.map(\.id) == ["AF12", "KLM34"])
        #expect(state.historyMap?.traced?.seed.count == 2)
        #expect(await bundling.trailCounts == [2, 1, 2])
    }

    @Test func closingMapCancelsThePendingSearch() async throws {
        let trace = Self.trace
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { _ in trace },
            bundle: { Bundling.bundle($0, settings: $1) }))
        let entries = [trip("AF12")]
        state.showHistoryMap(entries)
        await state.waitForHistoryMap()
        state.filterHistoryMap([History.Year(year: 2023, entries: entries)], query: "AF")
        let pending = try #require(state.historyMapLoadTask)
        state.closeHistoryMap()
        await pending.value

        #expect(pending.isCancelled)
        #expect(state.historyMap == nil)
        #expect(state.historyMapStatus == nil)
    }

    private actor BundlingProbe {
        private(set) var radii: [Double] = []
        private(set) var trailCounts: [Int] = []

        func bundle(_ traces: [[LatLon]], settings: Bundling.Settings) -> Bundling.Result {
            radii.append(settings.radius)
            trailCounts.append(traces.count)
            return Bundling.bundle(traces, settings: settings)
        }
    }

    /// Put one worker at a known suspension point instead of racing a real file or GPU.
    private actor Pause {
        private var reached = false
        private var released = false
        private var worker: CheckedContinuation<Void, Never>?
        private var waiter: CheckedContinuation<Void, Never>?

        func hold() async {
            reached = true
            waiter?.resume()
            waiter = nil
            if !released { await withCheckedContinuation { worker = $0 } }
        }

        func waitUntilHeld() async {
            if !reached { await withCheckedContinuation { waiter = $0 } }
        }

        func release() {
            released = true
            worker?.resume()
            worker = nil
        }
    }
}
