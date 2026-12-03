import SwiftUI

/// A navaid chosen on the map, or the station of a voracious session chosen
/// in the sidebar: what the sources say about it, and what was received
/// from it, every session stacked, each with its own close button. Stays
/// open until closed, as the radar card.
struct NavaidCard: View {
    let navaid: Navaid
    var sessions: [VorSession] = []
    var time: Double?
    var expected: (VorSession, Double) -> Double? = { _, _ in nil }
    /// Takes one session off the card (it stays in Recordings).
    var closeSession: (String) -> Void = { _ in }
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Image(nsImage: NavaidSymbol.image(for: navaid, label: false, selected: false))
                Text(navaid.ident)
                    .font(.title3.weight(.semibold).monospaced())
                    .strikethrough(navaid.isWithdrawn)
                if let frequency = navaid.frequency {
                    Text(String(format: "%.2f MHz", frequency))
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(navaid.name).font(.callout)
                Text("\(navaid.kind.rawValue) · \(NavaidSymbol.statusText(navaid))")
                    .font(.caption)
                    .foregroundStyle(navaid.isWithdrawn || navaid.isVORWithdrawn ? Color.orange : Color.secondary)
            }
            if !sessions.isEmpty {
                // Received: the station's details on one line, then each reception.
                Text(compactDetails)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(sessions) { session in
                            Divider()
                            HStack {
                                Text("Received " + Self.label(session) + (session.confirmed ? "" : " · not confirmed"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(session.confirmed ? Color.secondary : Color.orange)
                                Spacer()
                                Button { closeSession(session.id) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.plain)
                                .help("Take this reception off the card (it stays in Recordings)")
                            }
                            VorSessionCard(session: session, time: time, expected: { expected(session, $0) }, showsHeader: false)
                        }
                    }
                    // Clear of the scroller.
                    .padding(.trailing, sessions.count > 1 ? 12 : 0)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 640)
                .fixedSize(horizontal: false, vertical: sessions.count == 1)
            } else {
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    if let channel = navaid.channel {
                        row("DME channel", channel + (navaid.kind.hasVOR ? "" : " (paired VHF)"))
                    }
                    if let range = navaid.range { row("Range", "\(Int(range)) NM") }
                    row("Declination", Self.declination(navaid) + " (WMM, today)")
                    if let elevation = navaid.elevation { row("Elevation", "\(Int(elevation)) ft") }
                    row("Position", String(format: "%.5f, %.5f", navaid.position.latitude, navaid.position.longitude))
                    if let other = navaid.airacIdent { row("AIRAC", other) }
                }
                Divider()
                Text(navaid.sources.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
    }

    /// "DME 100X · 130 NM · 1.0° W · 200 ft"
    private var compactDetails: String {
        var parts: [String] = []
        if let channel = navaid.channel { parts.append("DME \(channel)") }
        if let range = navaid.range { parts.append("\(Int(range)) NM") }
        parts.append(Self.declination(navaid))
        if let elevation = navaid.elevation { parts.append("\(Int(elevation)) ft") }
        return parts.joined(separator: " · ")
    }

    /// The local magnetic declination now, as "1.8° E".
    private static func declination(_ navaid: Navaid) -> String {
        let value = Magnetic.declination(at: navaid.position, time: Date().timeIntervalSince1970)
        return String(format: "%.1f° %@", abs(value), value < 0 ? "W" : "E")
    }

    private static func label(_ session: VorSession) -> String {
        guard let start = session.start else { return session.url.lastPathComponent }
        return Date(timeIntervalSince1970: start).formatted(
            Date.FormatStyle(timeZone: .gmt).month(.abbreviated).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
            + "Z"
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit())
        }
    }
}
