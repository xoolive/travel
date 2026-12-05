import Charts
import SwiftUI

/// What voracious decoded from a VOR: the station it matches, the radial
/// and how much to trust it.
struct VorSessionCard: View {
    let session: VorSession
    /// The replay's time, when something is replayed.
    var time: Double?
    /// The magnetic radial the receiver was really on, at a time (from its track).
    var expected: (Double) -> Double? = { _ in nil }
    /// Off inside a station's card, which has its own.
    var showsHeader = true
    /// Moves the replay to a time, clicked or dragged on the chart.
    var seek: ((Double) -> Void)?
    /// Its ident heard (a recording holding the signal): playing, and the toggle.
    var audio: (playing: Bool, toggle: () -> Void)?
    var close: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsHeader {
                header
                Divider()
            }
            if let radial = session.radial {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.1f°", radial.median))
                        .font(.system(size: 26, weight: .semibold).monospacedDigit())
                    Text(String(format: "± %.1f°", radial.spread))
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        if let audio {
                            Button(action: audio.toggle) {
                                Image(systemName: audio.playing ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.title2)
                                    .symbolRenderingMode(.hierarchical)
                            }
                            .buttonStyle(.plain)
                            .help(audio.playing ? "Stop the ident" : "Hear the Morse ident from the replay's time (1020 Hz, as voracious --audio)")
                        }
                        QualityBadge(quality: quality)
                    }
                }
            }
            if let time { now(time) }
            chart
            VStack(alignment: .leading, spacing: 3) {
                if let residual = residuals.isEmpty ? nil : VorSession.median(residuals) {
                    DetailRow("Residual", String(format: "%+.1f° median of %d", residual, residuals.count))
                        .help("Decoded minus true radial, the true one from the receiver's track")
                }
                DetailRow("Valid", "\(session.valid.count) of \(session.observations.count) radials"
                    + (session.observations.count > session.valid.count ? " (\(session.observations.count - session.valid.count) outliers)" : ""))
                if let start = session.start, let end = session.end {
                    DetailRow("Time", Self.time(start) + "–" + Self.time(end) + " UTC (\(Int(end - start + Voracious.window)) s)")
                }
                gaugeRow("SNR 30 Hz", metric(\.snr30), format: "%.1f dB", scale: 40, fair: Voracious.ranges.snr30.fair, good: Voracious.ranges.snr30.good)
                gaugeRow("SNR 9960 Hz", metric(\.snr9960), format: "%.1f dB", scale: 20, fair: Voracious.ranges.snr9960.fair, good: Voracious.ranges.snr9960.good)
                gaugeRow("Phase lock", metric(\.lock), format: "%.2f", scale: 1, fair: Voracious.ranges.lock.fair, good: Voracious.ranges.lock.good)
                if let ident = session.ident {
                    let count = session.observations.filter { $0.ident == ident }.count
                    DetailRow("Ident", "\(ident)  \(Morse.code(ident))  ×\(count)")
                }
            }
            Text(session.url.lastPathComponent)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(showsHeader ? 14 : 0)
    }

    /// Decoded minus true radial, for the valid radials with a known receiver position.
    private var residuals: [Double] {
        session.valid.compactMap { observation in expected(observation.time).map { VorSession.wrap180(observation.radial - $0) } }
    }

    /// At the replay's time: the radial being decoded, the true one, the difference.
    private func now(_ time: Double) -> some View {
        let current = session.current(at: time)
        let truth = expected(time)
        return HStack(spacing: 14) {
            value("Decoded", current.map { String(format: "%.1f°", $0.radial) } ?? "–",
                  color: current.map { $0.quality == .good ? .green : $0.quality == .fair ? .yellow : .red } ?? .secondary)
            // Only with a receiver's track (Strava, the user's aircraft).
            if !residuals.isEmpty {
                value("True", truth.map { String(format: "%.1f°", $0) } ?? "–", color: .white)
                value("Difference", current.flatMap { c in truth.map { String(format: "%+.1f°", VorSession.wrap180(c.radial - $0)) } } ?? "–",
                      color: .secondary)
            }
        }
    }

    /// During a replay, the window being shown (nil between radials);
    /// otherwise the median over the valid radials.
    private func metric(_ key: KeyPath<VorSession.Observation, Double?>) -> Double? {
        if let time { return session.current(at: time)?[keyPath: key] }
        return Self.median(session.valid.compactMap { $0[keyPath: key] })
    }

    /// The value and a thin gauge coloured by the ranges voracious documents
    /// (readme: SNR 30 Hz good from 10 dB, 9960 Hz from 6 dB, phase lock
    /// near 1; bad near 0).
    private func gaugeRow(_ name: String, _ value: Double?, format: String, scale: Double, fair: Double, good: Double) -> some View {
        let color: Color = value.map { $0 >= good ? .green : $0 >= fair ? .yellow : .red } ?? .clear
        let fraction = value.map { min(max($0 / scale, 0), 1) } ?? 0
        return HStack(alignment: .center, spacing: 8) {
            Text(name).font(.caption).foregroundStyle(.secondary)
                .frame(width: DetailRow.labelWidth, alignment: .leading)
            Text(value.map { String(format: format, $0) } ?? "–").font(.callout.monospacedDigit())
                .frame(width: 64, alignment: .leading)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12))
                    Capsule().fill(color).frame(width: geometry.size.width * fraction)
                }
            }
            .frame(maxWidth: 110)
            .frame(height: 4)
            .animation(.easeOut(duration: 0.2), value: fraction)
            .help(String(format: "Fair from \(format), good from \(format)", fair, good))
        }
    }

    private func value(_ name: String, _ text: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(name).font(.caption2).foregroundStyle(.secondary)
            Text(text).font(.callout.monospacedDigit().weight(.medium)).foregroundStyle(color)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            if let navaid = session.navaid {
                Image(nsImage: NavaidSymbol.image(for: navaid, label: false, selected: false))
                    // Centred on the identifier's capitals, as in the hover card.
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5.5 }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(navaid.ident).font(.title3.weight(.semibold).monospaced())
                        if let frequency = navaid.frequency {
                            Text(String(format: "%.2f MHz", frequency)).font(.title3.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    Text(navaid.name).font(.callout)
                    Text(session.confirmed ? "Identifier and frequency match" : "Frequency only: nearest station, not confirmed")
                        .font(.caption)
                        .foregroundStyle(session.confirmed ? Color.secondary : Color.orange)
                }
            } else {
                Text(session.frequency.map { String(format: "%.2f MHz: no VOR found", $0) } ?? "No VOR found")
                    .font(.callout)
            }
            Spacer()
            Button(action: close) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Close")
        }
    }

    /// Valid radials over time, around their median; outliers left out.
    @ViewBuilder private var chart: some View {
        if let radial = session.radial, let start = session.start {
            let end = max(session.end ?? start, start + 1)
            let half = max(2, radial.spread * 4)
            Chart(session.valid) { observation in
                PointMark(x: .value("s", observation.time - start),
                          y: .value("Radial", radial.median + VorSession.wrap180(observation.radial - radial.median)))
                    .symbolSize(18)
                    .foregroundStyle(Color(nsColor: NavaidSymbol.color))
                RuleMark(y: .value("Median", radial.median))
                    .lineStyle(StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
                    .foregroundStyle(.secondary)
                if let truth = expected(observation.time) {
                    LineMark(x: .value("s", observation.time - start), y: .value("True", truth), series: .value("Series", "true"))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
                if let time, time >= start, time <= end {
                    RuleMark(x: .value("Now", time - start))
                        .foregroundStyle(.yellow.opacity(0.7))
                }
            }
            .chartLegend(.hidden)
            // The recording's span, whatever the replay's time.
            .chartXScale(domain: 0...(end - start), range: .plotDimension(padding: 4))
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let seek, let anchor = proxy.plotFrame {
                        let frame = geometry[anchor]
                        Rectangle().fill(.clear).contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                                if let x: Double = proxy.value(atX: drag.location.x - frame.minX) {
                                    seek(start + min(max(x, 0), end - start))
                                }
                            })
                    }
                }
            }
            // Radials beyond the scale stay out of the rows below.
            .chartPlotStyle { $0.clipped() }
            .chartYScale(domain: (radial.median - half)...(radial.median + half))
            .chartXAxisLabel("s", alignment: .trailing)
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: 90)
        }
    }

    /// During a replay, the window being shown; otherwise the session.
    /// A rough reading, not a navigation integrity indicator.
    private var quality: QualityBadge.Level {
        if let time {
            guard let current = session.current(at: time) else { return .none }
            switch current.quality {
            case .good: return .good
            case .fair: return .fair
            case .poor: return .poor
            }
        }
        guard let radial = session.radial, !session.observations.isEmpty else { return .poor }
        if session.valid.count < 3 { return .few }
        let share = Double(session.valid.count) / Double(session.observations.count)
        if share >= 0.7, radial.spread < 1 { return .good }
        if share >= 0.4, radial.spread < 3 { return .fair }
        return .poor
    }

    private static func median(_ values: [Double]) -> Double? { VorSession.median(values) }

    private static func time(_ t: Double) -> String {
        Date(timeIntervalSince1970: t).formatted(Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }
}

/// A label and its value, the labels in a column of the same width in the
/// station's details and in each reception's, so that they line up.
struct DetailRow: View {
    static let labelWidth: CGFloat = 84
    let name: String
    let value: String

    init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).font(.caption).foregroundStyle(.secondary)
                .frame(width: Self.labelWidth, alignment: .leading)
            Text(value).font(.callout.monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct QualityBadge: View {
    enum Level { case good, fair, poor, few, none }
    let quality: Level

    var body: some View {
        Text(quality == .good ? "Good" : quality == .fair ? "Fair" : quality == .few ? "Too few" : quality == .none ? "No radial" : "Poor")
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            .help("During a replay, the radial shown: the worst of its SNRs and phase lock. Otherwise the share of radials agreeing with their neighbours, and their spread. A rough reading, not a navigation integrity indicator")
    }

    private var color: Color { quality == .good ? .green : quality == .fair ? .yellow : quality == .few || quality == .none ? .secondary : .red }
}

enum Morse {
    private static let table: [Character: String] = [
        "A": ".-", "B": "-...", "C": "-.-.", "D": "-..", "E": ".", "F": "..-.", "G": "--.", "H": "....", "I": "..",
        "J": ".---", "K": "-.-", "L": ".-..", "M": "--", "N": "-.", "O": "---", "P": ".--.", "Q": "--.-", "R": ".-.",
        "S": "...", "T": "-", "U": "..-", "V": "...-", "W": ".--", "X": "-..-", "Y": "-.--", "Z": "--..",
        "0": "-----", "1": ".----", "2": "..---", "3": "...--", "4": "....-", "5": ".....", "6": "-....", "7": "--...",
        "8": "---..", "9": "----.",
    ]

    /// "TOU" → "− −−− ··−".
    static func code(_ text: String) -> String {
        text.uppercased().compactMap { table[$0] }
            .map { $0.replacingOccurrences(of: ".", with: "·").replacingOccurrences(of: "-", with: "−") }
            .joined(separator: " ")
    }
}
