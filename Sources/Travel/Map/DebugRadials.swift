import AppKit
import MapKit

/// Debugging only: `--radial TOU/139/20` draws the VOR TOU and its 139°
/// radial over 20 km (repeatable; `TOU@43.6,1.3/139/20` picks among VORs of
/// the same name). The station comes from X-Plane's `earth_nav.dat` (traffic's
/// copy): its slaved variation turns the magnetic radial into a true bearing.
enum DebugRadials {
    struct Station {
        var ident: String
        var name: String
        var position: LatLon
        /// MHz.
        var frequency: Double
        /// Degrees, east positive: the true direction of the 0° radial.
        var declination: Double
        /// VOR-DME or VORTAC: drawn in a box, as on charts.
        var hasDME: Bool { name.hasSuffix("DME") || name.hasSuffix("VORTAC") }
    }

    /// Half-width of the wedge drawn around each radial, degrees, unless given.
    static let uncertainty = 0.5

    /// The 4th field: degrees (`0.5`), or a circular variance V as voracious
    /// reports it (`v4e-6`, V = 1 − R), turned into the circular standard
    /// deviation √(−2 ln(1 − V)).
    static func halfWidth(_ field: String?) -> Double? {
        guard let field else { return uncertainty }
        if field.lowercased().hasPrefix("v") {
            guard let v = Double(field.dropFirst()), v >= 0, v < 1 else { return nil }
            return sqrt(-2 * log(1 - v)) * 180 / .pi
        }
        return Double(field)
    }

    struct Radial {
        var station: Station
        var radial: Double
        var length: Double
        /// Half-width of the wedge, degrees.
        var uncertainty: Double
    }

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/code/traffic/src/traffic/data/navdata/earth_nav.dat")
    }

    /// The `--radial` options, resolved; the others are printed.
    static let requested: [Radial] = {
        let options = CommandLine.arguments
        let specs = options.indices.dropLast().filter { options[$0] == "--radial" }.map { options[$0 + 1] }
        guard !specs.isEmpty else { return [] }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var result: [Radial] = []
        for spec in specs {
            let parts = spec.split(separator: "/").map(String.init)
            guard parts.count == 3 || parts.count == 4, let radial = Double(parts[1]), let km = Double(parts[2]),
                  let width = halfWidth(parts.count == 4 ? parts[3] : nil) else {
                print("--radial \(spec): expected IDENT/RADIAL/KM[/DEGREES or /vVARIANCE]"); continue
            }
            let identParts = parts[0].split(separator: "@")
            let ident = String(identParts[0]).uppercased()
            // Near a given point, else near western Europe.
            var near = LatLon(latitude: 47, longitude: 3)
            if identParts.count == 2 {
                let c = identParts[1].split(separator: ",").compactMap { Double($0) }
                if c.count == 2 { near = LatLon(latitude: c[0], longitude: c[1]) }
            }
            var candidates: [Station] = []
            for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("3 ") {
                // 3 LAT LON ELEV FREQ RANGE VARIATION IDENT NAME…
                let f = line.split(separator: " ", omittingEmptySubsequences: true)
                guard f.count >= 9, f[7] == ident, let lat = Double(f[1]), let lon = Double(f[2]),
                      let freq = Double(f[4]), let variation = Double(f[6]) else { continue }
                candidates.append(Station(ident: ident, name: f[8...].joined(separator: " "),
                                          position: LatLon(latitude: lat, longitude: lon),
                                          frequency: freq / 100, declination: variation))
            }
            guard let station = candidates.min(by: { Geo.distance($0.position, near) < Geo.distance($1.position, near) }) else {
                print("--radial \(spec): no VOR \(ident) in \(url.path)"); continue
            }
            print(String(format: "VOR %@ %@ %.2f MHz at %.5f %.5f, declination %+.1f°: radial %.1f° ±%.3f° is %.1f° true",
                         station.ident, station.name, station.frequency, station.position.latitude,
                         station.position.longitude, station.declination, radial, width, radial + station.declination))
            result.append(Radial(station: station, radial: radial, length: km * 1000, uncertainty: width))
        }
        fflush(stdout)
        return result
    }()

    final class StationAnnotation: NSObject, MKAnnotation {
        let coordinate: CLLocationCoordinate2D
        let label: String
        let hasDME: Bool

        init(_ station: Station) {
            coordinate = CLLocationCoordinate2D(latitude: station.position.latitude, longitude: station.position.longitude)
            label = "\(station.ident) \(String(format: "%.2f", station.frequency))"
            hasDME = station.hasDME
        }
    }

    static let lineTitle = "debugRadial"
    static let wedgeTitle = "debugRadialWedge"

    /// The chart symbol: a hexagon with a dot (in a box for VOR-DME and
    /// VORTAC), and the label on its right. The hexagon's centre is at
    /// `symbolCenter` from the image's left edge.
    static let symbolCenter: CGFloat = 10

    static func image(_ label: String, hasDME: Bool) -> NSImage {
        let color = NSColor.systemTeal
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        let text = NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: color])
        let textSize = text.size()
        let size = NSSize(width: symbolCenter * 2 + 4 + textSize.width, height: max(symbolCenter * 2, textSize.height))
        return NSImage(size: size, flipped: false) { _ in
            let c = NSPoint(x: symbolCenter, y: size.height / 2)
            let r: CGFloat = 7
            let hexagon = NSBezierPath()
            for k in 0..<6 {
                let a = CGFloat(k) * .pi / 3
                let p = NSPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                if k == 0 { hexagon.move(to: p) } else { hexagon.line(to: p) }
            }
            hexagon.close()
            NSColor.black.withAlphaComponent(0.35).setFill()
            hexagon.fill()
            color.setStroke()
            hexagon.lineWidth = 1.5
            hexagon.stroke()
            if hasDME {
                let box = NSBezierPath(rect: NSRect(x: c.x - r - 1.5, y: c.y - r * 0.866 - 1.5,
                                                    width: 2 * r + 3, height: 2 * r * 0.866 + 3))
                box.lineWidth = 1.2
                box.stroke()
            }
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - 1.5, y: c.y - 1.5, width: 3, height: 3)).fill()
            text.draw(at: NSPoint(x: symbolCenter * 2 + 4, y: (size.height - textSize.height) / 2))
            return true
        }
    }

    /// Adds the radials and their stations, once.
    static func add(to map: MKMapView) {
        for item in requested {
            let start = item.station.position
            let bearing = item.radial + item.station.declination
            func point(_ b: Double, _ d: Double) -> CLLocationCoordinate2D {
                let p = Geo.destination(start, bearing: b, distance: d)
                return CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude)
            }
            let origin = CLLocationCoordinate2D(latitude: start.latitude, longitude: start.longitude)
            // The wedge: ± uncertainty, its far edge an arc.
            var wedge = [origin]
            for k in 0...8 {
                wedge.append(point(bearing - item.uncertainty + Double(k) * 2 * item.uncertainty / 8, item.length))
            }
            let polygon = MKPolygon(coordinates: &wedge, count: wedge.count)
            polygon.title = wedgeTitle
            map.addOverlay(polygon, level: .aboveLabels)
            var coordinates = [origin, point(bearing, item.length)]
            let line = MKPolyline(coordinates: &coordinates, count: 2)
            line.title = lineTitle
            map.addOverlay(line, level: .aboveLabels)
            map.addAnnotation(StationAnnotation(item.station))
        }
    }

    /// Where the map opens: the last radial, its station and its end.
    static var focus: MapFocus? {
        guard let item = requested.last else { return nil }
        let start = item.station.position
        let end = Geo.destination(start, bearing: item.radial + item.station.declination, distance: item.length)
        let center = LatLon(latitude: (start.latitude + end.latitude) / 2, longitude: (start.longitude + end.longitude) / 2)
        return MapFocus(id: UUID(), center: center, extent: item.length * 2, frame: true, closest: 15_000)
    }
}
