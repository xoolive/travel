import MapKit
import SwiftUI

/// A leg of a flight plan on the map, to the point it ends at.
struct PlanLeg: Equatable {
    /// The plan (`FlightPlan.id`).
    var plan: String
    var from: LatLon
    var to: Waypoint

    /// Its field 15 (OTBOR N147 TRK), as the plan's card shows it in bold.
    var leg: [String] { to.leg }
}

extension GlobeView.Coordinator {
    /// Pixels from a point or a leg of a plan within which it is hovered.
    static let planHoverReach = 6.0

    /// A point of a plan hovered: the card of an airport or a navaid, as
    /// when hovering their symbols, else of the fix; a leg: its field 15,
    /// also in bold on the plan's card.
    func hoverPlan(at point: CGPoint?, on map: MKMapView) {
        var hovered: (leg: PlanLeg, onPoint: Bool)?
        // The symbols of the airport and navaid layers show their own cards.
        let onSymbol = point.map { p in
            let view = map.hitTest(map.superview.map { map.convert(p, to: $0) } ?? p)
            return (view as? MKAnnotationView).map { !($0.annotation is MarkAnnotation) } ?? false
        } ?? false
        if let point, map.bounds.contains(point), !planLegs.isEmpty, !onSymbol {
            func screen(_ p: LatLon) -> CGPoint {
                map.convert(CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude), toPointTo: map)
            }
            var best = Self.planHoverReach
            for leg in planLegs {
                let b = screen(leg.to.position)
                let d = hypot(point.x - b.x, point.y - b.y)
                if d <= best { best = d; hovered = (leg, true) }
            }
            if hovered == nil {
                for leg in planLegs {
                    let d = Self.distance(point, screen(leg.from), screen(leg.to.position))
                    if d <= best { best = d; hovered = (leg, false) }
                }
            }
        }
        if hovered?.leg != planHovered {
            planHovered = hovered?.leg
            onHoverPlanLeg(hovered?.onPoint == false ? hovered?.leg : nil)
            // The point's card: shown, or taken away when leaving the point.
            if let hovered, hovered.onPoint {
                showPointCard(hovered.leg.to, on: map)
                planPointCard = true
            } else if planPointCard {
                showHoverCard(Optional<EmptyView>.none, at: nil, on: map)
                planPointCard = false
            }
        }
        planHoverCard?.removeFromSuperview()
        planHoverCard = nil
        guard let hovered, !hovered.onPoint, let point, !hovered.leg.leg.isEmpty || !hovered.leg.to.resolved else { return }
        let card = PassThroughHostingView(rootView: PlanLegCard(leg: hovered.leg).environment(\.colorScheme, .dark))
        let size = card.fittingSize
        var x = point.x + 14
        if x + size.width > map.bounds.maxX - 8 { x = point.x - 14 - size.width }
        var y = map.isFlipped ? point.y + 14 : point.y - 14 - size.height
        y = max(map.bounds.minY + 8, min(map.bounds.maxY - size.height - 8, y))
        card.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        map.addSubview(card)
        planHoverCard = card
    }

    private func showPointCard(_ point: Waypoint, on map: MKMapView) {
        let at = CLLocationCoordinate2D(latitude: point.position.latitude, longitude: point.position.longitude)
        if let airport = MapAirport.all.first(where: { $0.entry.icao == point.name }) {
            showHoverCard(AirportHoverContent(airport: airport.entry, runway: airport.runway), at: at, on: map)
        } else if let navaid = Navaids.find(ident: point.name, frequency: nil, near: point.position),
                  Geo.distance(navaid.position, point.position) < 2_000 {
            showHoverCard(NavaidHoverContent(navaid: navaid), at: at, on: map)
        } else {
            showHoverCard(FixHoverContent(point: point), at: at, on: map)
        }
    }

    /// Distance in points from `p` to the segment from `a` to `b`.
    static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let l2 = dx * dx + dy * dy
        let f = l2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2)) : 0
        return hypot(p.x - a.x - f * dx, p.y - a.y - f * dy)
    }
}

/// The card of a point of a plan that is neither an airport nor a navaid,
/// as traffic's: a fix, its triangle and its name; a point given by its
/// coordinates (a track's), the coordinates and the position.
struct FixHoverContent: View {
    let point: Waypoint

    /// "54N020W", "5530N", "": not a name.
    private var isCoordinates: Bool { point.name.isEmpty || point.name.contains(where: \.isNumber) }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if isCoordinates {
                Text(point.name.isEmpty ? PlanLegCard.coordinates(point.position) : point.name)
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                if !point.name.isEmpty {
                    Text(PlanLegCard.coordinates(point.position))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 6) {
                    FixSymbol().frame(width: 22, height: 22)
                    Text(point.name)
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .fixedSize()
    }
}

/// traffic's symbol of a fix: a triangle, shaded, outlined in the navaids'
/// colour.
struct FixSymbol: View {
    var body: some View {
        Canvas { context, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            var path = Path()
            path.move(to: CGPoint(x: c.x, y: c.y - 5))
            path.addLine(to: CGPoint(x: c.x + 4.5, y: c.y + 3))
            path.addLine(to: CGPoint(x: c.x - 4.5, y: c.y + 3))
            path.closeSubpath()
            context.fill(path, with: .color(.black.opacity(0.35)))
            context.stroke(path, with: .color(Color(nsColor: NavaidSymbol.color)), lineWidth: 1.3)
        }
    }
}

/// The card of a hovered leg of a plan: its field 15.
struct PlanLegCard: View {
    let leg: PlanLeg

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !leg.leg.isEmpty {
                Text(leg.leg.joined(separator: " "))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
            }
            if !leg.to.resolved {
                Text("Not in the data: straight line")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
            } else if leg.to.source == .xplane {
                Text("From X-Plane's airways")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    /// 54°30'N 020°00'W
    static func coordinates(_ p: LatLon) -> String {
        func dms(_ value: Double, _ positive: String, _ negative: String, _ width: Int) -> String {
            let v = abs(value)
            let d = Int(v), m = Int((v - Double(d)) * 60 + 0.5)
            let (dd, mm) = m == 60 ? (d + 1, 0) : (d, m)
            return String(format: "%0\(width)d°%02d'%@", dd, mm, value >= 0 ? positive : negative)
        }
        return dms(p.latitude, "N", "S", 2) + " " + dms(p.longitude, "E", "W", 3)
    }
}
