import AppKit
import MapKit

/// The radials of a voracious session drawn from their station: one thin
/// line per observation (outliers faint), the median thicker, and the
/// robust spread as a wedge around it.
///
/// During a replay, only a cone around the radial being decoded at that
/// time (the session's spread wide, coloured by the window's quality), moving at each
/// step; the receiver (a Strava track, or the user's aircraft) only
/// stretches it to reach that far.
struct VorFan: Equatable {
    var id: String
    var station: LatLon
    /// True bearings, degrees: observation radials plus the station declination.
    var bearings: [(bearing: Double, outlier: Bool, current: Bool)]
    var median: Double?
    var spread: Double
    /// During a replay: the radial being decoded (true bearing), if any.
    var cone: (bearing: Double, quality: VorSession.Observation.Quality)?
    /// Metres.
    var length: Double
    var receiver: LatLon?

    static func == (a: VorFan, b: VorFan) -> Bool {
        a.id == b.id && a.median == b.median && a.bearings.count == b.bearings.count && a.length == b.length
            && a.bearings.firstIndex { $0.current } == b.bearings.firstIndex { $0.current }
            && a.cone?.bearing == b.cone?.bearing && a.cone?.quality == b.cone?.quality
            && a.receiver?.latitude == b.receiver?.latitude && a.receiver?.longitude == b.receiver?.longitude
    }

    /// `time`: the replay's, nil when nothing is replayed (every radial shown).
    /// `declination`: degrees east, turning magnetic radials into true bearings.
    init?(_ session: VorSession, declination: Double, time: Double? = nil, receiver: LatLon? = nil) {
        guard let navaid = session.navaid else { return nil }
        id = session.id
        station = navaid.position
        if let time {
            bearings = []
            median = nil
            cone = session.current(at: time).map { ($0.radial + declination, $0.quality) }
        } else {
            bearings = session.observations.map { ($0.radial + declination, $0.outlier, false) }
            median = session.radial.map { $0.median + declination }
        }
        // Between 0.2° and 15°: noise (spread near 90°) would shade half the map.
        spread = min(max(session.radial?.spread ?? 0, 0.2), 15)
        length = min(max((navaid.range ?? 25) * 1852 / 3, 20_000), 60_000)
        self.receiver = receiver
        if let receiver { length = max(length, Geo.distance(navaid.position, receiver) * 1.3) }
    }
}

extension GlobeView.Coordinator {
    static let vorObservationTitle = "vorObservation"
    static let vorOutlierTitle = "vorOutlier"
    static let vorMedianTitle = "vorMedian"
    static let vorWedgeTitle = "vorWedge"
    static let vorCurrentTitle = "vorCurrent"
    /// The cone of the radial being shown, by its quality.
    static func vorConeTitle(_ quality: VorSession.Observation.Quality) -> String { "vorCone-\(quality)" }

    static func vorConeColor(_ title: String?) -> NSColor? {
        guard let title, title.hasPrefix("vorCone-") else { return nil }
        if title.contains("good") { return .systemGreen }
        if title.contains("fair") { return .systemYellow }
        return .systemRed
    }

    func syncVorFans(_ fans: [VorFan], on map: MKMapView) {
        guard fans != shownVorFans else { return }
        map.removeOverlays(vorFanOverlays)
        vorFanOverlays = []
        shownVorFans = fans
        for fan in fans {
            func point(_ bearing: Double, _ distance: Double) -> CLLocationCoordinate2D {
                let p = Geo.destination(fan.station, bearing: bearing, distance: distance)
                return CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude)
            }
            let origin = CLLocationCoordinate2D(latitude: fan.station.latitude, longitude: fan.station.longitude)
            if let median = fan.median {
                var wedge = [origin] + (0...12).map { point(median - fan.spread + Double($0) * fan.spread / 6, fan.length) }
                let polygon = MKPolygon(coordinates: &wedge, count: wedge.count)
                polygon.title = Self.vorWedgeTitle
                vorFanOverlays.append(polygon)
            }
            if let cone = fan.cone {
                var wedge = [origin] + (0...12).map { point(cone.bearing - fan.spread + Double($0) * fan.spread / 6, fan.length) }
                let polygon = MKPolygon(coordinates: &wedge, count: wedge.count)
                polygon.title = Self.vorConeTitle(cone.quality)
                vorFanOverlays.append(polygon)
                var line = [origin, point(cone.bearing, fan.length)]
                let polyline = MKPolyline(coordinates: &line, count: 2)
                polyline.title = Self.vorConeTitle(cone.quality) + "Axis"
                vorFanOverlays.append(polyline)
            }
            for (bearing, outlier, current) in fan.bearings {
                var line = [origin, point(bearing, fan.length * (outlier ? 0.6 : 1))]
                let polyline = MKPolyline(coordinates: &line, count: 2)
                polyline.title = current ? Self.vorCurrentTitle : outlier ? Self.vorOutlierTitle : Self.vorObservationTitle
                vorFanOverlays.append(polyline)
            }
            if let median = fan.median {
                var line = [origin, point(median, fan.length * 1.1)]
                let polyline = MKPolyline(coordinates: &line, count: 2)
                polyline.title = Self.vorMedianTitle
                vorFanOverlays.append(polyline)
            }
        }
        map.addOverlays(vorFanOverlays, level: .aboveLabels)
    }

    func vorFanRenderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        if let polygon = overlay as? MKPolygon, polygon.title == Self.vorWedgeTitle {
            let renderer = MKPolygonRenderer(polygon: polygon)
            renderer.fillColor = NavaidSymbol.color.withAlphaComponent(0.22)
            renderer.strokeColor = NavaidSymbol.color.withAlphaComponent(0.6)
            renderer.lineWidth = 0.8
            return renderer
        }
        if let polygon = overlay as? MKPolygon, let color = Self.vorConeColor(polygon.title) {
            let renderer = MKPolygonRenderer(polygon: polygon)
            renderer.fillColor = color.withAlphaComponent(0.25)
            renderer.strokeColor = color.withAlphaComponent(0.7)
            renderer.lineWidth = 0.8
            return renderer
        }
        guard let line = overlay as? MKPolyline else { return nil }
        let renderer = MKPolylineRenderer(polyline: line)
        if let color = Self.vorConeColor(line.title) {
            renderer.strokeColor = color
            renderer.lineWidth = 2
            return renderer
        }
        switch line.title {
        case Self.vorObservationTitle:
            renderer.strokeColor = NavaidSymbol.color.withAlphaComponent(0.45)
            renderer.lineWidth = 1
        case Self.vorOutlierTitle:
            renderer.strokeColor = NSColor.systemOrange.withAlphaComponent(0.6)
            renderer.lineWidth = 1
            renderer.lineDashPattern = [3, 3]
        case Self.vorCurrentTitle:
            renderer.strokeColor = NSColor.systemYellow
            renderer.lineWidth = 2.2
        case Self.vorMedianTitle:
            renderer.strokeColor = NavaidSymbol.color
            renderer.lineWidth = 2
        default:
            return nil
        }
        return renderer
    }
}
