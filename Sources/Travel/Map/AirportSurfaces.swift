import AppKit
import MapKit

/// An apron, terminal or hangar outline.
final class SurfaceArea: MKPolygon {
    var kind: AirportLayout.Surface.Kind = .apron
}

/// A runway, taxiway or taxilane: its centreline and width.
final class SurfaceLine: MKPolyline {
    var kind: AirportLayout.Surface.Kind = .taxiway
    var width: Double = 23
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

    /// Drawing order, bottom first.
    static func order(_ kind: AirportLayout.Surface.Kind) -> Int {
        switch kind {
        case .apron: 0
        case .taxilane: 1
        case .taxiway: 2
        case .runway: 3
        case .hangar: 4
        case .terminal: 5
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
        context.setLineWidth(max(surface.width * perMetre, pixel))
        context.setStrokeColor(SurfaceStyle.fill(surface.kind).cgColor)
        context.strokePath()
        // The centreline, once the pavement is wide enough to hold it.
        guard surface.width * perMetre > 6 * pixel else { return }
        context.addPath(path)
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
            let overlays: [MKOverlay] = list
                .sorted { SurfaceStyle.order($0.kind) < SurfaceStyle.order($1.kind) }
                .map { surface in
                    let coordinates = surface.points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
                    if surface.kind.isArea {
                        let area = SurfaceArea(coordinates: coordinates, count: coordinates.count)
                        area.kind = surface.kind
                        return area
                    }
                    let line = SurfaceLine(coordinates: coordinates, count: coordinates.count)
                    line.kind = surface.kind
                    line.width = surface.width
                    return line
                }
            surfaceOverlays[icao] = overlays
            // Under everything else drawn on the map, above its roads.
            map.addOverlays(overlays, level: .aboveRoads)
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
