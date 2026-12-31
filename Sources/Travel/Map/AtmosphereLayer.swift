import AppKit
import MapKit

/// What the map is shaded with, besides the wind's speed: a level's
/// temperature, or where aircraft leave contrails (Schmidt–Appleman).
enum AtmosphereShading: String, Sendable {
    case temperature
    case contrails
}

/// A GFS level's temperature or contrails, as one image over the world.
final class AtmosphereOverlay: NSObject, ShadedOverlay {
    let field: AtmosphereField
    let shading: AtmosphereShading
    let efficiency: Double
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    var boundingMapRect: MKMapRect { WindOverlay.shadedRect }
    let image: CGImage?

    /// Rendered at once, off the main thread.
    init(_ field: AtmosphereField, shading: AtmosphereShading, efficiency: Double) {
        self.field = field
        self.shading = shading
        self.efficiency = efficiency
        switch shading {
        case .temperature:
            image = WindOverlay.shade { latitude, longitude in
                let celsius = field.sample(latitude: latitude, longitude: longitude).temperature - 273.15
                return Self.palette[min(Self.palette.count - 1, max(0, Int((celsius + 80).rounded())))]
            }
        case .contrails:
            let criterion = Contrails.Criterion(pressure: Double(field.hPa * 100), efficiency: efficiency)
            image = WindOverlay.shade { latitude, longitude in
                Self.contrailColors[field.contrail(latitude: latitude, longitude: longitude, criterion: criterion).rawValue]
            }
        }
    }

    /// Stops of the temperature scale, °C and RGB: cold in purple and
    /// blue, warm in orange and red.
    static let stops: [(celsius: Double, rgb: (Double, Double, Double))] = [
        (-80, (110, 50, 150)), (-65, (90, 70, 190)), (-55, (50, 100, 210)), (-45, (50, 160, 215)),
        (-35, (60, 185, 170)), (-25, (90, 190, 110)), (-15, (160, 200, 80)), (-5, (225, 215, 80)),
        (5, (240, 170, 60)), (15, (230, 110, 50)), (30, (170, 40, 45)),
    ]

    static func color(celsius: Double) -> (Double, Double, Double) {
        let c = min(30, max(-80, celsius))
        guard let upper = stops.firstIndex(where: { $0.celsius >= c }), upper > 0 else {
            let s = stops[0].rgb
            return (s.0 / 255, s.1 / 255, s.2 / 255)
        }
        let a = stops[upper - 1], b = stops[upper]
        let f = (c - a.celsius) / (b.celsius - a.celsius)
        return ((a.rgb.0 + (b.rgb.0 - a.rgb.0) * f) / 255,
                (a.rgb.1 + (b.rgb.1 - a.rgb.1) * f) / 255,
                (a.rgb.2 + (b.rgb.2 - a.rgb.2) * f) / 255)
    }

    /// One colour per degree, from −80 to +30 °C.
    private static let palette: [(UInt8, UInt8, UInt8, UInt8)] = (-80...30).map { celsius in
        let (r, g, b) = color(celsius: Double(celsius))
        return (UInt8(r * 255), UInt8(g * 255), UInt8(b * 255), 255)
    }

    /// None (clear), short-lived (pale blue), persistent (white).
    static let contrailColors: [(UInt8, UInt8, UInt8, UInt8)] = [(0, 0, 0, 0), (120, 170, 230, 150), (255, 255, 255, 255)]
}

extension GlobeView.Coordinator {
    /// The temperature or contrail shading of a level, nil to remove it.
    func syncAtmosphere(_ field: AtmosphereField?, shading: AtmosphereShading?, efficiency: Double, on map: MKMapView) {
        if let atmosphereOverlay, let renderer = map.renderer(for: atmosphereOverlay), renderer.alpha != windOpacity {
            renderer.alpha = windOpacity
            renderer.setNeedsDisplay()
        }
        let current = atmosphereOverlay
        let wanted = field.flatMap { field in shading.map { (field, $0) } }
        guard wanted?.0.step != current?.field.step || wanted?.0.hPa != current?.field.hPa
            || wanted?.1 != current?.shading || efficiency != current?.efficiency,
            wanted?.0.step != atmosphereRequested?.step || wanted?.0.hPa != atmosphereRequested?.hPa
            || wanted?.1 != atmosphereRequested?.shading || efficiency != atmosphereRequested?.efficiency
        else { return }
        guard let (field, shading) = wanted else {
            atmosphereRequested = nil
            if let current { map.removeOverlay(current) }
            atmosphereOverlay = nil
            return
        }
        let request = (step: field.step, hPa: field.hPa, shading: shading, efficiency: efficiency)
        atmosphereRequested = request
        Task { [weak self, weak map] in
            let overlay = await Task.detached(priority: .userInitiated) {
                AtmosphereOverlay(field, shading: shading, efficiency: efficiency)
            }.value
            guard let self, let map, let now = self.atmosphereRequested, now.step == request.step, now.hPa == request.hPa,
                  now.shading == request.shading, now.efficiency == request.efficiency else { return }
            if let old = self.atmosphereOverlay { map.removeOverlay(old) }
            self.atmosphereOverlay = overlay
            map.addOverlay(overlay, level: .aboveRoads)
        }
    }
}
