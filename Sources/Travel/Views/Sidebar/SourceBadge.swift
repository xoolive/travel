import SwiftUI

/// A small capsule saying where data comes from: icon and name, tinted.
/// Orange when Travel cannot read it; dimmed when switched off.
struct SourceBadge: View {
    let provenance: Provenance
    var readable = true
    var on = true

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: provenance.symbol)
                .font(.system(size: 8, weight: .semibold))
            Text(provenance.rawValue)
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .foregroundStyle(readable ? (on ? tint : Color.secondary) : Color.orange)
        .background((readable ? tint : Color.orange).opacity(on ? 0.18 : 0.05), in: Capsule())
        .overlay(Capsule().strokeBorder((readable ? tint : Color.orange).opacity(on ? 0 : 0.35), lineWidth: 0.5))
        .opacity(on ? 1 : 0.7)
    }

    var tint: Color {
        switch provenance {
        case .adsb, .opensky, .flightradar24: .blue
        case .plan: .purple
        case .vdl2, .airframes: .green
        case .uplink: .indigo
        case .ais: .cyan
        case .strava: .orange
        }
    }
}

/// Badges side by side, on as many lines as they need.
struct FlowLayout: SwiftUI.Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 3

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        let frames = place(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, place(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func place(_ subviews: LayoutSubviews, width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += line + lineSpacing
                line = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            line = max(line, size.height)
        }
        return frames
    }
}
