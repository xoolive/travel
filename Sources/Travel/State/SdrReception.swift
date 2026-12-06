import Foundation
import VoraciousFFI

/// Tuner gain, as the panel sets it.
enum SdrGain: Equatable {
    case auto
    /// RTL-SDR tuner gain, dB.
    case manual(Double)
    /// Airspy stages, dB.
    case stages(lna: Double, mixer: Double, vga: Double)

    var setting: GainSetting {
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
    var recording = SdrRecording()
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

extension AppState {
    /// Plugged SDRs, with whether Travel can open them (free, or already
    /// its own; not held by another application).
    var sdrSources: [(source: LiveSource, plugged: Bool)] {
        liveSources.filter(\.isDevice).compactMap { source in
            guard let device = receiver(for: source) else { return nil }
            let holder = device.ownerProcess?.pid
            return (source, holder == nil || holder == ProcessInfo.processInfo.processIdentifier)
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
        if driver == "rtlsdr", let serial = device.serial, !serial.isEmpty,
           same.filter({ $0.serial == serial }).count == 1,
           let encoded = serial.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            return ("rtlsdr://?serial=\(encoded)", driver)
        }
        let index = same.firstIndex { $0.locationID == device.locationID } ?? 0
        return ("\(driver)://\(index)", driver)
    }

    private func reportSdr(_ name: String, _ message: String) {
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

    /// Stops one VOR; the last one stops the device.
    func stopReceiving(_ frequency: Double, on sourceID: UUID) {
        guard var reception = vorReceptions[sourceID] else { return }
        reception.vors.removeAll { abs($0 - frequency) < 0.001 }
        if reception.vors.isEmpty {
            stopReception(sourceID)
            return
        }
        vorReceptions[sourceID] = reception
        guard let receiver = decoders[reception.url.path] as? Receiver else { return }
        Task.detached { try? receiver.removeVor(frequencyMhz: frequency) }
    }

    /// Stops the device; its sessions stay in Recordings.
    func stopReception(_ sourceID: UUID) {
        guard let reception = vorReceptions.removeValue(forKey: sourceID) else { return }
        let receiver = decoders.removeValue(forKey: reception.url.path) as? Receiver
        decoding.remove(reception.url.path)
        vorSessions.removeAll { $0.url == reception.url && $0.observations.isEmpty }
        if let receiver { Task.detached { receiver.stop() } }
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
        guard let reception = vorReceptions[sourceID],
              let receiver = decoders[reception.url.path] as? Receiver else { return nil }
        let waterfall = waterfalls[sourceID] ?? Waterfall()
        waterfalls[sourceID] = waterfall
        Task.detached { try? receiver.startSpectrum(size: 1024, linesPerSecond: 10) }
        return waterfall
    }

    func hideWaterfall(_ sourceID: UUID) {
        waterfalls[sourceID] = nil
        guard let reception = vorReceptions[sourceID],
              let receiver = decoders[reception.url.path] as? Receiver else { return }
        Task.detached { try? receiver.stopSpectrum() }
    }
}
