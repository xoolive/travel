import AppKit
import MapKit

/// An apron, terminal or hangar outline.
final class SurfaceArea: MKPolygon {
    var kind: AirportLayout.Surface.Kind = .apron
}

/// A runway, taxiway or taxilane: its pavement at its width, or its
/// centreline. Centrelines are separate overlays, above every pavement, so
/// that crossing pavements do not interrupt them.
final class SurfaceLine: MKPolyline {
    var kind: AirportLayout.Surface.Kind = .taxiway
    var width: Double = 23
    var isCentreline = false
}

/// Pavement colours, close to Apple's dark map airports.
enum SurfaceStyle {
    static func fill(_ kind: AirportLayout.Surface.Kind) -> NSColor {
        switch kind {
        case .apron: NSColor(white: 0.25, alpha: 1)
        case .terminal: NSColor(calibratedRed: 0.27, green: 0.31, blue: 0.38, alpha: 1)
        case .hangar: NSColor(white: 0.31, alpha: 1)
        case .taxiway, .taxilane: NSColor(white: 0.33, alpha: 1)
        case .runway: NSColor(white: 0.40, alpha: 1)
        }
    }

    /// Drawing order, bottom first: taxiway centrelines above all taxiway
    /// pavements, under runways.
    static func order(_ kind: AirportLayout.Surface.Kind, centreline: Bool = false) -> Int {
        switch (kind, centreline) {
        case (.apron, _): 0
        case (.taxilane, false): 1
        case (.taxiway, false): 2
        case (.taxilane, true), (.taxiway, true): 3
        case (.runway, false): 4
        case (.runway, true): 5
        case (.hangar, _): 6
        case (.terminal, _): 7
        }
    }
}

/// Draws a pavement at its width in metres, whatever the zoom, with its
/// centreline: dashed white on runways, yellow on taxiways.
final class SurfaceLineRenderer: MKOverlayPathRenderer {
    private let surface: SurfaceLine

    init(surface: SurfaceLine) {
        self.surface = surface
        super.init(overlay: surface)
    }

    override func createPath() {
        let path = CGMutablePath()
        let points = surface.points()
        for n in 0..<surface.pointCount {
            let point = self.point(for: points[n])
            if n == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        self.path = path
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let path else { return }
        let perMetre = MKMapPointsPerMeterAtLatitude(surface.coordinate.latitude)
        let pixel = 1 / zoomScale
        context.addPath(path)
        context.setLineCap(surface.kind == .runway ? .butt : .round)
        context.setLineJoin(.round)
        guard surface.isCentreline else {
            context.setLineWidth(max(surface.width * perMetre, pixel))
            context.setStrokeColor(SurfaceStyle.fill(surface.kind).cgColor)
            context.strokePath()
            return
        }
        // The centreline, once the pavement is wide enough to hold it.
        guard surface.width * perMetre > 6 * pixel else { return }
        if surface.kind == .runway {
            context.setStrokeColor(NSColor(white: 0.9, alpha: 0.8).cgColor)
            context.setLineWidth(max(0.9 * perMetre, pixel))
            context.setLineDash(phase: 0, lengths: [30 * perMetre, 20 * perMetre])
        } else {
            context.setStrokeColor(NSColor.systemYellow.withAlphaComponent(0.55).cgColor)
            context.setLineWidth(max(0.15 * perMetre, pixel))
        }
        context.strokePath()
    }
}

extension GlobeView.Coordinator {
    /// Camera distance below which airport surfaces are drawn, metres.
    static let surfacesBelow: CLLocationDistance = 60_000

    /// Adds or removes airport surfaces: in the Standard style (imagery shows
    /// the real ones), close enough to see them.
    func syncSurfaces(_ surfaces: [String: [AirportLayout.Surface]], on map: MKMapView) {
        let shown = style == .standard && map.camera.centerCoordinateDistance < Self.surfacesBelow
        let wanted = shown ? surfaces : [:]
        for icao in surfaceOverlays.keys where wanted[icao] == nil {
            map.removeOverlays(surfaceOverlays.removeValue(forKey: icao) ?? [])
        }
        for (icao, list) in wanted where surfaceOverlays[icao] == nil {
            var layers: [(order: Int, overlay: MKOverlay)] = []
            for surface in list {
                let coordinates = surface.points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
                if surface.kind.isArea {
                    let area = SurfaceArea(coordinates: coordinates, count: coordinates.count)
                    area.kind = surface.kind
                    layers.append((SurfaceStyle.order(surface.kind), area))
                    continue
                }
                for centreline in [false, true] {
                    let line = SurfaceLine(coordinates: coordinates, count: coordinates.count)
                    line.kind = surface.kind
                    line.width = surface.width
                    line.isCentreline = centreline
                    layers.append((SurfaceStyle.order(surface.kind, centreline: centreline), line))
                }
            }
            // A stable sort: OSM's order within a layer.
            let overlays = layers.enumerated()
                .sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }
                .map(\.element.overlay)
            surfaceOverlays[icao] = overlays
            // Under everything else drawn on the map, above its roads.
            map.addOverlays(overlays, level: .aboveRoads)
            // The history map stays above them.
            redrawHistoryMap(on: map)
        }
    }

    func surfaceRenderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        if let line = overlay as? SurfaceLine { return SurfaceLineRenderer(surface: line) }
        if let area = overlay as? SurfaceArea {
            let renderer = MKPolygonRenderer(polygon: area)
            renderer.fillColor = SurfaceStyle.fill(area.kind)
            if area.kind == .terminal || area.kind == .hangar {
                renderer.strokeColor = NSColor(white: 0.5, alpha: 0.6)
                renderer.lineWidth = 0.5
            }
            return renderer
        }
        return nil
    }
}
