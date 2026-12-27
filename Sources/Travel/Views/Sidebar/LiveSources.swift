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
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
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

    private var help: String {
        if source.service == .airframes { return "Airframes.io websocket, decoded by datalink · token in the keychain" }
        if source.service == .flightradar24 { return "Flightradar24 live feed, every 10 s around your flights and the selected aircraft" }
        guard let device = source.device else { return "Redis \(source.address) · \(source.channels)" }
        let plugged = state.receiver(for: source)
        return [device.model, device.serial.map { "serial \($0)" }, plugged.map { "port \($0.portPath)" },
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

        var id: String { rawValue }

        /// What can be added: receivers are listed as they are plugged in.
        static let addable: [Mode] = [.redis, .airframes, .flightradar24]
    }

    @Bindable var state: AppState
    @State var source: LiveSource
    let isNew: Bool
    let onSave: (LiveSource) -> Void
    @State private var mode: Mode
    /// Typed in, never read back: the saved one stays in the keychain.
    @State private var token = ""
    @State private var hasToken = Keychain.read(AirframesFeed.tokenAccount)?.isEmpty == false
    @State private var email = ""
    @State private var password = ""
    @State private var hasAccount = Flightradar24Feed.hasCredentials
    @Environment(\.dismiss) private var dismiss

    init(state: AppState, source: LiveSource, isNew: Bool, onSave: @escaping (LiveSource) -> Void) {
        self.state = state
        var source = source
        // A new source is named after what is picked, unless given a name.
        if isNew { source.name = "" }
        _source = State(initialValue: source)
        self.isNew = isNew
        self.onSave = onSave
        _mode = State(initialValue: source.service == .airframes ? .airframes
            : source.service == .flightradar24 ? .flightradar24 : source.isDevice ? .receiver : .redis)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "New Live Source" : source.isDevice ? "Rename Receiver" : "Edit Live Source")
                .font(.headline)
            if isNew {
                Picker("Kind", selection: $mode) {
                    ForEach(Mode.addable) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            switch mode {
            case .receiver:
                Form {
                    TextField("Name", text: $source.name, prompt: Text(source.device?.model ?? "Receiver"))
                }
                Text("Receivers are listed while they are plugged in, and recognised again by their serial number.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .airframes:
                Form {
                    TextField("Name", text: $source.name, prompt: Text("Airframes.io"))
                    SecureField("Token", text: $token, prompt: Text(hasToken ? "Saved in the keychain" : "Airframes.io API token"))
                    TextField("Radius (km)", value: $source.radius, format: .number, prompt: Text("Everything"))
                    Picker("Record", selection: Binding(get: { source.record ?? .kept }, set: { source.record = $0 })) {
                        Text("Off").tag(LiveSource.Recording.off)
                        Text("What the radius keeps").tag(LiveSource.Recording.kept)
                        Text("Everything").tag(LiveSource.Recording.everything)
                    }
                }
                Text("Messages from Airframes.io's websocket, decoded by datalink's library. The radius keeps only aircraft around the one followed (yours, else the selected one, else this Mac); empty keeps the whole world. Recordings go to \(History.displayFolder)/vdl2/<year>/<day>_airframes.jsonl. The token is kept in your login keychain; leave it empty to keep the saved one.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .flightradar24:
                Form {
                    TextField("Name", text: $source.name, prompt: Text("Flightradar24"))
                    TextField("Email", text: $email, prompt: Text(hasAccount ? "Account already known" : "Flightradar24 account"))
                    SecureField("Password", text: $password, prompt: Text(hasAccount ? "Account already known" : "Optional"))
                }
                Text("Flightradar24's live feed, asked every 10 s for your flights in progress (Flighty) and the selected aircraft, in a box around where each should be. Its positions only fill what is not heard here, with its delay taken off. Your flights' tracks are written to \(History.displayFolder)/flightradar24/, where the History finds them. The account comes from fr24's fr24.conf, else from what is typed here (kept in your login keychain); without one, fewer fields.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .redis:
                Form {
                    TextField("Name", text: $source.name, prompt: Text("Redis"))
                    TextField("Address", text: $source.address, prompt: Text("127.0.0.1:6379"))
                    TextField("Channels", text: $source.channels, prompt: Text("jet1090 ship162"))
                }
                Text("Redis pub/sub channels carrying jet1090 or ship162 decoded JSON.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private var canSave: Bool {
        switch mode {
        case .receiver: true
        case .redis: !source.address.trimmingCharacters(in: .whitespaces).isEmpty
        case .airframes: true
        case .flightradar24: true
        }
    }

    private func save() {
        var saved = source
        saved.name = saved.name.trimmingCharacters(in: .whitespaces)
        switch mode {
        case .receiver:
            if saved.name.isEmpty { saved.name = saved.device?.model ?? "Receiver" }
        case .redis:
            saved.device = nil
            saved.service = nil
            saved.address = saved.address.trimmingCharacters(in: .whitespaces)
            if saved.name.isEmpty { saved.name = "Redis" }
        case .airframes:
            saved.device = nil
            saved.service = .airframes
            saved.address = "airframes.io"
            saved.channels = ""
            if saved.name.isEmpty { saved.name = "Airframes.io" }
            let typed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if !typed.isEmpty { Keychain.write(typed, for: AirframesFeed.tokenAccount) }
        case .flightradar24:
            saved.device = nil
            saved.service = .flightradar24
            saved.address = "flightradar24.com"
            saved.channels = ""
            if saved.name.isEmpty { saved.name = "Flightradar24" }
            let login = email.trimmingCharacters(in: .whitespacesAndNewlines)
            if !login.isEmpty, !password.isEmpty {
                Keychain.write("\(login)\n\(password)", for: Flightradar24Feed.credentialsAccount)
                // Another account: its own token.
                Keychain.write("", for: Flightradar24Feed.tokenAccount)
            }
        }
        onSave(saved)
        dismiss()
    }
}
