import AppKit
import MapKit

/// The aurora forecast as colour shading over the whole map.
final class AuroraOverlay: NSObject, MKOverlay {
    let grid: AuroraGrid
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    let boundingMapRect = MKMapRect.world
    /// The grid drawn once, in map projection, interpolated between grid
    /// points: `columns` over 360° of longitude from −180°, `rows` over the
    /// height of the map.
    let image: CGImage?

    static let columns = 1440
    static let rows = 2048
    /// Probabilities fade in between these (percent): under about 10 %
    /// OVATION means a faint glow at best.
    static let fade: ClosedRange<Double> = 8...12
    /// OVATION files carry a spurious row at the equator: aurora is not
    /// modelled this far from the poles.
    static let minimumLatitude = 30.0

    init(_ grid: AuroraGrid) {
        self.grid = grid
        image = Self.render(grid)
    }

    /// Colours by half percent, premultiplied, from 0 to 100 %.
    private static let palette: [(UInt8, UInt8, UInt8, UInt8)] = (0...200).map { k in
        let (r, g, b, a) = color(Double(k) / 2)
        return (UInt8(r * a * 255), UInt8(g * a * 255), UInt8(b * a * 255), UInt8(a * 255))
    }

    private static func render(_ grid: AuroraGrid) -> CGImage? {
        let width = columns, height = rows
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let world = MKMapRect.world
        func value(_ latitude: Int, _ longitude: Int) -> Double {
            Double(grid.value(latitude: min(90, max(-90, latitude)), longitude: longitude))
        }
        for row in 0..<height {
            // Bitmap rows run from the bottom of the drawn rectangle up: in
            // map space (y towards the south) row 0 lands in the south.
            let y = world.maxY - (Double(row) + 0.5) / Double(height) * world.height
            let latitude = MKMapPoint(x: 0, y: y).coordinate.latitude
            guard abs(latitude) >= minimumLatitude else { continue }
            let south = Int(latitude.rounded(.down)), fy = latitude - Double(south)
            for column in 0..<width {
                let longitude = -180 + (Double(column) + 0.5) * 360 / Double(width)
                let west = Int(longitude.rounded(.down)), fx = longitude - Double(west)
                // Bilinear between the four grid points around.
                let p = (value(south, west) * (1 - fx) + value(south, west + 1) * fx) * (1 - fy)
                    + (value(south + 1, west) * (1 - fx) + value(south + 1, west + 1) * fx) * fy
                guard p > fade.lowerBound else { continue }
                let (r, g, b, a) = palette[min(200, Int(p * 2))]
                let k = (row * width + column) * 4
                pixels[k] = r
                pixels[k + 1] = g
                pixels[k + 2] = b
                pixels[k + 3] = a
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

    /// Faint green up to about 25 %, yellow towards 30–40 %, red from 50 %;
    /// fading in over `fade`.
    static func color(_ p: Double) -> (Double, Double, Double, Double) {
        // 0 at 10 %, 1 at 50 % and more.
        let q = min(1, max(0, (p - 10) / 40))
        let hue = 0.33 * (1 - q)
        let fadeIn = min(1, max(0, (p - fade.lowerBound) / (fade.upperBound - fade.lowerBound)))
        let alpha = (0.12 + 0.5 * q) * fadeIn
        let color = NSColor(hue: hue, saturation: 0.9, brightness: 0.95, alpha: 1).usingColorSpace(.deviceRGB)!
        return (color.redComponent, color.greenComponent, color.blueComponent, alpha)
    }
}

/// Draws the overlay's image over the world, smoothed between cells.
final class AuroraRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let image = (overlay as? AuroraOverlay)?.image else { return }
        context.interpolationQuality = .high
        context.draw(image, in: rect(for: MKMapRect.world))
    }
}

extension GlobeView.Coordinator {
    func syncAurora(_ grid: AuroraGrid?, on map: MKMapView) {
        guard grid?.forecast != auroraOverlay?.grid.forecast || (grid == nil) != (auroraOverlay == nil) else { return }
        if let auroraOverlay { map.removeOverlay(auroraOverlay) }
        auroraOverlay = grid.map(AuroraOverlay.init)
        // Under the roads and labels: the map stays readable.
        if let auroraOverlay { map.addOverlay(auroraOverlay, level: .aboveRoads) }
    }
}
