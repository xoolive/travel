import Charts
import SwiftUI

/// A receiver's card: where it stands, what it hears, its messages per
/// second over the last minutes.
struct ReceiverCard: View {
    let receiver: ReceiverMark
    let rates: [Int]
    let since: Date?
    let close: () -> Void
    /// Its town (OpenStreetMap), once known.
    @State private var place: String?
    /// How far back the rate is drawn.
    @AppStorage("receiver.rateMinutes") private var minutes = 5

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
                figure("\(receiver.statistics?.aircraft ?? 0)", "aircraft")
                figure("\(receiver.statistics?.messages ?? 0)", "msg/s")
            }

            if rates.count > 1 {
                RateChart(values: Array(rates.suffix(minutes * 60)), seconds: minutes * 60)
                    .frame(height: 90)
                    .padding(.top, 6)
                HStack {
                    Text("Messages per second")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Last", selection: $minutes) {
                        ForEach([5, 10, 15], id: \.self) { Text("\($0) min").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            Divider()
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                row(receiver.kind == "SeRo sensor" ? "Serial" : "Address", receiver.address)
                row("Place", place ?? CoordinatesText.format(receiver.position))
                if let altitude = receiver.altitude { row("Altitude", "\(Int(altitude.rounded())) m") }
                if let since { row("Heard since", since.formatted(date: .omitted, time: .shortened)) }
            }
            .font(.callout)
        }
        .padding(14)
        .task(id: PlaceNames.key(receiver.position)) {
            place = await PlaceNames.shared.cached(receiver.position)
            if place == nil { place = await PlaceNames.shared.name(of: receiver.position) }
        }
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

/// The rate over time, with its scale on the left.
/// The latest value on the right edge, older ones scrolling left.
private struct RateChart: View {
    let values: [Int]
    /// The width of the chart, in seconds.
    let seconds: Int

    var body: some View {
        let first = seconds - values.count
        Chart(Array(values.enumerated()), id: \.offset) { index, value in
            AreaMark(x: .value("Second", first + index), y: .value("msg/s", value))
                .foregroundStyle(Color.green.opacity(0.18))
            LineMark(x: .value("Second", first + index), y: .value("msg/s", value))
                .foregroundStyle(Color.green)
                .lineStyle(StrokeStyle(lineWidth: 1.2))
        }
        .chartXScale(domain: 0...max(seconds - 1, 1))
        .chartXAxis {
            AxisMarks(values: Array(stride(from: seconds - 1, through: 0, by: -60 * max(1, seconds / 300)))) { value in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.2))
                AxisValueLabel {
                    if let second = value.as(Int.self) {
                        let ago = (seconds - 1 - second) / 60
                        Text(ago == 0 ? "now" : "−\(ago)").font(.caption2.monospacedDigit())
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.3))
                AxisValueLabel().font(.caption2.monospacedDigit())
            }
        }
    }
}
