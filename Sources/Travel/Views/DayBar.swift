import SwiftUI

/// A receivers' day, in place of the clock: play, the day (and the ones
/// before and after), the time, and the day's hours, under them where
/// there are files (greener when larger). What is read shows in blue. A
/// click or a drag moves the clock, played back or forth, and reads 30
/// minutes from where it ends when that is not read yet. ⌘-drag zooms into
/// what it spans, ⌘-click in three times around it, a double click out.
/// Live, it is today's: what was received live in blue, the present at
/// its right; earlier, the files recorded, replayed from a click.
struct DayBar: View {
    @Bindable var state: AppState
    /// The day open; nil: today, live.
    let open: ParquetDays.Day?

    private var live: Bool { open == nil }
    /// Midnight UTC of the day shown.
    /// Live: that of the clock (today, or yesterday gone back to).
    private var start: Double {
        open?.start ?? Self.midnight(live && state.dataset != nil ? state.currentTime : Date().timeIntervalSince1970)
    }
    private var dayID: String { open?.id ?? Self.dayFormatter.string(from: Date(timeIntervalSince1970: start)) }
    /// The files shown: the day's; live, those of the last two days.
    private var days: [ParquetDays.Day] {
        if let open { return [open] }
        let today = Self.midnight(Date().timeIntervalSince1970)
        return (state.parquetDays ?? []).filter { $0.start >= today - 86_400 && $0.start <= today }
    }
    /// What is read, in blue: live, what was received.
    private var shown: ClosedRange<Double>? {
        live ? (state.dataset == nil ? nil : state.rangeStart...max(state.rangeEnd, state.rangeStart + 1)) : state.dayWindow
    }

    /// A ⌘-drag: what it spans.
    @State private var drag: (from: CGFloat, to: CGFloat)?
    @State private var zooming = false

    /// Zoomed in, else the day; live, `liveRange` (across midnight).
    private var range: ClosedRange<Double> {
        if let zoom = state.dayZoom { return zoom }
        guard live else { return start...(start + 86_400) }
        let now = Date().timeIntervalSince1970
        return Self.liveRange(now: now, first: min(spans.first?.from ?? now, shown?.lowerBound ?? now))
    }

    /// Live: from an hour before the first thing recorded or received (at
    /// most a day back) to an hour after now. It slides with the clock,
    /// through midnight as through any other time.
    static func liveRange(now: Double, first: Double) -> ClosedRange<Double> {
        max(now - 86_400, min(first, now) - 3600)...(now + 3600)
    }

    static func midnight(_ t: Double) -> Double { (t / 86_400).rounded(.down) * 86_400 }

    /// Each file's span and size, in time order.
    private var spans: [(from: Double, to: Double, bytes: Int64)] {
        let starts = days.flatMap { day in day.files.map { (ParquetDays.start(of: $0) ?? day.start, $0, day) } }.sorted { $0.0 < $1.0 }
        return starts.enumerated().map { i, item in
            let next = i + 1 < starts.count ? starts[i + 1].0 : .infinity
            let bytes = Int64((try? item.1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let end = item.2.end(of: item.1) ?? item.0 + ParquetDays.fileLength
            return (item.0, max(item.0 + 1, min(next, end)), bytes)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            if live {
                Button(action: state.followLive) {
                    Text("LIVE")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(state.following ? Color.red : Color.gray.opacity(0.4), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Return to the present")
            } else {
                Button(action: state.togglePlayback) {
                    Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: [])
                .disabled(state.dataset == nil)
            }
            if !live, state.canGoLive {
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
                    Text(dayID).font(.callout.monospacedDigit())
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

            if !live {
                Picker("Speed", selection: $state.speed) {
                    ForEach(ClockBar.speeds, id: \.self) { Text("\(Int($0))×").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if state.dayZoom != nil {
                Button { state.dayZoom = nil } label: { Image(systemName: "arrow.left.and.right") }
                    .buttonStyle(.plain)
                    .help("The whole day (or double click)")
            }
            if !live {
                Button { state.closeDay() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .help("Close the day")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .floatingPanel(corner: 14)
        // Live: today's files as they are written.
        .task(id: live) {
            while live, !Task.isCancelled {
                state.scanParquetDays()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func step(back: Bool) -> some View {
        Button { state.openDay(after: !back, from: start) } label: {
            Image(systemName: back ? "chevron.left" : "chevron.right").font(.caption.weight(.semibold))
        }
        .buttonStyle(.plain)
        .disabled(!state.hasDay(after: !back, from: start))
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
                if let window = shown, window.upperBound > range.lowerBound, window.lowerBound < range.upperBound {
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
                        if let window = shown, window.contains(time), state.dataset != nil {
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
                                let now = Date().timeIntervalSince1970
                                let day = live ? (now - 86_400)...(now + 3600) : start...(start + 86_400)
                                let from = max(day.lowerBound, min(middle - half, day.upperBound - 2 * half))
                                state.dayZoom = from...min(day.upperBound, from + max(2 * half, 600))
                            }
                            return
                        }
                        let time = t(value.location.x)
                        if let window = shown, window.contains(time), state.dataset != nil {
                            state.seek(to: time)
                        } else if let day = days.first(where: { $0.start <= time && time < $0.start + 86_400 }) {
                            // Live: the files recorded then, replayed, the
                            // bar as it was (within their day).
                            if live {
                                let shown = range
                                state.open(day, zoom: false)
                                let from = max(day.start, shown.lowerBound), to = min(day.start + 86_400, shown.upperBound)
                                state.dayZoom = to - from < 86_400 ? from...to : nil
                            }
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

    /// Midnight by its date ("Jan 2"), other times by the hour.
    static func label(_ t: Double) -> String {
        let seconds = Int(t - midnight(t))
        if seconds == 0 { return tickDateFormatter.string(from: Date(timeIntervalSince1970: t)) }
        return String(format: "%02d:%02d", seconds / 3600, seconds / 60 % 60)
    }

    private static let tickDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "MMM d"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func clock(_ t: Double) -> String {
        let seconds = Int(t.truncatingRemainder(dividingBy: 86_400))
        return String(format: "%02d:%02d:%02d UTC", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}
