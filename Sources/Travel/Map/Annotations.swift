import AppKit
import MapKit

final class TargetAnnotation: NSObject, MKAnnotation {
    let id: String
    let kind: Kind
    @objc dynamic var coordinate: CLLocationCoordinate2D
    /// Degrees; nil when the direction is unknown.
    var track: Double?
    /// Silhouette in the aircraft icon set.
    var symbol: Int
    /// Shown when the pointer is over the icon.
    var summary: HoverCard.Content
    /// Interrogated by the interrogator under the pointer.
    var highlighted = false
    /// Where the other source (Flightradar24) places it: drawn faded.
    var isAlternate: Bool { id.hasSuffix(Dataset.alternateSuffix) }
    var iconKey = -1

    init(
        id: String, kind: Kind, coordinate: CLLocationCoordinate2D, track: Double?, symbol: Int,
        summary: HoverCard.Content
    ) {
        self.id = id
        self.kind = kind
        self.coordinate = coordinate
        self.track = track
        self.symbol = symbol
        self.summary = summary
    }
}

/// An icon that reports when the pointer enters or leaves it. A click
/// released where it went down selects it; a drag from it pans the map.
final class TargetView: MKAnnotationView {
    var onHover: (TargetAnnotation?) -> Void = { _ in }
    var onClick: (TargetView) -> Void = { _ in }
    private var area: NSTrackingArea?
    private var down: NSPoint?
    private var dragging = false

    override func mouseDown(with event: NSEvent) {
        down = event.locationInWindow
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down else { return }
        let here = event.locationInWindow
        if !dragging, hypot(here.x - down.x, here.y - down.y) < 4 { return }
        dragging = true
        // The map under it, moved as a drag on it would.
        var ancestor = superview
        while let view = ancestor, !(view is MKMapView) { ancestor = view.superview }
        guard let map = ancestor as? MKMapView else { return }
        let up: CGFloat = map.isFlipped ? -1 : 1
        let center = CGPoint(x: map.bounds.midX - event.deltaX, y: map.bounds.midY + up * event.deltaY)
        map.setCenter(map.convert(center, toCoordinateFrom: map), animated: false)
    }

    override func mouseUp(with event: NSEvent) {
        defer { down = nil; dragging = false }
        if down != nil, !dragging { onClick(self) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHover(annotation as? TargetAnnotation)
    }

    override func mouseExited(with event: NSEvent) {
        onHover(nil)
    }
}

/// An interrogator at its candidate site.
final class RadarAnnotation: NSObject, MKAnnotation {
    var mark: RadarMark
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: mark.position.latitude, longitude: mark.position.longitude)
    }

    init(_ mark: RadarMark) { self.mark = mark }
}

/// A radar badge that reports hovering and can blink with its antenna.
final class RadarView: MKAnnotationView {
    var onHover: ([String]) -> Void = { _ in }
    private var area: NSTrackingArea?
    private var blinkPeriod: Double?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onHover((annotation as? RadarAnnotation)?.mark.codes ?? []) }
    override func mouseExited(with event: NSEvent) { onHover([]) }

    /// Fades out and back once per rotation of the antenna.
    func blink(every period: Double?) {
        guard period != blinkPeriod else { return }
        blinkPeriod = period
        wantsLayer = true
        layer?.removeAnimation(forKey: "blink")
        guard let period else { return }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 1
        animation.toValue = 0.15
        animation.duration = period / 2
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer?.add(animation, forKey: "blink")
    }
}

/// An active receiver (Beast, SeRo sensor) where it stands.
struct ReceiverMark: Equatable, Sendable {
    struct Statistics: Equatable, Sendable {
        var messages: Int
        var aircraft: Int
    }

    var id: String
    var name: String
    var position: LatLon
    var connected: Bool
    /// "Beast · WebSocket", "SeRo sensor"…
    var kind: String = ""
    var address: String = ""
    var altitude: Double?
    var serial: UInt64 = 0
    var statistics: Statistics?

    /// Changes that redraw the icon (not the statistics).
    func sameIcon(as other: ReceiverMark) -> Bool {
        id == other.id && position == other.position && connected == other.connected && name == other.name
    }
}

final class ReceiverAnnotation: NSObject, MKAnnotation {
    var mark: ReceiverMark
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: mark.position.latitude, longitude: mark.position.longitude)
    }
    var title: String? { mark.name }

    init(_ mark: ReceiverMark) { self.mark = mark }
}

/// A receiver's icon, with a small card while the pointer is on it: its
/// name, its aircraft, its messages per second.
final class ReceiverView: MKAnnotationView {
    private var area: NSTrackingArea?
    private let card = NSVisualEffectView()
    private let label = NSTextField(labelWithString: "")
    private var hovered = false

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        wantsLayer = true
        layer?.masksToBounds = false
        card.material = .hudWindow
        card.blendingMode = .withinWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 8
        card.layer?.masksToBounds = true
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        label.maximumNumberOfLines = 3
        card.addSubview(label)
        card.isHidden = true
        addSubview(card)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        refresh()
        card.isHidden = false
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        card.isHidden = true
    }

    /// The card's text again (every second, with the statistics).
    func refresh() {
        guard hovered, let mark = (annotation as? ReceiverAnnotation)?.mark else { return }
        let text = NSMutableAttributedString(string: mark.name, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        let detail: String
        if let statistics = mark.statistics {
            detail = "\n\(statistics.aircraft) aircraft · \(statistics.messages) msg/s"
        } else {
            detail = mark.connected ? "\nNothing heard yet" : "\nConnecting…"
        }
        text.append(NSAttributedString(string: detail, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.75),
        ]))
        label.attributedStringValue = text
        let size = label.fittingSize
        label.frame = NSRect(x: 8, y: 5, width: size.width, height: size.height)
        let cardSize = NSSize(width: size.width + 16, height: size.height + 10)
        card.frame = NSRect(x: (bounds.width - cardSize.width) / 2, y: bounds.height + 4,
                            width: cardSize.width, height: cardSize.height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // The card does not catch the pointer: only the icon does.
        let view = super.hitTest(point)
        return view === card || view === label ? nil : view
    }
}
