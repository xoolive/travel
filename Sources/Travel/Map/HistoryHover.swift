import AppKit
import MapKit
import SwiftUI

/// The trip under the mouse on the history map: its line drawn over the
/// others, and a card beside the pointer.
final class HistoryHighlight: MKMultiPolyline {}

/// What the card says of the trip hovered; `others`: the other trips
/// within reach (a bundled stream).
struct HistoryTripCard: View {
    let line: HistoryMap.Line
    let others: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(line.title).font(.callout.weight(.semibold).monospaced())
                Text(line.route).font(.callout.monospaced())
            }
            Text(line.date).font(.caption)
            if let aircraft = line.aircraft {
                Text(aircraft).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if let runways = line.runways {
                Text(runways).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if line.circle {
                Text("No trajectory: great circle").font(.caption2).foregroundStyle(.secondary)
            }
            if others > 0 {
                Text("+\(others) other flight\(others == 1 ? "" : "s") here")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.quaternary))
        .fixedSize()
    }
}

/// Lets the mouse through to the map.
final class PassThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension GlobeView.Coordinator {
    /// Pixels from a line within which it is hovered.
    static let historyHoverReach = 6.0

    /// Follows the mouse over the map (the tracking area's owner).
    @objc(mouseMoved:) func mouseMoved(with event: NSEvent) {
        guard let map = trackedMap else { return }
        let point = map.convert(event.locationInWindow, from: nil)
        hoverHistory(at: point, on: map)
        hoverAlternate(at: point, on: map)
    }

    @objc(mouseExited:) func mouseExited(with event: NSEvent) {
        guard let map = trackedMap else { return }
        hoverHistory(at: nil, on: map)
        hoverAlternate(at: nil, on: map)
    }

    /// The tracking area that sends the mouse's moves here.
    func trackMouse(on map: MKMapView) {
        trackedMap = map
        map.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    /// The line nearest `point` within reach, at the bundling step drawn
    /// now, and how many other lines are within reach.
    func hoverHistory(at point: CGPoint?, on map: MKMapView) {
        guard let point, let geometry = historyMapOverlay?.geometry, map.bounds.contains(point),
              !(map.hitTest(map.superview.map { map.convert(point, to: $0) } ?? point) is MKAnnotationView)
        else { return showHistoryHover(nil, others: 0, on: map) }
        let zoomScale = map.bounds.width / map.visibleMapRect.size.width
        let reach = Self.historyHoverReach / zoomScale
        let here = MKMapPoint(map.convert(point, toCoordinateFrom: map))
        let p = CGPoint(x: here.x, y: here.y)
        let step = HistoryMapRenderer.mixStep(zoomScale, geometry.settings)
        let chunks = (step < geometry.streams.count ? geometry.streams[step] : []) + geometry.circles
        var nearest: [Int32: Double] = [:]
        for chunk in chunks where chunk.line >= 0 && chunk.bounds.insetBy(dx: -reach, dy: -reach).contains(p) {
            for (a, b) in zip(chunk.points, chunk.points.dropFirst()) {
                let d = Self.distance(p, a, b)
                if d < reach, d < nearest[chunk.line] ?? .infinity { nearest[chunk.line] = d }
            }
        }
        guard let (line, _) = nearest.min(by: { $0.value < $1.value }), Int(line) < geometry.lines.count else {
            return showHistoryHover(nil, others: 0, on: map)
        }
        let highlight = chunks.filter { $0.line == line }
        showHistoryHover((Int(line), geometry.lines[Int(line)], highlight), others: nearest.count - 1, on: map, at: point)
    }

    private static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let l2 = dx * dx + dy * dy
        let f = l2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2)) : 0
        return hypot(p.x - a.x - f * dx, p.y - a.y - f * dy)
    }

    private func showHistoryHover(_ hovered: (index: Int, line: HistoryMap.Line, chunks: [HistoryMapGeometry.Chunk])?,
                                  others: Int, on map: MKMapView, at point: CGPoint = .zero) {
        guard let hovered else {
            historyHoverCard?.removeFromSuperview()
            historyHoverCard = nil
            if let historyHighlight { map.removeOverlay(historyHighlight) }
            historyHighlight = nil
            historyHovered = nil
            return
        }
        // The line drawn over the others, once per trip hovered.
        if historyHovered != hovered.index {
            historyHovered = hovered.index
            if let historyHighlight { map.removeOverlay(historyHighlight) }
            let polylines = hovered.chunks.map { chunk in
                MKPolyline(points: chunk.points.map { MKMapPoint(x: $0.x, y: $0.y) }, count: chunk.points.count)
            }
            let highlight = HistoryHighlight(polylines)
            map.addOverlay(highlight, level: .aboveLabels)
            historyHighlight = highlight
        }
        let card: PassThroughHostingView<HistoryTripCard>
        if let shown = historyHoverCard {
            card = shown
            card.rootView = HistoryTripCard(line: hovered.line, others: others)
        } else {
            card = PassThroughHostingView(rootView: HistoryTripCard(line: hovered.line, others: others))
            map.addSubview(card)
            historyHoverCard = card
        }
        // Below and right of the pointer, kept inside the map.
        let size = card.fittingSize
        var x = point.x + 14
        if x + size.width > map.bounds.maxX - 8 { x = point.x - 14 - size.width }
        var y = map.isFlipped ? point.y + 14 : point.y - 14 - size.height
        y = max(map.bounds.minY + 8, min(map.bounds.maxY - size.height - 8, y))
        card.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    func historyHighlightRenderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        guard let highlight = overlay as? HistoryHighlight else { return nil }
        let renderer = MKMultiPolylineRenderer(multiPolyline: highlight)
        renderer.strokeColor = NSColor(calibratedRed: 1, green: 0.45, blue: 0.75, alpha: 1)
        renderer.lineWidth = 2.6
        renderer.lineCap = .round
        renderer.lineJoin = .round
        return renderer
    }
}
