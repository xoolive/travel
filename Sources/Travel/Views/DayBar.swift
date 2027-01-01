import SwiftUI

/// A receivers' day, midnight to midnight UTC (or the part zoomed into):
/// the hours, under them where there are files (darker, larger), the 30
/// minutes loaded and the clock. A click loads 30 minutes from there; a
/// drag zooms into what it spans, a double click back to the whole day.
struct DayBar: View {
    @Bindable var state: AppState
    let day: ParquetDays.Day

    @State private var drag: (from: CGFloat, to: CGFloat)?

    private var range: ClosedRange<Double> { state.dayZoom ?? day.start...(day.start + 86_400) }

    /// Each file's span and size, in time order.
    private var spans: [(from: Double, to: Double, bytes: Int64)] {
        let starts = day.files.map { (ParquetDays.start(of: $0) ?? day.start, $0) }.sorted { $0.0 < $1.0 }
        return starts.enumerated().map { i, item in
            let next = i + 1 < starts.count ? starts[i + 1].0 : item.0 + 600
            let bytes = Int64((try? item.1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            return (item.0, min(next, item.0 + 3600), bytes)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(day.id)
                .font(.callout.monospacedDigit())
                .fixedSize()
                .overlay(alignment: .bottom) {
                    if state.dayBusy { ProgressView().controlSize(.mini).offset(y: 14) }
                }
            GeometryReader { geometry in
                let width = geometry.size.width
                let range = self.range
                let x = { (t: Double) in CGFloat((t - range.lowerBound) / (range.upperBound - range.lowerBound)) * width }
                let t = { (x: CGFloat) in range.lowerBound + Double(max(0, min(width, x)) / width) * (range.upperBound - range.lowerBound) }
                ZStack(alignment: .topLeading) {
                    // Hours.
                    ForEach(ticks(range, width: width), id: \.self) { tick in
                        Text(Self.label(tick))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .position(x: x(tick), y: 6)
                        Rectangle()
                            .fill(.white.opacity(0.15))
                            .frame(width: 1, height: 14)
                            .position(x: x(tick), y: 20)
                    }
                    // The track, clicked and dragged.
                    RoundedRectangle(cornerRadius: 3)
                        .fill(.white.opacity(0.06))
                        .frame(width: width, height: 14)
                        .offset(y: 13)
                    if let window = state.dayWindow {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.accentColor.opacity(0.45))
                            .frame(width: max(2, x(window.upperBound) - x(window.lowerBound)), height: 14)
                            .offset(x: x(window.lowerBound), y: 13)
                    }
                    if state.dataset != nil, range.contains(state.currentTime) {
                        Rectangle()
                            .fill(.white)
                            .frame(width: 2, height: 18)
                            .offset(x: x(state.currentTime) - 1, y: 11)
                    }
                    if let drag {
                        Rectangle()
                            .fill(.white.opacity(0.2))
                            .frame(width: abs(drag.to - drag.from), height: 14)
                            .offset(x: min(drag.from, drag.to), y: 13)
                    }
                    // Where there are files: darker when larger.
                    let largest = Double(spans.map(\.bytes).max() ?? 1)
                    ForEach(Array(spans.enumerated()), id: \.offset) { _, span in
                        if span.to > range.lowerBound, span.from < range.upperBound {
                            Rectangle()
                                .fill(Color.green.opacity(0.25 + 0.6 * Double(span.bytes) / max(largest, 1)))
                                .frame(width: max(1, x(min(span.to, range.upperBound)) - x(max(span.from, range.lowerBound)) - 0.5), height: 5)
                                .offset(x: x(max(span.from, range.lowerBound)), y: 31)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if abs(value.translation.width) > 6 { drag = (value.startLocation.x, value.location.x) }
                        }
                        .onEnded { value in
                            if let drag {
                                let (a, b) = (t(min(drag.from, drag.to)), t(max(drag.from, drag.to)))
                                if b - a >= 600 { state.dayZoom = a...b }
                                self.drag = nil
                            } else {
                                state.loadDayWindow(at: t(value.location.x))
                            }
                        }
                )
                .simultaneousGesture(TapGesture(count: 2).onEnded { state.dayZoom = nil })
            }
            .frame(height: 38)
            if state.dayZoom != nil {
                Button { state.dayZoom = nil } label: { Image(systemName: "arrow.left.and.right") }
                    .buttonStyle(.plain)
                    .help("The whole day (or double click)")
            } else if let first = spans.first?.from, let last = spans.last?.to, last - first < 80_000 {
                Button { state.dayZoom = (first - 600)...(last + 600) } label: { Image(systemName: "arrow.right.and.line.vertical.and.arrow.left") }
                    .buttonStyle(.plain)
                    .help("The hours with data")
            }
            Button { state.closeDay() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain)
                .help("Close the day")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .floatingPanel(corner: 14)
    }

    /// Round times for labels: every hour or more at full width, every 10
    /// or 15 minutes zoomed in.
    private func ticks(_ range: ClosedRange<Double>, width: CGFloat) -> [Double] {
        let span = range.upperBound - range.lowerBound
        let room = max(1, Double(width) / 48)
        let step = [300.0, 600, 900, 1800, 3600, 7200, 10_800, 21_600].first { span / $0 <= room } ?? 21_600
        var tick = (range.lowerBound / step).rounded(.up) * step
        var result: [Double] = []
        while tick <= range.upperBound { result.append(tick); tick += step }
        return result
    }

    private static func label(_ t: Double) -> String {
        let seconds = Int(t.truncatingRemainder(dividingBy: 86_400))
        return String(format: "%02d:%02d", seconds / 3600, seconds / 60 % 60)
    }
}
