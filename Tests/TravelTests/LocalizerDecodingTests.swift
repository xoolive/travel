import Foundation
import Testing
import VoraciousFFI
@testable import Travel

/// desperado's samples, decoded as a drop decodes them (skipped without them).
struct LocalizerDecodingTests {
    static let toulouse = NSString(string: "~/Documents/data/samples/decode_ils/gqrx_20260330_041215_109300000_1800000_fc.raw").expandingTildeInPath
    static let zurich = NSString(string: "~/Documents/data/samples/decode_ils/cubic_20241024_103228_111755000.wav").expandingTildeInPath

    final class Collect: ReceiverListener, @unchecked Sendable {
        let lock = NSLock()
        var frames: [IlsObservation] = []
        var done = false
        func onRadial(observation: VorObservation) {}
        func onLocalizer(observation: IlsObservation) { lock.withLock { frames.append(observation) } }
        func onRetuned(centerMhz: Double, outsideMhz: [Double]) {}
        func onSampleRate(sampleRate: UInt32) {}
        func onFiles(paths: [String]) {}
        func onError(message: String) {}
        func onSpectrum(centerMhz: Double, sampleRate: UInt32, powerDb: [Float]) {}
        func onStopped() { lock.withLock { done = true } }

        func wait() async -> [IlsObservation] {
            for _ in 0..<600 {
                if lock.withLock({ done }) { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return lock.withLock { frames }
        }
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: toulouse)))
    func toulouseIQ() async throws {
        let url = URL(fileURLWithPath: Self.toulouse)
        guard case let .success(capture) = RadioCapture.open(url), case let .iq(settings) = capture.kind else {
            Issue.record("not a capture"); return
        }
        #expect(Localizer.isChannel(capture.centerMhz))
        let collect = Collect()
        let receiver = try Receiver.start(
            settings: ReceiverSettings(input: url.path, sampleRate: settings.sampleRate, centerMhz: settings.centerMhz,
                                       format: settings.format, windowSeconds: Voracious.window, paced: false),
            vors: [], listener: collect, localizers: [IlsRequest(frequencyMhz: capture.centerMhz, windowSeconds: 1)])
        let frames = await collect.wait()
        receiver.stop()
        print("TBN", frames.map { String(format: "%.1f %.3f %@", $0.timestamp, $0.ddm, "\($0.side)") })
        #expect(frames.count == 2)
        #expect(frames.allSatisfy { $0.ddm < -0.155 && $0.side == .right })
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: zurich)))
    func zurichWAV() async throws {
        let collect = Collect()
        let decoding = try WavDecoding.startLocalizer(path: Self.zurich, localizer: IlsRequest(frequencyMhz: 111.755, windowSeconds: 1), listener: collect)
        let frames = await collect.wait()
        _ = decoding
        let idents = Set(frames.compactMap(\.ident))
        print("IKL", frames.count, "frames, idents", idents, "ddm", frames.map(\.ddm).min() ?? 0, frames.map(\.ddm).max() ?? 0)
        #expect(frames.count > 30)
        #expect(idents.contains { $0.uppercased().hasPrefix("IKL") })
    }
}
