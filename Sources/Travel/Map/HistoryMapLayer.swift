import AppKit
import MapKit

/// What the history map draws, in map points, prepared off the main thread:
/// lines cut into short chunks with their bounds, so that a tile only looks
/// at what crosses it. Lines across the antimeridian are drawn on both
/// sides (a copy shifted by the world's width).
struct HistoryMapGeometry: Sendable {
    struct Chunk: Sendable {
        var points: [CGPoint]
        /// Colour class of each segment (streams).
        var classes: [UInt8]
        var bounds: CGRect
        /// Its trip in `HistoryMap.lines`.
        var line: Int32
    }

    /// Steps between the bundles (0) and the real trajectories (`mixes`).
    static let mixes = 8
    /// Colour classes of the streams.
    static let classes = 12
    /// Segments per chunk.
    static let chunk = 48

    var id: UUID
    var settings: HistoryMapSettings
    /// Streams by mix step.
    var streams: [[Chunk]] = []
    var circles: [Chunk] = []
    /// The taxiing, as received: by airport, each with its bounds.
    var ground: [(bounds: CGRect, chunks: [Chunk])] = []
    /// What the streams and great circles cover.
    var bounds = CGRect.null
    /// The trips of the lines, for hovering.
    var lines: [HistoryMap.Line] = []

    static var world: Double { MKMapSize.world.width }

    /// Blocking.
    static func build(_ map: HistoryMap) -> HistoryMapGeometry {
        var geometry = HistoryMapGeometry(id: map.id, settings: map.settings)
        geometry.circles = map.circles.enumerated().flatMap { c, circle in
            chunks(mapPoints(circle.map(Bundling.mercator)), classes: nil, line: map.traces.count + c)
        }
        geometry.lines = map.lines
        geometry.bounds = geometry.circles.reduce(CGRect.null) { $0.union($1.bounds) }
        // Group taxiing by the closest airport for drawing, but keep the flight on each chunk.
        let lineByTrip = Dictionary(map.lines.enumerated().map { ($0.element.id, $0.offset) },
                                    uniquingKeysWith: { first, _ in first })
        var taxi: [String: [Chunk]] = [:]
        for run in map.ground {
            guard let start = run.points.first, let line = lineByTrip[run.tripID] else { continue }
            let airport = map.airports.min { Geo.distance($0.position, start) < Geo.distance($1.position, start) }
            let key = airport.flatMap { Geo.distance($0.position, start) < 20_000 ? $0.code : nil }
                ?? String(format: "%.1f,%.1f", start.latitude, start.longitude)
            taxi[key, default: []] += chunks(mapPoints(run.points.map(Bundling.mercator)), classes: nil, line: line)
        }
        geometry.ground = taxi.values.map { chunks in
            (chunks.reduce(CGRect.null) { $0.union($1.bounds) }, chunks)
        }
        guard let result = map.traced else { return geometry }
        let top = log(Double(max(2, map.settings.colorCap)))
        func colorClass(_ count: Int) -> UInt8 {
            let t = min(1, log(Double(max(1, count))) / top)
            return UInt8((t * Double(classes - 1)).rounded())
        }
        // Always the simplified trajectories themselves, moved by the
        // bundling: its offset (bundled − resampled) interpolated along the
        // distance flown, shrinking to nothing as the zoom relaxes it. The
        // shape stays the same from one zoom to the next.
        // A new slider value may be waiting for its own bundle; use the stations in this result.
        let spacing = result.spacing * 1000
        var lines: [(points: [Bundling.Point], offsets: [Bundling.Point], classes: [UInt8], line: Int)] = []
        for (t, trace) in map.traces.enumerated() where trace.count >= 2 {
            let seed = t < result.seed.count ? result.seed[t] : []
            let bundled = t < result.bundled.count ? result.bundled[t] : []
            let counts = t < result.count.count ? result.count[t] : []
            var flown = 0.0
            var offsets: [Bundling.Point] = []
            var classes: [UInt8] = []
            // Stations every `spacing` metres, the last one at the end.
            let total = zip(trace, trace.dropFirst()).reduce(0) { $0 + Geo.distance($1.0, $1.1) }
            for n in trace.indices {
                if n > 0 { flown += Geo.distance(trace[n - 1], trace[n]) }
                var offset = Bundling.Point(x: 0, y: 0)
                if seed.count >= 2, seed.count == bundled.count {
                    let last = seed.count - 1
                    // The last station is at `total`, the others `spacing` apart.
                    let position = flown >= Double(last - 1) * spacing
                        ? Double(last - 1) + (flown - Double(last - 1) * spacing) / max(1, total - Double(last - 1) * spacing)
                        : flown / spacing
                    let j = max(0, min(last - 1, Int(position)))
                    let f = max(0, min(1, position - Double(j)))
                    let a = (bundled[j].x - seed[j].x, bundled[j].y - seed[j].y)
                    let b = (bundled[j + 1].x - seed[j + 1].x, bundled[j + 1].y - seed[j + 1].y)
                    offset = Bundling.Point(x: a.0 + (b.0 - a.0) * f, y: a.1 + (b.1 - a.1) * f)
                }
                offsets.append(offset)
                if n < trace.count - 1 {
                    let j = min(max(0, counts.count - 1), Int(flown / spacing))
                    classes.append(colorClass(counts.isEmpty ? 1 : counts[j]))
                }
            }
            lines.append((trace.map(Bundling.mercator), offsets, classes, t))
        }
        for step in 0...mixes {
            let remaining = 1 - Double(step) / Double(mixes)
            var level: [Chunk] = []
            for line in lines {
                let moved = zip(line.points, line.offsets).map { p, o in
                    Bundling.Point(x: p.x + o.x * remaining, y: p.y + o.y * remaining)
                }
                level += chunks(mapPoints(moved), classes: line.classes, line: line.line)
            }
            geometry.streams.append(level)
        }
        geometry.bounds = (geometry.streams.flatMap { $0 } + geometry.circles).reduce(CGRect.null) { $0.union($1.bounds) }
        return geometry
    }

    /// In map points, unwrapped across the antimeridian (x beyond the world).
    private static func mapPoints(_ points: [Bundling.Point]) -> [CGPoint] {
        var shift = 0.0
        var previous = points.first?.x ?? 0
        return points.map { p in
            let x = p.x + shift
            if x - previous > 0.5 { shift -= 1 } else if x - previous < -0.5 { shift += 1 }
            previous = p.x + shift
            return CGPoint(x: previous * world, y: p.y * world)
        }
    }

    private static func chunks(_ points: [CGPoint], classes: [UInt8]?, line: Int) -> [Chunk] {
        guard points.count >= 2 else { return [] }
        var result: [Chunk] = []
        var start = 0
        while start < points.count - 1 {
            let end = min(start + chunk, points.count - 1)
            let slice = Array(points[start...end])
            let colours = classes.map { Array($0[min(start, $0.count)..<min(end, $0.count)]) } ?? []
            var bounds = CGRect.null
            for p in slice { bounds = bounds.union(CGRect(origin: p, size: .zero)) }
            let piece = Chunk(points: slice, classes: colours, bounds: bounds, line: Int32(line))
            result.append(piece)
            // Across the antimeridian: also drawn on the other side.
            if bounds.maxX > world { result.append(shifted(piece, by: -world)) }
            if bounds.minX < 0 { result.append(shifted(piece, by: world)) }
            start = end
        }
        return result
    }

    private static func shifted(_ chunk: Chunk, by dx: Double) -> Chunk {
        Chunk(points: chunk.points.map { CGPoint(x: $0.x + dx, y: $0.y) }, classes: chunk.classes,
              bounds: chunk.bounds.offsetBy(dx: dx, dy: 0), line: chunk.line)
    }
}

/// A settled zoom of the map view, not the zoom of a MapKit rendering tile.
struct HistoryMapViewport: Equatable, Sendable {
    static let groundFromZoom = 14.0

    let mixStep: Int
    let showsGround: Bool
    /// Renew the overlay on zoom transitions even outside the mix range.
    let band: Int

    init(zoomScale: MKZoomScale, settings: HistoryMapSettings) {
        let level = zoomScale.isFinite && zoomScale > 0
            ? log2(Double(zoomScale)) + log2(HistoryMapGeometry.world / 256) : 0
        let relaxed = max(0, min(1, (level - settings.bundledUntilZoom) / max(0.1, settings.relaxOverZooms)))
        mixStep = Int((relaxed * Double(HistoryMapGeometry.mixes)).rounded())
        showsGround = level >= Self.groundFromZoom
        band = Int((2 * level).rounded(.down))
    }
}

/// The history's bundled streams and great circles. Replace the overlay
/// when the viewport changes, so MapKit cannot reuse tiles from another zoom.
final class HistoryMapOverlay: NSObject, MKOverlay, @unchecked Sendable {
    let geometry: HistoryMapGeometry
    let viewport: HistoryMapViewport
    /// The world: with only the bounds of the lines, MapKit loses the
    /// drawing when zooming out to the globe. Each tile looks only at the
    /// chunks crossing it.
    let boundingMapRect = MKMapRect.world
    init(_ geometry: HistoryMapGeometry, viewport: HistoryMapViewport) {
        self.geometry = geometry
        self.viewport = viewport
    }
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
}

/// The taxiing at one airport, above the airport's runways and taxiways;
/// drawn only very close to the ground (thousands of points each).
final class HistoryGroundOverlay: NSObject, MKOverlay, @unchecked Sendable {
    let chunks: [HistoryMapGeometry.Chunk]
    let boundingMapRect: MKMapRect
    init(_ chunks: [HistoryMapGeometry.Chunk], bounds: CGRect) {
        self.chunks = chunks
        boundingMapRect = MKMapRect(bounds.insetBy(dx: -200, dy: -200))
    }
    var coordinate: CLLocationCoordinate2D { MKMapPoint(x: boundingMapRect.midX, y: boundingMapRect.midY).coordinate }
}

final class HistoryGroundRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let overlay = overlay as? HistoryGroundOverlay else { return }
        let pixel = 1 / zoomScale
        let tile = CGRect(mapRect).insetBy(dx: -4 * pixel, dy: -4 * pixel)
        let taxi = CGMutablePath()
        for chunk in overlay.chunks where chunk.bounds.intersects(tile) {
            HistoryMapRenderer.add(chunk, to: taxi, pixel: pixel)
        }
        guard !taxi.isEmpty else { return }
        // The renderer's points start at the overlay's corner.
        context.translateBy(x: -overlay.boundingMapRect.origin.x, y: -overlay.boundingMapRect.origin.y)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(taxi)
        context.setStrokeColor(CGColor(gray: 0, alpha: 0.45))
        context.setLineWidth(3 * pixel)
        context.strokePath()
        context.addPath(taxi)
        context.setStrokeColor(HistoryMapRenderer.color(0))
        context.setLineWidth(1.3 * pixel)
        context.strokePath()
    }
}

extension MKMapRect {
    init(_ rect: CGRect) { self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height) }
}

extension CGRect {
    init(_ rect: MKMapRect) { self.init(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height) }
}

final class HistoryMapRenderer: MKOverlayRenderer {
    /// Light blue (one flight) through teal and yellow to white (the cap).
    static func color(_ t: Double) -> CGColor {
        let a = (0.45, 0.75, 1.0), b = (0.16, 0.85, 0.70), c = (0.99, 0.85, 0.35), d = (1.0, 1.0, 1.0)
        func mix(_ p: (Double, Double, Double), _ q: (Double, Double, Double), _ f: Double) -> (Double, Double, Double) {
            (p.0 + (q.0 - p.0) * f, p.1 + (q.1 - p.1) * f, p.2 + (q.2 - p.2) * f)
        }
        let rgb = t < 0.35 ? mix(a, b, t / 0.35) : t < 0.75 ? mix(b, c, (t - 0.35) / 0.4) : mix(c, d, (t - 0.75) / 0.25)
        return CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0.95)
    }

    private static let casing = CGColor(gray: 0, alpha: 0.45)

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let overlay = overlay as? HistoryMapOverlay else { return }
        let geometry = overlay.geometry
        // The renderer's points start at the overlay's corner.
        context.translateBy(x: -overlay.boundingMapRect.origin.x, y: -overlay.boundingMapRect.origin.y)
        let pixel = 1 / zoomScale
        // The tile, with a margin for the line widths.
        let tile = CGRect(x: mapRect.origin.x, y: mapRect.origin.y, width: mapRect.size.width, height: mapRect.size.height)
            .insetBy(dx: -4 * pixel, dy: -4 * pixel)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        // Great circles, dashed, on a dark casing.
        let dashed = CGMutablePath()
        for chunk in geometry.circles where chunk.bounds.intersects(tile) {
            Self.add(chunk, to: dashed, pixel: pixel)
        }
        if !dashed.isEmpty {
            context.addPath(dashed)
            context.setStrokeColor(Self.casing)
            context.setLineWidth(3.4 * pixel)
            context.strokePath()
            context.saveGState()
            context.addPath(dashed)
            context.setStrokeColor(CGColor(red: 1, green: 0.93, blue: 0.85, alpha: 0.95))
            context.setLineWidth(1.6 * pixel)
            context.setLineDash(phase: 0, lengths: [8 * pixel, 5 * pixel])
            context.strokePath()
            context.restoreGState()
        }

        let step = overlay.viewport.mixStep
        guard step < geometry.streams.count else { return }
        let paths = (0..<HistoryMapGeometry.classes).map { _ in CGMutablePath() }
        for chunk in geometry.streams[step] where chunk.bounds.intersects(tile) {
            add(chunk, to: paths, pixel: pixel)
        }
        // A dark casing under every stream, then the colours, densest on top.
        let all = CGMutablePath()
        for path in paths where !path.isEmpty { all.addPath(path) }
        guard !all.isEmpty else { return }
        context.addPath(all)
        context.setStrokeColor(Self.casing)
        context.setLineWidth(3.4 * pixel)
        context.strokePath()
        for (k, path) in paths.enumerated() where !path.isEmpty {
            context.addPath(path)
            context.setStrokeColor(Self.color(Double(k) / Double(HistoryMapGeometry.classes - 1)))
            context.setLineWidth(1.6 * pixel)
            context.strokePath()
        }
    }

    /// The chunk, without the points less than a pixel from the last drawn.
    static func add(_ chunk: HistoryMapGeometry.Chunk, to path: CGMutablePath, pixel: Double) {
        guard let first = chunk.points.first else { return }
        path.move(to: first)
        var last = first
        for (n, p) in chunk.points.enumerated().dropFirst() {
            if n < chunk.points.count - 1, abs(p.x - last.x) < pixel, abs(p.y - last.y) < pixel { continue }
            path.addLine(to: p)
            last = p
        }
    }

    /// Each segment in its colour class; runs of one class drawn as one line,
    /// points less than a pixel apart skipped.
    private func add(_ chunk: HistoryMapGeometry.Chunk, to paths: [CGMutablePath], pixel: Double) {
        guard chunk.points.count >= 2, !chunk.classes.isEmpty else { return }
        var current = Int(chunk.classes[0])
        var last = chunk.points[0]
        paths[current].move(to: last)
        for j in 0..<min(chunk.classes.count, chunk.points.count - 1) {
            let k = Int(chunk.classes[j]), p = chunk.points[j + 1]
            if k != current {
                paths[k].move(to: last)
                current = k
            } else if j < chunk.classes.count - 1, abs(p.x - last.x) < pixel, abs(p.y - last.y) < pixel {
                continue
            }
            paths[k].addLine(to: p)
            last = p
        }
    }
}

/// An airport of the history map: a dot, larger the more it was flown
/// from or to, as Flighty draws them.
final class HistoryAirportAnnotation: NSObject, MKAnnotation {
    let airport: HistoryMap.Airport
    let coordinate: CLLocationCoordinate2D
    init(_ airport: HistoryMap.Airport) {
        self.airport = airport
        coordinate = CLLocationCoordinate2D(latitude: airport.position.latitude, longitude: airport.position.longitude)
    }
}

extension GlobeView.Coordinator {
    /// The dots give way to the map's own airports below this camera
    /// distance (metres).
    static let historyAirportsAbove: CLLocationDistance = 150_000

    func syncHistoryMap(_ wanted: HistoryMap?, on map: MKMapView) {
        syncHistoryAirports(wanted?.airports ?? [], on: map)
        guard let wanted else {
            if let historyMapOverlay { map.removeOverlay(historyMapOverlay) }
            map.removeOverlays(historyGroundOverlays)
            historyMapOverlay = nil
            historyGroundOverlays = []
            historyMapShown = nil
            hoverHistory(at: nil, on: map)
            return
        }
        guard historyMapShown != wanted.id else { return }
        historyMapShown = wanted.id
        // The lines change: nothing hovered.
        if let trackedMap { hoverHistory(at: nil, on: trackedMap) }
        Task.detached(priority: .userInitiated) {
            let geometry = HistoryMapGeometry.build(wanted)
            await MainActor.run {
                // Still the trips asked for.
                guard self.historyMapShown == geometry.id else { return }
                self.installHistoryMap(geometry, on: map)
            }
        }
    }

    private func historyViewport(for geometry: HistoryMapGeometry, on map: MKMapView) -> HistoryMapViewport {
        HistoryMapViewport(zoomScale: map.bounds.width / map.visibleMapRect.size.width, settings: geometry.settings)
    }

    /// Reinstall the same geometry after zooming, rather than asking MapKit
    /// to redraw tiles that were rasterized for the previous view.
    func refreshHistoryMapZoom(on map: MKMapView) {
        guard let overlay = historyMapOverlay else { return }
        let viewport = historyViewport(for: overlay.geometry, on: map)
        guard viewport != overlay.viewport else { return }
        installHistoryMap(overlay.geometry, on: map, viewport: viewport)
    }

    /// Style changes and new airport surfaces also need fresh overlays.
    func redrawHistoryMap(on map: MKMapView) {
        guard let geometry = historyMapOverlay?.geometry else { return }
        installHistoryMap(geometry, on: map)
    }

    private func installHistoryMap(_ geometry: HistoryMapGeometry, on map: MKMapView, viewport: HistoryMapViewport? = nil) {
        let viewport = viewport ?? historyViewport(for: geometry, on: map)
        let overlay = HistoryMapOverlay(geometry, viewport: viewport)
        hoverHistory(at: nil, on: map)
        map.addOverlay(overlay, level: .aboveRoads)
        if let old = historyMapOverlay { map.removeOverlay(old) }
        historyMapOverlay = overlay
        // Only install the taxiing layers when they can be seen.
        let ground = viewport.showsGround ? geometry.ground.map { HistoryGroundOverlay($0.chunks, bounds: $0.bounds) } : []
        map.addOverlays(ground, level: .aboveLabels)
        map.removeOverlays(historyGroundOverlays)
        historyGroundOverlays = ground
    }

    private func syncHistoryAirports(_ airports: [HistoryMap.Airport], on map: MKMapView) {
        let shown = historyAirports.values.map(\.airport)
        guard Set(shown.map(\.code)) != Set(airports.map(\.code))
            || shown.contains(where: { a in airports.first { $0.code == a.code }?.count != a.count })
        else { return }
        map.removeAnnotations(Array(historyAirports.values))
        historyAirports = Dictionary(airports.map { ($0.code, HistoryAirportAnnotation($0)) }, uniquingKeysWith: { a, _ in a })
        showsHistoryAirports = nil
        map.addAnnotations(Array(historyAirports.values))
    }

    func historyAirportView(_ annotation: HistoryAirportAnnotation, on map: MKMapView) -> MKAnnotationView {
        let view = MKAnnotationView(annotation: annotation, reuseIdentifier: nil)
        let count = annotation.airport.count
        let diameter = min(10, 3 + 1.4 * log2(Double(max(1, count))))
        view.image = Self.historyAirportImage(diameter: CGFloat(diameter.rounded()))
        let iata = Airports.entry(code: annotation.airport.code)?.iata
        let name = Airports.entry(code: annotation.airport.code)?.name
        view.toolTip = [iata ?? annotation.airport.code, name, "\(count) flight\(count == 1 ? "" : "s")"]
            .compactMap { $0 }.joined(separator: " · ")
        // The busiest stay when crowded.
        view.displayPriority = MKFeatureDisplayPriority(rawValue: Float(min(999, 600 + count * 10)))
        view.collisionMode = .circle
        view.zPriority = .min
        view.canShowCallout = false
        view.isHidden = map.camera.centerCoordinateDistance < Self.historyAirportsAbove
        return view
    }

    /// Shown far out, hidden close to the ground where the map names its
    /// airports.
    func refreshHistoryAirports(on map: MKMapView) {
        guard !historyAirports.isEmpty else { return }
        let shows = map.camera.centerCoordinateDistance >= Self.historyAirportsAbove
        guard shows != showsHistoryAirports else { return }
        showsHistoryAirports = shows
        for annotation in historyAirports.values { map.view(for: annotation)?.isHidden = !shows }
    }

    /// A click on the map while the history map is shown: the airport of
    /// the trips under it (the map's own name or symbol), within 5 mm.
    /// MapKit lets no one select its places on macOS.
    @objc func clicked(_ gesture: NSClickGestureRecognizer) {
        guard !historyAirports.isEmpty, let map = gesture.view as? MKMapView else { return }
        let point = gesture.location(in: map)
        // On a dot, an aircraft or another mark: theirs.
        var hit = map.hitTest(map.superview.map { map.convert(point, to: $0) } ?? point)
        while let view = hit, !(view is MKAnnotationView), view !== map { hit = view.superview }
        if hit is MKAnnotationView { return }
        let coordinate = map.convert(point, toCoordinateFrom: map)
        let here = LatLon(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let metresPerPoint = map.visibleMapRect.size.width / max(1, map.bounds.width)
            * MKMetersPerMapPointAtLatitude(coordinate.latitude)
        // 5 mm on the screen.
        let millimetre = (map.window?.screen ?? NSScreen.main).map { screen -> Double in
            let size = CGDisplayScreenSize(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0)
            return size.width > 0 ? screen.frame.width / size.width : 72 / 25.4
        } ?? 72 / 25.4
        let reach = 5 * millimetre * metresPerPoint
        let closest = historyAirports.values.map(\.airport)
            .map { ($0, Geo.distance($0.position, here)) }
            .filter { $0.1 < reach }
            .min { $0.1 < $1.1 }?.0.code
        guard let code = closest else { return }
        onSelectHistoryAirport(code)
    }

    private static var historyAirportImages: [CGFloat: NSImage] = [:]

    /// A white dot in a dark ring.
    static func historyAirportImage(diameter: CGFloat) -> NSImage {
        if let image = historyAirportImages[diameter] { return image }
        let side = diameter + 3
        let image = rasterized(NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let ring = NSRect(x: rect.midX - diameter / 2 - 1, y: rect.midY - diameter / 2 - 1,
                              width: diameter + 2, height: diameter + 2)
            NSColor(white: 0, alpha: 0.6).setFill()
            NSBezierPath(ovalIn: ring).fill()
            NSColor(white: 1, alpha: 0.95).setFill()
            NSBezierPath(ovalIn: ring.insetBy(dx: 1, dy: 1)).fill()
            return true
        })
        historyAirportImages[diameter] = image
        return image
    }
}
