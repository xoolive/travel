import SwiftUI

/// A navaid chosen on the map: what the sources say about it. Stays open
/// until closed, as the radar card.
struct NavaidCard: View {
    let navaid: Navaid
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
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                if let channel = navaid.channel {
                    row("DME channel", channel + (navaid.kind.hasVOR ? "" : " (paired VHF)"))
                }
                if let range = navaid.range { row("Range", "\(Int(range)) NM") }
                if let declination = navaid.declination {
                    row("Declination", String(format: "%.1f° %@", abs(declination), declination < 0 ? "W" : "E"))
                }
                if let elevation = navaid.elevation { row("Elevation", "\(Int(elevation)) ft") }
                row("Position", String(format: "%.5f, %.5f", navaid.position.latitude, navaid.position.longitude))
                if let other = navaid.airacIdent { row("AIRAC", other) }
            }
            Divider()
            Text(navaid.sources.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit())
        }
    }
}
