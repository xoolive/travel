import simd
import AppKit
import MapKit

/// The wind speed of a level as colour shading over the whole map, as
/// windy.com does: calm in blue, jet streams in red and purple.
/// An overlay drawn as one image over the world (Mercator, ±84.5°).
protocol ShadedOverlay: MKOverlay {
    var image: CGImage? { get }
}

final class WindOverlay: NSObject, ShadedOverlay {
    let field: WindField
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    /// Short of the poles: an overlay out to the edge of the Mercator world
    /// has MapKit's globe smear it over the polar caps.
    static let latitudeLimit = 84.5
    var boundingMapRect: MKMapRect { Self.shadedRect }
    static let shadedRect: MKMapRect = {
        let top = MKMapPoint(CLLocationCoordinate2D(latitude: latitudeLimit, longitude: 0)).y
        let bottom = MKMapPoint(CLLocationCoordinate2D(latitude: -latitudeLimit, longitude: 0)).y
        return MKMapRect(x: 0, y: top, width: MKMapRect.world.width, height: bottom - top)
    }()
    let image: CGImage?

    static let columns = 1440
    static let rows = 2048

    /// Rendered at once: a second or so, off the main thread.
    init(_ field: WindField) {
        self.field = field
        image = Self.render(field)
    }

    /// Colours by knot, opaque, from 0 to 200 kt: the renderer's alpha is
    /// the opacity chosen in the wind panel.
    private static let palette: [(UInt8, UInt8, UInt8, UInt8)] = (0...200).map { knots in
        let (r, g, b) = color(knots: Double(knots))
        return (UInt8(r * 255), UInt8(g * 255), UInt8(b * 255), 255)
    }

    /// Stops of windy.com's wind scale, knots and RGB.
    static let stops: [(knots: Double, rgb: (Double, Double, Double))] = [
        (0, (98, 113, 183)), (10, (57, 97, 159)), (20, (74, 148, 169)), (30, (77, 141, 123)),
        (40, (83, 165, 83)), (50, (53, 159, 53)), (60, (167, 157, 81)), (80, (159, 127, 58)),
        (100, (161, 108, 92)), (120, (129, 58, 78)), (140, (175, 80, 136)), (160, (117, 74, 147)),
        (200, (109, 97, 163)),
    ]

    static func color(knots: Double) -> (Double, Double, Double) {
        let k = min(200, max(0, knots))
        guard let upper = stops.firstIndex(where: { $0.knots >= k }), upper > 0 else {
            let c = stops[0].rgb
            return (c.0 / 255, c.1 / 255, c.2 / 255)
        }
        let a = stops[upper - 1], b = stops[upper]
        let f = (k - a.knots) / (b.knots - a.knots)
        return ((a.rgb.0 + (b.rgb.0 - a.rgb.0) * f) / 255,
                (a.rgb.1 + (b.rgb.1 - a.rgb.1) * f) / 255,
                (a.rgb.2 + (b.rgb.2 - a.rgb.2) * f) / 255)
    }

    private static func render(_ field: WindField) -> CGImage? {
        let knots = 3600.0 / 1852.0
        return shade { latitude, longitude in
            let (u, v) = field.wind(latitude: latitude, longitude: longitude)
            return palette[min(200, Int((u * u + v * v).squareRoot() * knots))]
        }
    }

    /// The world's image, a colour per pixel (RGBA, not premultiplied),
    /// rows of Mercator: faded out near its edge.
    static func shade(_ color: (_ latitude: Double, _ longitude: Double) -> (UInt8, UInt8, UInt8, UInt8)) -> CGImage? {
        let width = columns, height = rows
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let world = MKMapRect.world
        for row in 0..<height {
            // Bitmap rows run from the bottom of the drawn rectangle up.
            let y = world.maxY - (Double(row) + 0.5) / Double(height) * world.height
            let latitude = MKMapPoint(x: 0, y: y).coordinate.latitude
            // Faded out from 80° to the edge of the map (85°): MapKit's
            // globe stretches the last rows over the poles.
            let fade = min(1, max(0, (84.5 - abs(latitude)) / 4.5))
            for column in 0..<width {
                let longitude = -180 + (Double(column) + 0.5) * 360 / Double(width)
                let (r, g, b, a) = color(latitude, longitude)
                let k = (row * width + column) * 4
                // Premultiplied.
                let alpha = Double(a) / 255 * fade
                pixels[k] = UInt8(Double(r) * alpha)
                pixels[k + 1] = UInt8(Double(g) * alpha)
                pixels[k + 2] = UInt8(Double(b) * alpha)
                pixels[k + 3] = UInt8(255 * alpha)
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

final class WindRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let image = (overlay as? ShadedOverlay)?.image else { return }
        let world = MKMapRect.world
        let area = mapRect.intersection(overlay.boundingMapRect)
        guard !area.isNull, !area.isEmpty else { return }
        context.clip(to: rect(for: area))
        context.interpolationQuality = .high
        context.draw(image, in: rect(for: world))
    }
}

/// Particles carried by the wind, in a plain view over the map: cheap to
/// redraw 30 times a second. Each keeps its geographic position, moved along
/// the great circle of the wind, and MapKit projects it to the screen, so
/// that it follows the globe; those beyond the horizon are not drawn. Trails
/// are kept in screen points, and dropped when the camera moves.
@MainActor
final class WindParticles: NSView {
    static let trailLength = 10
    weak var map: MKMapView?
    var field: WindField? {
        didSet { if field?.step != oldValue?.step || field?.hPa != oldValue?.hPa { particles.removeAll() } }
    }

    private struct Particle {
        var coordinate: CLLocationCoordinate2D
        var trail: [CGPoint]
        var age: Int
        var life: Int
    }

    private var particles: [Particle] = []
    private var timer: Timer?
    private var paused = false
    private static let count = 3000
    /// Screen points per (m/s) per frame.
    private static let pointsPerSpeed = 0.035

    init(map: MKMapView) {
        self.map = map
        super.init(frame: map.bounds)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isFlipped: Bool { true }

    func stop() {
        timer?.invalidate()
        timer = nil
        removeFromSuperview()
    }

    /// Hidden while the camera moves: the trails are in screen points.
    func pause() {
        paused = true
        particles.removeAll()
        needsDisplay = true
    }

    func resume() { paused = false }

    /// The camera, looking straight down at the centre of the view: our own
    /// projection of the globe, as MapKit converts coordinates to the screen
    /// as on a flat map.
    private struct Camera {
        static let radius = 6_371_000.0
        var center: CLLocationCoordinate2D
        /// Angle (radians) from the centre out to which the Earth is seen.
        var angle: Double
        var metresPerPoint: Double
        var screen: CGPoint
        var focal: Double
        var eye: SIMD3<Double>
        var right: SIMD3<Double>, up: SIMD3<Double>, forward: SIMD3<Double>

        static func unit(_ c: CLLocationCoordinate2D) -> SIMD3<Double> {
            let lat = c.latitude * .pi / 180, lon = c.longitude * .pi / 180
            return SIMD3(cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat))
        }

        /// The place under a point of the view, nil off the globe: where
        /// the ray from the eye through it meets the sphere.
        func unproject(_ point: CGPoint) -> CLLocationCoordinate2D? {
            let direction = simd_normalize(forward + right * (Double(point.x - screen.x) / focal)
                - up * (Double(point.y - screen.y) / focal))
            let b = simd_dot(eye, direction)
            let c = simd_dot(eye, eye) - Self.radius * Self.radius
            let discriminant = b * b - c
            guard discriminant > 0 else { return nil }
            let p = eye + direction * (-b - discriminant.squareRoot())
            let u = p / Self.radius
            return CLLocationCoordinate2D(latitude: asin(min(1, max(-1, u.z))) * 180 / .pi,
                                          longitude: atan2(u.y, u.x) * 180 / .pi)
        }

        /// The point of the view where a place is, nil beyond the horizon.
        func project(_ c: CLLocationCoordinate2D) -> CGPoint? {
            let p = Self.unit(c) * Self.radius
            guard simd_dot(p, eye) > Self.radius * Self.radius else { return nil }
            let v = p - eye
            let z = simd_dot(v, forward)
            guard z > 0 else { return nil }
            return CGPoint(x: screen.x + focal * simd_dot(v, right) / z, y: screen.y - focal * simd_dot(v, up) / z)
        }
    }

    private func camera() -> Camera? {
        guard let map, bounds.height > 0 else { return nil }
        let radius = Camera.radius
        let screen = CGPoint(x: bounds.midX, y: bounds.midY)
        // The place under the middle of the view; MapKit's globe is seen
        // with a vertical field of view of 30°.
        let under = map.convert(screen, toCoordinateFrom: self)
        let center = CLLocationCoordinate2DIsValid(under) ? under : map.camera.centerCoordinate
        let distance = max(1, map.camera.centerCoordinateDistance)
        let focal = Double(bounds.height) / (2 * tan(15 * Double.pi / 180))
        let n = Camera.unit(center)
        let lat = center.latitude * .pi / 180, lon = center.longitude * .pi / 180
        let east = SIMD3(-sin(lon), cos(lon), 0.0)
        let north = SIMD3(-sin(lat) * cos(lon), -sin(lat) * sin(lon), cos(lat))
        let heading = map.camera.heading * .pi / 180
        let right = east * cos(heading) - north * sin(heading)
        let up = north * cos(heading) + east * sin(heading)
        let metresPerPoint = distance / focal
        let horizon = acos(radius / (radius + distance))
        let edge = metresPerPoint * hypot(bounds.width, bounds.height) / 2 / radius
        return Camera(center: center, angle: min(horizon * 0.99, edge * 1.5), metresPerPoint: metresPerPoint,
                      screen: screen, focal: focal, eye: n * (radius + distance),
                      right: right, up: up, forward: -n)
    }

    private static func angle(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let r = Double.pi / 180
        let cosine = sin(a.latitude * r) * sin(b.latitude * r)
            + cos(a.latitude * r) * cos(b.latitude * r) * cos((b.longitude - a.longitude) * r)
        return acos(min(1, max(-1, cosine)))
    }

    /// Where a great circle leaves from `start` with this bearing (radians
    /// from north) after this arc (radians).
    static func destination(_ start: CLLocationCoordinate2D, bearing: Double, arc: Double) -> CLLocationCoordinate2D {
        let r = Double.pi / 180
        let lat1 = start.latitude * r, lon1 = start.longitude * r
        let lat2 = asin(min(1, max(-1, sin(lat1) * cos(arc) + cos(lat1) * sin(arc) * cos(bearing))))
        let lon2 = lon1 + atan2(sin(bearing) * sin(arc) * cos(lat1), cos(arc) - sin(lat1) * sin(lat2))
        let longitude = (lon2 / r + 540).truncatingRemainder(dividingBy: 360) - 180
        return CLLocationCoordinate2D(latitude: lat2 / r, longitude: longitude)
    }

    /// The place under a random point of the view, evenly spread over the
    /// screen (not over the sphere, which crowds the rim of the globe);
    /// none in space or beyond 84.5°, where the map has no shading.
    private func seed(_ view: Camera) -> Particle? {
        let point = CGPoint(x: CGFloat.random(in: 0..<bounds.width), y: CGFloat.random(in: 0..<bounds.height))
        guard let coordinate = view.unproject(point), abs(coordinate.latitude) < WindOverlay.latitudeLimit else { return nil }
        return Particle(coordinate: coordinate, trail: [], age: 0, life: Int.random(in: 50...120))
    }

    private func tick() {
        guard let field, !paused, window?.occlusionState.contains(.visible) == true,
              let view = camera()
        else { return }
        var tries = 0
        let wanted = min(Self.count, Int(bounds.width * bounds.height / 400))
        while particles.count < wanted && tries < wanted {
            tries += 1
            if let particle = seed(view) { particles.append(particle) }
        }
        // Radians of arc per (m/s) per frame.
        let scale = Self.pointsPerSpeed * view.metresPerPoint / 6_371_000
        for k in particles.indices.reversed() {
            var p = particles[k]
            p.age += 1
            let (u, v) = field.wind(latitude: p.coordinate.latitude, longitude: p.coordinate.longitude)
            p.coordinate = Self.destination(p.coordinate, bearing: atan2(u, v), arc: (u * u + v * v).squareRoot() * scale)
            if p.age > p.life || abs(p.coordinate.latitude) > WindOverlay.latitudeLimit {
                if let fresh = seed(view) { particles[k] = fresh } else { particles.remove(at: k) }
                continue
            }
            guard let point = view.project(p.coordinate), bounds.contains(point) else {
                if let fresh = seed(view) { particles[k] = fresh } else { particles.remove(at: k) }
                continue
            }
            if let last = p.trail.last, hypot(point.x - last.x, point.y - last.y) > 40 { p.trail.removeAll() }
            p.trail.append(point)
            if p.trail.count > Self.trailLength { p.trail.removeFirst() }
            particles[k] = p
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, !particles.isEmpty else { return }
        context.setLineWidth(1.3)
        context.setLineCap(.round)
        // Three shades along the trails, the newest third brightest.
        let paths = [CGMutablePath(), CGMutablePath(), CGMutablePath()]
        let length = Self.trailLength
        for p in particles where p.trail.count > 1 {
            let trail = p.trail
            for i in 1..<trail.count {
                let shade = min(2, (length - trail.count + i) * 3 / length)
                paths[shade].move(to: trail[i - 1])
                paths[shade].addLine(to: trail[i])
            }
        }
        for (shade, alpha) in [0.25, 0.5, 0.85].enumerated() {
            context.setStrokeColor(NSColor.white.withAlphaComponent(alpha).cgColor)
            context.addPath(paths[shade])
            context.strokePath()
        }
    }
}

extension GlobeView.Coordinator {
    /// The shading and particles of a wind field, nil to remove them.
    func syncWind(_ field: WindField?, opacity: Double, on map: MKMapView) {
        windOpacity = opacity
        let shaded = shadesWind ? opacity : 0
        if let windOverlay, let renderer = map.renderer(for: windOverlay), renderer.alpha != shaded {
            renderer.alpha = shaded
            renderer.setNeedsDisplay()
        }
        let changed = field?.step != windField?.step || field?.hPa != windField?.hPa
        guard changed else { return }
        windField = field
        if let field {
            if windParticles == nil {
                let particles = WindParticles(map: map)
                map.addSubview(particles)
                windParticles = particles
            }
            windParticles?.field = field
            // The shading takes a second: rendered off the main thread.
            Task { [weak self, weak map] in
                let overlay = await Task.detached(priority: .userInitiated) { WindOverlay(field) }.value
                guard let self, let map, self.windField?.step == field.step, self.windField?.hPa == field.hPa else { return }
                if let old = self.windOverlay { map.removeOverlay(old) }
                self.windOverlay = overlay
                map.addOverlay(overlay, level: .aboveRoads)
            }
        } else {
            if let windOverlay { map.removeOverlay(windOverlay) }
            windOverlay = nil
            windParticles?.stop()
            windParticles = nil
        }
    }
}
