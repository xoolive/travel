import SwiftUI

struct MapPane: View {
    @Bindable var state: AppState
    let style: GlobeStyle
    let zoomRequest: Int

    var body: some View {
        GlobeView(
            entities: state.entities + state.alternateEntities,
            selectedID: state.selectedID,
            track: state.selectedTrack,
            marks: state.layoutMarks + state.stationMarks + state.selectedMarks + planMarks + [state.searchedFix].compactMap { $0 },
            radars: state.mapLayers.radars ? state.radarMarks : [],
            receivers: state.mapLayers.receivers ? state.receiverMarks : [],
            highlighted: state.highlighted,
            mineID: state.mineID,
            route: state.mineRoute,
            intent: state.selectedIntent,
            plans: shownRoutes.values.flatMap { $0.stretches.resolved },
            replacedPlans: shownRoutes.values.flatMap { $0.replaced.map { $0.map(\.position) } },
            unresolvedPlans: shownRoutes.values.flatMap { $0.stretches.unresolved },
            surfaces: state.airportLayouts.mapValues(\.surfaces),
            mineNote: state.mineNote,
            centerline: state.mineAlignment?.ongoing == true ? state.mineCenterline : [],
            aurora: state.showsAurora ? state.aurora : nil,
            wind: state.showsWind ? state.wind : nil,
            windOpacity: state.windOpacity,
            atmosphere: state.atmosphereShading == nil ? nil : state.atmosphere,
            atmosphereShading: state.atmosphereShading,
            contrailEfficiency: state.contrailEfficiency,
            historyMap: state.historyMap,
            navaids: state.shownNavaids,
            selectedNavaid: state.selectedNavaid,
            showsAirports: state.mapLayers.airports,
            showsClosedAirports: state.showsClosedAirports,
            showsNonCommercialAirports: state.showsNonCommercialAirports,
            airportTableVersion: state.airportTableVersion,
            myLocation: state.myLocationMode == .off ? nil : state.here,
            vorFans: state.vorSessions.compactMap { session in
                VorFan(session, declination: state.vorDeclination(session),
                       time: state.replayTime, receiver: state.vorReceiver)
            },
            localizers: state.localizerCones,
            style: style,
            focus: focus,
            zoomRequest: zoomRequest,
            onSelect: { id in
                // The second aircraft (Flightradar24) stands for the first.
                state.selectedID = id.hasSuffix(Dataset.alternateSuffix) ? String(id.dropLast(Dataset.alternateSuffix.count)) : id
            },
            onHoverRadar: { state.hoveredInterrogators = $0 },
            onSelectRadar: { state.selectedRadar = state.selectedRadar == $0 ? nil : $0 },
            onSelectReceiver: { state.selectedReceiver = state.selectedReceiver == $0 ? nil : $0 },
            onSelectAirport: { state.toggleAirport($0) },
            onSelectMark: { id in
                if id == AppState.searchedFixID { state.searchedFix = nil }
                // "rwyLFBO/32L/3": a runway's designator.
                let parts = id.split(separator: "/")
                if id.hasPrefix("rwy"), parts.count == 3 {
                    state.toggleLocalizer(airport: String(parts[0].dropFirst(3)), runway: String(parts[1]))
                }
            },
            onSelectNavaid: { state.selectNavaid(state.selectedNavaid == $0 ? nil : $0) },
            onSelectHistoryAirport: { state.selectHistoryAirport($0) },
            planLegs: planLegs,
            onHoverPlanLeg: { leg in
                let hovered = leg.map { AppState.HoveredLeg(plan: $0.plan, leg: $0.leg) }
                if state.hoveredLeg != hovered { state.hoveredLeg = hovered }
            }
        )
    }

    /// The routes of the plans loaded, but those switched off on their card.
    private var shownRoutes: [String: PlanRoute] {
        state.planRoutes.filter { !state.hiddenPlans.contains($0.key) }
    }

    /// The legs of the plans shown, each to a point.
    private var planLegs: [PlanLeg] {
        shownRoutes.flatMap { id, route in
            zip(route.points, route.points.dropFirst()).map { a, b in PlanLeg(plan: id, from: a.position, to: b) }
        }
    }

    /// Waypoint names of the dropped flight plans (airports aside).
    private var planMarks: [TrackMark] {
        shownRoutes.flatMap { id, route in
            route.points.dropFirst().dropLast().enumerated().map { n, point in
                TrackMark(id: "p\(id)\(n)", kind: .waypoint, position: point.position, label: point.name)
            }
            // The filed SID or STAR that B2B replaced, in gray; their airports aside.
            + route.replaced.enumerated().flatMap { k, points in
                points.filter { $0.name != route.points.first?.name && $0.name != route.points.last?.name }
                    .filter { point in !route.points.contains { $0.name == point.name } }
                    .enumerated().map { n, point in
                        TrackMark(id: "f\(id)\(k)-\(n)", kind: .filedWaypoint, position: point.position, label: point.name)
                    }
            }
        }
    }

    private var focus: MapFocus? {
        if let requested = state.requestedFocus { return requested }
        guard let dataset = state.dataset, dataset.hasPositions else { return nil }
        // Airframes.io's aircraft are all over the globe: their middle means nothing.
        if dataset.isLive, state.runsWorldwideFeed { return nil }
        return MapFocus(id: dataset.id, center: dataset.firstPosition ?? dataset.center, extent: dataset.extent)
    }
}

struct StatusOverlay: View {
    @Bindable var state: AppState

    var body: some View {
        if let progress = state.loadProgress {
            panel {
                Text("Loading recording…").font(.headline)
                ProgressView(value: progress).frame(width: 240)
            }
        } else if let error = state.loadError {
            panel {
                Text(error).font(.headline)
                Button("Dismiss") { state.loadError = nil }
            }
        }
    }

    private func panel(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 10, content: content)
            .padding(26)
            .floatingPanel()
    }
}
