import SwiftUI

/// A receivers' day, in place of the clock: play, the day (and the ones
/// before and after), the time, and the day's hours, under them where
/// there are files (greener when larger). What is read shows in blue. A
/// click or a drag moves the clock, played back or forth, and reads 30
/// minutes from where it ends when that is not read yet. ⌘-drag zooms into
/// what it spans, ⌘-click in three times around it, a double click out.
struct DayBar: View {
    @Bindable var state: AppState
    let day: ParquetDays.Day

    /// A ⌘-drag: what it spans.
    @State private var drag: (from: CGFloat, to: CGFloat)?
    @State private var zooming = false

    private var range: ClosedRange<Double> { state.dayZoom ?? day.start...(day.start + 86_400) }

    /// Each file's span and size, in time order.
    private var spans: [(from: Double, to: Double, bytes: Int64)] {
        let starts = day.files.map { (ParquetDays.start(of: $0) ?? day.start, $0) }.sorted { $0.0 < $1.0 }
        return starts.enumerated().map { i, item in
            let next = i + 1 < starts.count ? starts[i + 1].0 : item.0 + 600
            let bytes = Int64((try? item.1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            return (item.0, min(next, item.0 + ParquetDays.fileLength), bytes)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: state.togglePlayback) {
                Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .disabled(state.dataset == nil)
            if state.canGoLive {
                Button {
                    state.closeDay()
                    state.goLive()
                } label: {
                    Text("LIVE")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.gray.opacity(0.4), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Back to the live view (⌘L)")
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    step(back: true)
                    Text(day.id).font(.callout.monospacedDigit())
                    step(back: false)
                }
                HStack(spacing: 4) {
                    Text(state.dataset == nil ? "--:--:--" : Self.clock(state.currentTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if state.dayBusy { ProgressView().controlSize(.mini) }
                }
                .padding(.leading, 18)
            }
            .fixedSize()

            track.frame(height: 40)

            Picker("Speed", selection: $state.speed) {
                ForEach(ClockBar.speeds, id: \.self) { Text("\(Int($0))×").tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            if state.dayZoom != nil {
                Button { state.dayZoom = nil } label: { Image(systemName: "arrow.left.and.right") }
                    .buttonStyle(.plain)
                    .help("The whole day (or double click)")
            }
            Button { state.closeDay() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain)
                .help("Close the day")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .floatingPanel(corner: 14)
    }

    private func step(back: Bool) -> some View {
        Button { state.openDay(after: !back) } label: {
            Image(systemName: back ? "chevron.left" : "chevron.right").font(.caption.weight(.semibold))
        }
        .buttonStyle(.plain)
        .disabled(!state.hasDay(after: !back))
        .help(back ? "The day before" : "The day after")
    }

    private var track: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let range = self.range
            let x = { (t: Double) in CGFloat((min(max(t, range.lowerBound), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound)) * width }
            let t = { (x: CGFloat) in range.lowerBound + Double(max(0, min(width, x)) / width) * (range.upperBound - range.lowerBound) }
            ZStack(alignment: .topLeading) {
                ForEach(ticks(range, width: width), id: \.self) { tick in
                    Text(Self.label(tick))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .position(x: x(tick), y: 6)
                    Rectangle()
                        .fill(.white.opacity(0.15))
                        .frame(width: 1, height: 14)
                        .position(x: x(tick), y: 21)
                }
                RoundedRectangle(cornerRadius: 3)
                    .fill(.white.opacity(0.06))
                    .frame(width: width, height: 14)
                    .offset(y: 14)
                // What is read, cut at the ends of what is shown.
                if let window = state.dayWindow, window.upperBound > range.lowerBound, window.lowerBound < range.upperBound {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.accentColor.opacity(0.45))
                        .frame(width: max(2, x(window.upperBound) - x(window.lowerBound)), height: 14)
                        .offset(x: x(window.lowerBound), y: 14)
                }
                if state.dataset != nil, range.contains(state.currentTime) {
                    Rectangle()
                        .fill(.white)
                        .frame(width: 2, height: 18)
                        .offset(x: x(state.currentTime) - 1, y: 12)
                }
                if let drag {
                    Rectangle()
                        .fill(.white.opacity(0.2))
                        .frame(width: abs(drag.to - drag.from), height: 14)
                        .offset(x: max(0, min(drag.from, drag.to)), y: 14)
                }
                let largest = Double(spans.map(\.bytes).max() ?? 1)
                ForEach(Array(spans.enumerated()), id: \.offset) { _, span in
                    if span.to > range.lowerBound, span.from < range.upperBound {
                        Rectangle()
                            .fill(Color.green.opacity(0.25 + 0.6 * Double(span.bytes) / max(largest, 1)))
                            .frame(width: max(1, x(span.to) - x(span.from) - 0.5), height: 5)
                            .offset(x: x(span.from), y: 32)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if value.translation == .zero { zooming = NSEvent.modifierFlags.contains(.command) }
                        if zooming {
                            if abs(value.translation.width) > 6 { drag = (value.startLocation.x, value.location.x) }
                            return
                        }
                        // Scrubbing through what is read.
                        let time = t(value.location.x)
                        if let window = state.dayWindow, window.contains(time), state.dataset != nil {
                            state.seek(to: time)
                        }
                    }
                    .onEnded { value in
                        defer { zooming = false; drag = nil }
                        if zooming {
                            if let drag {
                                let (a, b) = (t(min(drag.from, drag.to)), t(max(drag.from, drag.to)))
                                if b - a >= 600 { state.dayZoom = a...b }
                            } else {
                                let middle = t(value.location.x), half = (range.upperBound - range.lowerBound) / 6
                                let day = self.day.start...(self.day.start + 86_400)
                                let from = max(day.lowerBound, min(middle - half, day.upperBound - 2 * half))
                                state.dayZoom = from...min(day.upperBound, from + max(2 * half, 600))
                            }
                            return
                        }
                        let time = t(value.location.x)
                        if let window = state.dayWindow, window.contains(time), state.dataset != nil {
                            state.seek(to: time)
                        } else {
                            state.loadDayWindow(at: time)
                        }
                    }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { state.dayZoom = nil })
        }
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

    private static func clock(_ t: Double) -> String {
        let seconds = Int(t.truncatingRemainder(dividingBy: 86_400))
        return String(format: "%02d:%02d:%02d UTC", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}
