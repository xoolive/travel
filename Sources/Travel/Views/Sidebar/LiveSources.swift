import Adsb
import SwiftUI

/// One live source: status, and a button to start or stop it.
struct LiveRow: View {
    @Bindable var state: AppState
    let source: LiveSource
    let onEdit: () -> Void
    @State private var showsPanel = false

    var body: some View {
        let running = state.isRunning(source)
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if source.isDevice {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(source.name)
                        .lineLimit(1)
                }
                // A free receiver says nothing here (as in radio).
                if !(source.isDevice && caption == "Free") {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(heldElsewhere ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let identity {
                    // The port first: it tells identical dongles apart.
                    Text(identity)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(identity)
                }
            }
            Spacer(minLength: 4)
            if source.isDevice, state.receiver(for: source) != nil {
                let vor = state.vorReceptions[source.id] != nil
                Button {
                    showsPanel.toggle()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .help(vor ? "Gain, sample rate, VORs and recording" : "Datalink: region, channels, gain; uplink: gain")
                .padding(.trailing, SidebarHeader<EmptyView>.trailingInset)
                .popover(isPresented: $showsPanel, arrowEdge: .trailing) {
                    if vor {
                        SdrPanel(state: state, sourceID: source.id)
                    } else {
                        DatalinkPanel(state: state, sourceID: source.id)
                    }
                }
            }
            if source.isDevice, state.datalinkReceptions[source.id] != nil {
                Button {
                    state.stop(source)
                } label: {
                    Image(systemName: "stop.fill")
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .help("Stop receiving")
                .padding(.trailing, SidebarHeader<EmptyView>.trailingInset)
            } else if source.isDevice, state.vorReceptions[source.id] == nil, !tasks.isEmpty, isFree {
                Menu {
                    receiveMenu
                } label: {
                    Image(systemName: "play.fill")
                        .frame(width: 18, height: 18)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Receive datalink or uplink (VORs: from a VOR's card)")
                .padding(.trailing, SidebarHeader<EmptyView>.trailingInset)
            }
            if source.isDevice, let task = state.vorReceptions[source.id] {
                Button {
                    state.stopReception(source.id)
                } label: {
                    Image(systemName: "stop.fill")
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .help("Stop receiving \(task.vors.isEmpty ? "VORs" : task.vors.map { String(format: "%.2f", $0) }.joined(separator: ", "))")
                .padding(.trailing, SidebarHeader<EmptyView>.trailingInset)
            }
            if !source.isDevice {
                Button {
                    state.toggle(source)
                } label: {
                    Image(systemName: running ? "stop.fill" : "play.fill")
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .help(running ? "Stop" : "Start")
                // In the column of the section buttons (SidebarHeader).
                .padding(.trailing, SidebarHeader<EmptyView>.trailingInset)
            }
        }
        .help(help)
        .contextMenu {
            if !source.isDevice {
                Button(running ? "Stop" : "Start") { state.toggle(source) }
            }
            if source.isDevice {
                if let reception = state.datalinkReceptions[source.id] {
                    Button("Stop Receiving") { state.stop(source) }
                    let what = reception.task.isDatalink ? "Datalink" : "Uplink"
                    Button("Backfill Today's \(what)") { state.backfillToday(reception.task) }
                        .help("Reads what was recorded today (\(reception.task.folder)/…_sdr.jsonl) into the live view")
                } else if state.vorReceptions[source.id] == nil, !tasks.isEmpty, isFree {
                    Menu("Receive") { receiveMenu }
                }
                if state.vorReceptions[source.id] != nil {
                    Button("Stop Receiving") { state.stopReception(source.id) }
                } else if let owner = state.receiver(for: source)?.ownerProcess,
                          owner.pid != ProcessInfo.processInfo.processIdentifier,
                          let app = NSRunningApplication(processIdentifier: owner.pid) {
                    // Asked to quit, as from its menu: it can save and refuse.
                    Button("Quit \(app.localizedName ?? owner.name)") { app.terminate() }
                }
            }
            if source.isDevice {
                Button("Datalink Settings…") { showsPanel = true }
                    .disabled(state.vorReceptions[source.id] != nil)
                Button("Reset") { state.resetReceiver(source.id) }
                    .help("Default settings (gain, region, channels); what it receives is stopped")
            } else {
                Button("Edit…", action: onEdit)
                Button("Remove") { state.remove(source) }
            }
            Divider()
            Button("Clear Live Data") { state.clearLive() }
        }
    }

    /// What the device can receive, when Travel can open it.
    private var tasks: [SdrDatalinkReception.Task] {
        state.driver(of: source).map(SdrDatalinkReception.Task.offered) ?? []
    }

    private var isFree: Bool {
        guard let pid = state.receiver(for: source)?.ownerProcess?.pid else { return true }
        return pid == ProcessInfo.processInfo.processIdentifier
    }

    @ViewBuilder private var receiveMenu: some View {
        ForEach(tasks.filter(\.isDatalink)) { task in
            Button(task.rawValue) { state.receiveDatalink(task, on: source.id) }
        }
        if tasks.contains(.uplink) {
            Divider()
            Button(SdrDatalinkReception.Task.uplink.rawValue) { state.receiveDatalink(.uplink, on: source.id) }
                .help("Radar and TCAS interrogations, at 10 MS/s")
        }
        Divider()
        Text("VORs: from a VOR's card")
    }

    /// Held by another program (not this one opening it).
    private var heldElsewhere: Bool {
        guard source.isDevice, let receiver = state.receiver(for: source),
              state.vorReceptions[source.id] == nil, state.datalinkReceptions[source.id] == nil else { return false }
        if let owner = receiver.ownerProcess { return owner.pid != ProcessInfo.processInfo.processIdentifier }
        return receiver.owner != nil
    }

    /// A receiver's third line, as radio shows it: `port 0-1.3 · serial …`,
    /// the port alone without a serial (the serial alone when unplugged).
    private var identity: String? {
        guard let device = source.device else { return nil }
        let serial = device.serial.flatMap { $0.isEmpty ? nil : "serial " + LiveSource.Device.shownSerial($0) }
        let port = state.receiver(for: source).map { "port \($0.portPath)" }
        let parts = [port, serial].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var help: String {
        if source.service == .airframes { return "Airframes.io websocket, decoded by datalink · token in the keychain" }
        if source.service == .sero { return "SeRo Systems · " + (source.sensors ?? []).joined(separator: ", ") }
        if source.service == .beast {
            let place = source.latitude != nil ? source.receiverPosition.map(CoordinatesText.format) : source.position
            return "Beast \(source.address)" + (place.map { " · \($0)" } ?? "")
        }
        if source.service == .digitraffic { return "Digitraffic · ships around Finland" }
        if source.service == .flightradar24 { return "Flightradar24 live feed, every 10 s around your flights and the selected aircraft" }
        guard let device = source.device else { return "Redis \(source.address) · \(source.channels)" }
        let plugged = state.receiver(for: source)
        return [device.model, plugged.map { "port \($0.portPath)" }, device.serial.map { "serial \(LiveSource.Device.shownSerial($0))" },
                plugged?.ownerProcess.map { "held by \($0.name) (pid \($0.pid))" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var color: Color {
        if source.isDevice {
            guard let receiver = state.receiver(for: source) else { return .gray }
            if let reception = state.vorReceptions[source.id] { return reception.failure == nil ? .green : .red }
            if state.datalinkReceptions[source.id] != nil {
                if case .failed = state.status(of: source) { return .red }
                return .green
            }
            return receiver.owner == nil ? .blue : .orange
        }
        switch state.status(of: source) {
        case .off: return .gray
        case .connecting: return .yellow
        case .connected: return .green
        case .failed: return .red
        }
    }

    private var caption: String {
        if source.isDevice {
            guard let receiver = state.receiver(for: source) else { return "Unplugged" }
            if let reception = state.datalinkReceptions[source.id] {
                if case let .failed(message) = state.status(of: source) { return message }
                return reception.caption
            }
            if let reception = state.vorReceptions[source.id] {
                if let failure = reception.failure { return failure }
                let vors = reception.vors.map { String(format: "%.2f", $0) }.joined(separator: ", ")
                return String(format: "VOR %@ · %.3g MS/s", vors.isEmpty ? "starting" : vors, Double(reception.sampleRate) / 1e6)
            }
            if let owner = receiver.ownerProcess {
                return owner.pid == ProcessInfo.processInfo.processIdentifier ? "Opening…" : "In use by \(owner.name)"
            }
            if let owner = receiver.owner { return "In use by \(owner)" }
            return "Free"
        }
        switch state.status(of: source) {
        case .off: return source.address
        case .connecting: return "Connecting…"
        case .connected: return "Connected · \(source.address)"
        case let .failed(message): return "\(message) · retrying"
        }
    }
}

struct LiveSourceEditor: View {
    enum Mode: String, CaseIterable, Identifiable {
        case receiver = "Receiver"
        case redis = "Redis"
        case airframes = "Airframes.io"
        case flightradar24 = "Flightradar24"
        case sero = "SeRo"
        case digitraffic = "Digitraffic"
        case tcp = "TCP"
        case websocket = "WebSocket"
        case udp = "UDP"

        var id: String { rawValue }

        static let services: [Mode] = [.airframes, .flightradar24, .sero, .digitraffic]
        /// Beast receivers, by how they are reached (the sidebar's groups).
        static let beast: [Mode] = [.tcp, .websocket, .udp]
        /// One of each at most: their name is theirs.
        static let unique: Set<Mode> = [.redis, .airframes, .digitraffic]

        var scheme: String? {
            switch self {
            case .tcp: "tcp://"
            case .websocket: "ws://"
            case .udp: "udp://"
            default: nil
            }
        }

        init(_ source: LiveSource) {
            if source.isDevice { self = .receiver; return }
            switch source.service {
            case .airframes: self = .airframes
            case .flightradar24: self = .flightradar24
            case .sero: self = .sero
            case .digitraffic: self = .digitraffic
            case .beast:
                let address = source.address.trimmingCharacters(in: .whitespaces)
                self = address.hasPrefix("ws://") || address.hasPrefix("wss://") ? .websocket : address.hasPrefix("udp://") ? .udp : .tcp
            default: self = .redis
            }
        }
    }

    @Bindable var state: AppState
    @State var source: LiveSource
    let isNew: Bool
    let onSave: (LiveSource) -> Void
    @State private var mode: Mode
    /// A Beast receiver's address without its scheme (the mode's).
    @State private var host = ""
    /// Secrets typed in, never read back: the saved ones, each source's
    /// own, stay in the keychain.
    @State private var token = ""
    @State private var email = ""
    @State private var password = ""
    enum PlacedBy { case airport, coordinates }
    /// How a Beast receiver's position is given.
    @State private var placedBy = PlacedBy.airport
    /// Another source of the service whose saved secret this one takes.
    @State private var reuse: UUID?
    @State private var seroSensors: [SeroSensor] = []
    @State private var seroLoading = false
    @State private var seroError: String?
    @Environment(\.dismiss) private var dismiss

    init(state: AppState, source: LiveSource, isNew: Bool, onSave: @escaping (LiveSource) -> Void) {
        self.state = state
        var source = source
        // A new source is named after what is picked, unless given a name.
        if isNew { source.name = "" }
        if source.latitude == nil, let old = CoordinatesText.parse(source.position ?? "") {
            // Written "43.63, 1.37" before: now in their fields.
            source.latitude = old.latitude
            source.longitude = old.longitude
            source.position = nil
        }
        _source = State(initialValue: source)
        self.isNew = isNew
        self.onSave = onSave
        _placedBy = State(initialValue: source.latitude != nil ? .coordinates : .airport)
        var mode = Mode(source)
        if isNew {
            let taken = Set(state.liveSources.map(Mode.init).filter(Mode.unique.contains))
            if taken.contains(mode) { mode = .tcp }
        } else if mode.scheme != nil {
            let address = source.address.trimmingCharacters(in: .whitespaces)
            // wss:// kept as typed: the mode's scheme is ws://.
            _host = State(initialValue: address.hasPrefix("wss://") ? address
                : String(address.drop { $0 != "/" }.drop { $0 == "/" }))
        }
        _mode = State(initialValue: mode)
    }

    /// What can be added: receivers are listed as they are plugged in,
    /// Redis and Digitraffic once.
    private var taken: Set<Mode> {
        Set(state.liveSources.filter { $0.id != source.id }.map(Mode.init).filter(Mode.unique.contains))
    }

    /// Whether this source's secret is saved (editing it).
    private func saved(_ account: String) -> Bool {
        !isNew && Keychain.read(account, of: source.id)?.isEmpty == false
    }

    /// The keychain account of the mode's secret (Flightradar24: the login).
    private var secretAccount: String? {
        switch mode {
        case .airframes: AirframesFeed.tokenAccount
        case .sero: SeroFeed.tokenAccount
        case .flightradar24: Flightradar24Feed.credentialsAccount
        default: nil
        }
    }

    /// Secrets of the kind saved for other sources, removed ones included:
    /// theirs can be taken (never shown), a source not having one yet.
    /// Named after their source, else (removed) Flightradar24's email or
    /// when it was saved.
    private var reusable: [(id: UUID, name: String)] {
        guard let account = secretAccount, !saved(account) else { return [] }
        // The same secret once (a source made from another's account):
        // a source's own before a removed one's.
        let existing = Set(state.liveSources.map(\.id))
        var seen = Set<String>()
        let all = Keychain.saved(account).filter { $0.id != source.id }
        let entries = (all.filter { existing.contains($0.id) } + all.filter { !existing.contains($0.id) })
            .filter { entry in
                Keychain.read(account, of: entry.id).map {
                    // Flightradar24: one per email, the latest password.
                    seen.insert(mode == .flightradar24 ? String($0.split(separator: "\n").first ?? "") : $0).inserted
                } ?? false
            }
        return entries.compactMap { entry in
            if let other = state.liveSources.first(where: { $0.id == entry.id }) {
                return (entry.id, "Same as \(other.name)")
            }
            if mode == .flightradar24, let email = Flightradar24Feed.credentials(of: entry.id)?.email {
                return (entry.id, email)
            }
            let when = entry.modified.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "earlier"
            return (entry.id, "Saved \(when)")
        }
    }

    /// Reuse, else typed in: the picker over the secret's fields.
    @ViewBuilder private var reuseField: some View {
        let others = reusable
        if !others.isEmpty {
            Picker("Account", selection: $reuse) {
                Text("New").tag(UUID?.none)
                ForEach(others, id: \.id) { other in
                    Text(other.name).tag(UUID?.some(other.id))
                }
            }
        }
    }

    private func secretPrompt(_ account: String, _ otherwise: String) -> Text {
        // Editing: whether one is saved, said either way.
        Text(saved(account) ? "Saved in the keychain" : isNew ? otherwise : "None saved")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "New Live Source" : "Edit Live Source")
                .font(.headline)
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    if isNew {
                        Picker("Source", selection: $mode) {
                            if !taken.contains(.redis) { Text(Mode.redis.rawValue).tag(Mode.redis) }
                            Section("Services") {
                                ForEach(Mode.services.filter { !taken.contains($0) }) { Text($0.rawValue).tag($0) }
                            }
                            Section("Beast receivers") {
                                ForEach(Mode.beast) { Text($0.rawValue).tag($0) }
                            }
                        }
                    }
                    if Mode.unique.contains(mode) || mode == .receiver {
                        // Theirs alone: nothing to tell apart.
                        LabeledContent("Name", value: mode == .receiver ? (source.device?.model ?? source.name) : mode.rawValue)
                    } else {
                        TextField("Name", text: $source.name, prompt: Text(mode.scheme == nil ? mode.rawValue : "Beast"))
                    }
                }
                fields
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 460)
        // A SeRo source's sensors listed again, to change the choice.
        // A new source takes the latest saved account of its kind, unless
        // New is picked.
        .onChange(of: mode, initial: true) { reuse = isNew ? reusable.first?.id : nil }
        .task(id: mode) {
            if mode == .sero, saved(SeroFeed.tokenAccount), seroSensors.isEmpty { loadSeroSensors() }
        }
    }

    @ViewBuilder private var fields: some View {
        switch mode {
        case .receiver:
            if let driver = state.driver(of: source), ["rtlsdr", "airspy"].contains(driver) {
                let supported = SdrSettings.biasTeeDrivers.contains(driver)
                Section {
                    Toggle("Bias tee", isOn: Binding(
                        get: { supported && source.sdr?.biasTee == true },
                        set: { on in
                            var settings = source.sdr ?? SdrSettings()
                            settings.biasTee = on ? true : nil
                            source.sdr = settings
                            // At once, on what it receives now.
                            state.updateSdrSettings(source.id) { $0.biasTee = on ? true : nil }
                        }))
                    .disabled(!supported)
                    .help(supported
                          ? "Puts DC voltage on the antenna connector, to power an LNA or an active antenna. Off unless one needs it: it can damage equipment that does not expect it. Switched at once while receiving; off when the receiver is closed."
                          : "Not for this receiver")
                }
            }
        case .redis:
            Section {
                TextField("Address", text: $source.address, prompt: Text("127.0.0.1:6379"))
                TextField("Channels", text: $source.channels, prompt: Text("jet1090 ship162"))
            } footer: {
                footer("Pub/sub channels carrying jet1090 or ship162 decoded JSON.")
            }
        case .airframes:
            Section {
                reuseField
                if reuse == nil {
                    SecureField("Token", text: $token, prompt: secretPrompt(AirframesFeed.tokenAccount, "Optional"))
                }
                TextField("Radius (km)", value: $source.radius, format: .number, prompt: Text("Everything"))
                // While Live ▸ Record is on.
                Picker("Record", selection: Binding(get: { source.record == .everything ? .everything : .kept }, set: { source.record = $0 })) {
                    Text("What the radius keeps").tag(LiveSource.Recording.kept)
                    Text("Everything").tag(LiveSource.Recording.everything)
                }
            } footer: {
                footer("The radius keeps aircraft around the one followed (yours, else the selected one, else this Mac). While Live ▸ Record is on, written to \(History.displayFolder)/vdl2/.")
            }
        case .flightradar24:
            Section {
                reuseField
                if reuse == nil {
                    TextField("Email", text: $email, prompt: secretPrompt(Flightradar24Feed.credentialsAccount, "Optional"))
                    SecureField("Password", text: $password, prompt: secretPrompt(Flightradar24Feed.credentialsAccount, "Optional"))
                }
                TextField("Area (± °)", value: $source.span, format: .number, prompt: Text("None"))
            } footer: {
                footer("Asked every 10 s for your flights in progress and the selected aircraft; with an area, everything within so many degrees north, south, west and east of the aircraft followed, else this Mac. While Live ▸ Record is on, your flights' tracks go to \(History.displayFolder)/flightradar24/. Without an account, fewer fields.")
            }
        case .sero:
            Section {
                reuseField
                if reuse == nil {
                    SecureField("Token", text: $token, prompt: secretPrompt(SeroFeed.tokenAccount, "Required"))
                }
                LabeledContent("Sensors") {
                    HStack {
                        if seroLoading { ProgressView().controlSize(.small) }
                        Button("Load", action: loadSeroSensors)
                            .disabled(seroLoading || (token.isEmpty && !saved(SeroFeed.tokenAccount) && reuse == nil))
                    }
                }
                if let seroError {
                    Text(seroError).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
                ForEach(seroSensors, id: \.serial) { sensor in
                    Toggle(isOn: Binding(
                        get: { source.sensors?.contains(sensor.alias) ?? false },
                        set: { on in
                            var chosen = Set(source.sensors ?? [])
                            if on { chosen.insert(sensor.alias) } else { chosen.remove(sensor.alias) }
                            source.sensors = seroSensors.map(\.alias).filter(chosen.contains)
                        })) {
                        LabeledContent(sensor.alias.isEmpty ? String(sensor.serial) : sensor.alias, value: Self.lastSeen(sensor.lastSeen))
                    }
                }
            }
        case .digitraffic:
            Section {
            } footer: {
                footer("Ships around Finland, from Fintraffic's public broker.")
            }
        case .tcp, .websocket, .udp:
            Section {
                TextField("Address", text: $host, prompt: Text(mode == .websocket ? "host:8080" : "host:30005"))
            } footer: {
                if mode == .websocket { footer("ws:// unless wss:// is typed.") }
            }
            Section {
                Picker("Position", selection: $placedBy) {
                    Text("Airport").tag(PlacedBy.airport)
                    Text("Coordinates").tag(PlacedBy.coordinates)
                }
                .pickerStyle(.segmented)
                if placedBy == .airport {
                    AirportField(code: Binding(get: { source.position ?? "" }, set: { source.position = $0 }))
                } else {
                    TextField("Latitude", value: $source.latitude, format: .number, prompt: Text("49.0097"))
                    TextField("Longitude", value: $source.longitude, format: .number, prompt: Text("2.5479"))
                    TextField("Altitude (m)", value: $source.altitude, format: .number, prompt: Text("Optional"))
                }
            }
        }
    }

    private func footer(_ text: String) -> some View {
        // A grouped form's footers go to the trailing edge: held leading.
        HStack {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    /// A Beast receiver's whole address: the mode's scheme unless typed.
    private var beastAddress: String {
        let typed = host.trimmingCharacters(in: .whitespaces)
        return typed.contains("://") ? typed : (mode.scheme ?? "") + typed
    }

    private var canSave: Bool {
        switch mode {
        case .receiver: true
        case .redis: !source.address.trimmingCharacters(in: .whitespaces).isEmpty && !taken.contains(.redis)
        case .tcp, .websocket, .udp:
            !host.trimmingCharacters(in: .whitespaces).isEmpty
                && ["ws://", "wss://", "tcp://", "udp://"].contains(where: beastAddress.hasPrefix)
                && (placedBy == .airport
                    ? source.position?.trimmingCharacters(in: .whitespaces).isEmpty ?? true || BeastFeed.position(source.position) != nil
                    : (source.latitude == nil) == (source.longitude == nil)
                        && (source.latitude.map { abs($0) <= 90 } ?? true) && (source.longitude.map { abs($0) <= 180 } ?? true))
        case .airframes: !taken.contains(.airframes)
        case .flightradar24: true
        case .digitraffic: !taken.contains(.digitraffic)
        case .sero: !(source.sensors ?? []).isEmpty && (saved(SeroFeed.tokenAccount) || reuse != nil || !SeroFeed.cleaned(token).isEmpty)
        }
    }

    /// The token typed, else this source's saved one.
    private var currentSeroToken: String {
        let typed = SeroFeed.cleaned(token)
        if let reuse, typed.isEmpty { return Keychain.read(SeroFeed.tokenAccount, of: reuse) ?? "" }
        return typed.isEmpty ? Keychain.read(SeroFeed.tokenAccount, of: source.id) ?? "" : typed
    }

    private func loadSeroSensors() {
        let token = currentSeroToken
        seroLoading = true
        seroError = nil
        Task {
            let result = await Task.detached { Result { try SeroFeed.sensors(token: token) } }.value
            seroLoading = false
            switch result {
            case let .success(sensors):
                seroSensors = sensors
                if sensors.isEmpty { seroError = "No sensor for this token" }
            case let .failure(error):
                seroError = "\(error)"
            }
        }
    }

    private static func lastSeen(_ milliseconds: UInt64) -> String {
        guard milliseconds > 0 else { return "never" }
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        return RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
    }

    /// The sources kept, this one included.
    private var liveIDs: Set<UUID> { Set(state.liveSources.map(\.id) + [source.id]) }

    private func save() {
        var saved = source
        saved.name = saved.name.trimmingCharacters(in: .whitespaces)
        if mode != .receiver {
            saved.device = nil
            saved.channels = mode == .redis ? saved.channels : ""
        }
        switch mode {
        case .receiver:
            saved.name = saved.device?.model ?? saved.name
        case .redis:
            saved.service = nil
            saved.address = saved.address.trimmingCharacters(in: .whitespaces)
            saved.name = "Redis"
        case .tcp, .websocket, .udp:
            saved.service = .beast
            saved.address = beastAddress
            if placedBy == .airport {
                let position = saved.position?.trimmingCharacters(in: .whitespaces).uppercased()
                saved.position = position?.isEmpty == false ? position : nil
                saved.latitude = nil
                saved.longitude = nil
                saved.altitude = nil
            } else {
                saved.position = nil
            }
            if saved.name.isEmpty { saved.name = "Beast" }
        case .airframes:
            saved.service = .airframes
            saved.address = "airframes.io"
            let typed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if !typed.isEmpty { Keychain.replace(typed, AirframesFeed.tokenAccount, of: saved.id, live: liveIDs) }
            saved.name = "Airframes.io"
        case .sero:
            saved.service = .sero
            saved.address = "secureadsb.com"
            if saved.name.isEmpty { saved.name = "SeRo" }
            let typed = SeroFeed.cleaned(token)
            if !typed.isEmpty { Keychain.replace(typed, SeroFeed.tokenAccount, of: saved.id, live: liveIDs) }
        case .digitraffic:
            saved.service = .digitraffic
            saved.address = "meri.digitraffic.fi"
            saved.name = "Digitraffic"
        case .flightradar24:
            saved.service = .flightradar24
            saved.address = "flightradar24.com"
            if saved.name.isEmpty { saved.name = "Flightradar24" }
            let login = email.trimmingCharacters(in: .whitespacesAndNewlines)
            if !login.isEmpty, !password.isEmpty {
                Keychain.replace("\(login)\n\(password)", Flightradar24Feed.credentialsAccount, of: saved.id, live: liveIDs,
                                 companions: [Flightradar24Feed.tokenAccount])
                // Another account: its own token.
                Keychain.write("", Flightradar24Feed.tokenAccount, of: saved.id)
            }
        }
        // Another source's secret, copied as this one's own.
        if let reuse, let account = secretAccount, let secret = Keychain.read(account, of: reuse) {
            Keychain.replace(secret, account, of: saved.id, live: liveIDs,
                             companions: mode == .flightradar24 ? [Flightradar24Feed.tokenAccount] : [])
        }
        onSave(saved)
        dismiss()
    }
}

/// An airport typed in, completed from a menu of the ones it matches (the
/// field's own dropdown, macOS's completion).
struct AirportField: View {
    @Binding var code: String

    var body: some View {
        let field = TextField("Airport", text: $code, prompt: Text("LFPG, CDG…"))
        if #available(macOS 15.0, *) {
            let typed = code.trimmingCharacters(in: .whitespaces)
            // None once one is chosen.
            let matches = typed.isEmpty || Airports.search(typed, limit: 1).first?.icao == typed
                ? [] : Airports.search(typed, limit: 8)
            field.textInputSuggestions {
                ForEach(matches) { airport in
                    Text("\(airport.icao)  \(airport.name)")
                        .textInputCompletion(airport.icao)
                }
            }
        } else {
            field
        }
    }
}
