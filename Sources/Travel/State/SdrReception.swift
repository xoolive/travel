import Datalink
import Foundation
import Uplink1030
import VoraciousFFI

extension SdrGain {
    var setting: GainSetting {
        switch self {
        case .auto: .auto
        case let .manual(db): .manual(db: db)
        case let .stages(lna, mixer, vga): .stages(lna: lna, mixer: mixer, vga: vga)
        }
    }

    var datalink: DatalinkGain {
        switch self {
        case .auto: .auto
        case let .manual(db): .manual(db: db)
        case let .stages(lna, mixer, vga): .stages(lna: lna, mixer: mixer, vga: vga)
        }
    }

    var label: String {
        switch self {
        case .auto: "gain auto"
        case let .manual(db): String(format: "gain %.0f dB", db)
        case let .stages(lna, mixer, vga): String(format: "LNA %.0f · mix %.0f · VGA %.0f", lna, mixer, vga)
        }
    }
}

/// What each VOR keeps on disk while received.
struct SdrRecording: Equatable {
    var jsonl = false
    var wav = false
    var iq = false

    var isEmpty: Bool { !(jsonl || wav || iq) }

    /// `~/Documents/data/travel/vor/<year>/`.
    static var directory: URL {
        let year = Calendar(identifier: .gregorian).component(.year, from: Date())
        return History.folder.appendingPathComponent("vor/\(year)")
    }

    var ffi: Recording? {
        isEmpty ? nil : Recording(directory: Self.directory.path, jsonl: jsonl, wav: wav, iq: iq)
    }
}

/// VORs received live on one SDR (a live source of kind receiver).
struct SdrVorReception: Equatable {
    let sourceID: UUID
    let name: String
    /// desperado's driver: `rtlsdr`, `airspy`.
    let driver: String
    let uri: String
    var sampleRate: UInt32
    var centerMhz: Double
    var gain: SdrGain = .auto
    var vors: [Double] = []
    /// Localizers received on it (with the VORs, or alone).
    var localizers: [Localizer] = []
    var recording = SdrRecording()
    /// The device lost, and when it is opened again.
    var failure: String?
    /// Its sessions' key (`/sdr/<source>`): sessions and decoder.
    let url: URL

    var isRTL: Bool { driver == "rtlsdr" }

    /// An Airspy's sample rates: the R2 (2.5, 10 MS/s) and the Mini (3, 6)
    /// share their USB identifiers; the one plugged in refuses the others.
    static let airspyRates: [UInt32] = [2_500_000, 3_000_000, 6_000_000, 10_000_000]

    /// An RTL-SDR takes any rate in 0.9–3.2 MS/s (and 0.225–0.3); offered in
    /// steps of 0.1 MS/s, so that each VOR's channel is the rate over an
    /// integer factor (50 kS/s). Above 2.4 MS/s many dongles drop samples.
    static let rtlRates: ClosedRange<Double> = 0.9...3.2
    static let rtlReliable = 2.4

    static func defaultRate(_ driver: String) -> [UInt32] {
        // Airspy: tried in turn, the R2 refusing 6 MS/s and the Mini 2.5.
        driver == "rtlsdr" ? [2_400_000] : [6_000_000, 10_000_000, 3_000_000, 2_500_000]
    }
}

/// What one SDR receives as a live feed: VHF ACARS, VDL2, or both (an
/// Airspy), or 1030 MHz interrogations (an Airspy, at 10 MS/s).
struct SdrDatalinkReception: Equatable {
    /// What a device can be asked for.
    enum Task: String, CaseIterable, Identifiable {
        case acars = "VHF ACARS"
        case vdl2 = "VDL2"
        case both = "VHF ACARS + VDL2"
        case uplink = "Uplink 1030 MHz"

        var id: String { rawValue }

        var services: [DatalinkService] {
            switch self {
            case .acars: [.acars]
            case .vdl2: [.vdl2]
            case .both: [.acars, .vdl2]
            case .uplink: []
            }
        }

        var isDatalink: Bool { self != .uplink }

        /// Where its messages are recorded (`~/Documents/data/travel/<folder>`).
        var folder: String { isDatalink ? "vdl2" : "uplink1030" }

        /// ACARS (131 MHz) and VDL2 (136 MHz) together need about 6 MHz,
        /// 1030 MHz 8 MS/s: an Airspy, not an RTL-SDR.
        static func offered(_ driver: String) -> [Task] {
            switch driver {
            case "rtlsdr": [.acars, .vdl2]
            case "airspy": [.acars, .vdl2, .both, .uplink]
            default: []
            }
        }

    }

    /// The device's rates for these channels, preferred first: the lowest
    /// that takes them all (less to process). An RTL-SDR takes 0.225–0.3
    /// and 0.9–3.2 MS/s (reliably up to 2.4); an Airspy R2 2.5 and 10, a
    /// Mini 3 and 6, each refusing the other's.
    static func rates(_ driver: String, for channels: [DatalinkChannel]) -> [UInt32] {
        let needed = datalinkRequiredRate(channels: channels)
        func up(_ rate: UInt32, _ step: UInt32) -> UInt32 { (rate + step - 1) / step * step }
        switch driver {
        case "rtlsdr":
            if needed <= 300_000 { return [max(up(needed, 10_000), 250_000)] }
            if needed <= 960_000 { return [960_000] }
            return [min(up(needed, 50_000), 2_400_000)]
        default:
            let rates: [UInt32] = [2_500_000, 3_000_000, 6_000_000, 10_000_000]
            let enough = rates.filter { $0 >= needed }
            return enough + rates.filter { $0 < needed }.reversed()
        }
    }

    /// The default gain: an RTL-SDR's high, as dumpvdl2 users set it (its
    /// automatic gain hears less); an Airspy's automatic.
    static func defaultGain(_ driver: String) -> SdrGain {
        driver == "rtlsdr" ? .manual(40.2) : .auto
    }

    let task: Task
    var tuning: SdrTuning?
    var messages = 0
    /// 1030 MHz: how the reception goes (levels, saturation, load, losses).
    var health: UplinkReception?

    /// What goes wrong in it, as the uplink1030 CLI warns: saturated or
    /// lost samples from 0.1 %, a load from 90 %.
    var healthWarnings: [String] {
        guard let health else { return [] }
        var warnings: [String] = []
        if health.saturated >= 0.001 { warnings.append(String(format: "saturated %.1f %%: lower the gain", health.saturated * 100)) }
        if health.lost >= 0.001 { warnings.append(String(format: "%.1f %% of samples lost", health.lost * 100)) }
        if health.load >= 0.9 { warnings.append(String(format: "load %.0f %%", health.load * 100)) }
        return warnings
    }

    /// Its levels, on the scale of the interrogations' rssi.
    var healthLine: String? {
        guard let health else { return nil }
        var parts: [String] = []
        if let noise = health.noiseDb { parts.append(String(format: "noise %.0f dB", noise)) }
        if let levels = health.levels {
            parts.append(String(format: "messages %.0f / %.0f / %.0f dB", levels.lowDb, levels.medianDb, levels.highDb))
        }
        parts.append(String(format: "load %.0f %%", health.load * 100))
        if health.lostSeconds > 0 { parts.append(String(format: "%.1f s lost", health.lostSeconds)) }
        return parts.joined(separator: " · ")
    }

    var caption: String {
        var parts = [task.rawValue]
        if task == .uplink {
            // Short enough for the sidebar row.
            parts = ["Uplink"]
            if let tuning { parts.append(String(format: "%.3g MS/s", Double(tuning.sampleRate) / 1e6)) }
            parts.append(messages == 1 ? "1 interrogation" : "\(messages) interrogations")
            return parts.joined(separator: " · ")
        }
        if let tuning {
            parts.append("\(tuning.channels) channels" + (tuning.leftOut > 0 ? " (\(tuning.leftOut) out of band)" : ""))
            parts.append(String(format: "%.3g MS/s", Double(tuning.sampleRate) / 1e6))
        } else {
            parts.append("opening")
        }
        parts.append(messages == 1 ? "1 message" : "\(messages) messages")
        return parts.joined(separator: " · ")
    }
}

extension AppState {
    /// The device's driver (`rtlsdr`, `airspy`), when plugged in.
    func driver(of source: LiveSource) -> String? {
        receiver(for: source)?.sdr?.driver
    }

    /// Receives datalink or 1030 MHz on an SDR (not while it receives
    /// VORs): a live feed, its messages shown with the other live data.
    func receiveDatalink(_ task: SdrDatalinkReception.Task, on sourceID: UUID) {
        guard let source = liveSources.first(where: { $0.id == sourceID }) else { return }
        guard vorReceptions[sourceID] == nil, !isRunning(source) else {
            reportSdr(source.name, "already receiving; stop it first")
            return
        }
        guard let (uri, driver) = deviceURI(source) else {
            reportSdr(source.name, "not plugged in, or not an RTL-SDR or Airspy")
            return
        }
        let settings = source.sdr ?? SdrSettings()
        if task == .uplink {
            receiveUplink(source, uri: uri, gain: settings.gain ?? SdrDatalinkReception.defaultGain(driver))
            // What is received, heard or not: the table's uplink tab.
            tableTab = .uplink
            showsTable = true
            return
        }
        let channels = datalinkChannels(task.services, settings)
        guard !channels.isEmpty else {
            reportSdr(source.name, "no \(task.rawValue) channel chosen (the receiver's datalink settings)")
            return
        }
        let gain = settings.gain ?? SdrDatalinkReception.defaultGain(driver)
        let (onStatus, onBatch) = liveCallbacks(sourceID)
        let feed = SdrDatalinkFeed(
            name: source.name, uri: uri, rates: SdrDatalinkReception.rates(driver, for: channels),
            channels: channels, gain: gain.datalink,
            // Failures are retried by the feed (unplugged, claimed…), shown
            // on the receiver's row until it works again or is stopped.
            onStatus: onStatus,
            onBatch: onBatch,
            onTuned: { [weak self] tuning in
                Task { @MainActor in self?.datalinkReceptions[sourceID]?.tuning = tuning }
            },
            onMessages: { [weak self] count in
                Task { @MainActor in self?.datalinkReceptions[sourceID]?.messages = count }
            }
        )
        start(feed, task, on: source)
        // What is received, positions or not: the table's datalink tab.
        tableTab = .datalink
        showsTable = true
    }

    /// 1030 MHz interrogations, shown on the aircraft they address.
    private func receiveUplink(_ source: LiveSource, uri: String, gain: SdrGain) {
        let sourceID = source.id
        let (onStatus, onBatch) = liveCallbacks(sourceID)
        let feed = SdrUplinkFeed(
            name: source.name, uri: uri, gain: gain, biasTee: source.sdr?.biasTee == true,
            onStatus: onStatus,
            onBatch: onBatch,
            onTuned: { [weak self] tuning in
                Task { @MainActor in self?.datalinkReceptions[sourceID]?.tuning = tuning }
            },
            onMessages: { [weak self] count in
                Task { @MainActor in self?.datalinkReceptions[sourceID]?.messages = count }
            }
        )
        feed.onReception = { [weak self] health in
            Task { @MainActor in self?.datalinkReceptions[sourceID]?.health = health }
        }
        if source.sdr?.publishUplink == true { feed.publish(to: redisAddress) }
        start(feed, .uplink, on: source)
    }

    /// Runs an SDR feed, its spectrum going to the device's waterfall.
    private func start(_ feed: SdrFeeding, _ task: SdrDatalinkReception.Task, on source: LiveSource) {
        let sourceID = source.id
        feed.onSpectrum = { [weak self] center, rate, power in
            Task { @MainActor in self?.waterfalls[sourceID]?.append(centerMhz: center, sampleRate: rate, powerDb: power) }
        }
        // Its panel open (channels changed): the waterfall goes on.
        if waterfalls[sourceID] != nil { feed.showSpectrum(true) }
        datalinkReceptions[sourceID] = SdrDatalinkReception(task: task)
        run(feed, for: source)
    }

    /// Today's recording of what a task receives (every receiver's, UTC
    /// day), read into the live view; messages already there appear once.
    func backfillToday(_ task: SdrDatalinkReception.Task) {
        let url = DayRecorder.url(folder: task.folder)
        guard FileManager.default.fileExists(atPath: url.path) else {
            reportSdr(task.rawValue, "nothing recorded today")
            return
        }
        backfill([url])
    }

    /// Where decoded messages are published: the first Redis source's
    /// server, else the local one.
    var redisAddress: String {
        liveSources.first { !$0.isDevice && $0.service == nil }?.address ?? "127.0.0.1:6379"
    }

    /// The region a receiver's datalink channels are chosen in.
    func datalinkRegion(_ settings: SdrSettings) -> DatalinkRegion {
        switch settings.region {
        case "europe": .europe
        case "north-america": .northAmerica
        case "world": .world
        default: Datalink.datalinkRegion(country: Locale.current.region?.identifier ?? "")
        }
    }

    /// The channels chosen for these services: the region's, unless picked.
    func datalinkChannels(_ services: [DatalinkService], _ settings: SdrSettings) -> [DatalinkChannel] {
        let region = datalinkRegion(settings)
        return services.flatMap { service in
            let picked = service == .acars ? settings.acars : settings.vdl2
            return (picked ?? Datalink.datalinkChannels(service: service, region: region))
                .map { DatalinkChannel(service: service, frequencyHz: $0) }
        }
    }

    /// Changes a receiver's settings, kept with it: a datalink reception
    /// takes a new gain at once, and restarts on new channels.
    func updateSdrSettings(_ sourceID: UUID, _ change: (inout SdrSettings) -> Void) {
        guard let source = liveSources.first(where: { $0.id == sourceID }) else { return }
        let before = source.sdr ?? SdrSettings()
        var after = before
        change(&after)
        guard after != before else { return }
        // Not through `save`, which would stop the reception.
        var kept = source
        kept.sdr = after
        keep(kept)
        guard let reception = datalinkReceptions[sourceID] else { return }
        if reception.task.isDatalink,
           after.region != before.region || after.acars != before.acars || after.vdl2 != before.vdl2 {
            stop(source)
            receiveDatalink(reception.task, on: sourceID)
        } else if after.gain != before.gain, let driver = driver(of: source) {
            sdrFeed(sourceID)?.setGain(after.gain ?? SdrDatalinkReception.defaultGain(driver))
        }
        if after.biasTee != before.biasTee { switchBiasTee(after.biasTee == true, on: sourceID) }
        if after.publishUplink != before.publishUplink, let feed = sdrFeed(sourceID) as? SdrUplinkFeed {
            feed.publish(to: after.publishUplink == true ? redisAddress : nil)
        }
    }

    /// Back to how it was first plugged in: default settings, whatever it
    /// was doing stopped.
    func resetReceiver(_ sourceID: UUID) {
        guard var source = liveSources.first(where: { $0.id == sourceID }) else { return }
        stopReception(sourceID)
        stop(source)
        source.sdr = nil
        keep(source)
    }

    /// Plugged SDRs, with whether Travel can open them (free, or already
    /// its own; not held by another application).
    var sdrSources: [(source: LiveSource, plugged: Bool)] {
        liveSources.filter(\.isDevice).compactMap { source in
            guard let device = receiver(for: source) else { return nil }
            let holder = device.ownerProcess?.pid
            let mine = holder == nil || holder == ProcessInfo.processInfo.processIdentifier
            return (source, mine && datalinkReceptions[source.id] == nil)
        }
    }

    func isReceiving(_ frequency: Double, on sourceID: UUID) -> Bool {
        vorReceptions[sourceID]?.vors.contains { abs($0 - frequency) < 0.001 } ?? false
    }

    /// The device URI desperado opens: an RTL-SDR by its USB serial number
    /// (the same dongle whatever the port), unless it has none or shares it
    /// with another one plugged in (many leave 00000001); else, and for an
    /// Airspy, its index among the devices of its driver.
    private func deviceURI(_ source: LiveSource) -> (uri: String, driver: String)? {
        guard let device = receiver(for: source), let driver = device.sdr?.driver,
              driver == "rtlsdr" || driver == "airspy" else { return nil }
        let same = usb.receivers.filter { $0.sdr?.driver == driver }.sorted { $0.locationID < $1.locationID }
        // Power on the antenna connector, when asked (and the driver's
        // library switches it on).
        let biasTee = source.sdr?.biasTee == true && SdrSettings.biasTeeDrivers.contains(driver)
        if driver == "rtlsdr", let serial = device.serial, !serial.isEmpty,
           same.filter({ $0.serial == serial }).count == 1,
           let encoded = serial.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            return ("rtlsdr://?serial=\(encoded)" + (biasTee ? "&bias_tee=1" : ""), driver)
        }
        let index = same.firstIndex { $0.locationID == device.locationID } ?? 0
        return ("\(driver)://\(index)" + (biasTee ? "?bias_tee=1" : ""), driver)
    }

    func reportSdr(_ name: String, _ message: String) {
        endActivity(beginActivity(name), error: "\(name): \(message)")
    }

    /// Starts receiving a VOR on an SDR: the device is opened when it is
    /// the first, retuned when the VOR lies outside its band (refused when
    /// the VORs cannot be captured together).
    func receiveVor(_ navaid: Navaid, on sourceID: UUID) {
        guard let frequency = navaid.frequency,
              let source = liveSources.first(where: { $0.id == sourceID }) else { return }
        guard let (uri, driver) = deviceURI(source) else {
            reportSdr(source.name, "not plugged in, or not an RTL-SDR or Airspy")
            return
        }
        guard datalinkReceptions[sourceID] == nil else {
            reportSdr(source.name, "receiving datalink; stop it first")
            return
        }
        if var reception = vorReceptions[sourceID] {
            guard !isReceiving(frequency, on: sourceID),
                  let receiver = decoders[reception.url.path] as? Receiver else { return }
            addSession(navaid, frequency, reception.url, name: source.name)
            let all = reception.vors + [frequency]
            let rate = reception.sampleRate
            let center = reception.centerMhz
            let recording = reception.recording.ffi
            Task {
                let result = await Task.detached { () -> Result<Double, Error> in
                    Result {
                        var tuned = center
                        if !covers(sampleRate: rate, centerMhz: center, frequencyMhz: frequency) {
                            guard let planned = planCenter(frequenciesMhz: all, sampleRate: rate, avoidDc: driver == "rtlsdr") else {
                                throw VoraciousError.Refused(String(format: "%.2f MHz cannot be captured with the others at %.1f MS/s", frequency, Double(rate) / 1e6))
                            }
                            try receiver.tune(centerMhz: planned)
                            tuned = planned
                        }
                        try receiver.addVor(vor: VorRequest(frequencyMhz: frequency, recording: recording))
                        return tuned
                    }
                }.value
                switch result {
                case let .success(tuned):
                    reception.centerMhz = tuned
                    reception.vors = all
                    if vorReceptions[sourceID] != nil { vorReceptions[sourceID] = reception }
                case let .failure(error):
                    vorSessions.removeAll { $0.id == Self.sessionID(reception.url, frequency) && $0.observations.isEmpty }
                    reportSdr(source.name, "\(error)")
                }
            }
            return
        }

        // The first VOR: the device opened.
        let url = URL(fileURLWithPath: "/sdr/\(sourceID.uuidString)")
        var reception = SdrVorReception(
            sourceID: sourceID, name: source.name, driver: driver, uri: uri,
            sampleRate: SdrVorReception.defaultRate(driver)[0], centerMhz: frequency, url: url
        )
        vorReceptions[sourceID] = reception
        decoding.insert(url.path)
        addSession(navaid, frequency, url, name: source.name)
        let activity = beginActivity("Receiving \(navaid.ident) on \(source.name)")
        let stream = VorStream(
            deliver: { [weak self = self] radials, errors, ended in
                self?.receive(radials, errors: errors, from: url, ended: ended, activity: activity)
            },
            spectrum: { [weak self = self] center, rate, power in
                self?.waterfalls[sourceID]?.append(centerMhz: center, sampleRate: rate, powerDb: power)
            }
        )
        stream.localizer = { [weak self = self] observation in self?.receive(observation, on: sourceID) }
        let recording = reception.recording.ffi
        Task {
            let started = await Task.detached { () -> Result<(Receiver, UInt32, Double), Error> in
                var failure: Error = VoraciousError.Source("no sample rate accepted")
                for rate in SdrVorReception.defaultRate(driver) {
                    let center = planCenter(frequenciesMhz: [frequency], sampleRate: rate, avoidDc: driver == "rtlsdr") ?? frequency
                    let settings = ReceiverSettings(input: uri, sampleRate: rate, centerMhz: center, format: nil, windowSeconds: Voracious.window, paced: false)
                    do {
                        let receiver = try Receiver.start(
                            settings: settings,
                            vors: [VorRequest(frequencyMhz: frequency, recording: recording)],
                            listener: stream
                        )
                        return .success((receiver, rate, center))
                    } catch {
                        failure = error
                    }
                }
                return .failure(failure)
            }.value
            switch started {
            case let .success((receiver, rate, center)):
                guard vorReceptions[sourceID] != nil else {
                    Task.detached { receiver.stop() }
                    return
                }
                decoders[url.path] = receiver
                reception.sampleRate = rate
                reception.centerMhz = center
                reception.vors = [frequency]
                vorReceptions[sourceID] = reception
            case let .failure(error):
                vorReceptions[sourceID] = nil
                decoding.remove(url.path)
                vorSessions.removeAll { $0.url == url && $0.observations.isEmpty }
                endActivity(activity, error: "\(source.name): \(error)")
            }
        }
    }

    /// A live session on the station chosen (not from the frequency: the
    /// user said which), its card open.
    private func addSession(_ navaid: Navaid, _ frequency: Double, _ url: URL, name: String) {
        let id = Self.sessionID(url, frequency)
        guard !vorSessions.contains(where: { $0.id == id && $0.observations.isEmpty }) else { return }
        var session = VorSession(id: id, url: url, frequency: frequency, observations: [])
        session.navaid = navaid
        session.confirmed = true
        vorSessions.removeAll { $0.id == id }
        vorSessions.append(session)
        if !showsNavaids { showsNavaids = true }
        selectVorSession(id)
    }

    /// Stops one VOR; the last one (localizers too) stops the device.
    func stopReceiving(_ frequency: Double, on sourceID: UUID) {
        guard var reception = vorReceptions[sourceID] else { return }
        reception.vors.removeAll { abs($0 - frequency) < 0.001 }
        if reception.vors.isEmpty, reception.localizers.isEmpty {
            stopReception(sourceID)
            return
        }
        vorReceptions[sourceID] = reception
        guard let receiver = decoders[reception.url.path] as? Receiver else { return }
        Task.detached { try? receiver.removeVor(frequencyMhz: frequency) }
    }

    /// The device lost: opened again after 1 s, 2 s, 4 s… up to 30 s, as
    /// jet1090 and Radio do, with its VORs, gain and recording, until it
    /// works or the reception is stopped.
    func retryVor(_ sourceID: UUID, _ message: String, activity: UUID) {
        guard vorReceptions[sourceID] != nil else { return }
        var backoff = vorRetries[sourceID] ?? Backoff()
        let delay = backoff.next()
        vorRetries[sourceID] = backoff
        vorReceptions[sourceID]?.failure = "\(message) · trying again in \(Int(delay)) s"
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, let reception = self.vorReceptions[sourceID],
                  self.decoders[reception.url.path] == nil else { return }
            self.reopenVor(sourceID, activity: activity)
        }
    }

    private func reopenVor(_ sourceID: UUID, activity: UUID) {
        guard let reception = vorReceptions[sourceID] else { return }
        let url = reception.url
        let stream = VorStream(
            deliver: { [weak self = self] radials, errors, ended in
                self?.receive(radials, errors: errors, from: url, ended: ended, activity: activity)
            },
            spectrum: { [weak self = self] center, rate, power in
                self?.waterfalls[sourceID]?.append(centerMhz: center, sampleRate: rate, powerDb: power)
            }
        )
        let settings = ReceiverSettings(
            input: reception.uri, sampleRate: reception.sampleRate, centerMhz: reception.centerMhz,
            format: nil, windowSeconds: Voracious.window, paced: false
        )
        stream.localizer = { [weak self = self] observation in self?.receive(observation, on: sourceID) }
        let requests = reception.vors.map { VorRequest(frequencyMhz: $0, recording: reception.recording.ffi) }
        let localizers = reception.localizers.map { IlsRequest(frequencyMhz: $0.frequency) }
        let gain = reception.gain
        let spectrum = waterfalls[sourceID] != nil
        Task {
            let started = await Task.detached { () -> Result<Receiver, Error> in
                Result {
                    let receiver = try Receiver.start(settings: settings, vors: requests, listener: stream, localizers: localizers)
                    if gain != .auto { try? receiver.setGain(gain: gain.setting) }
                    if spectrum { try? receiver.startSpectrum(size: 1024, linesPerSecond: 10) }
                    return receiver
                }
            }.value
            switch started {
            case let .success(receiver):
                guard vorReceptions[sourceID] != nil else {
                    Task.detached { receiver.stop() }
                    return
                }
                decoders[url.path] = receiver
                vorReceptions[sourceID]?.failure = nil
                // Working a while: the next failure retried after 1 s again.
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(Backoff.settle))
                    guard let self, self.decoders[url.path] === receiver else { return }
                    self.vorRetries[sourceID] = nil
                }
            case let .failure(error):
                retryVor(sourceID, "\(error)", activity: activity)
            }
        }
    }

    /// Stops the device; its sessions stay in Recordings.
    func stopReception(_ sourceID: UUID) {
        vorRetries[sourceID] = nil
        guard let reception = vorReceptions.removeValue(forKey: sourceID) else { return }
        let receiver = decoders.removeValue(forKey: reception.url.path) as? Receiver
        decoding.remove(reception.url.path)
        vorSessions.removeAll { $0.url == reception.url && $0.observations.isEmpty }
        if let receiver { Task.detached { receiver.stop() } }
    }

    /// The bias tee switched on what the device receives now: 1030 MHz,
    /// VORs and localizers (datalink's library takes it when it opens).
    private func switchBiasTee(_ on: Bool, on sourceID: UUID) {
        guard let source = liveSources.first(where: { $0.id == sourceID }) else { return }
        let name = source.name
        let failed: @Sendable (String) -> Void = { [weak self] failure in
            Task { @MainActor in self?.reportSdr(name, "bias tee: \(failure)") }
        }
        if let feed = sdrFeed(sourceID) as? SdrUplinkFeed { feed.setBiasTee(on, failed: failed) }
        if let reception = vorReceptions[sourceID], let receiver = decoders[reception.url.path] as? Receiver {
            Task.detached {
                do { try receiver.setBiasTee(on: on) } catch { failed("\(error)") }
            }
        }
    }

    func setGain(_ gain: SdrGain, on sourceID: UUID) {
        guard var reception = vorReceptions[sourceID],
              let receiver = decoders[reception.url.path] as? Receiver else { return }
        reception.gain = gain
        vorReceptions[sourceID] = reception
        let name = reception.name
        Task {
            let failure = await Task.detached { () -> String? in
                do { try receiver.setGain(gain: gain.setting); return nil } catch { return "\(error)" }
            }.value
            if let failure { reportSdr(name, "gain: \(failure)") }
        }
    }

    /// The device reopened at this rate (about a second without samples),
    /// retuned when its VORs no longer fit around the centre.
    func setSampleRate(_ rate: UInt32, on sourceID: UUID) {
        guard var reception = vorReceptions[sourceID], rate != reception.sampleRate,
              let receiver = decoders[reception.url.path] as? Receiver else { return }
        let vors = reception.vors
        let center = reception.centerMhz
        let avoidDc = reception.isRTL
        let name = reception.name
        Task {
            let result = await Task.detached { () -> Result<Double, Error> in
                Result {
                    let fits = vors.allSatisfy { covers(sampleRate: rate, centerMhz: center, frequencyMhz: $0) }
                    let planned = fits ? center : planCenter(frequenciesMhz: vors, sampleRate: rate, avoidDc: avoidDc)
                    guard let planned else {
                        throw VoraciousError.Refused(String(format: "its VORs do not fit together at %.1f MS/s", Double(rate) / 1e6))
                    }
                    try receiver.setSampleRate(sampleRate: rate)
                    if planned != center { try receiver.tune(centerMhz: planned) }
                    return planned
                }
            }.value
            switch result {
            case let .success(planned):
                reception.sampleRate = rate
                reception.centerMhz = planned
                if vorReceptions[sourceID] != nil { vorReceptions[sourceID] = reception }
            case let .failure(error):
                reportSdr(name, "sample rate: \(error)")
            }
        }
    }

    /// What the VORs keep from now on: each is restarted with it (a few
    /// seconds before its next radial).
    func setRecording(_ recording: SdrRecording, on sourceID: UUID) {
        guard var reception = vorReceptions[sourceID], recording != reception.recording,
              let receiver = decoders[reception.url.path] as? Receiver else { return }
        reception.recording = recording
        vorReceptions[sourceID] = reception
        let vors = reception.vors
        let options = recording.ffi
        let name = reception.name
        Task {
            let failure = await Task.detached { () -> String? in
                do {
                    for frequency in vors {
                        try receiver.removeVor(frequencyMhz: frequency)
                        try receiver.addVor(vor: VorRequest(frequencyMhz: frequency, recording: options))
                    }
                    return nil
                } catch {
                    return "\(error)"
                }
            }.value
            if let failure { reportSdr(name, "recording: \(failure)") }
        }
    }
}

extension AppState {
    /// The band's spectrum for a waterfall, while one is shown: 1024 points,
    /// 10 lines a second.
    func showWaterfall(_ sourceID: UUID) -> Waterfall? {
        if let feed = sdrFeed(sourceID) {
            let waterfall = waterfalls[sourceID] ?? Waterfall()
            waterfalls[sourceID] = waterfall
            feed.showSpectrum(true)
            return waterfall
        }
        guard let reception = vorReceptions[sourceID],
              let receiver = decoders[reception.url.path] as? Receiver else { return nil }
        let waterfall = waterfalls[sourceID] ?? Waterfall()
        waterfalls[sourceID] = waterfall
        Task.detached { try? receiver.startSpectrum(size: 1024, linesPerSecond: 10) }
        return waterfall
    }

    func hideWaterfall(_ sourceID: UUID) {
        waterfalls[sourceID] = nil
        sdrFeed(sourceID)?.showSpectrum(false)
        guard let reception = vorReceptions[sourceID],
              let receiver = decoders[reception.url.path] as? Receiver else { return }
        Task.detached { try? receiver.stopSpectrum() }
    }
}

// MARK: Localizers

extension AppState {
    func isReceivingLocalizer(_ localizer: Localizer, on sourceID: UUID) -> Bool {
        vorReceptions[sourceID]?.localizers.contains { $0.id == localizer.id } ?? false
    }

    /// Starts receiving a localizer on an SDR: with its VORs when it
    /// receives some (retuned if needed), else the device opened for it.
    func receiveLocalizer(_ localizer: Localizer, on sourceID: UUID) {
        guard let source = liveSources.first(where: { $0.id == sourceID }) else { return }
        guard let (uri, driver) = deviceURI(source) else {
            reportSdr(source.name, "not plugged in, or not an RTL-SDR or Airspy")
            return
        }
        guard datalinkReceptions[sourceID] == nil else {
            reportSdr(source.name, "receiving datalink; stop it first")
            return
        }
        let frequency = localizer.frequency
        if var reception = vorReceptions[sourceID] {
            guard !isReceivingLocalizer(localizer, on: sourceID),
                  let receiver = decoders[reception.url.path] as? Receiver else { return }
            let all = reception.vors + reception.localizers.map(\.frequency) + [frequency]
            let rate = reception.sampleRate
            let center = reception.centerMhz
            Task {
                let result = await Task.detached { () -> Result<Double, Error> in
                    Result {
                        var tuned = center
                        if !covers(sampleRate: rate, centerMhz: center, frequencyMhz: frequency) {
                            guard let planned = planCenter(frequenciesMhz: all, sampleRate: rate, avoidDc: driver == "rtlsdr") else {
                                throw VoraciousError.Refused(String(format: "%.2f MHz cannot be captured with the others at %.1f MS/s", frequency, Double(rate) / 1e6))
                            }
                            try receiver.tune(centerMhz: planned)
                            tuned = planned
                        }
                        try receiver.addLocalizer(localizer: IlsRequest(frequencyMhz: frequency, windowSeconds: 1))
                        return tuned
                    }
                }.value
                switch result {
                case let .success(tuned):
                    reception.centerMhz = tuned
                    reception.localizers.append(localizer)
                    if vorReceptions[sourceID] != nil { vorReceptions[sourceID] = reception }
                case let .failure(error):
                    reportSdr(source.name, "\(error)")
                }
            }
            return
        }

        // Alone: the device opened for it.
        let url = URL(fileURLWithPath: "/sdr/\(sourceID.uuidString)")
        var reception = SdrVorReception(
            sourceID: sourceID, name: source.name, driver: driver, uri: uri,
            sampleRate: SdrVorReception.defaultRate(driver)[0], centerMhz: frequency, url: url
        )
        reception.localizers = [localizer]
        vorReceptions[sourceID] = reception
        decoding.insert(url.path)
        let activity = beginActivity("Receiving \(localizer.ident) on \(source.name)")
        let stream = VorStream(
            deliver: { [weak self = self] radials, errors, ended in
                self?.receive(radials, errors: errors, from: url, ended: ended, activity: activity)
            },
            spectrum: { [weak self = self] center, rate, power in
                self?.waterfalls[sourceID]?.append(centerMhz: center, sampleRate: rate, powerDb: power)
            }
        )
        stream.localizer = { [weak self = self] observation in self?.receive(observation, on: sourceID) }
        Task {
            let started = await Task.detached { () -> Result<(Receiver, UInt32, Double), Error> in
                var failure: Error = VoraciousError.Source("no sample rate accepted")
                for rate in SdrVorReception.defaultRate(driver) {
                    let center = planCenter(frequenciesMhz: [frequency], sampleRate: rate, avoidDc: driver == "rtlsdr") ?? frequency
                    let settings = ReceiverSettings(input: uri, sampleRate: rate, centerMhz: center, format: nil, windowSeconds: Voracious.window, paced: false)
                    do {
                        let receiver = try Receiver.start(
                            settings: settings, vors: [], listener: stream,
                            localizers: [IlsRequest(frequencyMhz: frequency, windowSeconds: 1)]
                        )
                        return .success((receiver, rate, center))
                    } catch {
                        failure = error
                    }
                }
                return .failure(failure)
            }.value
            switch started {
            case let .success((receiver, rate, center)):
                guard vorReceptions[sourceID] != nil else {
                    Task.detached { receiver.stop() }
                    return
                }
                decoders[url.path] = receiver
                reception.sampleRate = rate
                reception.centerMhz = center
                vorReceptions[sourceID] = reception
            case let .failure(error):
                vorReceptions[sourceID] = nil
                decoding.remove(url.path)
                endActivity(activity, error: "\(source.name): \(error)")
            }
        }
    }

    /// Stops one localizer; the last thing received stops the device.
    func stopReceivingLocalizer(_ localizer: Localizer, on sourceID: UUID) {
        guard var reception = vorReceptions[sourceID] else { return }
        reception.localizers.removeAll { $0.id == localizer.id }
        if reception.vors.isEmpty, reception.localizers.isEmpty {
            stopReception(sourceID)
            return
        }
        vorReceptions[sourceID] = reception
        guard let receiver = decoders[reception.url.path] as? Receiver else { return }
        let frequency = localizer.frequency
        Task.detached { try? receiver.removeLocalizer(frequencyMhz: frequency) }
    }

    /// A frame received: kept with its localizer (the last 30 minutes).
    func receive(_ observation: IlsObservation, on sourceID: UUID) {
        guard let localizer = vorReceptions[sourceID]?.localizers
            .first(where: { abs($0.frequency - observation.frequencyMhz) < 0.001 }) else { return }
        let reading = LocalizerReading(observation)
        var readings = localizerReadings[localizer.id] ?? []
        readings.append(reading)
        readings.removeAll { $0.time < reading.time - 1800 }
        localizerReadings[localizer.id] = readings
        if !shownLocalizers.contains(where: { $0.id == localizer.id }) { shownLocalizers.append(localizer) }
    }
}

extension LocalizerReading {
    init(_ observation: IlsObservation) {
        let side: Side = switch observation.side {
        case .left: .left
        case .right: .right
        case .onCourse: .onCourse
        default: .unknown
        }
        self.init(time: observation.timestamp, window: 1, ddm: observation.ddm, side: side,
                  valid: observation.valid, estimated: observation.ddmEstimated, ddmSpread: observation.ddmStd)
    }
}
