import Foundation
import Testing
@testable import Travel

@Suite @MainActor struct HistoryMapTests {
    private static let trace = TraceStore.Trace(points: [
        LatLon(latitude: 45, longitude: 0), LatLon(latitude: 45, longitude: 2),
    ])

    private func trip(_ id: String, origin: String? = nil, destination: String? = nil) -> History.Entry {
        History.Entry(id: id, date: 1_700_000_000, title: id, origin: origin,
                      destination: destination, fromFlighty: false, files: [])
    }

    private func years(_ entries: [History.Entry]) -> [History.Year] {
        [History.Year(year: 2023, entries: entries)]
    }

    @Test func radiusChangesDuringLoadUseLatestSettingsWithoutCancellingIt() async throws {
        let reading = Pause()
        let bundling = BundlingProbe()
        let trace = Self.trace
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { _ in await reading.hold(); return trace },
            bundle: { await bundling.bundle($0, settings: $1) }))
        defer { Task { await reading.release() } }

        state.showHistoryMap(years([trip("first")]))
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

        state.showHistoryMap(years([trip("first")]))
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

        state.showHistoryMap(years([trip("first")]))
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

        state.showHistoryMap(years([trip("first")]))
        await state.historyMapLoadTask?.value
        let stale = try #require(state.historyMapBundleTask)
        await oldBundle.waitUntilHeld()
        state.showHistoryMap(years([trip("replacement")]))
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

        state.showHistoryMap(years(entries))
        await state.waitForHistoryMap()
        #expect(state.historyMap?.traced?.seed.count == 2)

        state.setHistoryQuery("AF")
        let intermediate = try #require(state.historyMapLoadTask)
        state.setHistoryQuery("KLM")
        await state.waitForHistoryMap()
        #expect(intermediate.isCancelled)
        #expect(state.historyMap?.lines.map(\.id) == ["KLM34"])
        #expect(state.historyMap?.traces == [second.points])
        #expect(state.historyMap?.traced?.seed.count == 1)

        state.setHistoryQuery("no match")
        await state.waitForHistoryMap()
        #expect(state.historyMap?.trips == 0)
        #expect(state.historyMap?.traced == nil)
        #expect(state.historyMapStatus == "No matching trips")

        state.setHistoryQuery("")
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
        state.showHistoryMap(years(entries))
        await state.waitForHistoryMap()
        state.setHistoryQuery("AF")
        let pending = try #require(state.historyMapLoadTask)
        state.closeHistoryMap()
        await pending.value

        #expect(pending.isCancelled)
        #expect(state.historyMap == nil)
        #expect(state.historyMapStatus == nil)
    }

    @Test func airportSearchAndMapSelectionStayInSync() async {
        let trace = Self.trace
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { _ in trace },
            bundle: { Bundling.bundle($0, settings: $1) }))
        let entries = [trip("AF12", origin: "XAAA", destination: "XBBB"),
                       trip("KLM34", origin: "XCCC", destination: "XBBB"),
                       trip("XAAA1", origin: "XCCC", destination: "XDDD")]
        state.showHistoryMap(years(entries))
        state.setHistoryQuery(" xaaa 2023 ")
        await state.waitForHistoryMap()
        #expect(state.selectedHistoryAirport == "XAAA")
        #expect(state.historyAirportFilter?.departures == true)
        #expect(state.historyMapEntries.map(\.id) == ["AF12"])
        #expect(state.historyMap?.traced?.seed.count == 1)

        state.selectHistoryAirport("XBBB")
        #expect(state.historyQuery == "XBBB 2023")
        #expect(state.selectedHistoryAirport == "XBBB")
        await state.waitForHistoryMap()
        #expect(state.historyMapEntries.map(\.id) == ["AF12", "KLM34"])
        #expect(state.historyMap?.traced?.seed.count == 2)

        state.closeHistoryAirport()
        await state.waitForHistoryMap()
        #expect(state.historyQuery == "2023")
        #expect(state.selectedHistoryAirport == nil)
        #expect(state.historyMap?.traced?.seed.count == 3)

        state.setHistoryQuery("XAA")
        await state.waitForHistoryMap()
        #expect(state.selectedHistoryAirport == nil)
        #expect(state.historyMapEntries.map(\.id) == ["AF12", "XAAA1"])
    }

    @Test func openingMapUsesTheAirportAlreadyInTheSearchField() async {
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { _ in nil }, bundle: { Bundling.bundle($0, settings: $1) }))
        state.setHistoryQuery("XAAA")
        #expect(state.historyMap == nil)
        state.showHistoryMap(years([trip("AF12", origin: "XAAA", destination: "XBBB")]))
        await state.waitForHistoryMap()
        #expect(state.selectedHistoryAirport == "XAAA")
        state.selectHistoryAirport("XAAA")
        await state.waitForHistoryMap()
        #expect(state.selectedHistoryAirport == nil)
        #expect(state.historyQuery.isEmpty)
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
