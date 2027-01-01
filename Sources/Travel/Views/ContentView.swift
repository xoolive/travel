import SwiftUI

/// Sizes of the floating layout.
enum Layout {
    static let margin: CGFloat = 10
    /// Height of the window header, which appears when the pointer is over it.
    static let header: CGFloat = 30
    static let panelWidth: CGFloat = 330
    /// Left edge of what floats beside the side panel.
    static let contentLeading = panelWidth + 2 * margin
    static let clockHeight: CGFloat = 44
    static let corner: CGFloat = 18
}

extension View {
    /// The translucent rounded surface shared by everything floating on the map.
    func floatingPanel(corner: CGFloat = Layout.corner) -> some View {
        background(.regularMaterial, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(.white.opacity(0.1)))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
    }
}

/// The map fills the window; everything else floats on it.
struct ContentView: View {
    @Bindable var state: AppState
    @State private var style: GlobeStyle = .standard
    /// The sources panel: open at launch, unless recordings are opened with it.
    @State var showSources = true
    @State private var isDropTarget = false
    @State var zoomRequest = 0
    @State private var headerHovered = false
    @State private var windowHeight: CGFloat = 800
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ZStack(alignment: .topLeading) {
            MapPane(state: state, style: style, zoomRequest: zoomRequest)

            WindowHeader(title: state.dataset?.name ?? "Travel", isHovered: $headerHovered)

            // Table, controls and clock share the area beside the side panel.
            VStack(spacing: Layout.margin) {
                HStack {
                    Spacer()
                    controls
                }
                // A runway's localizer: what it is, what was received.
                if let localizer = state.selectedLocalizerItem {
                    HStack {
                        Spacer()
                        LocalizerCard(
                            localizer: localizer,
                            reading: state.localizerReadings[localizer.id]?.reading(at: state.replayTime),
                            frames: state.localizerReadings[localizer.id] ?? [],
                            seek: state.replayTime == nil ? nil : { time in
                                state.isPlaying = false
                                state.seek(to: time)
                            },
                            receivers: state.sdrSources.map { entry in
                                (entry.source.id, entry.source.name, entry.plugged,
                                 state.isReceivingLocalizer(localizer, on: entry.source.id))
                            },
                            receive: { state.receiveLocalizer(localizer, on: $0) },
                            stopReceiving: { state.stopReceivingLocalizer(localizer, on: $0) }
                        ) { state.closeLocalizer(localizer.id) }
                            .frame(width: 300)
                            .floatingPanel(corner: 14)
                    }
                    .transition(.opacity)
                }
                // A receiver: what it hears.
                if let receiver = state.selectedReceiverMark {
                    HStack {
                        Spacer()
                        ReceiverCard(receiver: receiver, rates: state.receiverRates[receiver.serial] ?? [],
                                     since: state.receiverSince[receiver.serial]) { state.selectedReceiver = nil }
                            .frame(width: 300)
                            .floatingPanel(corner: 14)
                    }
                    .transition(.opacity)
                }
                if let radar = state.selectedRadarMark {
                    HStack {
                        Spacer()
                        RadarCard(radar: radar, aircraft: state.selectedRadarCount) { state.selectedRadar = nil }
                            .frame(width: 300)
                            .floatingPanel(corner: 14)
                    }
                    .transition(.opacity)
                }
                // An airport of the history map: its statistics.
                if let code = state.selectedHistoryAirport {
                    HStack {
                        Spacer()
                        HistoryAirportCard(
                            stats: AirportStats(code: code, trips: state.historyMapEntries,
                                                cancelled: state.historyMapCancelled, events: state.historyMapEvents,
                                                since: state.historyMapFirstYear),
                            scope: "\(state.historyMapEntries.count) trips on the map",
                            filter: state.historyAirportFilter,
                            toggle: { state.toggleHistoryAirportFlights(departures: $0) },
                            toggleRunway: { state.toggleHistoryAirportRunway($0, departures: $1) }
                        ) { state.closeHistoryAirport() }
                            .frame(width: 330)
                            .floatingPanel(corner: 14)
                    }
                    .transition(.opacity)
                }
                // A station: what is known of it, and what was received from it.
                if let navaid = state.selectedNavaidItem {
                    HStack {
                        Spacer()
                        NavaidCard(
                            navaid: navaid,
                            sessions: state.vorSessions.filter { $0.navaid?.id == navaid.id && !state.vorSessionsOffCard.contains($0.id) },
                            time: state.replayTime,
                            expected: { state.expectedRadial($0, at: $1) },
                            closeSession: { state.vorSessionsOffCard.insert($0) },
                            seek: state.replayTime == nil ? nil : { state.seek(to: $0) },
                            audio: { session in
                                state.canPlay(session)
                                    ? (state.playingVorSession == session.id, { state.toggleVorAudio(session.id) })
                                    : nil
                            },
                            receivers: state.sdrSources.map { entry in
                                (entry.source.id, entry.source.name, entry.plugged,
                                 navaid.frequency.map { state.isReceiving($0, on: entry.source.id) } ?? false)
                            },
                            receive: { state.receiveVor(navaid, on: $0) },
                            stopReceiving: { id in navaid.frequency.map { state.stopReceiving($0, on: id) } }
                        ) {
                            state.selectedNavaid = nil
                            state.selectedVorSession = nil
                        }
                        .frame(width: 330)
                        .floatingPanel(corner: 14)
                    }
                    .transition(.opacity)
                } else if let session = state.selectedVorSessionItem {
                    // Received, but no station found.
                    HStack {
                        Spacer()
                        VorSessionCard(session: session, time: state.replayTime, expected: { state.expectedRadial(session, at: $0) },
                                       seek: state.replayTime == nil ? nil : { state.seek(to: $0) },
                                       audio: state.canPlay(session)
                                           ? (state.playingVorSession == session.id, { state.toggleVorAudio(session.id) })
                                           : nil) {
                            state.selectedVorSession = nil
                        }
                        .frame(width: 330)
                        .floatingPanel(corner: 14)
                    }
                    .transition(.opacity)
                }
                Spacer(minLength: 0)
                if state.showsTable {
                    // A drawer above the clock: at most half the window.
                    EntityTable(state: state, maxHeight: windowHeight / 2)
                        .clipShape(RoundedRectangle(cornerRadius: Layout.corner, style: .continuous))
                        .floatingPanel()
                }
                // A receivers' day, or today's live.
                if state.openDay != nil || state.dataset?.isLive == true {
                    DayBar(state: state, open: state.openDay)
                        .frame(maxWidth: 900)
                        .padding(.trailing, 110)
                }
                if state.openDay == nil, state.dataset?.isLive != true, state.dataset != nil || state.replaysVorOnly {
                    ClockBar(state: state)
                        .frame(maxWidth: 900)
                        // Clear of the map's compass and zoom buttons.
                        .padding(.trailing, 110)
                }
            }
            .padding(.leading, panelVisible ? Layout.contentLeading : Layout.margin)
            .padding([.trailing, .bottom], Layout.margin)
            .padding(.top, Layout.header + 4)

            // The wind layer: its level above the map's compass, its scale
            // left of the zoom buttons (above the clock when it shows).
            if state.showsWeather {
                WindLevelSlider(state: state)
                    .floatingPanel(corner: 12)
                    .padding(.trailing, 12)
                    .padding(.bottom, 70)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.opacity)
                WindScale(state: state)
                    .floatingPanel(corner: 12)
                    .padding(.trailing, 132)
                    .padding(.bottom, state.dataset != nil || state.replaysVorOnly ? Layout.clockHeight + 2 * Layout.margin : 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.opacity)
            }

            if panelVisible {
                SidePanel(state: state, showSources: $showSources)
                    .frame(width: Layout.panelWidth)
                    .padding([.leading, .trailing], Layout.margin)
                    .padding(.top, Layout.header + 4)
                    // The map's logo and legal link stay visible under the panel.
                    .padding(.bottom, Layout.margin + 26)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            StatusOverlay(state: state)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.leading, panelVisible ? Layout.contentLeading : 0)

            if state.showsGoTo {
                // Closed by a click anywhere else.
                Color.black.opacity(0.001)
                    .onTapGesture { state.showsGoTo = false }
                GoToPanel(state: state)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 90)
                    .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.15), value: state.showsGoTo)
        .animation(.snappy(duration: 0.25), value: panelVisible)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onChange(of: geometry.size.height, initial: true) { _, height in windowHeight = height }
            }
        }
        .ignoresSafeArea()
        .onAppear {
            let open = openWindow
            AppDelegate.openWindow = { open(id: AppDelegate.windowID) }
        }
        .task { await applyLaunchOptions() }
        .dropDestination(for: URL.self) { urls, _ in
            state.add(urls)
            return true
        } isTargeted: {
            isDropTarget = $0
        }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: 4)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
    }

    /// The side panel exists for a selected target, or when sources are asked for.
    private var panelVisible: Bool {
        showSources || state.selectedID != nil || state.selectedFlightID != nil || state.selectedPlanID != nil
    }

    private var controls: some View {
        HStack(spacing: 2) {
            ActivityIndicator(state: state)

            Toggle(isOn: $showSources) {
                Image(systemName: "sidebar.left")
            }
            .toggleStyle(.button)
            .help("Show live sources and recordings")

            Toggle(isOn: $state.showsTable) {
                Image(systemName: "tablecells")
            }
            .toggleStyle(.button)
            .help("Show the table of aircraft and ships")

            // The layers of the map: navaids, airports, aurora forecast.
            Menu {
                Toggle(isOn: $state.mapLayers.navaids) {
                    Label { Text("Navaids") } icon: { Image(nsImage: NavaidSymbol.toolbarIcon) }
                }
                Toggle(isOn: $state.mapLayers.airports) {
                    Label { Text("Airports") } icon: { Image(nsImage: AirportSymbol.toolbarIcon) }
                }
                Toggle(isOn: $state.mapLayers.receivers) {
                    Label("Receivers", systemImage: "dot.radiowaves.left.and.right")
                }
                Toggle(isOn: $state.mapLayers.radars) {
                    Label { Text("Radars (SSR)") } icon: { Image(nsImage: GlobeView.Coordinator.radarToolbarIcon) }
                }
                Divider()
                Toggle(isOn: $state.showsWind) {
                    Label("Wind", systemImage: "wind")
                }
                Toggle(isOn: $state.showsTemperature) {
                    Label("Temperature", systemImage: "thermometer.medium")
                }
                Toggle(isOn: $state.showsContrails) {
                    Label { Text("Contrails") } icon: { Image(nsImage: AtmosphereOverlay.contrailIcon) }
                }
                Toggle(isOn: $state.showsAurora) {
                    Label("Aurora Forecast", systemImage: "sparkles")
                }
            } label: {
                Image(systemName: "square.3.layers.3d")
            }
            .menuIndicator(.hidden)
            .help("Layers of the map: navaids, airports, receivers, wind, aurora forecast")

            Menu {
                Picker("Map style", selection: $style) {
                    ForEach(GlobeStyle.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "map")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Map style")

            Button(action: state.cycleMyLocation) {
                Image(systemName: state.myLocationMode == .centered ? "location.fill" : "location")
                    .foregroundStyle(state.myLocationMode == .off ? Color.primary : Color.accentColor)
            }
            .help("Show my position")

            Button {
                state.showsTable = false
                zoomRequest += 1
            } label: {
                Image(systemName: "scope")
            }
            .help("Center the map")
            .disabled(state.dataset?.hasPositions != true)
        }
        .buttonStyle(.borderless)
        .font(.title3)
        .padding(.horizontal, 10)
        .frame(height: 36)
        .floatingPanel(corner: 12)
    }
}
