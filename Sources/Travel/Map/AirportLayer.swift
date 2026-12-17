import AppKit
import MapKit
import SwiftUI

/// An airport of the reference table on the map, shown with the navaids.
final class AirportAnnotation: NSObject, MKAnnotation {
    let airport: Airports.Entry
    /// True bearing of the longest runway, when the thresholds are known.
    let runway: Double?
    let isMajor: Bool
    let coordinate: CLLocationCoordinate2D

    init(_ airport: MapAirport) {
        self.airport = airport.entry
        runway = airport.runway
        isMajor = airport.isMajor
        coordinate = CLLocationCoordinate2D(latitude: airport.entry.position.latitude, longitude: airport.entry.position.longitude)
    }
}

/// An airport as the map layer needs it: the table entry, the bearing of its
/// longest runway, and whether it is a large one.
struct MapAirport: Sendable {
    var entry: Airports.Entry
    var runway: Double?
    /// A runway of 8,000 ft or more: shown from further away.
    var isMajor: Bool

    /// Every airport of the table, read once.
    static let all: [MapAirport] = Airports.all.map { entry in
        let longest = Runways.longest(at: entry.icao)
        return MapAirport(entry: entry, runway: longest?.bearing, isMajor: (longest?.length ?? 0) >= 8_000)
    }
}

/// The airport symbol of the traffic library (`symbol_svg("airport")`): a
/// shaded circle crossed by a runway, here along the longest runway when it
/// is known, else at -40° as in traffic.
@MainActor
enum AirportSymbol {
    /// The runway of traffic's symbol: a vertical bar rotated by -40°.
    static let defaultBearing = 320.0

    private static var cache: [String: NSImage] = [:]

    /// The symbol, its runway drawn at `angle` degrees clockwise from the
    /// top of the screen.
    static func image(for airport: Airports.Entry, angle: Double, label: Bool) -> NSImage {
        let text = label ? airport.icao : ""
        // A runway is the same both ways round.
        let degrees = Int((angle.truncatingRemainder(dividingBy: 180) + 180).rounded()) % 180
        let key = "\(degrees)|\(text)"
        if let image = cache[key] { return image }
        let image = GlobeView.Coordinator.rasterized(drawn(angle: Double(degrees), text: text))
        cache[key] = image
        return image
    }

    private static func drawn(angle: Double, text: String) -> NSImage {
        let center = NavaidSymbol.center
        let color = NavaidSymbol.color
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        let label = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color,
            .strokeColor: NSColor.black.withAlphaComponent(0.8), .strokeWidth: -3.0,
        ])
        let labelSize = text.isEmpty ? .zero : label.size()
        let size = NSSize(width: center * 2 + (text.isEmpty ? 0 : 3 + ceil(labelSize.width)), height: center * 2)
        return NSImage(size: size, flipped: false) { _ in
            let c = NSPoint(x: center, y: center)
            let circle = NSBezierPath(ovalIn: NSRect(x: c.x - 6.5, y: c.y - 6.5, width: 13, height: 13))
            NSColor.black.withAlphaComponent(0.35).setFill()
            circle.fill()
            color.setStroke()
            circle.lineWidth = 1.4
            circle.stroke()
            // A vertical bar of 2.6 × 16, turned clockwise by the angle.
            let bar = NSBezierPath(rect: NSRect(x: -1.3, y: -8, width: 2.6, height: 16))
            let turn = AffineTransform(rotationByDegrees: -angle)
            bar.transform(using: turn)
            bar.transform(using: AffineTransform(translationByX: c.x, byY: c.y))
            color.setFill()
            bar.fill()
            if !text.isEmpty {
                label.draw(at: NSPoint(x: center * 2 + 3, y: (size.height - labelSize.height) / 2))
            }
            return true
        }
    }
}

extension GlobeView.Coordinator {
    /// Above this camera distance (metres), no airport; below the second,
    /// the airports without a long runway too; below the third, the labels.
    static let airportsBelow = 1_500_000.0
    static let minorAirportsBelow = 400_000.0
    static let airportLabelsBelow = 600_000.0

    /// The airports in view, at this zoom, while the navaid layer is on:
    /// called when the layer is toggled and once the camera has settled.
    func syncAirports(on map: MKMapView) {
        let distance = map.camera.centerCoordinateDistance
        let labels = distance < Self.airportLabelsBelow
        let heading = map.camera.heading
        var wanted: [String: MapAirport] = [:]
        if showsAirports && distance < Self.airportsBelow {
            let visible = map.visibleMapRect
            let view = visible.insetBy(dx: -visible.size.width / 4, dy: -visible.size.height / 4)
            for airport in MapAirport.all {
                guard airport.isMajor || distance < Self.minorAirportsBelow else { continue }
                let point = MKMapPoint(CLLocationCoordinate2D(latitude: airport.entry.position.latitude, longitude: airport.entry.position.longitude))
                if view.contains(point) { wanted[airport.entry.icao] = airport }
            }
        }
        // The runways turn with the map.
        let turned = abs(heading - airportHeading) > 1
        let stale = airportAnnotations.filter { id, _ in wanted[id] == nil || airportLabels != labels || turned }
        if !stale.isEmpty {
            map.removeAnnotations(Array(stale.values))
            for id in stale.keys { airportAnnotations[id] = nil }
        }
        airportLabels = labels
        airportHeading = heading
        var added: [AirportAnnotation] = []
        for (id, airport) in wanted where airportAnnotations[id] == nil {
            let annotation = AirportAnnotation(airport)
            airportAnnotations[id] = annotation
            added.append(annotation)
        }
        if !added.isEmpty { map.addAnnotations(added) }
    }

    func airportView(_ annotation: AirportAnnotation, on map: MKMapView) -> MKAnnotationView {
        let view = AirportView(annotation: annotation, reuseIdentifier: nil)
        view.onHover = { [weak self, weak map] hovered in
            guard let self, let map else { return }
            self.showHoverCard(hovered.map { AirportHoverContent(airport: $0.airport, runway: $0.runway) },
                               at: hovered?.coordinate, on: map)
        }
        let angle = (annotation.runway ?? AirportSymbol.defaultBearing) - airportHeading
        let image = AirportSymbol.image(for: annotation.airport, angle: angle, label: airportLabels)
        view.image = image
        view.centerOffset = CGPoint(x: image.size.width / 2 - NavaidSymbol.center, y: 0)
        // Large airports just under the VORs when crowded, the others under
        // the DMEs; all under aircraft and radars.
        view.displayPriority = MKFeatureDisplayPriority(rawValue: annotation.isMajor ? 550 : 240)
        view.zPriority = .min
        view.collisionMode = .rectangle
        return view
    }
}

/// An airport symbol that reports the pointer entering and leaving it.
final class AirportView: MKAnnotationView {
    var onHover: (AirportAnnotation?) -> Void = { _ in }
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onHover(annotation as? AirportAnnotation) }
    override func mouseExited(with event: NSEvent) { onHover(nil) }
}

/// The small card over a hovered airport, as traffic's `airport_card`: the
/// symbol, ICAO and IATA codes, name, then "airport · country · altitude".
struct AirportHoverContent: View {
    let airport: Airports.Entry
    let runway: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(nsImage: AirportSymbol.image(for: airport, angle: runway ?? AirportSymbol.defaultBearing, label: false))
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                Text(airport.icao)
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                if let iata = airport.iata {
                    Text(iata)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            Text(airport.name).font(.system(size: 12, weight: .medium))
            Text(caption)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .fixedSize()
    }

    /// "airport · France · 499 ft", without what is unknown.
    private var caption: String {
        var parts = ["airport"]
        if !airport.country.isEmpty { parts.append(airport.country) }
        if let altitude = airport.altitude { parts.append("\(altitude.formatted(.number.precision(.fractionLength(0)))) ft") }
        return parts.joined(separator: " · ")
    }
}
