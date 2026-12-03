import AppKit
import MapKit

extension GlobeView.Coordinator {
    // MARK: Icons

    /// Points each icon along its track as seen on screen, which on a globe
    /// depends on camera heading, pitch and where the target sits, and
    /// sizes it for the zoom level.
    func refreshIcons(on map: MKMapView) {
        let frame = CameraFrame(map.camera)
        let size = sizeLevel(for: map.camera.centerCoordinateDistance)
        for annotation in annotations.values {
            guard let view = map.view(for: annotation) else { continue }
            let key = iconKey(for: annotation, frame: frame, size: size)
            if annotation.iconKey != key {
                annotation.iconKey = key
                view.image = icon(for: key)
                view.zPriority = annotation.id == selectedID ? .max : .defaultUnselected
            }
        }
        placeHoverLabel(on: map)
    }

    /// Small on the globe, growing as the camera comes down to an airport:
    /// the size follows the logarithm of the camera distance.
    func sizeLevel(for distance: CLLocationDistance) -> Int {
        let far = log(3_000_000.0), near = log(4_000.0)
        let f = (far - log(max(distance, 1))) / (far - near)
        return Int((min(1, max(0, f)) * Double(Self.sizes.count - 1)).rounded())
    }

    func iconKey(for annotation: TargetAnnotation, frame: CameraFrame, size: Int) -> Int {
        var bucket = Self.buckets - 1
        if let track = annotation.track {
            let here = LatLon(latitude: annotation.coordinate.latitude, longitude: annotation.coordinate.longitude)
            let ahead = Geo.destination(here, bearing: track, distance: 1000)
            // Degrees counter-clockwise from screen east.
            var degrees = 90 - track
            if let p0 = frame.project(here), let p1 = frame.project(ahead) {
                let dx = p1.x - p0.x, dy = p1.y - p0.y
                if dx.isFinite, dy.isFinite, dx != 0 || dy != 0 {
                    degrees = atan2(dy, dx) * 180 / .pi
                }
            }
            bucket = Int(((degrees.truncatingRemainder(dividingBy: 360) + 360) / Self.step).rounded()) % (Self.buckets - 1)
        }
        let selected = annotation.id == selectedID ? 1 : 0
        let lit = annotation.highlighted ? 1 : 0
        // 0 aircraft, 1 ship, 2 a Strava track.
        let kind = annotation.kind == .ship ? 1 : Strava.isEntity(annotation.id) ? 2 : 0
        let style = ((bucket * 2 + selected) * 2 + lit) * 3 + kind
        return (style * AircraftIcons.capacity + annotation.symbol) * Self.sizes.count + size
    }

    func icon(for key: Int) -> NSImage {
        if let cached = icons[key] { return cached }
        let size = Self.sizes[key % Self.sizes.count]
        let symbol = (key / Self.sizes.count) % AircraftIcons.capacity
        let style = key / Self.sizes.count / AircraftIcons.capacity
        let isShip = style % 3 == 1
        let isStrava = style % 3 == 2
        let lit = (style / 3) % 2 == 1
        let selected = (style / 6) % 2 == 1
        let bucket = style / 12
        let hasDirection = bucket < Self.buckets - 1
        let angle = Double(bucket) * Self.step * .pi / 180
        // The box of a sprite, of which the silhouette fills about two thirds.
        let side = (38 * size * (selected ? 1.2 : 1)).rounded()
        let fill = selected ? Self.selectedColor
            : lit ? Self.radarColor.cgColor
            : (isShip ? Self.shipColor : isStrava ? Self.stravaColor : Self.aircraftColor)

        // Drawn into a plain bitmap, independent of the view it ends up in.
        let pixels = Int((side * Self.bitmapScale).rounded())
        guard let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return NSImage() }
        context.scaleBy(x: Self.bitmapScale, y: Self.bitmapScale)
        context.translateBy(x: side / 2, y: side / 2)
        // A soft dark halo instead of an outline keeps the shape readable
        // on both bright and dark maps.
        context.setShadow(offset: .zero, blur: 2.5 * Self.bitmapScale, color: CGColor(gray: 0, alpha: 0.85))
        context.setFillColor(fill)
        if !hasDirection {
            // Direction unknown: a dot.
            let radius = side * 0.12
            context.fillEllipse(in: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
        } else {
            // Shapes are drawn nose up; angles are counter-clockwise from east.
            context.rotate(by: angle - .pi / 2)
            let box = CGRect(x: -side / 2, y: -side / 2, width: side, height: side)
            if !isShip, let sprite = AircraftIcons.sprite(symbol) {
                // The sprite gives the shape; its own colours are replaced.
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                context.draw(sprite, in: box)
                context.setBlendMode(.sourceIn)
                context.fill(box)
                context.endTransparencyLayer()
            } else {
                let scale = side / 38 * (isShip ? 0.75 : 0.8)
                context.scaleBy(x: scale, y: scale)
                context.addPath(isShip ? Self.shipShape : Self.aircraftShape)
                context.fillPath()
            }
        }
        let image = context.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: side, height: side)) } ?? NSImage()
        icons[key] = image
        return image
    }

    static let bitmapScale: CGFloat = 2
    // The tangram palette.
    static let aircraftColor = CGColor(srgbRed: 0.976, green: 0.992, blue: 0.082, alpha: 1)
    static let selectedColor = CGColor(srgbRed: 1, green: 0.392, blue: 0.392, alpha: 1)
    static let shipColor = CGColor(srgbRed: 0.25, green: 0.78, blue: 0.82, alpha: 1)
    /// Strava's orange.
    static let stravaColor = CGColor(srgbRed: 0.988, green: 0.298, blue: 0.008, alpha: 1)

    /// Used when the icon atlas is missing: tangram's medium jet, centred, nose up.
    static let aircraftShape: CGPath = polygon([
        (12, 28), (13, 26), (14, 23), (14, 18), (16, 17), (16, 19), (18, 19), (18, 16), (24, 11), (24, 10),
        (23, 10), (15, 13), (14, 13), (13, 6), (13, 5), (16, 2), (16, 0), (13, 2), (12, 0), (11, 2),
        (8, 0), (8, 2), (11, 5), (11, 6), (10, 13), (9, 13), (1, 10), (0, 10), (0, 11), (6, 16),
        (6, 19), (8, 19), (8, 17), (10, 18), (10, 23), (11, 26),
    ], width: 24, height: 28)

    /// A hull, centred, bow up.
    static let shipShape: CGPath = polygon(
        [(6, 24), (11, 16), (11, 2), (9, 0), (3, 0), (1, 2), (1, 16)], width: 12, height: 24
    )

    static func polygon(_ points: [(CGFloat, CGFloat)], width: CGFloat, height: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for (i, point) in points.enumerated() {
            let p = CGPoint(x: point.0 - width / 2, y: point.1 - height / 2)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        return path
    }
}
