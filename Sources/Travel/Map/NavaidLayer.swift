import AppKit
import MapKit
import SwiftUI

/// A radio navigation aid on the map.
final class NavaidAnnotation: NSObject, MKAnnotation {
    let navaid: Navaid
    let coordinate: CLLocationCoordinate2D

    init(_ navaid: Navaid) {
        self.navaid = navaid
        coordinate = CLLocationCoordinate2D(latitude: navaid.position.latitude, longitude: navaid.position.longitude)
    }
}

/// Chart symbols, as on ICAO charts: a hexagon with a dot for a VOR, boxed for
/// a VOR-DME, with three tabs for a VORTAC; a box for a DME, tabs alone for a
/// TACAN. What has been withdrawn is drawn dashed and grey: Orly's DME keeps
/// its box, its former VOR a grey dashed hexagon.
@MainActor
enum NavaidSymbol {
    static let color = NSColor(calibratedRed: 0.35, green: 0.68, blue: 0.98, alpha: 1)
    static let gone = NSColor(calibratedWhite: 0.6, alpha: 0.9)
    /// The symbol's centre, from the image's left edge.
    static let center: CGFloat = 11

    private static var cache: [String: NSImage] = [:]

    static func image(for navaid: Navaid, label: Bool, selected: Bool) -> NSImage {
        let text = label ? navaid.ident : ""
        let key = "\(navaid.kind.rawValue)|\(navaid.status)|\(text)|\(selected)"
        if let image = cache[key] { return image }
        let image = GlobeView.Coordinator.rasterized(drawn(navaid, text: text, selected: selected))
        cache[key] = image
        return image
    }

    /// The VOR-DME symbol for the toolbar: a template image, tinted with the
    /// button's state like an SF Symbol.
    static let toolbarIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let c = NSPoint(x: rect.midX, y: rect.midY)
            let r: CGFloat = 5.6
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let box = NSBezierPath(rect: NSRect(x: c.x - r - 1.6, y: c.y - r * 0.87 - 1.6, width: 2 * r + 3.2, height: 2 * r * 0.87 + 3.2))
            box.lineWidth = 1.3
            box.stroke()
            let hexagon = NSBezierPath()
            for k in 0..<6 {
                let a = CGFloat(k) * .pi / 3
                let p = NSPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                if k == 0 { hexagon.move(to: p) } else { hexagon.line(to: p) }
            }
            hexagon.close()
            hexagon.lineWidth = 1.3
            hexagon.stroke()
            NSBezierPath(ovalIn: NSRect(x: c.x - 1.4, y: c.y - 1.4, width: 2.8, height: 2.8)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    private static func drawn(_ navaid: Navaid, text: String, selected: Bool) -> NSImage {
        let withdrawn = navaid.isWithdrawn
        let vorGone = withdrawn || navaid.isVORWithdrawn
        let main = withdrawn ? gone : color
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        let label = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: main,
            .strokeColor: NSColor.black.withAlphaComponent(0.8), .strokeWidth: -3.0,
        ])
        let labelSize = text.isEmpty ? .zero : label.size()
        let size = NSSize(width: center * 2 + (text.isEmpty ? 0 : 3 + ceil(labelSize.width)), height: center * 2)
        return NSImage(size: size, flipped: false) { _ in
            let c = NSPoint(x: center, y: center)
            let r: CGFloat = 6.5
            func hexagon() -> NSBezierPath {
                let path = NSBezierPath()
                for k in 0..<6 {
                    let a = CGFloat(k) * .pi / 3
                    let p = NSPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                    if k == 0 { path.move(to: p) } else { path.line(to: p) }
                }
                path.close()
                return path
            }
            if selected {
                NSColor.white.withAlphaComponent(0.25).setFill()
                NSBezierPath(ovalIn: NSRect(x: c.x - 10.5, y: c.y - 10.5, width: 21, height: 21)).fill()
            }
            let kind = navaid.kind
            // The box of a DME (alone or with a VOR).
            if kind == .dme || kind == .vorDME {
                let box = NSBezierPath(rect: NSRect(x: c.x - r - 1.5, y: c.y - r * 0.87 - 1.5, width: 2 * r + 3, height: 2 * r * 0.87 + 3))
                NSColor.black.withAlphaComponent(0.35).setFill()
                box.fill()
                main.setStroke()
                box.lineWidth = 1.3
                box.stroke()
            }
            // Three tabs on alternate sides: TACAN, and the TACAN part of a VORTAC.
            if kind == .tacan || kind == .vortac {
                main.setFill()
                for k in [0, 2, 4] {
                    let a = (CGFloat(k) + 0.5) * .pi / 3
                    let mid = NSPoint(x: c.x + r * 0.87 * cos(a), y: c.y + r * 0.87 * sin(a))
                    let tab = NSBezierPath()
                    let along = NSPoint(x: -sin(a) * r / 2, y: cos(a) * r / 2)
                    let out = NSPoint(x: cos(a) * 3.5, y: sin(a) * 3.5)
                    tab.move(to: NSPoint(x: mid.x - along.x, y: mid.y - along.y))
                    tab.line(to: NSPoint(x: mid.x + along.x, y: mid.y + along.y))
                    tab.line(to: NSPoint(x: mid.x + along.x + out.x, y: mid.y + along.y + out.y))
                    tab.line(to: NSPoint(x: mid.x - along.x + out.x, y: mid.y - along.y + out.y))
                    tab.close()
                    tab.fill()
                }
            }
            // The hexagon of a VOR, dashed and grey once withdrawn. A DME
            // whose VOR was withdrawn shows it too.
            if kind.hasVOR || navaid.isVORWithdrawn {
                let path = hexagon()
                if !vorGone {
                    NSColor.black.withAlphaComponent(0.35).setFill()
                    path.fill()
                }
                (vorGone ? gone : color).setStroke()
                path.lineWidth = 1.4
                if vorGone { path.setLineDash([2, 1.5], count: 2, phase: 0) }
                path.stroke()
            }
            main.setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - 1.5, y: c.y - 1.5, width: 3, height: 3)).fill()
            if withdrawn {
                gone.setStroke()
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: c.x - 8, y: c.y - 8))
                slash.line(to: NSPoint(x: c.x + 8, y: c.y + 8))
                slash.lineWidth = 1.2
                slash.stroke()
            }
            if !text.isEmpty {
                label.draw(at: NSPoint(x: center * 2 + 3, y: (size.height - labelSize.height) / 2))
            }
            return true
        }
    }

    /// "AIRAC 2612", "VOR withdrawn after AIRAC 1910".
    static func statusText(_ navaid: Navaid) -> String {
        switch navaid.status {
        case .current: navaid.airacCycle.map { "AIRAC \($0)" } ?? "in the AIRAC data"
        case .unlisted: "not in the AIRAC data"
        case .vorWithdrawn(let seen) where seen.isEmpty: "VOR withdrawn"
        case .vorWithdrawn(let seen): "VOR withdrawn after AIRAC \(seen)"
        case .withdrawn(let seen): "withdrawn after AIRAC \(seen)"
        }
    }
}

extension GlobeView.Coordinator {
    /// Above this camera distance (metres), no navaid; below the second, the
    /// DMEs and TACANs too; below the third, the labels.
    static let navaidsBelow = 4_000_000.0
    static let dmesBelow = 1_200_000.0
    static let navaidLabelsBelow = 600_000.0

    /// The navaids in view, at this zoom: called when the list changes and
    /// once the camera has settled.
    func syncNavaids(on map: MKMapView) {
        let distance = map.camera.centerCoordinateDistance
        let labels = distance < Self.navaidLabelsBelow
        var wanted: [String: Navaid] = [:]
        if distance < Self.navaidsBelow {
            let visible = map.visibleMapRect
            let view = visible.insetBy(dx: -visible.size.width / 4, dy: -visible.size.height / 4)
            for navaid in navaids {
                guard navaid.kind.hasVOR || navaid.isVORWithdrawn || distance < Self.dmesBelow else { continue }
                let point = MKMapPoint(CLLocationCoordinate2D(latitude: navaid.position.latitude, longitude: navaid.position.longitude))
                if view.contains(point) { wanted[navaid.id] = navaid }
            }
        }
        let stale = navaidAnnotations.filter { id, _ in wanted[id] == nil || navaidLabels != labels }
        if !stale.isEmpty {
            map.removeAnnotations(Array(stale.values))
            for id in stale.keys { navaidAnnotations[id] = nil }
        }
        navaidLabels = labels
        // The selection drawn again in the views themselves: an annotation
        // removed and added again while MapKit handles its click was left
        // invisible (until closed).
        if shownSelectedNavaid != selectedNavaid {
            for id in [shownSelectedNavaid, selectedNavaid].compactMap({ $0 }) {
                guard let annotation = navaidAnnotations[id], let view = map.view(for: annotation) else { continue }
                styleNavaidView(view, annotation.navaid)
            }
        }
        shownSelectedNavaid = selectedNavaid
        var added: [NavaidAnnotation] = []
        for (id, navaid) in wanted where navaidAnnotations[id] == nil {
            let annotation = NavaidAnnotation(navaid)
            navaidAnnotations[id] = annotation
            added.append(annotation)
        }
        if !added.isEmpty { map.addAnnotations(added) }
    }

    func navaidView(_ annotation: NavaidAnnotation, on map: MKMapView) -> MKAnnotationView {
        let view = NavaidView(annotation: annotation, reuseIdentifier: nil)
        view.onHover = { [weak self, weak map] hovered in
            guard let self, let map else { return }
            self.hoverNavaid(hovered, on: map)
        }
        styleNavaidView(view, annotation.navaid)
        view.zPriority = .min
        view.collisionMode = .rectangle
        return view
    }

    /// The symbol of a navaid, selected or not, and its priority.
    func styleNavaidView(_ view: MKAnnotationView, _ navaid: Navaid) {
        let image = NavaidSymbol.image(for: navaid, label: navaidLabels, selected: navaid.id == selectedNavaid)
        view.image = image
        view.centerOffset = CGPoint(x: image.size.width / 2 - NavaidSymbol.center, y: 0)
        // VORs before DMEs when crowded; under aircraft and radars.
        view.displayPriority = navaid.id == selectedNavaid ? .required
            : navaid.kind.hasVOR && !navaid.isWithdrawn ? MKFeatureDisplayPriority(rawValue: 600) : .defaultLow
    }
}

/// A navaid symbol that reports the pointer entering and leaving it.
final class NavaidView: MKAnnotationView {
    var onHover: (NavaidAnnotation?) -> Void = { _ in }
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onHover(annotation as? NavaidAnnotation) }
    override func mouseExited(with event: NSEvent) { onHover(nil) }
}

/// The small card over a hovered navaid: symbol, identifier, frequency,
/// name and kind (the card opened by a click has the rest).
struct NavaidHoverContent: View {
    let navaid: Navaid

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(nsImage: NavaidSymbol.image(for: navaid, label: false, selected: false))
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                Text(navaid.ident)
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .strikethrough(navaid.isWithdrawn)
                if let tuning = navaid.tuning(unit: true) {
                    Text(tuning)
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text(navaid.name).font(.system(size: 12, weight: .medium))
            Text(kindText)
                .font(.system(size: 10.5))
                .foregroundStyle(navaid.isWithdrawn || navaid.isVORWithdrawn ? Color.orange : Color.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .fixedSize()
    }

    private var kindText: String {
        if navaid.isWithdrawn { return "\(navaid.kind.rawValue) · withdrawn" }
        if navaid.isVORWithdrawn { return "\(navaid.kind == .vortac ? "TACAN" : "DME") · VOR withdrawn" }
        return navaid.kind.rawValue
    }
}

extension GlobeView.Coordinator {
    func hoverNavaid(_ annotation: NavaidAnnotation?, on map: MKMapView) {
        showHoverCard(annotation.map { NavaidHoverContent(navaid: $0.navaid) }, at: annotation?.coordinate, on: map)
    }

    /// The card of a hovered symbol (navaid, airport), or none: a dark
    /// translucent panel beside the symbol, on its right.
    func showHoverCard(_ content: (some View)?, at coordinate: CLLocationCoordinate2D?, on map: MKMapView) {
        navaidHoverCard?.removeFromSuperview()
        navaidHoverCard = nil
        guard let content, let coordinate else { return }
        let card = NSVisualEffectView()
        card.material = .hudWindow
        card.blendingMode = .withinWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 9
        card.layer?.masksToBounds = true
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        let host = NSHostingView(rootView: content.environment(\.colorScheme, .dark))
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        card.addSubview(host)
        let point = map.convert(coordinate, toPointTo: map)
        // Beside the symbol, on its right.
        card.frame = NSRect(x: point.x + NavaidSymbol.center + 4, y: point.y - size.height / 2, width: size.width, height: size.height)
        map.addSubview(card)
        navaidHoverCard = card
    }
}
