import AppKit
import MapKit
import SwiftUI

enum GlobeStyle: String, CaseIterable, Identifiable {
    case standard = "Standard"
    case hybrid = "Hybrid"
    case satellite = "Satellite"

    var id: String { rawValue }

    var configuration: MKMapConfiguration {
        switch self {
        case .satellite: MKImageryMapConfiguration(elevationStyle: .realistic)
        case .hybrid: MKHybridMapConfiguration(elevationStyle: .realistic)
        case .standard: MKStandardMapConfiguration(elevationStyle: .realistic)
        }
    }
}

/// Where the camera should go; a new `id` triggers the move.
struct MapFocus: Equatable {
    let id: UUID
    let center: LatLon
    /// Metres.
    let extent: Double
    /// Zoom in to frame it, not only turn the globe towards it.
    var frame = false
    /// The closest camera distance, metres: an airport or a stand is
    /// looked at from much closer than a flight.
    var closest: Double = 30_000
}

/// MapKit globe showing aircraft, ships and the selected target's track.
struct GlobeView: NSViewRepresentable {
    var entities: [Entity]
    var selectedID: String?
    var track: [TrackSegment]
    var marks: [TrackMark] = []
    var radars: [RadarMark] = []
    var receivers: [ReceiverMark] = []
    /// Aircraft drawn in the highlight colour.
    var highlighted: Set<String> = []
    /// The user's own aircraft: its card stays shown.
    var mineID: String?
    /// Dashed great circle from the user's aircraft to its destination.
    var route: [LatLon] = []
    /// The selected aircraft's ADS-C projected intent (dashed).
    var intent: [LatLon] = []
    /// Routes of dropped flight plans, departure to destination.
    var plans: [[LatLon]] = []
    /// The filed SIDs and STARs that B2B replaced (drawn in gray).
    var replacedPlans: [[LatLon]] = []
    /// Legs of the plans drawn straight for want of data: dotted.
    var unresolvedPlans: [[LatLon]] = []
    /// Runways, taxiways, aprons and buildings of airports (OSM), by ICAO code.
    var surfaces: [String: [AirportLayout.Surface]] = [:]
    /// Third line of the user's aircraft card (flight, runway alignment).
    var mineNote: String?
    /// Extended centreline of the runway the user's aircraft is aligned with.
    var centerline: [LatLon] = []
    /// Aurora forecast shown as shading, when the layer is on.
    var aurora: AuroraGrid?
    /// GFS wind of one level: shading and particles, when the layer is on.
    var wind: WindField?
    /// Opacity of the wind shading, 0 to 1.
    var windOpacity = 0.3
    /// A level's temperature or contrails, shaded instead of the wind's speed.
    var atmosphere: AtmosphereField?
    var atmosphereShading: AtmosphereShading?
    /// Overall propulsion efficiency of the contrails' criterion.
    var contrailEfficiency = 0.3
    /// The trips of the history filter, all at once.
    var historyMap: HistoryMap?
    /// Radio navigation aids, when the layer is on.
    var navaids: [Navaid] = []
    var selectedNavaid: String?
    /// The airports of the reference table, shown with the navaids.
    var showsAirports = false
    /// With the closed airports (an option of the settings).
    var showsClosedAirports = false
    /// With the airports without an IATA code, without airline traffic (an
    /// option of the settings, on by default).
    var showsNonCommercialAirports = true
    /// Changes when airports are added to the table.
    var airportTableVersion = 0
    /// Where the Mac is: a blue dot, as in Maps.
    var myLocation: LatLon?
    /// Radials decoded by voracious, from their station.
    var vorFans: [VorFan] = []
    var localizers: [LocalizerCone] = []
    var style: GlobeStyle
    var focus: MapFocus?
    /// Incremented to frame the data closely.
    var zoomRequest = 0
    var onSelect: (String) -> Void
    var onHoverRadar: ([String]) -> Void = { _ in }
    var onSelectRadar: (String) -> Void = { _ in }
    var onSelectReceiver: (String) -> Void = { _ in }
    var onSelectAirport: (Airports.Entry) -> Void = { _ in }
    /// A mark clicked (the fix looked up, to take it away).
    var onSelectMark: (String) -> Void = { _ in }
    var onSelectNavaid: (String) -> Void = { _ in }
    /// An airport of the history map clicked (its dot, or the map's own
    /// airport): ICAO code, else the code the trips give.
    var onSelectHistoryAirport: (String) -> Void = { _ in }
    /// The legs of the plans shown, to hover them.
    var planLegs: [PlanLeg] = []
    /// A leg of a plan hovered, or none.
    var onHoverPlanLeg: (PlanLeg?) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        context.coordinator.ownPresses(on: map)
        map.showsCompass = true
        map.showsZoomControls = true
        map.isPitchEnabled = true
        map.register(TargetView.self, forAnnotationViewWithReuseIdentifier: Coordinator.reuseID)
        map.camera = MKMapCamera(
            lookingAtCenter: CLLocationCoordinate2D(latitude: 46, longitude: 4),
            fromDistance: 14_000_000,
            pitch: 0,
            heading: 0
        )
        DebugRadials.add(to: map)
        // A click on the map's own airport names (history map).
        let click = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.clicked(_:)))
        click.delaysPrimaryMouseButtonEvents = false
        map.addGestureRecognizer(click)
        // Hovering the trips of the history map.
        context.coordinator.trackMouse(on: map)
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = onSelect
        coordinator.onHoverRadar = onHoverRadar
        coordinator.onSelectRadar = onSelectRadar
        coordinator.onSelectReceiver = onSelectReceiver
        coordinator.onSelectAirport = onSelectAirport
        coordinator.onSelectNavaid = onSelectNavaid
        coordinator.onSelectMark = onSelectMark
        coordinator.onSelectHistoryAirport = onSelectHistoryAirport
        coordinator.planLegs = planLegs
        coordinator.onHoverPlanLeg = onHoverPlanLeg
        coordinator.syncVorFans(vorFans, on: map)
        coordinator.syncLocalizers(localizers, on: map)
        coordinator.syncMyLocation(myLocation, on: map)
        // Another set: its size, else its ends (VORs and DMEs swapped, data read again).
        if coordinator.navaids.count != navaids.count || coordinator.selectedNavaid != selectedNavaid
            || coordinator.navaids.first?.id != navaids.first?.id || coordinator.navaids.last?.id != navaids.last?.id {
            coordinator.navaids = navaids
            coordinator.selectedNavaid = selectedNavaid
            coordinator.syncNavaids(on: map)
            // the airports at a navaid's point move off it, or back
            coordinator.syncAirports(on: map)
        }
        if coordinator.showsAirports != showsAirports || coordinator.showsClosedAirports != showsClosedAirports
            || coordinator.showsNonCommercialAirports != showsNonCommercialAirports
            || coordinator.airportTableVersion != airportTableVersion {
            coordinator.showsAirports = showsAirports
            coordinator.showsClosedAirports = showsClosedAirports
            coordinator.showsNonCommercialAirports = showsNonCommercialAirports
            coordinator.airportTableVersion = airportTableVersion
            coordinator.syncAirports(on: map)
        }
        if coordinator.style != style {
            coordinator.style = style
            coordinator.applyStyle(to: map)
        }
        coordinator.syncFocus(focus, zoomRequest: zoomRequest, on: map)
        coordinator.syncTargets(entities, highlighted: highlighted, on: map)
        coordinator.syncSelection(selectedID, on: map)
        coordinator.syncTrack(track, on: map)
        coordinator.syncMarks(marks, on: map)
        coordinator.surfaces = surfaces
        coordinator.syncSurfaces(surfaces, on: map)
        coordinator.syncPlans(plans, replaced: replacedPlans, unresolved: unresolvedPlans, on: map)
        coordinator.syncIntent(intent, on: map)
        coordinator.syncRadars(radars, on: map)
        coordinator.syncReceivers(receivers, on: map)
        coordinator.syncMine(mineID, route: route, note: mineNote, centerline: centerline, on: map)
        coordinator.syncAurora(aurora, on: map)
        coordinator.shadesWind = atmosphereShading == nil
        coordinator.syncWind(wind, opacity: windOpacity, on: map)
        coordinator.syncAtmosphere(atmosphere, shading: atmosphereShading, efficiency: contrailEfficiency, on: map)
        coordinator.syncHistoryMap(historyMap, on: map)
        coordinator.refreshIcons(on: map)
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        static let reuseID = "target"
        static let gapTitle = "gap"
        static let aboveTitle = "above"
        static let turbulentTitle = "turbulent"
        /// Degrees per direction bucket.
        static let step = 3.0
        /// Direction buckets, plus one for "unknown".
        static let buckets = Int(360 / step) + 1
        /// Icon sizes between the globe and an airport apron.
        static let sizes: [CGFloat] = [0.72, 0.8, 0.9, 1.0, 1.12, 1.26, 1.42]

        var onSelect: (String) -> Void = { _ in }
        var onHoverRadar: ([String]) -> Void = { _ in }
        var onSelectRadar: (String) -> Void = { _ in }
        var onSelectReceiver: (String) -> Void = { _ in }
        var onSelectAirport: (Airports.Entry) -> Void = { _ in }
        var style: GlobeStyle?

        var annotations: [String: TargetAnnotation] = [:]
        /// The targets last given, for catching up after the view moved.
        var lastTargets: (entities: [Entity], highlighted: Set<String>)?
        var selectedID: String?
        var trackOverlays: [(signature: [Double], line: MKPolyline)] = []
        var focusID: UUID?
        var zoomRequest = 0
        var icons: [Int: NSImage] = [:]
        var hovered: TargetAnnotation?
        var hoverCard: HoverCard?

        /// What is drawn now, which differs from `style` far out: MapKit only
        /// draws a globe with imagery, so the Standard style hands over to the
        /// hybrid one when the camera is far enough to see the Earth as a whole.
        var drawn: GlobeStyle?
        var showsGlobe = true
        /// Camera distances between which the hand-over happens, metres. Two
        /// values so that it does not flicker around a single limit.
        static let globeAbove = 4_500_000.0
        static let flatBelow = 3_000_000.0

        func applyStyle(to map: MKMapView) {
            guard let style else { return }
            let distance = map.camera.centerCoordinateDistance
            if distance > Self.globeAbove { showsGlobe = true }
            if distance < Self.flatBelow { showsGlobe = false }
            let wanted: GlobeStyle = style == .standard && showsGlobe ? .hybrid : style
            guard wanted != drawn else { return }
            drawn = wanted
            map.preferredConfiguration = wanted.configuration
            // The new configuration may not draw the history map again.
            redrawHistoryMap(on: map)
        }

        // Stored here for the extensions: Overlays.swift, Mine.swift.
        var markAnnotations: [String: MarkAnnotation] = [:]
        /// Dashed lines from datalink envelopes to their ground station.
        var markLinks: [String: MKPolyline] = [:]

        var auroraOverlay: AuroraOverlay?
        var windField: WindField?
        var windOverlay: WindOverlay?
        var windOpacity = 0.3
        var windParticles: WindParticles?
        var atmosphereOverlay: AtmosphereOverlay?
        var atmosphereRequested: (step: GFS.Step, hPa: Int, shading: AtmosphereShading, efficiency: Double)?
        /// The wind's speed is not shaded under another shading.
        var shadesWind = true
        var historyMapOverlay: HistoryMapOverlay?
        var historyGroundOverlays: [HistoryGroundOverlay] = []
        weak var trackedMap: MKMapView?
        var historyHoverCard: PassThroughHostingView<HistoryTripCard>?
        var historyHighlight: HistoryHighlight?
        var historyHovered: HistoryHoverHit.Key?
        /// The selected aircraft's track as drawn, and what of it is emphasized.
        var shownTrack: [TrackSegment] = []
        var shownRecorded: [TrackPoint] = []
        var trackEmphasis: MKPolyline?
        var emphasized: String?

        var planLines: [MKPolyline] = []
        var surfaces: [String: [AirportLayout.Surface]] = [:]
        var surfaceOverlays: [String: [MKOverlay]] = [:]
        var intentLine: MKPolyline?
        var intentPoints: [LatLon] = []
        static let intentTitle = "intent"
        var planSignature: [Double] = []

        var myLocationAnnotation: MyLocationAnnotation?

        func syncMyLocation(_ here: LatLon?, on map: MKMapView) {
            guard let here else {
                if let old = myLocationAnnotation { map.removeAnnotation(old) }
                myLocationAnnotation = nil
                return
            }
            let coordinate = CLLocationCoordinate2D(latitude: here.latitude, longitude: here.longitude)
            if let annotation = myLocationAnnotation {
                if annotation.coordinate.latitude != coordinate.latitude || annotation.coordinate.longitude != coordinate.longitude {
                    annotation.coordinate = coordinate
                }
            } else {
                let annotation = MyLocationAnnotation(coordinate: coordinate)
                myLocationAnnotation = annotation
                map.addAnnotation(annotation)
            }
        }

        var radarAnnotations: [String: RadarAnnotation] = [:]
        var receiverAnnotations: [String: ReceiverAnnotation] = [:]
        var navaids: [Navaid] = []
        var navaidAnnotations: [String: NavaidAnnotation] = [:]
        var navaidLabels = false
        var selectedNavaid: String?
        var shownSelectedNavaid: String?
        var navaidHoverCard: NSView?
        var showsAirports = false
        var showsClosedAirports = false
        var showsNonCommercialAirports = true
        var airportTableVersion = 0
        var airportAnnotations: [String: AirportAnnotation] = [:]
        var airportHeading = 0.0
        var shownVorFans: [VorFan] = []
        var vorFanOverlays: [MKOverlay] = []
        var shownLocalizers: [LocalizerCone] = []
        var localizerOverlays: [MKOverlay] = []
        var onSelectNavaid: (String) -> Void = { _ in }
        var onSelectMark: (String) -> Void = { _ in }
        var onSelectHistoryAirport: (String) -> Void = { _ in }
        var planLegs: [PlanLeg] = []
        var onHoverPlanLeg: (PlanLeg?) -> Void = { _ in }
        var planHoverCard: NSView?
        var planHovered: PlanLeg?
        var planPointCard = false
        var historyAirports: [String: HistoryAirportAnnotation] = [:]
        var historyMapShown: UUID?
        var showsHistoryAirports: Bool?

        var mineID: String?
        var mineNote: String?
        var mineCard: HoverCard?
        var centerlineLine: MKPolyline?
        var centerlineSignature: [Double] = []
        var routeLine: MKPolyline?
        var routeSignature: [Double] = []

        // MARK: Sync from SwiftUI

        /// A new dataset turns the globe towards the data without zooming in;
        /// a zoom request frames the data.
        func syncFocus(_ focus: MapFocus?, zoomRequest: Int, on map: MKMapView) {
            let zoom = zoomRequest != self.zoomRequest || (focus.map { $0.frame && $0.id != focusID } ?? false)
            self.zoomRequest = zoomRequest
            guard let focus, zoom || focus.id != focusID else { return }
            focusID = focus.id
            let center = CLLocationCoordinate2D(latitude: focus.center.latitude, longitude: focus.center.longitude)
            // Without a zoom request: turn towards it, at the same height.
            guard zoom else {
                map.setCenter(center, animated: true)
                return
            }
            let fitting = min(20_000_000, max(focus.closest, focus.extent * 1.6))
            map.setCamera(MKMapCamera(lookingAtCenter: center, fromDistance: fitting, pitch: 0, heading: 0), animated: true)
        }

        func syncTargets(_ entities: [Entity], highlighted: Set<String>, on map: MKMapView) {
            // Map points per screen point: moves smaller than half of one are
            // not given to MapKit (each one is a KVO notification).
            let step = map.visibleMapRect.size.width / max(map.bounds.width, 1) / 2
            // Out of view (with a margin of half the view each side), aircraft
            // are not moved: they are when the view moves (regionDidChange).
            let visible = map.visibleMapRect
            let view = visible.insetBy(dx: -visible.size.width / 2, dy: -visible.size.height / 2)
            let wholeWorld = view.size.width >= MKMapRect.world.size.width
            lastTargets = (entities, highlighted)
            var seen = Set<String>()
            var added: [TargetAnnotation] = []
            for entity in entities {
                guard let latitude = entity.latitude, let longitude = entity.longitude else { continue }
                seen.insert(entity.id)
                let symbol: Int
                if entity.kind == .ship {
                    symbol = 0
                } else if entity.info.isVehicle {
                    symbol = AircraftIcons.vehicle
                } else {
                    symbol = AircraftIcons.symbol(for: entity.info.typecode)
                }
                let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
                if let annotation = annotations[entity.id] {
                    let old = MKMapPoint(annotation.coordinate), new = MKMapPoint(coordinate)
                    let inView = wholeWorld || view.contains(old) || view.contains(new)
                    if inView, abs(old.x - new.x) > step || abs(old.y - new.y) > step {
                        annotation.coordinate = coordinate
                    }
                    annotation.track = entity[.track]
                    annotation.symbol = symbol
                    // Rebuilt only when it changes: this runs for every
                    // target on every tick.
                    let shown = annotation.summary
                    if !annotation.isAlternate, shown.name != entity.name || shown.flag != entity.info.flag
                        || shown.registration != entity.info.registration || shown.typecode != entity.info.typecode {
                        annotation.summary = HoverCard.Content(
                            name: entity.name, flag: entity.info.flag, registration: entity.info.registration,
                            typecode: entity.info.typecode, address: shown.address
                        )
                    }
                    annotation.highlighted = highlighted.contains(entity.id)
                } else {
                    let summary = HoverCard.Content(
                        name: entity.name, flag: entity.info.flag, registration: entity.info.registration,
                        typecode: entity.info.typecode, address: entity.id.uppercased()
                    )
                    let annotation = TargetAnnotation(
                        id: entity.id, kind: entity.kind, coordinate: coordinate,
                        track: entity[.track], symbol: symbol, summary: summary
                    )
                    annotation.highlighted = highlighted.contains(entity.id)
                    annotations[entity.id] = annotation
                    added.append(annotation)
                }
            }
            let gone = annotations.filter { !seen.contains($0.key) }
            if !gone.isEmpty {
                if let hovered, gone[hovered.id] != nil { hover(nil, on: map) }
                map.removeAnnotations(Array(gone.values))
                for id in gone.keys { annotations[id] = nil }
            }
            if !added.isEmpty { map.addAnnotations(added) }
        }

        /// The selection is ours, not MapKit's: it changes only when a target
        /// is clicked or the detail panel is closed.
        func syncSelection(_ id: String?, on map: MKMapView) {
            guard id != selectedID else { return }
            selectedID = id
            if let id, let annotation = annotations[id], !map.visibleMapRect.contains(MKMapPoint(annotation.coordinate)) {
                // Selected from the table: bring it into view.
                map.setCenter(annotation.coordinate, animated: true)
            }
        }

        // MARK: MKMapViewDelegate

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let receiver = annotation as? ReceiverAnnotation {
                let view = ReceiverView(annotation: receiver, reuseIdentifier: nil)
                view.image = Self.receiverImage(connected: receiver.mark.connected)
                view.displayPriority = .required
                view.zPriority = .min
                view.collisionMode = .circle
                return view
            }
            if let radar = annotation as? RadarAnnotation {
                let view = RadarView(annotation: radar, reuseIdentifier: nil)
                let image = Self.radarImage(radar.mark.label, selected: radar.mark.selected)
                view.image = image
                // Weak candidates are drawn faded.
                view.alphaValue = radar.mark.isDoubtful ? 0.55 : 1
                view.centerOffset = CGPoint(x: (image.size.width - 18) / 2, y: 0)
                // Few and meaningful: never hidden behind aircraft.
                view.displayPriority = .required
                view.zPriority = .min
                view.onHover = { [weak self] codes in self?.onHoverRadar(codes) }
                view.blink(every: radar.mark.blinking ? radar.mark.period ?? 4 : nil)
                return view
            }
            if let navaid = annotation as? NavaidAnnotation { return navaidView(navaid, on: mapView) }
            if let airport = annotation as? AirportAnnotation { return airportView(airport, on: mapView) }
            if let airport = annotation as? HistoryAirportAnnotation { return historyAirportView(airport, on: mapView) }

            if annotation is MyLocationAnnotation {
                let view = MKAnnotationView(annotation: annotation, reuseIdentifier: nil)
                view.image = MyLocationAnnotation.image
                view.displayPriority = .required
                view.zPriority = .min
                view.canShowCallout = false
                return view
            }
            if let station = annotation as? DebugRadials.StationAnnotation {
                let view = MKAnnotationView(annotation: station, reuseIdentifier: nil)
                let image = DebugRadials.image(station.label, hasDME: station.hasDME)
                view.image = image
                view.centerOffset = CGPoint(x: image.size.width / 2 - DebugRadials.symbolCenter, y: 0)
                view.displayPriority = .required
                return view
            }
            if let mark = annotation as? MarkAnnotation {
                let view = MKAnnotationView(annotation: mark, reuseIdentifier: nil)
                if mark.mark.kind == .runway {
                    view.isHidden = mapView.camera.centerCoordinateDistance >= Self.runwaysBelow
                    view.image = Self.runwayImage(mark.mark.label)
                    view.displayPriority = .defaultHigh
                    view.zPriority = .min
                    return view
                }
                if mark.mark.kind == .stand || mark.mark.kind == .assignedStand {
                    let assigned = mark.mark.kind == .assignedStand
                    view.isHidden = mapView.camera.centerCoordinateDistance >= Self.standsBelow
                    let image = Self.standImage(mark.mark.label, assigned: assigned)
                    view.image = image
                    view.centerOffset = CGPoint(x: (image.size.width - (assigned ? 9 : 5)) / 2, y: 0)
                    // Hundreds at a large airport: they give way when crowded,
                    // the plan's own last.
                    view.displayPriority = assigned ? .defaultHigh : .defaultLow
                    // Above the map's labels, under the aircraft.
                    view.zPriority = assigned ? MKAnnotationViewZPriority(rawValue: 400) : .min
                    return view
                }
                if mark.mark.kind == .waypoint || mark.mark.kind == .filedWaypoint {
                    let image = Self.waypointImage(mark.mark.label, color: mark.mark.kind == .waypoint ? .systemPurple : .systemGray)
                    view.image = image
                    view.centerOffset = CGPoint(x: (image.size.width - 7) / 2, y: 0)
                    view.displayPriority = .defaultHigh
                    view.zPriority = .min
                    return view
                }
                if mark.mark.kind == .groundStation {
                    let image = Self.stationImage(mark.mark.label.components(separatedBy: "\n")[0])
                    view.image = image
                    // The badge, not the middle of the label, sits on the station.
                    view.centerOffset = CGPoint(x: (image.size.width - 16) / 2, y: 0)
                    // Stations give way to aircraft and to each other when crowded.
                    view.displayPriority = .defaultHigh
                } else {
                    view.image = Self.markImage(mark.mark.kind)
                    view.displayPriority = .required
                }
                view.toolTip = mark.mark.label
                view.zPriority = .min
                return view
            }
            guard let annotation = annotation as? TargetAnnotation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: Self.reuseID, for: annotation)
            view.canShowCallout = false
            view.displayPriority = .required
            (view as? TargetView)?.onHover = { [weak self, weak mapView] hovered in
                guard let self, let mapView else { return }
                self.hover(hovered, on: mapView)
            }
            let size = sizeLevel(for: mapView.camera.centerCoordinateDistance)
            let key = iconKey(for: annotation, frame: CameraFrame(mapView.camera), size: size)
            annotation.iconKey = key
            view.image = icon(for: key)
            view.zPriority = annotation.id == selectedID ? .max : .defaultUnselected
            view.alphaValue = annotation.isAlternate ? 0.55 : 1
            return view
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if overlay is AuroraOverlay { return AuroraRenderer(overlay: overlay) }
            if overlay is WindOverlay {
                let renderer = WindRenderer(overlay: overlay)
                renderer.alpha = shadesWind ? windOpacity : 0
                return renderer
            }
            if overlay is AtmosphereOverlay {
                let renderer = AtmosphereRenderer(overlay: overlay)
                renderer.alpha = windOpacity
                return renderer
            }
            if overlay is HistoryMapOverlay { return HistoryMapRenderer(overlay: overlay) }
            if overlay is HistoryGroundOverlay { return HistoryGroundRenderer(overlay: overlay) }
            if let renderer = historyHighlightRenderer(for: overlay) { return renderer }
            if let renderer = surfaceRenderer(for: overlay) { return renderer }
            if let renderer = vorFanRenderer(for: overlay) { return renderer }
            if let renderer = localizerRenderer(for: overlay) { return renderer }
            if let wedge = overlay as? MKPolygon, wedge.title == DebugRadials.wedgeTitle {
                let renderer = MKPolygonRenderer(polygon: wedge)
                renderer.fillColor = NSColor.systemTeal.withAlphaComponent(0.2)
                renderer.strokeColor = NSColor.systemTeal.withAlphaComponent(0.6)
                renderer.lineWidth = 0.8
                return renderer
            }
            guard let line = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: line)
            if line.title == Self.unresolvedPlanTitle {
                renderer.strokeColor = NSColor.systemPurple.withAlphaComponent(0.9)
                renderer.lineWidth = 2
                renderer.lineCap = .round
                renderer.lineDashPattern = [0.5, 5]
                return renderer
            }
            if line.title == Self.planTitle || line.title == Self.filedPlanTitle {
                let filed = line.title == Self.filedPlanTitle
                renderer.strokeColor = (filed ? NSColor.systemGray : NSColor.systemPurple).withAlphaComponent(filed ? 0.7 : 0.9)
                renderer.lineWidth = filed ? 1.5 : 2
                renderer.lineDashPattern = [6, 4]
                return renderer
            }
            if line.title == DebugRadials.lineTitle {
                renderer.strokeColor = .systemTeal
                renderer.lineWidth = 1.5
                return renderer
            }
            if line.title == Self.intentTitle {
                renderer.strokeColor = NSColor.systemYellow.withAlphaComponent(0.85)
                renderer.lineWidth = 2
                renderer.lineDashPattern = [4, 4]
                return renderer
            }
            if line.title == Self.centerlineTitle {
                renderer.strokeColor = NSColor.systemGreen.withAlphaComponent(0.9)
                renderer.lineWidth = 2
                renderer.lineDashPattern = [2, 4]
                return renderer
            }
            if line.title == Self.routeTitle {
                renderer.strokeColor = NSColor.white.withAlphaComponent(0.85)
                renderer.lineWidth = 1.5
                renderer.lineDashPattern = [6, 5]
                return renderer
            }
            if line.title == Self.downlinkTitle || line.title == Self.uplinkTitle {
                renderer.strokeColor = (line.title == Self.downlinkTitle ? NSColor.systemOrange : .systemCyan).withAlphaComponent(0.85)
                renderer.lineWidth = 1.2
                renderer.lineDashPattern = [4, 4]
                return renderer
            }
            renderer.strokeColor = .systemYellow
            renderer.lineWidth = 3
            if line.title == Self.gapTitle {
                renderer.lineDashPattern = [2, 9]
                renderer.strokeColor = NSColor.systemYellow.withAlphaComponent(0.75)
            }
            // Filled from Flightradar24: thinner and dashed, below the recording's quality.
            if line.title == Self.externalTitle {
                renderer.lineWidth = 1.8
                renderer.lineDashPattern = [6, 4]
                renderer.strokeColor = NSColor.systemYellow.withAlphaComponent(0.85)
            }
            // The counterpart of a hovered disagreeing stretch.
            if line.title == Self.emphasisTitle || line.title == Self.emphasisDashedTitle {
                renderer.lineWidth = 5
                renderer.strokeColor = NSColor(calibratedRed: 1, green: 0.93, blue: 0.45, alpha: 1)
                if line.title == Self.emphasisDashedTitle { renderer.lineDashPattern = [8, 5] }
            }
            if line.title == Self.stravaTitle {
                renderer.strokeColor = NSColor(cgColor: Self.stravaColor) ?? .systemOrange
            }
            if line.title == Self.aboveTitle || line.title == Self.turbulentTitle {
                renderer.strokeColor = line.title == Self.turbulentTitle ? .systemRed : .systemOrange
                renderer.lineWidth = 6
            }
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        /// A press on an icon: Travel's, not MapKit's (which selects every
        /// icon a drag passes over and does not pan). Moved, it pans the
        /// map; released where it went down, it selects the icon.
        private var press: (start: NSPoint, last: NSPoint, view: MKAnnotationView, moved: Bool)?
        private var pressMonitor: Any?

        func ownPresses(on map: MKMapView) {
            guard pressMonitor == nil else { return }
            pressMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self, weak map] event in
                guard let self, let map, event.window === map.window else { return event }
                switch event.type {
                case .leftMouseDown:
                    self.press = nil
                    guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                          let view = Self.annotationView(at: event.locationInWindow, in: map) else { return event }
                    self.press = (event.locationInWindow, event.locationInWindow, view, false)
                    return nil
                case .leftMouseDragged:
                    guard var press = self.press else { return event }
                    let here = event.locationInWindow
                    if !press.moved, hypot(here.x - press.start.x, here.y - press.start.y) < 4 { return nil }
                    // The place under the pointer stays under it: the camera
                    // moves by what lies between where it was and where it is.
                    let from = map.convert(map.convert(press.last, from: nil), toCoordinateFrom: map)
                    let to = map.convert(map.convert(here, from: nil), toCoordinateFrom: map)
                    press.moved = true
                    press.last = here
                    self.press = press
                    guard CLLocationCoordinate2DIsValid(from), CLLocationCoordinate2DIsValid(to) else { return nil }
                    var longitude = to.longitude - from.longitude
                    if longitude > 180 { longitude -= 360 } else if longitude < -180 { longitude += 360 }
                    let camera = map.camera.copy() as! MKMapCamera
                    let center = camera.centerCoordinate
                    var newLongitude = center.longitude - longitude
                    if newLongitude > 180 { newLongitude -= 360 } else if newLongitude < -180 { newLongitude += 360 }
                    camera.centerCoordinate = CLLocationCoordinate2D(
                        latitude: max(-85, min(85, center.latitude - (to.latitude - from.latitude))), longitude: newLongitude)
                    map.camera = camera
                    return nil
                default:
                    guard let press = self.press else { return event }
                    self.press = nil
                    if !press.moved { self.select(press.view, on: map) }
                    return nil
                }
            }
        }

        /// The icon under a point of the window, if any.
        private static func annotationView(at point: NSPoint, in map: MKMapView) -> MKAnnotationView? {
            var view = map.window?.contentView?.hitTest(point)
            while let current = view {
                if let annotation = current as? MKAnnotationView { return annotation }
                if current === map { return nil }
                view = current.superview
            }
            return nil
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            // Presses are handled above: MapKit's own selections while the
            // button is down (or from pressure, or on release) are not.
            let mouse: Set<NSEvent.EventType> = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .pressure]
            if let event = NSApp.currentEvent, mouse.contains(event.type) || NSEvent.pressedMouseButtons & 1 != 0 {
                if let annotation = view.annotation { mapView.deselectAnnotation(annotation, animated: false) }
                return
            }
            select(view, on: mapView)
        }

        private func select(_ view: MKAnnotationView, on mapView: MKMapView) {
            if let airport = view.annotation as? HistoryAirportAnnotation {
                mapView.deselectAnnotation(airport, animated: false)
                onSelectHistoryAirport(airport.airport.code)
                return
            }
            if let mark = view.annotation as? MarkAnnotation {
                mapView.deselectAnnotation(mark, animated: false)
                onSelectMark(mark.mark.id)
                return
            }
            if let receiver = view.annotation as? ReceiverAnnotation {
                mapView.deselectAnnotation(receiver, animated: false)
                onSelectReceiver(receiver.mark.id)
                return
            }
            if let radar = view.annotation as? RadarAnnotation {
                mapView.deselectAnnotation(radar, animated: false)
                onSelectRadar(radar.mark.id)
                return
            }
            if let navaid = view.annotation as? NavaidAnnotation {
                mapView.deselectAnnotation(navaid, animated: false)
                onSelectNavaid(navaid.navaid.id)
                return
            }
            if let airport = view.annotation as? AirportAnnotation {
                // Hovering shows its card; a click goes there (as Go To).
                mapView.deselectAnnotation(airport, animated: false)
                onSelectAirport(airport.airport)
                return
            }
            guard let annotation = view.annotation as? TargetAnnotation else { return }
            // MapKit must not keep a selection of its own: clicking the map
            // would clear it, and clicking the same target again would be ignored.
            mapView.deselectAnnotation(annotation, animated: false)
            selectedID = annotation.id
            onSelect(annotation.id)
            refreshIcons(on: mapView)
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            refreshIcons(on: mapView)
            refreshAirportLabels(on: mapView)
            refreshHistoryAirports(on: mapView)
        }

        /// Stands appear close to the ground only, runway numbers a little
        /// higher: camera distances, in metres.
        static let standsBelow: CLLocationDistance = 8_000
        static let runwaysBelow: CLLocationDistance = 60_000
        var showsStands: Bool?
        var showsRunways: Bool?

        /// Shows or hides the stands and runway numbers when the camera
        /// crosses their distance.
        func refreshAirportLabels(on map: MKMapView) {
            let distance = map.camera.centerCoordinateDistance
            let stands = distance < Self.standsBelow, runways = distance < Self.runwaysBelow
            guard stands != showsStands || runways != showsRunways else { return }
            showsStands = stands
            showsRunways = runways
            for annotation in markAnnotations.values {
                switch annotation.mark.kind {
                case .stand, .assignedStand: map.view(for: annotation)?.isHidden = !stands
                case .runway: map.view(for: annotation)?.isHidden = !runways
                default: continue
                }
            }
        }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            windParticles?.pause()
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            // Once the camera has settled, not during a gesture.
            windParticles?.resume()
            applyStyle(to: mapView)
            syncSurfaces(surfaces, on: mapView)
            refreshHistoryMapZoom(on: mapView)
            hoverNavaid(nil, on: mapView)
            syncNavaids(on: mapView)
            syncAirports(on: mapView)
            // Aircraft left in place while out of view catch up.
            if let lastTargets { syncTargets(lastTargets.entities, highlighted: lastTargets.highlighted, on: mapView) }
        }
    }
}

/// Where the Mac is, as Maps shows it: a thin blue dot in a white ring, with
/// a faint halo.
final class MyLocationAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D

    init(coordinate: CLLocationCoordinate2D) { self.coordinate = coordinate }

    @MainActor static let image: NSImage = GlobeView.Coordinator.rasterized(NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
        let c = NSPoint(x: rect.midX, y: rect.midY)
        let blue = NSColor(calibratedRed: 0.0, green: 0.48, blue: 1.0, alpha: 1)
        blue.withAlphaComponent(0.18).setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - 10, y: c.y - 10, width: 20, height: 20)).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - 5.5, y: c.y - 5.5, width: 11, height: 11)).fill()
        blue.setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)).fill()
        return true
    })
}
