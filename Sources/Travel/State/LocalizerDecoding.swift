import Foundation
import VoraciousFFI

/// Localizer recordings dropped on the window: a WAV or an I/Q tuned to a
/// localizer's channel decoded by voracious, or voracious' lines read;
/// the localizer is the one on that frequency nearest the Mac (or the
/// map), its frames shown with the replay.
extension AppState {
    /// voracious' localizer lines (the first line tells).
    static func isLocalizerOutput(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "jsonl" || url.lastPathComponent.lowercased().hasSuffix(".json"),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
        return head.contains("\"ddm\"") && head.contains("\"frequency_mhz\"")
    }

    /// A capture whose frequency is a localizer's channel.
    static func isLocalizerCapture(_ capture: RadioCapture) -> Bool {
        Localizer.isChannel(capture.centerMhz)
    }

    func addLocalizerOutputs(_ urls: [URL]) {
        for url in urls {
            guard let (frequency, readings) = LocalizerReading.read(url) else {
                endActivity(beginActivity(url.lastPathComponent), error: "\(url.lastPathComponent): no localizer frame")
                continue
            }
            Task {
                guard let localizer = await localizer(on: frequency, name: url.lastPathComponent) else { return }
                show(localizer, readings: readings)
            }
        }
    }

    func decodeLocalizer(_ capture: RadioCapture) {
        let url = capture.url
        let frequency = capture.centerMhz
        decoding.insert(url.path)
        let activity = beginActivity("Decoding the localizer of \(url.lastPathComponent)")
        Task {
            guard let localizer = await localizer(on: frequency, name: url.lastPathComponent) else {
                decoding.remove(url.path)
                endActivity(activity)
                return
            }
            show(localizer, readings: [])
            var frames: [LocalizerReading] = []
            let stream = VorStream { [weak self = self] _, errors, ended in
                guard let self, ended else { return }
                self.decoding.remove(url.path)
                self.decoders[url.path] = nil
                self.endActivity(activity, error: errors.isEmpty ? nil : errors.joined(separator: "\n"))
                if frames.isEmpty {
                    self.endActivity(self.beginActivity(url.lastPathComponent),
                                     error: "\(url.lastPathComponent): \(localizer.ident) not received")
                } else if let first = frames.first?.time, self.dataset != nil,
                          first - 2 >= self.rangeStart, first <= self.rangeEnd {
                    self.isPlaying = false
                    self.seek(to: first - 1)
                }
            }
            var current = localizer
            stream.localizer = { [weak self = self] observation in
                guard let self else { return }
                let reading = LocalizerReading(observation)
                frames.append(reading)
                // Its identifier read: the localizer it names, if another.
                if let ident = observation.ident?.uppercased(), !ident.isEmpty, !ident.hasPrefix(current.ident),
                   let named = Localizer.on(frequency, near: nil).first(where: { ident.hasPrefix($0.ident) || $0.ident.hasPrefix(ident) }) {
                    let moved = self.localizerReadings.removeValue(forKey: current.id) ?? []
                    self.closeLocalizer(current.id)
                    self.show(named, readings: moved)
                    current = named
                }
                self.localizerReadings[current.id, default: []].append(reading)
            }
            let request = IlsRequest(frequencyMhz: frequency, windowSeconds: 1)
            do {
                switch capture.kind {
                case .audio:
                    decoders[url.path] = try WavDecoding.startLocalizer(path: url.path, localizer: request, listener: stream)
                case .iq(let settings):
                    let receiverSettings = ReceiverSettings(
                        input: url.path, sampleRate: settings.sampleRate, centerMhz: settings.centerMhz,
                        format: settings.format, windowSeconds: Voracious.window, paced: false
                    )
                    decoders[url.path] = try Receiver.start(settings: receiverSettings, vors: [], listener: stream, localizers: [request])
                }
            } catch {
                decoding.remove(url.path)
                endActivity(activity, error: "\(url.lastPathComponent): \(error)")
            }
        }
    }

    /// The localizer on a frequency nearest the Mac (else the VORs shown):
    /// a frequency alone can name one far away, its identifier then tells.
    private func localizer(on frequency: Double, name: String) async -> Localizer? {
        let near = here ?? vorSessions.compactMap(\.navaid?.position).first
        let found = await Task.detached { Localizer.on(frequency, near: near).first }.value
        if found == nil {
            endActivity(beginActivity(name), error: String(format: "%@: no localizer on %.2f MHz", name, frequency))
        }
        return found
    }

    private func show(_ localizer: Localizer, readings: [LocalizerReading]) {
        localizerReadings[localizer.id] = ((localizerReadings[localizer.id] ?? []) + readings).sorted { $0.time < $1.time }
        if !shownLocalizers.contains(where: { $0.id == localizer.id }) { shownLocalizers.append(localizer) }
        selectedLocalizer = localizer.id
        if let first = readings.first?.time, dataset != nil, first - 2 >= rangeStart, first <= rangeEnd {
            isPlaying = false
            seek(to: first - 1)
        }
    }
}
