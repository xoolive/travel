import Charts
import SwiftUI

/// What voracious decoded from a VOR: the station it matches, the radial
/// and how much to trust it.
struct VorSessionCard: View {
    let session: VorSession
    /// The replay's time, when something is replayed.
    var time: Double?
    /// Use the WMM declination rather than the station's (X-Plane).
    @Binding var localDeclination: Bool
    /// The magnetic radial the receiver was really on, at a time (from its track).
    var expected: (Double) -> Double? = { _ in nil }
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            Divider()
            if let radial = session.radial {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.1f°", radial.median))
                        .font(.system(size: 26, weight: .semibold).monospacedDigit())
                    Text(String(format: "± %.1f°", radial.spread))
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    QualityBadge(quality: quality)
                }
                Toggle(isOn: $localDeclination) {
                    Text(declinationText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.checkbox)
                .help("Turn radials into true bearings with the local magnetic declination (World Magnetic Model, at the station, when received) instead of the station declination X-Plane publishes")
            }
            if let time { now(time) }
            chart
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                if let residual = residuals.isEmpty ? nil : VorSession.median(residuals) {
                    row("Residual", String(format: "%+.1f° median over %d radials (decoded − true)", residual, residuals.count))
                }
                row("Valid", "\(session.valid.count) of \(session.observations.count) radials"
                    + (session.observations.count > session.valid.count ? " (\(session.observations.count - session.valid.count) far from their neighbours)" : ""))
                if let start = session.start, let end = session.end {
                    row("Time", Self.time(start) + "–" + Self.time(end) + " UTC (\(Int(end - start + 3)) s)")
                }
                row("SNR 30 Hz", Self.median(session.valid.compactMap(\.snr30)).map { String(format: "%.1f dB", $0) } ?? "–")
                row("SNR 9960 Hz", Self.median(session.valid.compactMap(\.snr9960)).map { String(format: "%.1f dB", $0) } ?? "–")
                row("Phase lock", Self.median(session.valid.compactMap(\.lock)).map { String(format: "%.2f", $0) } ?? "–")
                if let ident = session.ident {
                    let count = session.observations.filter { $0.ident == ident }.count
                    row("Ident", "\(ident)  \(Morse.code(ident))  ×\(count)")
                }
            }
            Text(session.url.lastPathComponent)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(14)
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
                  color: current?.outlier == true ? .orange : .yellow)
            value("True", truth.map { String(format: "%.1f°", $0) } ?? "–", color: .white)
            value("Difference", current.flatMap { c in truth.map { String(format: "%+.1f°", VorSession.wrap180(c.radial - $0)) } } ?? "–",
                  color: .secondary)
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
                if let time, time >= start - Voracious.window, time <= (session.end ?? start) + Voracious.window {
                    RuleMark(x: .value("Now", time - start))
                        .foregroundStyle(.yellow.opacity(0.7))
                }
            }
            .chartYScale(domain: (radial.median - half)...(radial.median + half))
            .chartXAxisLabel("s", alignment: .trailing)
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: 90)
        }
    }

    /// A rough reading, not a navigation integrity indicator.
    private var quality: QualityBadge.Level {
        guard let radial = session.radial, !session.observations.isEmpty else { return .poor }
        let share = Double(session.valid.count) / Double(session.observations.count)
        if share >= 0.7, radial.spread < 1 { return .good }
        if share >= 0.4, radial.spread < 3 { return .fair }
        return .poor
    }

    /// Which declination is used, and the other one.
    private var declinationText: String {
        let station = session.navaid?.declination
        let local = session.navaid.flatMap { navaid in session.start.map { Magnetic.declination(at: navaid.position, time: $0) } }
        func text(_ value: Double?) -> String { value.map { String(format: "%.1f° %@", abs($0), $0 < 0 ? "W" : "E") } ?? "unknown" }
        return "Local declination (WMM) \(text(local)), instead of the station's \(text(station)) (X-Plane)"
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit())
        }
    }

    private static func median(_ values: [Double]) -> Double? { VorSession.median(values) }

    private static func time(_ t: Double) -> String {
        Date(timeIntervalSince1970: t).formatted(Date.FormatStyle(timeZone: .gmt).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }
}

struct QualityBadge: View {
    enum Level { case good, fair, poor }
    let quality: Level

    var body: some View {
        Text(quality == .good ? "Good" : quality == .fair ? "Fair" : "Poor")
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            .help("Share of radials agreeing with their neighbours, and their spread: a rough reading, not a navigation integrity indicator")
    }

    private var color: Color { quality == .good ? .green : quality == .fair ? .yellow : .red }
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
