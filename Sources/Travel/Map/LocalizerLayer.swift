import AppKit
import MapKit

/// Localizers on the map: the centre line of the approach (dashed), the
/// course sector faintly, and what a frame says: a thin cone inside the
/// sector, else the side alone, hatched from the sector's edge to 35°.
extension GlobeView.Coordinator {
    static let locAxisTitle = "locAxis"
    static let locSectorTitle = "locSector"
    static let locConeTitle = "locCone"
    static let locConeEstimatedTitle = "locConeEstimated"
    static let locConeAxisTitle = "locConeAxis"
    static let locConeAxisEstimatedTitle = "locConeAxisEstimated"
    static let locSideTitle = "locSide"

    func syncLocalizers(_ cones: [LocalizerCone], on map: MKMapView) {
        guard cones != shownLocalizers else { return }
        map.removeOverlays(localizerOverlays)
        localizerOverlays = []
        shownLocalizers = cones
        for cone in cones {
            let localizer = cone.localizer
            let origin = CLLocationCoordinate2D(latitude: localizer.position.latitude, longitude: localizer.position.longitude)
            func point(_ bearing: Double, _ distance: Double) -> CLLocationCoordinate2D {
                let p = Geo.destination(localizer.position, bearing: bearing, distance: distance)
                return CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude)
            }
            /// From the antenna, an arc between two bearings (the short way).
            func wedge(_ from: Double, _ to: Double, _ title: String) {
                let delta = (to - from + 540).truncatingRemainder(dividingBy: 360) - 180
                let steps = max(2, Int(abs(delta) / 1.5) + 2)
                var coordinates = [origin] + (0...steps).map { point(from + delta * Double($0) / Double(steps), cone.length) }
                let polygon = MKPolygon(coordinates: &coordinates, count: coordinates.count)
                polygon.title = title
                localizerOverlays.append(polygon)
            }
            func ray(_ bearing: Double, _ length: Double, _ title: String) {
                var line = [origin, point(bearing, length)]
                let polyline = MKPolyline(coordinates: &line, count: 2)
                polyline.title = title
                localizerOverlays.append(polyline)
            }
            let a = localizer.halfSector
            wedge(localizer.bearing(angle: -a), localizer.bearing(angle: a), Self.locSectorTitle)
            switch cone.shape {
            case let .cone(bearing, halfWidth, estimated, _):
                wedge(bearing - halfWidth, bearing + halfWidth, estimated ? Self.locConeEstimatedTitle : Self.locConeTitle)
                ray(bearing, cone.length, estimated ? Self.locConeAxisEstimatedTitle : Self.locConeAxisTitle)
            case let .side(from, to):
                wedge(from, to, Self.locSideTitle)
            case nil:
                break
            }
            ray(localizer.bearing(angle: 0), cone.length * 1.15, Self.locAxisTitle)
        }
        map.addOverlays(localizerOverlays, level: .aboveLabels)
    }

    func localizerRenderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        if let polygon = overlay as? MKPolygon {
            let renderer = MKPolygonRenderer(polygon: polygon)
            switch polygon.title {
            case Self.locSectorTitle:
                renderer.fillColor = NSColor.white.withAlphaComponent(0.07)
                renderer.strokeColor = NSColor.white.withAlphaComponent(0.25)
                renderer.lineWidth = 0.6
            case Self.locConeTitle:
                renderer.fillColor = NSColor.systemGreen.withAlphaComponent(0.35)
                renderer.strokeColor = NSColor.systemGreen
                renderer.lineWidth = 1
            case Self.locConeEstimatedTitle:
                renderer.fillColor = NSColor.systemGreen.withAlphaComponent(0.18)
                renderer.strokeColor = NSColor.systemGreen
                renderer.lineWidth = 1
                renderer.lineDashPattern = [4, 4]
            case Self.locSideTitle:
                renderer.fillColor = NSColor.systemOrange.withAlphaComponent(0.18)
                renderer.strokeColor = NSColor.systemOrange.withAlphaComponent(0.8)
                renderer.lineWidth = 1
                renderer.lineDashPattern = [6, 3]
            default:
                return nil
            }
            return renderer
        }
        guard let line = overlay as? MKPolyline else { return nil }
        let renderer = MKPolylineRenderer(polyline: line)
        switch line.title {
        case Self.locAxisTitle:
            renderer.strokeColor = NSColor.white.withAlphaComponent(0.7)
            renderer.lineWidth = 1.3
            renderer.lineDashPattern = [8, 6]
        case Self.locConeAxisTitle:
            renderer.strokeColor = NSColor.systemGreen
            renderer.lineWidth = 2
        case Self.locConeAxisEstimatedTitle:
            renderer.strokeColor = NSColor.systemGreen
            renderer.lineWidth = 2
            renderer.lineDashPattern = [8, 4]
        default:
            return nil
        }
        return renderer
    }
}
