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
    /// Moves the replay, from a session's chart.
    var seek: ((Double) -> Void)?
    /// A session's ident heard, when its recording holds the signal.
    var audio: (VorSession) -> (playing: Bool, toggle: () -> Void)? = { _ in nil }
    /// The plugged SDRs: free (or Travel's), receiving it.
    var receivers: [(id: UUID, name: String, plugged: Bool, receiving: Bool)] = []
    var receive: (UUID) -> Void = { _ in }
    var stopReceiving: (UUID) -> Void = { _ in }
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Image(nsImage: NavaidSymbol.image(for: navaid, label: false, selected: false))
                    // Centred on the identifier's capitals, as in the hover card.
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5.5 }
                Text(navaid.ident)
                    .font(.title3.weight(.semibold).monospaced())
                    .strikethrough(navaid.isWithdrawn)
                if let frequency = navaid.frequency {
                    Text(String(format: "%.2f MHz", frequency))
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                // A VOR on the air today: not one withdrawn since (PGS at
                // Roissy, a DME only), whose frequency only pairs the DME.
                if navaid.hadVOR(at: nil), navaid.frequency != nil, !receivers.isEmpty {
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
                    .help("Receive this VOR with an SDR")
                }
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(navaid.name).font(.callout)
                Text(kindText)
                    .font(.caption)
                    .foregroundStyle(navaid.isWithdrawn || navaid.isVORWithdrawn ? Color.orange : Color.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 3) {
                if let channel = navaid.channel {
                    DetailRow("DME channel", channel + (navaid.hadVOR(at: nil) ? "" : " (paired VHF)"))
                }
                // Declination, then range, on one line: the values' space
                // shared in two columns.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Declination").font(.caption).foregroundStyle(.secondary)
                        .frame(width: DetailRow.labelWidth, alignment: .leading)
                    Text(Self.declination(navaid)).font(.callout.monospacedDigit()).fixedSize()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let range = navaid.range {
                            Text("Range").font(.caption).foregroundStyle(.secondary)
                            Text("\(Int(range)) NM").font(.callout.monospacedDigit()).fixedSize()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let elevation = navaid.elevation { DetailRow("Elevation", "\(Int(elevation)) ft") }
                if let other = navaid.airacIdent { DetailRow("AIRAC ident", other) }
            }
            if !sessions.isEmpty {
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
                            VorSessionCard(session: session, time: time, expected: { expected(session, $0) }, showsHeader: false, seek: seek, audio: audio(session))
                        }
                    }
                    // Clear of the scroller.
                    .padding(.trailing, sessions.count > 1 ? 12 : 0)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 640)
                .fixedSize(horizontal: false, vertical: sessions.count == 1)
            }
        }
        .padding(14)
    }

    /// "VOR-DME · AIRAC 2612", "DME · VOR withdrawn after AIRAC 1910".
    private var kindText: String {
        let kind = navaid.isVORWithdrawn ? (navaid.kind == .vortac || navaid.kind == .tacan ? "TACAN" : "DME") : navaid.kind.rawValue
        return "\(kind) · \(NavaidSymbol.statusText(navaid))"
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

}
