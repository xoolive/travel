import Foundation
import VoraciousFFI

/// VOR reception through voracious' receiver (Rust, linked in): several
/// VORs from one SDR or recording, on a thread of its own.
enum VorReception {
    /// Debugging: decodes `frequencies` (MHz) from a recording as fast as it
    /// can be read, printing each radial's JSON line, then a summary.
    /// Rate, centre and format come from the recording (SDRIQ header or
    /// name). Returns when the recording ends.
    static func printRadials(of path: String, frequencies: [Double]) async {
        guard let capture = captureSettings(path: path) else {
            print("\(path): sample rate and centre unknown (not an SDRIQ or a recognised name)")
            return
        }
        let printer = Printer()
        let settings = ReceiverSettings(
            input: path, sampleRate: capture.sampleRate, centerMhz: capture.centerMhz,
            format: capture.format, windowSeconds: 3, paced: false
        )
        let started = Date()
        do {
            let receiver = try Receiver.start(
                settings: settings,
                vors: frequencies.map { VorRequest(frequencyMhz: $0, recording: nil) },
                listener: printer
            )
            await printer.stopped()
            receiver.stop()
        } catch {
            print("voracious: \(error)")
            return
        }
        print(String(format: "voracious %@: %d radials in %.1f s", version(), printer.count, Date().timeIntervalSince(started)))
        fflush(stdout)
    }

    private final class Printer: ReceiverListener, @unchecked Sendable {
        private let lock = NSLock()
        private var radials = 0
        private var waiting: CheckedContinuation<Void, Never>?
        private var done = false

        var count: Int { lock.withLock { radials } }

        func stopped() async {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    if done { continuation.resume() } else { waiting = continuation }
                }
            }
        }

        func onRadial(observation: VorObservation) {
            lock.withLock { radials += 1 }
            print(observation.json)
        }

        func onLocalizer(observation: IlsObservation) { print(observation.json) }
        func onRetuned(centerMhz: Double, outsideMhz: [Double]) {}
        func onSampleRate(sampleRate: UInt32) {}
        func onFiles(paths: [String]) { paths.forEach { print("wrote \($0)") } }
        func onError(message: String) { print("voracious error: \(message)") }
        func onSpectrum(centerMhz: Double, sampleRate: UInt32, powerDb: [Float]) {}

        func onStopped() {
            lock.withLock {
                done = true
                waiting?.resume()
                waiting = nil
            }
        }
    }
}
