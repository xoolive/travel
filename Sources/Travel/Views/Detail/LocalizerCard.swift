import SwiftUI

/// The localizer of a runway, chosen by clicking its designator: what
/// X-Plane's data say of it, what was last received, and the SDRs that can
/// receive it, as the card of a VOR.
struct LocalizerCard: View {
    let localizer: Localizer
    var reading: LocalizerReading?
    /// Every frame kept, and a way to the first one.
    var frames: [LocalizerReading] = []
    var seek: ((Double) -> Void)?
    var receivers: [(id: UUID, name: String, plugged: Bool, receiving: Bool)] = []
    var receive: (UUID) -> Void = { _ in }
    var stopReceiving: (UUID) -> Void = { _ in }
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(localizer.ident)
                    .font(.title3.weight(.semibold).monospaced())
                Text(String(format: "%.2f", localizer.frequency))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if !receivers.isEmpty {
                    Menu {
                        ForEach(receivers, id: \.id) { receiver in
                            if receiver.receiving {
                                Button("Stop receiving on \(receiver.name)") { stopReceiving(receiver.id) }
                            } else {
                                Button(receiver.plugged ? receiver.name : "\(receiver.name) (in use)") { receive(receiver.id) }
                                    .disabled(!receiver.plugged)
                            }
                        }
                    } label: {
                        Image(systemName: receivers.contains(where: \.receiving)
                              ? "antenna.radiowaves.left.and.right.circle.fill" : "antenna.radiowaves.left.and.right")
                            .foregroundStyle(receivers.contains(where: \.receiving) ? Color.accentColor : Color.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Receive this localizer on an SDR")
                }
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            Text("Localizer · \(localizer.airport) runway \(localizer.runway)")
                .font(.callout)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                row("Course", String(format: "%03.0f° true", localizer.course))
                row("Full scale", String(format: "±%.2f°", localizer.halfSector))
                if let threshold = localizer.threshold {
                    row("To threshold", String(format: "%.1f km", Geo.distance(localizer.position, threshold) / 1000))
                }
            }
            .font(.callout)

            Divider()
            if let reading {
                readingView(reading)
            } else {
                Text(frames.isEmpty ? "Nothing received" : "No frame at this time")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let first = frames.first, let last = frames.last {
                HStack {
                    Text("\(frames.count) frame\(frames.count == 1 ? "" : "s") · \(Self.clock(first.time - first.window))–\(Self.clock(last.time))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let seek {
                        Button("Go to") { seek(first.time - first.window) }
                            .controlSize(.small)
                    }
                }
            }
        }
        .padding(14)
    }

    @ViewBuilder
    private func readingView(_ reading: LocalizerReading) -> some View {
        let beyond = abs(reading.ddm) > Localizer.fullScale
        let angle = localizer.angle(ddm: reading.ddm)
        HStack(spacing: 18) {
            figure(String(format: "%+.3f", reading.ddm), "DDM")
            if reading.valid {
                figure(beyond ? sideText(reading) : String(format: "%.2f° %@", abs(angle), angle >= 0 ? "L" : "R"),
                       beyond ? "beyond full scale" : "off the centre line")
            } else {
                figure("–", "not valid")
            }
        }
        if reading.estimated {
            Text("Scale estimated (no carrier)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Text(Date(timeIntervalSince1970: reading.time).formatted(
            Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)) + "Z")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }

    private static func clock(_ time: Double) -> String {
        Date(timeIntervalSince1970: time).formatted(
            Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)) + "Z"
    }

    private func sideText(_ reading: LocalizerReading) -> String {
        reading.ddm > 0 ? "Left" : "Right"
    }

    private func figure(_ value: String, _ caption: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.title2.weight(.semibold).monospacedDigit())
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }
}
