import Foundation
import MapKit
import Testing
@testable import Travel

@Suite @MainActor struct HistoryHoverTests {
    private static let taxiway = [LatLon(latitude: 45, longitude: 2), LatLon(latitude: 45, longitude: 2.003)]
    private static let airportScale = pow(2.0, HistoryMapViewport.groundFromZoom + 1) * 256 / HistoryMapGeometry.world

    private func hit(_ geometry: HistoryMapGeometry, at scale: Double) -> HistoryHoverHit? {
        let viewport = HistoryMapViewport(zoomScale: scale, settings: geometry.settings)
        return geometry.hoverHit(at: midpoint(), zoomScale: scale, viewport: viewport, pixelReach: 6)
    }

    private func midpoint() -> CGPoint {
        let point = Bundling.mercator(LatLon(latitude: 45, longitude: 2.0015))
        return CGPoint(x: point.x * HistoryMapGeometry.world, y: point.y * HistoryMapGeometry.world)
    }

    @Test func taxiOnlyTripCanBeHoveredAtAirportZoom() async throws {
        let points = Self.taxiway
        let state = AppState(startServices: false, historyMapDefaults: nil, historyMapWorkers: .init(
            read: { _ in TraceStore.Trace(points: points, ground: [true, true]) },
            bundle: { Bundling.bundle($0, settings: $1) }))
        let trip = History.Entry(id: "taxi", date: 1_700_000_000, title: "AF12", fromFlighty: false, files: [])
        state.showHistoryMap([History.Year(year: 2023, entries: [trip])])
        await state.waitForHistoryMap()
        let map = try #require(state.historyMap)
        #expect(map.traces.isEmpty)
        #expect(map.circles.isEmpty)

        let geometry = HistoryMapGeometry.build(map)
        let hovered = try #require(hit(geometry, at: Self.airportScale))
        #expect(hovered.key.onGround)
        #expect(geometry.lines[hovered.key.line].id == "taxi")
        #expect(geometry.lines[hovered.key.line].title == "AF12")
        #expect(!hovered.chunks.isEmpty)
        #expect(hit(geometry, at: Self.airportScale / 4) == nil)
    }

    @Test func overlappingAirborneAndTaxiingPathsCountTheSameTripOnlyOnce() throws {
        let points = Self.taxiway
        let map = HistoryMap(trips: 1, circles: [],
                             traced: Bundling.Result(spacing: 10, seed: [], bundled: [], count: [], maxCount: 1),
                             traces: [points], ground: [.init(tripID: "both", points: points)],
                             lines: [.init(id: "both", title: "AF12", route: "TLS → CDG", date: "Yesterday")], airports: [])
        let geometry = HistoryMapGeometry.build(map)
        let ground = try #require(hit(geometry, at: Self.airportScale))
        #expect(ground.key.onGround)
        #expect(ground.others == 0)
        let air = try #require(hit(geometry, at: Self.airportScale / 4))
        #expect(!air.key.onGround)
        #expect(air.key.line == ground.key.line)
    }

    @Test func drawingKeepsTheOldStationsWhileSpacingIsRecomputed() throws {
        let trace = [2.0, 2.2, 2.4].map { LatLon(latitude: 45, longitude: $0) }
        let spacing = 10.0
        let seed = Bundling.resample(trace, spacing: spacing)
        try #require(seed.count > 2)
        var moved = seed
        moved[1].y += 0.001
        let result = Bundling.Result(spacing: spacing, seed: [seed], bundled: [moved],
                                     count: [[1, 3, 5, 5]], maxCount: 5)
        var map = HistoryMap(trips: 1, circles: [], traced: result, traces: [trace], airports: [])
        let original = HistoryMapGeometry.build(map)
        map.settings.bundling.spacing = 50
        let pending = HistoryMapGeometry.build(map)

        #expect(!original.streams[0].isEmpty)
        #expect(pending.streams[0].map(\.points) == original.streams[0].map(\.points))
        #expect(pending.streams[0].map(\.classes) == original.streams[0].map(\.classes))
    }

    @Test func zoomingBackOutReinstallsTheBundledOverlay() throws {
        let points = Self.taxiway
        let history = HistoryMap(trips: 1, circles: [],
                                 traced: Bundling.Result(spacing: 10, seed: [], bundled: [], count: [], maxCount: 1),
                                 traces: [points], ground: [.init(tripID: "both", points: points)],
                                 lines: [.init(id: "both", title: "AF12", route: "TLS → CDG", date: "Yesterday")], airports: [])
        let geometry = HistoryMapGeometry.build(history)
        let view = MKMapView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        let coordinator = GlobeView.Coordinator()
        let center = CLLocationCoordinate2D(latitude: 45, longitude: 2)
        func setSpan(_ degrees: Double) {
            view.setRegion(MKCoordinateRegion(center: center, span: MKCoordinateSpan(latitudeDelta: degrees, longitudeDelta: degrees)),
                           animated: false)
        }
        setSpan(60)
        // Seed the coordinator with the geometry, as after a finished background build.
        coordinator.historyMapOverlay = HistoryMapOverlay(geometry, viewport: HistoryMapViewport(zoomScale: 0, settings: geometry.settings))
        coordinator.redrawHistoryMap(on: view)
        let wide = try #require(coordinator.historyMapOverlay)
        #expect(wide.viewport.mixStep == 0)
        #expect(coordinator.historyGroundOverlays.isEmpty)

        setSpan(0.01)
        coordinator.refreshHistoryMapZoom(on: view)
        let close = try #require(coordinator.historyMapOverlay)
        #expect(close !== wide)
        #expect(close.viewport.mixStep == HistoryMapGeometry.mixes)
        #expect(!coordinator.historyGroundOverlays.isEmpty)

        setSpan(60)
        coordinator.refreshHistoryMapZoom(on: view)
        let returned = try #require(coordinator.historyMapOverlay)
        #expect(returned !== wide && returned !== close)
        #expect(returned.viewport.mixStep == 0)
        #expect(returned.geometry.id == wide.geometry.id)
        #expect(!returned.geometry.streams[0].isEmpty)
        #expect(coordinator.historyGroundOverlays.isEmpty)
    }
}
