import Foundation
import VoraciousFFI

/// A radio recording dropped on the window: I/Q samples (`.raw`, `.iq`,
/// `.sdriq`, `.cu8`…, optionally `.zst`) or demodulated audio (`.wav`).
/// What it holds is told by its frequency: today Travel decodes the VOR
/// band; other bands are recognised and named.
struct RadioCapture {
    enum Band: Equatable {
        /// 108–118 MHz: VORs (and ILS localizers, not decoded).
        case vor
        /// 1090 MHz: Mode S and ADS-B replies.
        case adsb
        /// 1030 MHz: Mode S interrogations.
        case uplink
        /// 161.975 / 162.025 MHz.
        case ais
        /// 118–137 MHz: voice, ACARS, VDL2.
        case vhfAviation
        case other

        init(centerMhz f: Double) {
            switch f {
            case 107.9..<118.05: self = .vor
            case 1085..<1095: self = .adsb
            case 1025..<1035: self = .uplink
            case 160.5..<163.5: self = .ais
            case 118.05..<137.05: self = .vhfAviation
            default: self = .other
            }
        }

        var name: String {
            switch self {
            case .vor: "VOR"
            case .adsb: "ADS-B (1090 MHz)"
            case .uplink: "Mode S interrogations (1030 MHz)"
            case .ais: "AIS (162 MHz)"
            case .vhfAviation: "VHF aviation (voice, ACARS, VDL2)"
            case .other: "radio"
            }
        }
    }

    enum Kind: Equatable {
        case iq(CaptureSettings)
        /// One station's AM audio, at this frequency (from the name).
        case audio(frequencyMhz: Double)
    }

    let url: URL
    let kind: Kind

    var centerMhz: Double {
        switch kind {
        case let .iq(settings): settings.centerMhz
        case let .audio(frequency): frequency
        }
    }

    var band: Band { Band(centerMhz: centerMhz) }

    private static let iqExtensions: Set<String> = ["raw", "iq", "sdriq", "cu8", "cs8", "cs16", "cf32"]

    /// Whether the file is a radio recording (by its extension, `.zst` aside).
    static func isCapture(_ url: URL) -> Bool {
        var name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".zst") { name.removeLast(4) }
        let ext = (name as NSString).pathExtension
        return iqExtensions.contains(ext) || ext == "wav"
    }

    /// What the file says of itself; nil, with the reason, when it does not.
    static func open(_ url: URL) -> Result<RadioCapture, CaptureError> {
        if url.pathExtension.lowercased() == "wav" {
            // GQRX and voracious: gqrx_<date>_<time>_<freq Hz>.wav.
            let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_")
            guard parts.count >= 4, let hz = Double(parts[3]), hz > 1e6 else {
                return .failure(.unknownFrequency(url.lastPathComponent))
            }
            return .success(RadioCapture(url: url, kind: .audio(frequencyMhz: hz / 1e6)))
        }
        guard let settings = captureSettings(path: url.path) else {
            return .failure(.unknownSettings(url.lastPathComponent))
        }
        return .success(RadioCapture(url: url, kind: .iq(settings)))
    }

    enum CaptureError: Error, LocalizedError {
        case unknownSettings(String)
        case unknownFrequency(String)

        var errorDescription: String? {
            switch self {
            case let .unknownSettings(name):
                "\(name): sample rate and centre frequency unknown (a GQRX, RTL-SDR, Airspy or SDRuno name, or an SDRIQ file)"
            case let .unknownFrequency(name):
                "\(name): no frequency in its name (gqrx_<date>_<time>_<Hz>.wav)"
            }
        }
    }
}

/// Radials from voracious' receiver (or WAV decoder), handed to the main
/// actor in order and in batches: the receiver calls from its own thread.
final class VorStream: ReceiverListener, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [VorObservation] = []
    private var errors: [String] = []
    private var scheduled = false
    private let deliver: @MainActor ([VorObservation], [String], Bool) -> Void
    /// Spectrum lines (a waterfall shown), on the main actor as they come.
    private let spectrum: (@MainActor (Double, UInt32, [Float]) -> Void)?
    /// A localizer's frames, on the main actor as they come.
    var localizer: (@MainActor (IlsObservation) -> Void)?

    /// `deliver(radials, errors, ended)` runs on the main actor.
    init(deliver: @escaping @MainActor ([VorObservation], [String], Bool) -> Void,
         spectrum: (@MainActor (Double, UInt32, [Float]) -> Void)? = nil) {
        self.deliver = deliver
        self.spectrum = spectrum
    }

    func onSpectrum(centerMhz: Double, sampleRate: UInt32, powerDb: [Float]) {
        guard let spectrum else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { spectrum(centerMhz, sampleRate, powerDb) } }
    }

    private func schedule(ended: Bool = false) {
        let run: Bool = lock.withLock {
            if scheduled && !ended { return false }
            scheduled = true
            return true
        }
        guard run else { return }
        // A little later, so that radials arrive together.
        DispatchQueue.main.asyncAfter(deadline: .now() + (ended ? 0 : 0.2)) { [self] in
            let (radials, failures) = lock.withLock {
                defer { pending = []; errors = []; scheduled = false }
                return (pending, errors)
            }
            MainActor.assumeIsolated { deliver(radials, failures, ended) }
        }
    }

    func onRadial(observation: VorObservation) {
        lock.withLock { pending.append(observation) }
        schedule()
    }

    func onLocalizer(observation: IlsObservation) {
        guard let localizer else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { localizer(observation) } }
    }

    func onRetuned(centerMhz: Double, outsideMhz: [Double]) {}
    func onSampleRate(sampleRate: UInt32) {}
    func onFiles(paths: [String]) {}

    func onError(message: String) {
        lock.withLock { errors.append(message) }
        schedule()
    }

    func onStopped() {
        schedule(ended: true)
    }
}

extension VorSession.Observation {
    init(_ observation: VorObservation) {
        self.init(
            time: observation.timestamp, radial: observation.radialDeg,
            snr30: observation.snr30hzDb, snr9960: observation.snr9960hzDb,
            lock: observation.lockQuality, variance: nil,
            ident: observation.ident.flatMap { $0.isEmpty ? nil : $0.uppercased() }
        )
    }
}

/// Tells the main actor that a playback ended (the recording's end, or stopped).
final class PlaybackEnd: ReceiverListener, @unchecked Sendable {
    private let ended: @MainActor () -> Void

    init(_ ended: @escaping @MainActor () -> Void) { self.ended = ended }

    func onRadial(observation: VorObservation) {}
    func onLocalizer(observation: IlsObservation) {}
    func onRetuned(centerMhz: Double, outsideMhz: [Double]) {}
    func onSampleRate(sampleRate: UInt32) {}
    func onFiles(paths: [String]) {}
    func onError(message: String) {}
    func onSpectrum(centerMhz: Double, sampleRate: UInt32, powerDb: [Float]) {}

    func onStopped() {
        DispatchQueue.main.async { [ended] in MainActor.assumeIsolated { ended() } }
    }
}
