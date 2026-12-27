import AppKit
import MapKit
import SwiftUI

/// An airport of the reference table on the map, shown with the navaids.
final class AirportAnnotation: NSObject, MKAnnotation {
    let airport: Airports.Entry
    /// True bearing of the longest runway, when the thresholds are known.
    let runway: Double?
    let tier: MapAirport.Tier
    /// Drawn with its codes.
    let label: Bool
    let coordinate: CLLocationCoordinate2D

    /// Its symbol drawn off its point, a dotted line to it: a navaid is
    /// there (Algiers and its VOR/DME).
    let displaced: Bool

    init(_ airport: MapAirport, label: Bool, displaced: Bool = false) {
        self.airport = airport.entry
        runway = airport.runway
        tier = airport.tier
        self.label = label
        self.displaced = displaced
        coordinate = CLLocationCoordinate2D(latitude: airport.entry.position.latitude, longitude: airport.entry.position.longitude)
    }
}

/// An airport as the map layer needs it: the table entry, the bearing of its
/// longest runway, and how large it is.
struct MapAirport: Sendable {
    var entry: Airports.Entry
    var runway: Double?
    var tier: Tier

    /// How large an airport is, from its longest runway and whether airlines
    /// serve it (an IATA code): the larger, the further away it shows.
    enum Tier: Int, Comparable, Sendable {
        /// A runway of 3,000 m or more, and airline service: the hubs.
        case large
        /// A runway of 8,000 ft or more.
        case major
        /// Airline service, on a shorter runway.
        case served
        /// Airfields.
        case minor

        static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }

        init(runway length: Double?, served: Bool) {
            let length = length ?? 0
            self = length >= 9_800 && served ? .large : length >= 8_000 ? .major : served ? .served : .minor
        }

        /// Shown below this camera distance (metres).
        var shownBelow: Double {
            switch self {
            case .large: 5_000_000
            case .major: 1_500_000
            case .served: 700_000
            case .minor: 400_000
            }
        }

        /// Labelled below this camera distance (metres).
        var labelledBelow: Double {
            switch self {
            case .large: 2_000_000
            case .major: 800_000
            case .served, .minor: 400_000
            }
        }

        /// MapKit's priority when symbols collide: hubs over VORs, the
        /// others under them; all under aircraft and radars.
        var displayPriority: Float {
            switch self {
            case .large: 650
            case .major: 550
            case .served: 300
            case .minor: 240
            }
        }
    }

    /// Every airport of the table, read once, and those of the resolver
    /// added since.
    static var all: [MapAirport] {
        let added = Airports.added
        lock.lock()
        defer { lock.unlock() }
        if addedCount != added.count {
            addedCount = added.count
            extra = added.map(make)
        }
        return table + extra
    }

    private static func make(_ entry: Airports.Entry) -> MapAirport {
        let longest = Runways.longest(at: entry.icao)
        return MapAirport(entry: entry, runway: longest?.bearing, tier: Tier(runway: longest?.length, served: entry.iata != nil))
    }

    private static let table: [MapAirport] = Airports.all.map(make)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var extra: [MapAirport] = []
    nonisolated(unsafe) private static var addedCount = 0

    /// The closed airports (an option of the settings): the ones airlines
    /// served as such, the others as airfields; no runway known.
    static let closed: [MapAirport] = Airports.closedAirports.map { entry in
        MapAirport(entry: entry, runway: nil, tier: entry.iata != nil ? .served : .minor)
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

    /// The symbol for menus, in the text colour: the circle and its runway.
    static let toolbarIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let c = NSPoint(x: rect.midX, y: rect.midY)
            NSColor.black.set()
            let circle = NSBezierPath(ovalIn: NSRect(x: c.x - 6, y: c.y - 6, width: 12, height: 12))
            circle.lineWidth = 1.3
            circle.stroke()
            let bar = NSBezierPath(rect: NSRect(x: -1.2, y: -7.5, width: 2.4, height: 15))
            bar.transform(using: AffineTransform(rotationByDegrees: -defaultBearing))
            bar.transform(using: AffineTransform(translationByX: c.x, byY: c.y))
            bar.fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// The symbol, its runway drawn at `angle` degrees clockwise from the
    /// top of the screen.
    static func image(for airport: Airports.Entry, angle: Double, label: Bool) -> NSImage {
        image(angle: angle, text: label ? airport.icao : "", closed: airport.closed, heliport: airport.heliport)
    }

    /// How far up a displaced symbol is drawn, points.
    static let displacement: CGFloat = 28

    /// The dotted line of a displaced symbol, its colour on a dark
    /// outline, `length` points long.
    static func dottedLine(length: CGFloat, closed: Bool) -> NSImage {
        let color = closed ? NSColor(white: 0.62, alpha: 1) : NavaidSymbol.color
        return NSImage(size: NSSize(width: 6, height: length), flipped: false) { _ in
            let line = NSBezierPath()
            line.move(to: NSPoint(x: 3, y: 1.5))
            line.line(to: NSPoint(x: 3, y: length))
            line.setLineDash([2.5, 2], count: 2, phase: 0)
            line.lineCapStyle = .round
            NSColor.black.withAlphaComponent(0.6).setStroke()
            line.lineWidth = 2.6
            line.stroke()
            color.setStroke()
            line.lineWidth = 1.2
            line.stroke()
            return true
        }
    }

    /// The symbol over the top of its dotted line (from the bottom of the
    /// image to the circle).
    static func displaced(_ symbol: NSImage, closed: Bool) -> NSImage {
        let center = NavaidSymbol.center
        let stub = dottedLine(length: center - 6.5, closed: closed)
        return NSImage(size: symbol.size, flipped: false) { _ in
            stub.draw(at: NSPoint(x: center - 3, y: 0), from: .zero, operation: .sourceOver, fraction: 1)
            symbol.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }

    /// The symbol alone: a closed airport in grey, its runway crossed out;
    /// a heliport with an H in place of the runway.
    static func image(angle: Double, text: String = "", closed: Bool = false, heliport: Bool = false) -> NSImage {
        // A runway is the same both ways round.
        let degrees = heliport ? 0 : Int((angle.truncatingRemainder(dividingBy: 180) + 180).rounded()) % 180
        let key = "\(degrees)|\(text)|\(closed)|\(heliport)"
        if let image = cache[key] { return image }
        let image = GlobeView.Coordinator.rasterized(drawn(angle: Double(degrees), text: text, closed: closed, heliport: heliport))
        cache[key] = image
        return image
    }

    private static func drawn(angle: Double, text: String, closed: Bool, heliport: Bool) -> NSImage {
        let center = NavaidSymbol.center
        let color = closed ? NSColor(white: 0.62, alpha: 1) : NavaidSymbol.color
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
            color.setFill()
            if heliport {
                // An H, upright, inside the circle.
                let h = NSBezierPath()
                for x in [-3.2, 1.8] { h.appendRect(NSRect(x: c.x + x, y: c.y - 4, width: 1.4, height: 8)) }
                h.appendRect(NSRect(x: c.x - 2, y: c.y - 0.7, width: 4, height: 1.4))
                h.fill()
            } else {
                // A vertical bar of 2.6 × 16, turned clockwise by the angle.
                let bar = NSBezierPath(rect: NSRect(x: -1.3, y: -8, width: 2.6, height: 16))
                let turn = AffineTransform(rotationByDegrees: -angle)
                bar.transform(using: turn)
                bar.transform(using: AffineTransform(translationByX: c.x, byY: c.y))
                bar.fill()
            }
            if closed {
                // Crossed out, as the withdrawn navaids.
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: c.x - 5, y: c.y - 5))
                slash.line(to: NSPoint(x: c.x + 5, y: c.y + 5))
                NSColor.black.withAlphaComponent(0.8).setStroke()
                slash.lineWidth = 3
                slash.stroke()
                color.setStroke()
                slash.lineWidth = 1.4
                slash.stroke()
            }
            if !text.isEmpty {
                label.draw(at: NSPoint(x: center * 2 + 3, y: (size.height - labelSize.height) / 2))
            }
            return true
        }
    }
}

extension GlobeView.Coordinator {
    /// The airports in view, at this zoom, while the airport layer is on:
    /// the larger from further away (`MapAirport.Tier`). Called when the
    /// layer is toggled and once the camera has settled.
    func syncAirports(on map: MKMapView) {
        let distance = map.camera.centerCoordinateDistance
        let heading = map.camera.heading
        var wanted: [String: MapAirport] = [:]
        if showsAirports && distance < MapAirport.Tier.large.shownBelow {
            let visible = map.visibleMapRect
            let view = visible.insetBy(dx: -visible.size.width / 4, dy: -visible.size.height / 4)
            for airport in MapAirport.all + (showsClosedAirports ? MapAirport.closed : []) {
                guard distance < airport.tier.shownBelow else { continue }
                // the airports without airline traffic (no IATA code) unless
                // left aside; the closed ones have their own option
                // (and the heliports, of their own option too)
                guard showsNonCommercialAirports || airport.entry.iata != nil || airport.entry.closed
                    || airport.entry.heliport else { continue }
                let point = MKMapPoint(CLLocationCoordinate2D(latitude: airport.entry.position.latitude, longitude: airport.entry.position.longitude))
                if view.contains(point) { wanted[airport.entry.id] = airport }
            }
        }
        // The runways turn with the map.
        let turned = abs(heading - airportHeading) > 1
        func labelled(_ tier: MapAirport.Tier) -> Bool { distance < tier.labelledBelow }
        // An airport whose reference point is a navaid's (Algiers and its
        // VOR/DME): its symbol off the point, a dotted line to it; the
        // navaid's where it is.
        let navaidPoints = navaidAnnotations.values.map(\.navaid.position)
        let displaced = Set(wanted.compactMap { id, airport in
            navaidPoints.contains { Geo.distance($0, airport.entry.position) < 300 } ? id : nil
        })
        let stale = airportAnnotations.filter { id, annotation in
            wanted[id] == nil || annotation.label != labelled(annotation.tier) || turned
                || annotation.displaced != displaced.contains(id)
        }
        if !stale.isEmpty {
            map.removeAnnotations(Array(stale.values))
            for id in stale.keys { airportAnnotations[id] = nil }
        }
        airportHeading = heading
        var added: [AirportAnnotation] = []
        for (id, airport) in wanted where airportAnnotations[id] == nil {
            let annotation = AirportAnnotation(airport, label: labelled(airport.tier), displaced: displaced.contains(id))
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
        let symbol = AirportSymbol.image(for: annotation.airport, angle: angle, label: annotation.label)
        let image = annotation.displaced ? AirportSymbol.displaced(symbol, closed: annotation.airport.closed) : symbol
        view.image = image
        // the point of the airport where its symbol's centre is, or where
        // the dotted line ends
        view.centerOffset = CGPoint(x: image.size.width / 2 - NavaidSymbol.center,
                                    y: annotation.displaced ? -AirportSymbol.displacement : 0)
        view.displayPriority = MKFeatureDisplayPriority(rawValue: annotation.tier.displayPriority)
        view.zPriority = .min
        view.collisionMode = .rectangle
        if annotation.displaced {
            // The rest of the line, down to the point, outside the view:
            // the symbol alone collides with the others (not with the
            // navaid under it), and the line goes with it.
            let below = AirportSymbol.displacement - NavaidSymbol.center
            let line = CALayer()
            line.contents = AirportSymbol.dottedLine(length: below, closed: annotation.airport.closed)
            line.frame = CGRect(x: NavaidSymbol.center - 3, y: view.isFlipped ? image.size.height : -below,
                                width: 6, height: below)
            view.wantsLayer = true
            view.layer?.masksToBounds = false
            view.layer?.addSublayer(line)
        }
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

/// An annotation view that reports the pointer entering and leaving it.
final class HoverAnnotationView: MKAnnotationView {
    var onHover: (Bool) -> Void = { _ in }
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) { onHover(false) }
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
        var parts = [airport.closed ? "closed airport" : airport.heliport ? "heliport" : "airport"]
        if !airport.country.isEmpty { parts.append(airport.country) }
        if let altitude = airport.altitude { parts.append("\(altitude.formatted(.number.precision(.fractionLength(0)))) ft") }
        return parts.joined(separator: " · ")
    }
}
