import SwiftUI

/// A receiver's card: where it stands, what it hears, its messages per
/// second over the last minutes.
struct ReceiverCard: View {
    let receiver: ReceiverMark
    let rates: [Int]
    let since: Date?
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(receiver.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            HStack(spacing: 6) {
                Circle()
                    .fill(receiver.statistics != nil ? Color.green : receiver.connected ? Color.orange : Color.gray)
                    .frame(width: 7, height: 7)
                Text(receiver.kind)
                if receiver.statistics == nil {
                    Text(receiver.connected ? "· nothing heard" : "· connecting").foregroundStyle(.secondary)
                }
            }
            .font(.callout)

            HStack(spacing: 18) {
                figure("\(receiver.statistics?.aircraft ?? 0)", "aircraft (1 min)")
                figure("\(receiver.statistics?.messages ?? 0)", "msg/s")
                figure(average.map { String(format: "%.0f", $0) } ?? "–", "msg/s (1 min)")
            }

            if rates.count > 1 {
                Sparkline(values: rates)
                    .frame(height: 44)
                Text("Messages per second, last \(max(1, rates.count / 60)) min · peak \(rates.max() ?? 0)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                row(receiver.kind == "SeRo sensor" ? "Serial" : "Address", receiver.address)
                row("Position", CoordinatesText.format(receiver.position))
                if let altitude = receiver.altitude { row("Altitude", "\(Int(altitude.rounded())) m") }
                if let since { row("Heard since", since.formatted(date: .omitted, time: .shortened)) }
            }
            .font(.callout)
        }
        .padding(14)
    }

    private var average: Double? {
        let minute = rates.suffix(60)
        guard !minute.isEmpty else { return nil }
        return Double(minute.reduce(0, +)) / Double(minute.count)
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
            Text(value).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
    }
}

/// A line of values, scaled to its highest, filled below.
private struct Sparkline: View {
    let values: [Int]

    var body: some View {
        GeometryReader { geometry in
            let top = Double(max(values.max() ?? 1, 1))
            let step = geometry.size.width / Double(max(values.count - 1, 1))
            let points = values.enumerated().map { index, value in
                CGPoint(x: Double(index) * step, y: geometry.size.height * (1 - Double(value) / top))
            }
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: geometry.size.height))
                    points.forEach { path.addLine(to: $0) }
                    path.addLine(to: CGPoint(x: points.last?.x ?? 0, y: geometry.size.height))
                    path.closeSubpath()
                }
                .fill(Color.green.opacity(0.18))
                Path { path in
                    guard let first = points.first else { return }
                    path.move(to: first)
                    points.dropFirst().forEach { path.addLine(to: $0) }
                }
                .stroke(Color.green, lineWidth: 1.2)
            }
        }
    }
}
