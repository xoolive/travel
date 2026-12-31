import AppKit
import MapKit

/// What the map is shaded with, besides the wind's speed: a level's
/// temperature, or where aircraft leave contrails (Schmidt–Appleman).
enum AtmosphereShading: String, Sendable {
    case temperature
    case contrails
}

/// A GFS level's temperature or contrails. Drawn tile by tile at the
/// screen's resolution, each pixel kriged from the 4 × 4 nodes around it:
/// smooth at any zoom. Contrails are drawn from their margins, kriged,
/// so their edges fade instead of stepping from one class to another.
final class AtmosphereOverlay: NSObject, MKOverlay, @unchecked Sendable {
    let field: AtmosphereField
    let shading: AtmosphereShading
    let efficiency: Double
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    var boundingMapRect: MKMapRect { WindOverlay.shadedRect }
    /// What is kriged, at the nodes: °C, or the two margins.
    let celsius: [Float]
    let formation: [Float]
    let persistence: [Float]

    /// The nodes computed at once (a fraction of a second), off the main thread.
    init(_ field: AtmosphereField, shading: AtmosphereShading, efficiency: Double) {
        self.field = field
        self.shading = shading
        self.efficiency = efficiency
        switch shading {
        case .temperature:
            celsius = field.temperature.map { $0 - 273.15 }
            formation = []
            persistence = []
        case .contrails:
            celsius = []
            (formation, persistence) = field.contrailMargins(Contrails.Criterion(pressure: Double(field.hPa * 100), efficiency: efficiency))
        }
    }

    /// Premultiplied RGBA of a point.
    func pixel(latitude: Double, longitude: Double) -> (UInt8, UInt8, UInt8, UInt8) {
        let g = field.grid
        let x = (longitude - g.longitude1) / g.di
        let y = (g.latitude1 - latitude) / g.dj
        let kriging = GridKriging.shared
        // Faded out from 80° to the edge of the map: MapKit's globe
        // stretches the last rows over the poles.
        let fade = min(1, max(0, (WindOverlay.latitudeLimit - abs(latitude)) / 4.5))
        let rgb: (Double, Double, Double)
        let alpha: Double
        switch shading {
        case .temperature:
            let c = celsius.withUnsafeBufferPointer { kriging.value($0, ni: g.ni, nj: g.nj, x: x, y: y) }
            rgb = Self.color(celsius: c)
            alpha = 1
        case .contrails:
            let f = formation.withUnsafeBufferPointer { kriging.value($0, ni: g.ni, nj: g.nj, x: x, y: y) }
            let p = persistence.withUnsafeBufferPointer { kriging.value($0, ni: g.ni, nj: g.nj, x: x, y: y) }
            // Half a kelvin, and five per cent of humidity, from one side to the other.
            let forms = Self.smoothstep(f, -0.5, 0.5)
            let persists = Self.smoothstep(p, -5, 5)
            let short = Self.shortLived, lasting = Self.persistent
            rgb = (short.0 + (lasting.0 - short.0) * persists,
                   short.1 + (lasting.1 - short.1) * persists,
                   short.2 + (lasting.2 - short.2) * persists)
            alpha = forms * (0.6 + 0.4 * persists)
        }
        let a = alpha * fade
        return (UInt8(rgb.0 * a * 255), UInt8(rgb.1 * a * 255), UInt8(rgb.2 * a * 255), UInt8(a * 255))
    }

    private static func smoothstep(_ v: Double, _ low: Double, _ high: Double) -> Double {
        let t = min(1, max(0, (v - low) / (high - low)))
        return t * t * (3 - 2 * t)
    }

    /// Contrails: short-lived in pale blue, persistent in white.
    static let shortLived = (120.0 / 255, 170.0 / 255, 230.0 / 255)
    static let persistent = (1.0, 1.0, 1.0)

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
}

/// Draws each tile MapKit asks for (on its own threads) at the tile's
/// resolution on screen.
final class AtmosphereRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let overlay = overlay as? AtmosphereOverlay else { return }
        let area = mapRect.intersection(overlay.boundingMapRect)
        guard !area.isNull, !area.isEmpty else { return }
        // Pixels of the screen: the context's scale, at most 512 a side.
        let drawn = rect(for: area).applying(context.ctm)
        let width = min(512, max(1, Int(abs(drawn.width).rounded(.up))))
        let height = min(512, max(1, Int(abs(drawn.height).rounded(.up))))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            // Bitmap rows run from the bottom of the drawn rectangle up.
            let y = area.maxY - (Double(row) + 0.5) / Double(height) * area.size.height
            for column in 0..<width {
                let x = area.minX + (Double(column) + 0.5) / Double(width) * area.size.width
                let c = MKMapPoint(x: x, y: y).coordinate
                let (r, g, b, a) = overlay.pixel(latitude: c.latitude, longitude: c.longitude)
                let k = (row * width + column) * 4
                pixels[k] = r
                pixels[k + 1] = g
                pixels[k + 2] = b
                pixels[k + 3] = a
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return }
        context.interpolationQuality = .high
        context.draw(image, in: rect(for: area))
    }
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

extension AtmosphereOverlay {
    /// For the layers menu: an aircraft climbing to the upper right, two
    /// contrails behind it. A template, tinted by the system.
    static let contrailIcon: NSImage = {
        let size = NSSize(width: 18, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setStroke()
            for offset in [-1.6, 1.6] {
                let trail = NSBezierPath()
                // Along the diagonal, a little apart, fading towards the tail.
                let dx = offset * 0.707, dy = -offset * 0.707
                trail.move(to: NSPoint(x: 1 + dx, y: 1 + dy))
                trail.line(to: NSPoint(x: 9.5 + dx, y: 7.5 + dy))
                trail.lineWidth = 1.3
                trail.lineCapStyle = .round
                trail.setLineDash([2.2, 1.4], count: 2, phase: 0)
                trail.stroke()
            }
            if let plane = NSImage(systemSymbolName: "airplane", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .bold)) {
                let side = 10.0
                NSGraphicsContext.current?.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by: rect.maxX - side / 2 - 0.5, yBy: rect.maxY - side / 2 - 0.5)
                transform.rotate(byDegrees: 38)
                transform.concat()
                plane.draw(in: NSRect(x: -side / 2, y: -side / 2, width: side, height: side))
                NSGraphicsContext.current?.restoreGraphicsState()
            }
            return true
        }
        image.isTemplate = true
        return image
    }()
}
