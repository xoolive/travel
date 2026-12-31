import AppKit
import MapKit

extension GlobeView.Coordinator {
    /// Points per polyline. A live track grows at its end: cut into
    /// fixed chunks, only the last one is replaced at each update, and
    /// MapKit has time to draw the others.
    static let chunkSize = 200

    func syncTrack(_ segments: [TrackSegment], on map: MKMapView) {
        if segments != shownTrack {
            shownTrack = segments
            // The recording's points, in time order, when there is something to compare.
            shownRecorded = segments.contains(where: \.isAlternate)
                ? segments.filter { !$0.isGap && !$0.isExternal && !$0.isAlternate && $0.mark == nil }
                    .flatMap(\.points).sorted { $0.timestamp < $1.timestamp }
                : []
            if let trackEmphasis { map.removeOverlay(trackEmphasis) }
            trackEmphasis = nil
            emphasized = nil
        }
        var track: [TrackSegment] = []
        for segment in segments {
            guard !segment.isGap, segment.mark == nil, segment.points.count > Self.chunkSize else {
                track.append(segment)
                continue
            }
            var start = 0
            while start < segment.points.count - 1 {
                let end = min(start + Self.chunkSize, segment.points.count - 1)
                // Chunks share their boundary point, so the line is unbroken.
                track.append(TrackSegment(points: Array(segment.points[start...end]), isGap: false,
                                          isExternal: segment.isExternal, isAlternate: segment.isAlternate))
                start = end
            }
        }
        // A Strava activity's track in Strava's orange.
        let strava = selectedID.map(Strava.isEntity) ?? false
        for (i, segment) in track.enumerated() {
            let signature: [Double] = [
                Double(segment.points.count),
                segment.points.first?.timestamp ?? 0,
                segment.points.last?.timestamp ?? 0,
                segment.isGap ? 1 : 0,
                segment.mark == nil ? 0 : (segment.mark == .turbulent ? 2 : 1),
                segment.isExternal ? 1 : 0,
                segment.isAlternate ? 1 : 0,
                strava ? 1 : 0,
            ]
            if i < trackOverlays.count {
                if trackOverlays[i].signature == signature { continue }
                map.removeOverlay(trackOverlays[i].line)
            }
            let coordinates = segment.points.map {
                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            }
            // Bridges across gaps follow the great circle.
            let line: MKPolyline = segment.isGap
                ? MKGeodesicPolyline(coordinates: coordinates, count: coordinates.count)
                : MKPolyline(coordinates: coordinates, count: coordinates.count)
            line.title = segment.isGap ? Self.gapTitle : segment.isExternal ? Self.externalTitle : strava ? Self.stravaTitle : nil
            if let mark = segment.mark { line.title = mark == .turbulent ? Self.turbulentTitle : Self.aboveTitle }
            if segment.isAlternate { line.title = Self.externalTitle }
            map.addOverlay(line, level: .aboveLabels)
            if i < trackOverlays.count {
                trackOverlays[i] = (signature, line)
            } else {
                trackOverlays.append((signature, line))
            }
        }
        if trackOverlays.count > track.count {
            map.removeOverlays(trackOverlays[track.count...].map(\.line))
            trackOverlays.removeSubrange(track.count...)
        }
    }

    // MARK: Track marks

    final class MarkAnnotation: NSObject, MKAnnotation {
        let mark: TrackMark
        var coordinate: CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: mark.position.latitude, longitude: mark.position.longitude)
        }
        var title: String? { mark.label }

        init(_ mark: TrackMark) { self.mark = mark }
    }

    static let downlinkTitle = "link-down"
    static let uplinkTitle = "link-up"

    func syncMarks(_ marks: [TrackMark], on map: MKMapView) {
        let wanted = Dictionary(uniqueKeysWithValues: marks.map { ($0.id, $0) })
        let stale = markAnnotations.filter { wanted[$0.key] != $0.value.mark }
        if !stale.isEmpty {
            map.removeAnnotations(Array(stale.values))
            let lines = stale.keys.compactMap { markLinks.removeValue(forKey: $0) }
            if !lines.isEmpty { map.removeOverlays(lines) }
            for id in stale.keys { markAnnotations[id] = nil }
        }
        let added = marks.filter { markAnnotations[$0.id] == nil }.map(MarkAnnotation.init)
        for annotation in added { markAnnotations[annotation.mark.id] = annotation }
        if !added.isEmpty { map.addAnnotations(added) }
        var lines: [MKPolyline] = []
        for annotation in added {
            guard let link = annotation.mark.link else { continue }
            let ends = [annotation.coordinate, CLLocationCoordinate2D(latitude: link.latitude, longitude: link.longitude)]
            let line = MKGeodesicPolyline(coordinates: ends, count: 2)
            line.title = annotation.mark.kind == .datalinkUp ? Self.uplinkTitle : Self.downlinkTitle
            markLinks[annotation.mark.id] = line
            lines.append(line)
        }
        if !lines.isEmpty { map.addOverlays(lines, level: .aboveLabels) }
    }

    // MARK: ADS-C intent

    func syncIntent(_ points: [LatLon], on map: MKMapView) {
        // A geodesic line holds more points than given: compared by what was given.
        guard points != intentPoints else { return }
        intentPoints = points
        if let intentLine { map.removeOverlay(intentLine) }
        intentLine = nil
        guard points.count >= 2 else { return }
        let coordinates = points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        let line = MKGeodesicPolyline(coordinates: coordinates, count: coordinates.count)
        line.title = Self.intentTitle
        intentLine = line
        map.addOverlay(line, level: .aboveLabels)
    }

    // MARK: Flight plans

    static let planTitle = "plan"
    /// Track stretches from another source (Flightradar24).
    static let externalTitle = "track-external"
    /// Over the track: the hovered stretch's counterpart from the other
    /// source (dashed when it is the other source's).
    static let emphasisTitle = "track-emphasis"
    static let emphasisDashedTitle = "track-emphasis-dashed"
    static let stravaTitle = "track-strava"

    /// Filed SIDs and STARs replaced by B2B's.
    static let filedPlanTitle = "plan-filed"
    /// Legs drawn straight for want of data (an airway or a track not found).
    static let unresolvedPlanTitle = "plan-unresolved"

    func syncPlans(_ plans: [[LatLon]], replaced: [[LatLon]], unresolved: [[LatLon]] = [], on map: MKMapView) {
        let signature = (plans + [[]] + replaced + [[]] + unresolved).flatMap { [Double($0.count)] + $0.flatMap { [$0.latitude, $0.longitude] } }
        guard signature != planSignature else { return }
        planSignature = signature
        map.removeOverlays(planLines)
        func lines(_ routes: [[LatLon]], _ title: String) -> [MKPolyline] {
            routes.filter { $0.count >= 2 }.map { points in
                let coordinates = points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
                let line = MKGeodesicPolyline(coordinates: coordinates, count: coordinates.count)
                line.title = title
                return line
            }
        }
        // The replaced ones first: the current route is drawn over them.
        planLines = lines(replaced, Self.filedPlanTitle) + lines(plans, Self.planTitle)
            + lines(unresolved, Self.unresolvedPlanTitle)
        map.addOverlays(planLines, level: .aboveLabels)
    }

    /// A small dot with the waypoint's name beside it.
    static func waypointImage(_ name: String, color: NSColor = .systemPurple) -> NSImage {
        let text = NSAttributedString(string: name, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold), .foregroundColor: NSColor.white,
            .strokeColor: NSColor.black.withAlphaComponent(0.7), .strokeWidth: -3.0,
        ])
        let dot: CGFloat = 7
        let width = dot + 3 + ceil(text.size().width)
        let height = max(dot, ceil(text.size().height))
        return NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            let circle = NSRect(x: 0, y: (rect.height - dot) / 2, width: dot, height: dot)
            color.setFill()
            NSBezierPath(ovalIn: circle).fill()
            NSColor.white.setStroke()
            NSBezierPath(ovalIn: circle.insetBy(dx: 0.5, dy: 0.5)).stroke()
            text.draw(at: NSPoint(x: dot + 3, y: (rect.height - text.size().height) / 2))
            return true
        }
    }

    // MARK: Receivers

    func syncReceivers(_ receivers: [ReceiverMark], on map: MKMapView) {
        let wanted = Dictionary(receivers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let stale = receiverAnnotations.filter { id, annotation in
            wanted[id].map { !$0.sameIcon(as: annotation.mark) } ?? true
        }
        if !stale.isEmpty {
            map.removeAnnotations(Array(stale.values))
            for id in stale.keys { receiverAnnotations[id] = nil }
        }
        // The rest: only the statistics, shown on hover.
        for (id, annotation) in receiverAnnotations {
            guard let mark = wanted[id], mark != annotation.mark else { continue }
            annotation.mark = mark
            (map.view(for: annotation) as? ReceiverView)?.refresh()
        }
        let added = receivers.filter { receiverAnnotations[$0.id] == nil }.map(ReceiverAnnotation.init)
        for annotation in added { receiverAnnotations[annotation.mark.id] = annotation }
        if !added.isEmpty { map.addAnnotations(added) }
    }

    /// An antenna in a disc: green when receiving, grey while connecting.
    static func receiverImage(connected: Bool) -> NSImage {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            (connected ? NSColor.systemGreen : NSColor.systemGray).withAlphaComponent(0.9).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            NSColor.white.withAlphaComponent(0.9).setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            ring.lineWidth = 1
            ring.stroke()
            let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let symbol = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) {
                let origin = NSPoint(x: (rect.width - symbol.size.width) / 2, y: (rect.height - symbol.size.height) / 2)
                symbol.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            }
            return true
        }
        return rasterized(image)
    }

    // MARK: Radars

    func syncRadars(_ radars: [RadarMark], on map: MKMapView) {
        let wanted = Dictionary(uniqueKeysWithValues: radars.map { ($0.id, $0) })
        let gone = radarAnnotations.filter { wanted[$0.key] == nil }
        if !gone.isEmpty {
            map.removeAnnotations(Array(gone.values))
            for code in gone.keys { radarAnnotations[code] = nil }
        }
        var added: [RadarAnnotation] = []
        for mark in radars {
            if let annotation = radarAnnotations[mark.id],
               annotation.mark.label == mark.label, annotation.mark.selected == mark.selected {
                annotation.mark = mark
                (map.view(for: annotation) as? RadarView)?.blink(every: mark.blinking ? mark.period ?? 4 : nil)
            } else {
                // New, or its codes changed: the badge is redrawn.
                if let old = radarAnnotations[mark.id] { map.removeAnnotation(old) }
                let annotation = RadarAnnotation(mark)
                radarAnnotations[mark.id] = annotation
                added.append(annotation)
            }
        }
        if !added.isEmpty { map.addAnnotations(added) }
    }

    /// A teal badge with a radar glyph and the interrogator code beside it,
    /// drawn once into a bitmap: an image with a drawing handler runs it
    /// again each time MapKit displays it.
    static func radarImage(_ code: String, selected: Bool) -> NSImage {
        let key = "\(code)|\(selected)"
        if let image = radarImages[key] { return image }
        let image = rasterized(drawnRadarImage(code, selected: selected))
        radarImages[key] = image
        return image
    }

    private static var radarImages: [String: NSImage] = [:]

    /// The image drawn once at the screen's scale, as a bitmap.
    static func rasterized(_ image: NSImage) -> NSImage {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        guard image.size.width > 0, image.size.height > 0,
              let bitmap = NSBitmapImageRep(
                  bitmapDataPlanes: nil, pixelsWide: Int(ceil(image.size.width * scale)),
                  pixelsHigh: Int(ceil(image.size.height * scale)), bitsPerSample: 8, samplesPerPixel: 4,
                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return image }
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        let result = NSImage(size: image.size)
        result.addRepresentation(bitmap)
        return result
    }

    /// A radar's dish: Lucide's `satellite-dish` (lucide.dev, ISC
    /// licence), its four strokes in its 24-point box drawn into `rect`.
    static func drawRadarGlyph(in rect: NSRect, color: NSColor) {
        let s = min(rect.width, rect.height) / 24
        let origin = NSPoint(x: rect.midX - 12 * s, y: rect.midY + 12 * s)
        // SVG coordinates: y down.
        func p(_ x: Double, _ y: Double) -> NSPoint { NSPoint(x: origin.x + x * s, y: origin.y - y * s) }
        /// An arc of a circle (SVG coordinates and angles, degrees), as segments.
        func arc(_ path: NSBezierPath, center: (Double, Double), radius: Double, from a0: Double, to a1: Double) {
            let n = 24
            for k in 0...n {
                let a = (a0 + (a1 - a0) * Double(k) / Double(n)) * .pi / 180
                let point = p(center.0 + radius * cos(a), center.1 + radius * sin(a))
                if k == 0 && path.isEmpty { path.move(to: point) } else { path.line(to: point) }
            }
        }
        let path = NSBezierPath()
        // The two waves: M18 12a6 6 0 0 0-6-6, M22 12A10 10 0 0 0 12 2.
        let inner = NSBezierPath(), outer = NSBezierPath()
        arc(inner, center: (12, 12), radius: 6, from: 0, to: -90)
        arc(outer, center: (12, 12), radius: 10, from: 0, to: -90)
        path.append(inner)
        path.append(outer)
        // The bowl: an arc of radius 8 round (10, 14) through the lower
        // left, closed by its rim (rounded at both ends).
        let bowl = NSBezierPath()
        arc(bowl, center: (10, 14), radius: 8, from: 206.27, to: 63.73)
        bowl.curve(to: p(13.724, 19.724), controlPoint1: p(14.099, 20.900), controlPoint2: p(14.164, 20.164))
        bowl.line(to: p(4.276, 10.276))
        bowl.curve(to: p(2.824, 10.459), controlPoint1: p(3.836, 9.836), controlPoint2: p(3.100, 9.901))
        path.append(bowl)
        // The feed: m9 15 4-4.
        path.move(to: p(9, 15))
        path.line(to: p(13, 11))
        path.lineWidth = 2 * s
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }

    /// The radar glyph for menus: a template, tinted by the system.
    static let radarToolbarIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            drawRadarGlyph(in: rect.insetBy(dx: 1, dy: 1), color: .black)
            return true
        }
        image.isTemplate = true
        return image
    }()

    private static func drawnRadarImage(_ code: String, selected: Bool) -> NSImage {
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
        let text = NSAttributedString(string: code, attributes: [
            .font: font, .foregroundColor: NSColor.white,
            .strokeColor: NSColor.black.withAlphaComponent(0.7), .strokeWidth: -3.0,
        ])
        let badge: CGFloat = 18
        let width = badge + 2 + ceil(text.size().width)
        return NSImage(size: NSSize(width: width, height: badge), flipped: false) { rect in
            let circle = NSRect(x: 0, y: 0, width: badge, height: badge).insetBy(dx: 1, dy: 1)
            Self.radarColor.setFill()
            NSBezierPath(ovalIn: circle).fill()
            // The selected radar gets a white ring.
            let ring = NSBezierPath(ovalIn: circle.insetBy(dx: selected ? 0.75 : 0, dy: selected ? 0.75 : 0))
            ring.lineWidth = selected ? 2 : 1
            (selected ? NSColor.white : NSColor.black.withAlphaComponent(0.5)).setStroke()
            ring.stroke()
            Self.drawRadarGlyph(in: circle.insetBy(dx: 2, dy: 2), color: .white)
            text.draw(at: NSPoint(x: badge + 2, y: (rect.height - text.size().height) / 2))
            return true
        }
    }

    /// A runway designator, as painted on the runway: white on a dark box.
    static func runwayImage(_ name: String) -> NSImage {
        let text = NSAttributedString(string: name, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.white,
        ])
        let size = NSSize(width: ceil(text.size().width) + 12, height: ceil(text.size().height) + 6)
        return NSImage(size: size, flipped: false) { rect in
            let box = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
            NSColor.black.withAlphaComponent(0.75).setFill()
            box.fill()
            NSColor.white.withAlphaComponent(0.8).setStroke()
            box.stroke()
            text.draw(at: NSPoint(x: 6, y: 3))
            return true
        }
    }

    /// A stand: a small square with its reference; the one a plan gives
    /// is larger, in yellow.
    static func standImage(_ name: String, assigned: Bool) -> NSImage {
        let color: NSColor = assigned ? .systemYellow : NSColor.white.withAlphaComponent(0.7)
        let text = NSAttributedString(string: name, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: assigned ? 13 : 11, weight: assigned ? .bold : .medium),
            .foregroundColor: color,
            .strokeColor: NSColor.black.withAlphaComponent(0.8), .strokeWidth: -3.0,
        ])
        let dot: CGFloat = assigned ? 9 : 5
        let gap: CGFloat = 5
        let width = dot + gap + ceil(text.size().width) + 4
        let height = max(dot, ceil(text.size().height)) + 4
        return NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            let square = NSRect(x: 0, y: (rect.height - dot) / 2, width: dot, height: dot)
            color.setFill()
            NSBezierPath(rect: square).fill()
            text.draw(at: NSPoint(x: dot + gap, y: (rect.height - text.size().height) / 2))
            return true
        }
    }

    static let radarColor = NSColor.systemTeal

    /// A small antenna badge with the station's code beside it.
    static func stationImage(_ code: String) -> NSImage {
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
        let text = NSAttributedString(string: code, attributes: [
            .font: font, .foregroundColor: NSColor.white,
            .strokeColor: NSColor.black.withAlphaComponent(0.7), .strokeWidth: -3.0,
        ])
        let badge: CGFloat = 16
        let width = badge + 3 + ceil(text.size().width)
        let glyph = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white])))
        return NSImage(size: NSSize(width: width, height: badge), flipped: false) { rect in
            let circle = NSRect(x: 0, y: 0, width: badge, height: badge).insetBy(dx: 1, dy: 1)
            NSColor.systemGray.setFill()
            NSBezierPath(ovalIn: circle).fill()
            NSColor.black.withAlphaComponent(0.5).setStroke()
            NSBezierPath(ovalIn: circle).stroke()
            if let glyph {
                glyph.draw(in: NSRect(x: circle.midX - glyph.size.width / 2, y: circle.midY - glyph.size.height / 2,
                                      width: glyph.size.width, height: glyph.size.height))
            }
            text.draw(at: NSPoint(x: badge + 2, y: (rect.height - text.size().height) / 2))
            return true
        }
    }

    static func markImage(_ kind: TrackMark.Kind) -> NSImage {
        let color: NSColor = switch kind {
        case .datalinkDown: .systemOrange
        case .datalinkUp: .systemCyan
        case .resolution: .systemRed
        case .groundStation: .systemGray
        case .waypoint: .systemPurple
        case .filedWaypoint: .systemGray
        case .runway, .stand: .systemGray
        case .assignedStand: .systemYellow
        }
        let symbol = kind == .resolution ? "exclamationmark.triangle.fill" : "envelope.fill"
        let configuration = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        return NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5)).fill()
            NSColor.black.withAlphaComponent(0.5).setStroke()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5)).stroke()
            if let glyph {
                let size = glyph.size
                glyph.draw(in: NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
            }
            return true
        }
    }
}

// MARK: Disagreeing sources

extension GlobeView.Coordinator {
    /// Hovering a stretch where Flightradar24 and the recording disagree
    /// draws the other one of the same time, wider and brighter.
    func hoverAlternate(at point: CGPoint?, on map: MKMapView) {
        let runs = shownTrack.filter(\.isAlternate)
        guard let point, !runs.isEmpty, map.bounds.contains(point) else { return emphasize(nil, on: map) }
        let zoomScale = map.bounds.width / map.visibleMapRect.size.width
        let reach = Self.historyHoverReach / zoomScale
        let here = MKMapPoint(map.convert(point, toCoordinateFrom: map))
        func near(_ points: [TrackPoint]) -> Double {
            var best = Double.infinity
            for (a, b) in zip(points, points.dropFirst()) {
                let pa = MKMapPoint(CLLocationCoordinate2D(latitude: a.latitude, longitude: a.longitude))
                let pb = MKMapPoint(CLLocationCoordinate2D(latitude: b.latitude, longitude: b.longitude))
                let dx = pb.x - pa.x, dy = pb.y - pa.y
                let l2 = dx * dx + dy * dy
                let f = l2 > 0 ? max(0, min(1, ((here.x - pa.x) * dx + (here.y - pa.y) * dy) / l2)) : 0
                best = min(best, hypot(here.x - pa.x - f * dx, here.y - pa.y - f * dy))
            }
            return best
        }
        let recorded = shownRecorded
        var found: (distance: Double, run: Int, alternate: Bool)?
        for (i, run) in runs.enumerated() {
            guard let first = run.points.first, let last = run.points.last else { continue }
            let mine = recorded.filter { $0.timestamp >= first.timestamp && $0.timestamp <= last.timestamp }
            for (alternate, points) in [(true, run.points), (false, mine)] {
                let d = near(points)
                if d < reach, d < found?.distance ?? .infinity { found = (d, i, alternate) }
            }
        }
        guard let found else { return emphasize(nil, on: map) }
        let run = runs[found.run]
        // The other one: hovering Flightradar24 shows the recording's.
        let points = found.alternate
            ? recorded.filter { $0.timestamp >= run.points[0].timestamp && $0.timestamp <= run.points.last!.timestamp }
            : run.points
        emphasize((points, dashed: !found.alternate, key: "\(found.run) \(found.alternate)"), on: map)
    }

    private func emphasize(_ wanted: (points: [TrackPoint], dashed: Bool, key: String)?, on map: MKMapView) {
        guard wanted?.key != emphasized else { return }
        if let trackEmphasis { map.removeOverlay(trackEmphasis) }
        trackEmphasis = nil
        emphasized = wanted?.key
        guard let wanted, wanted.points.count > 1 else { return }
        let coordinates = wanted.points.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        let line = MKPolyline(coordinates: coordinates, count: coordinates.count)
        line.title = wanted.dashed ? Self.emphasisDashedTitle : Self.emphasisTitle
        trackEmphasis = line
        map.addOverlay(line, level: .aboveLabels)
    }
}
