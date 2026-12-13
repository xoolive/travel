import SwiftUI

/// Airport connections laid out by initial bearing and distance from the origin.
struct AirportConnectionsRose: View {
    struct Destination {
        let code: String
        let count: Int
        let bearing: Double
        let distanceKm: Double

        init?(code: String, count: Int, origin: LatLon, position: LatLon) {
            let distance = Geo.distance(origin, position) / 1000
            guard distance.isFinite, distance > 0 else { return nil }
            self.code = code
            self.count = count
            bearing = Geo.bearing(origin, position)
            distanceKm = distance
        }

        var label: String { "\(code) \(count.formatted())" }
    }

    struct Sector {
        let destination: Destination
        let intensity: Double
        let tip: CGPoint
        let path: Path
    }

    let origin: String
    let destinations: [Destination]

    private static let hub = 12.0

    var body: some View {
        Canvas { context, size in
            draw(in: context, size: size)
        }
        .aspectRatio(1.2, contentMode: .fit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Connections from \(origin)")
        .accessibilityValue(destinations.map(\.label).joined(separator: ", "))
        .help("Direction and distance from \(origin). Brighter sectors indicate more flights.")
    }

    private func draw(in context: GraphicsContext, size: CGSize) {
        let bounds = CGRect(origin: .zero, size: size)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let sectors = Self.sectors(for: destinations, in: bounds)
        guard !sectors.isEmpty else { return }
        func color(_ t: Double) -> Color { Color(red: 0.45 + 0.39 * t, green: 0.75 + 0.19 * t, blue: 1) }
        func text(_ title: String, color: Color) -> Text {
            Text(title).font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(color)
        }

        // The labels do not determine what is plotted. Draw longer sectors first,
        // so nearby connections in the same direction still get an edge of their own.
        for sector in sectors.sorted(by: { $0.destination.distanceKm > $1.destination.distanceKm }) {
            context.fill(sector.path, with: .color(color(sector.intensity).opacity(0.30 + 0.50 * sector.intensity)))
            context.stroke(sector.path, with: .color(color(0).opacity(0.55)), lineWidth: 0.5)
        }
        let hub = Self.hub
        let marker = CGRect(x: center.x - hub, y: center.y - hub, width: 2 * hub, height: 2 * hub)
        context.fill(Path(ellipseIn: marker), with: .color(color(0).opacity(0.13)))
        context.draw(text(origin, color: color(1)), at: center)

        let labels = sectors.map { context.resolve(text($0.destination.label, color: color($0.intensity))) }
        let measures = labels.map { label in
            let measured = label.measure(in: size)
            return CGSize(width: measured.width + 4, height: measured.height + 2)
        }
        let frames = Self.labelFrames(for: sectors, sizes: measures, in: bounds.insetBy(dx: 4, dy: 4),
                                      hub: marker.insetBy(dx: -2, dy: -2))
        var lettering = context
        lettering.addFilter(.shadow(color: .black.opacity(0.7), radius: 1))
        for (label, frame) in zip(labels, frames) {
            if let frame { lettering.draw(label, at: CGPoint(x: frame.midX, y: frame.midY)) }
        }
    }

    /// Draw every known destination; return them in label priority (busiest first).
    static func sectors(for destinations: [Destination], in bounds: CGRect) -> [Sector] {
        let radius = min(bounds.width, bounds.height) * 0.37
        guard radius > hub, let farthest = destinations.map(\.distanceKm).max() else { return [] }
        let busiest = destinations.map(\.count).max() ?? 1
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        return destinations.sorted { $0.count != $1.count ? $0.count > $1.count : $0.code < $1.code }.map { destination in
            let distance = max(hub + 5, hub + (radius - hub) * sqrt(destination.distanceKm / farthest))
            let t = intensity(for: destination.count, cap: busiest)
            let halfAngle = 2 + 4 * t
            func at(_ offset: Double, _ radius: Double) -> CGPoint {
                point(from: center, bearing: destination.bearing + offset, radius: radius)
            }
            let tip = at(0, distance)
            var sector = Path()
            sector.move(to: at(-2, hub + 2))
            sector.addLine(to: at(-halfAngle, distance))
            sector.addQuadCurve(to: at(halfAngle, distance), control: at(0, distance + 1.5))
            sector.addLine(to: at(2, hub + 2))
            sector.closeSubpath()
            return Sector(destination: destination, intensity: t, tip: tip, path: sector)
        }
    }

    static func intensity(for count: Int, cap: Int) -> Double {
        min(1, log1p(Double(max(0, count))) / log1p(Double(max(1, cap))))
    }

    static func point(from center: CGPoint, bearing: Double, radius: Double) -> CGPoint {
        let angle = bearing * .pi / 180
        return CGPoint(x: center.x + sin(angle) * radius, y: center.y - cos(angle) * radius)
    }

    /// Keep a few alternate layouts so a busier label can change anchor to
    /// make room for the next one, but never drop it in favour of a quieter one.
    static func labelFrames(for sectors: [Sector], sizes: [CGSize], in bounds: CGRect, hub: CGRect) -> [CGRect?] {
        struct Layout {
            var frames: [CGRect?] = []
            var cost = 0
        }
        let obstacles = sectors.map { ($0.path.boundingRect, $0.path) }
        let choices = zip(sectors, sizes).enumerated().map { index, item in
            let (sector, size) = item
            return anchors(near: sector.tip, bearing: sector.destination.bearing, size: size)
                .enumerated().compactMap { rank, frame -> (frame: CGRect, cost: Int)? in
                    guard bounds.contains(frame), !hub.intersects(frame) else { return nil }
                    let rectangle = Path(frame)
                    let distance = distanceToLabel(at: sector.tip, frame: frame)
                    guard distance <= 40 else { return nil }
                    var crossesNearbySector = false
                    for (other, neighbour) in sectors.enumerated() {
                        // Tips in a tight cluster can share label space, but a
                        // short route's name must not migrate to a distant sector.
                        let separated = hypot(neighbour.tip.x - sector.tip.x, neighbour.tip.y - sector.tip.y) > 32
                        if separated, distanceToLabel(at: neighbour.tip, frame: frame) + 4 < distance { return nil }
                        let (box, path) = obstacles[other]
                        if box.intersects(frame) && !path.intersection(rectangle).isEmpty {
                            guard !separated, other > index else { return nil }
                            crossesNearbySector = true
                        }
                    }
                    return (frame, rank + (crossesNearbySector ? 60 : 0))
                }
        }
        var layouts = [Layout()]
        for options in choices {
            var next: [Layout] = []
            for layout in layouts {
                for option in options
                where !layout.frames.contains(where: { $0?.insetBy(dx: -1, dy: -1).intersects(option.frame) == true }) {
                    var placed = layout
                    placed.frames.append(option.frame)
                    placed.cost += option.cost
                    next.append(placed)
                }
            }
            if next.isEmpty {
                for index in layouts.indices { layouts[index].frames.append(nil) }
            } else {
                layouts = Array(next.sorted { $0.cost < $1.cost }.prefix(24))
            }
        }
        return layouts[0].frames
    }

    static func distanceToLabel(at tip: CGPoint, frame: CGRect) -> Double {
        let dx = max(0, frame.minX - tip.x, tip.x - frame.maxX)
        let dy = max(0, frame.minY - tip.y, tip.y - frame.maxY)
        return hypot(dx, dy)
    }

    private static func anchors(near tip: CGPoint, bearing: Double, size: CGSize) -> [CGRect] {
        let direction = point(from: .zero, bearing: bearing, radius: 1)
        let w = size.width / 2, h = size.height / 2
        let inset = min(w / abs(direction.x), h / abs(direction.y))
        let alignments: [(x: Double, y: Double)] = [(0, -1), (1, -1), (1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0), (-1, -1)]
        func alignmentScore(_ alignment: (x: Double, y: Double)) -> Double {
            (alignment.x * direction.x + alignment.y * direction.y) / hypot(alignment.x, alignment.y)
        }
        let ordered = alignments.sorted { alignmentScore($0) > alignmentScore($1) }
        return [3.0, 6, 10, 15, 21, 28].flatMap { gap in
            let outward = point(from: tip, bearing: bearing, radius: inset + gap)
            let centers = [outward] + ordered.map {
                CGPoint(x: tip.x + $0.x * (w + gap), y: tip.y + $0.y * (h + gap))
            }
            return centers.map { CGRect(x: $0.x - w, y: $0.y - h, width: size.width, height: size.height) }
        }
    }
}
