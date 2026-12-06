import AppKit
import Observation
import SwiftUI

/// The band an SDR captures, line after line: filled while its panel is
/// open (the receiver computes the spectrum only then).
@MainActor
@Observable
final class Waterfall {
    static let height = 160

    private(set) var centerMhz = 0.0
    private(set) var sampleRate: UInt32 = 0
    /// The lines as an image, newest at the top.
    private(set) var image: CGImage?

    @ObservationIgnored private var lines: [[Float]] = []

    func append(centerMhz: Double, sampleRate: UInt32, powerDb: [Float]) {
        // Another band: start again.
        if centerMhz != self.centerMhz || sampleRate != self.sampleRate || lines.first?.count != powerDb.count {
            lines = []
            self.centerMhz = centerMhz
            self.sampleRate = sampleRate
        }
        lines.insert(powerDb, at: 0)
        if lines.count > Self.height { lines.removeLast() }
        image = render()
    }

    /// The colour scale, dBFS: fixed, as gqrx's, so that levels compare
    /// from one moment (or band) to the next. Noise floors measured from
    /// −72 (RTL-SDR, VDL2) to −49 dBFS (8 MS/s), signals up to −10.
    static let scale: ClosedRange<Float> = -85 ... -15

    /// dB to colour on the fixed scale. The spectrum's dB are the FFT's
    /// power: a full-scale sine is at 20·log10(N/2) (N points, Hann window),
    /// taken off to read dBFS.
    private func render() -> CGImage? {
        guard let newest = lines.first, !newest.isEmpty else { return nil }
        let fullScale = 20 * log10(Float(newest.count) / 2)
        let floor = Self.scale.lowerBound + fullScale
        let span = Self.scale.upperBound - Self.scale.lowerBound
        let width = newest.count
        let height = Self.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for (row, line) in lines.enumerated() {
            for (column, db) in line.enumerated() {
                let t = min(max((db - floor) / span, 0), 1)
                let (r, g, b) = Self.colour(t)
                let k = (row * width + column) * 4
                pixels[k] = r
                pixels[k + 1] = g
                pixels[k + 2] = b
                pixels[k + 3] = 255
            }
        }
        // Rows not filled yet: the darkest colour.
        for row in lines.count..<height {
            let (r, g, b) = Self.colour(0)
            for column in 0..<width {
                let k = (row * width + column) * 4
                pixels[k] = r
                pixels[k + 1] = g
                pixels[k + 2] = b
                pixels[k + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// Dark blue → blue → cyan → yellow → red.
    private static func colour(_ t: Float) -> (UInt8, UInt8, UInt8) {
        let stops: [(Float, Float, Float)] = [(0.02, 0.02, 0.12), (0.05, 0.15, 0.55), (0.0, 0.7, 0.9), (0.95, 0.9, 0.2), (0.95, 0.2, 0.1)]
        let x = t * Float(stops.count - 1)
        let i = min(Int(x), stops.count - 2)
        let f = x - Float(i)
        let a = stops[i], b = stops[i + 1]
        func mix(_ p: Float, _ q: Float) -> UInt8 { UInt8(max(0, min(255, (p + (q - p) * f) * 255))) }
        return (mix(a.0, b.0), mix(a.1, b.1), mix(a.2, b.2))
    }
}

/// The waterfall with the band's edges, its centre and the VORs received.
struct WaterfallView: View {
    let waterfall: Waterfall
    /// Frequencies marked (VORs, datalink channels): MHz, label (empty:
    /// the line alone).
    let vors: [(Double, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    if let image = waterfall.image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(.medium)
                    } else {
                        Rectangle().fill(Color.black.opacity(0.6))
                        Text("Waiting for the spectrum…").font(.caption2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    if waterfall.sampleRate > 0 {
                        let low = waterfall.centerMhz - Double(waterfall.sampleRate) / 2e6
                        let width = Double(waterfall.sampleRate) / 1e6
                        // The centre (an RTL-SDR's DC spike).
                        marker(at: (waterfall.centerMhz - low) / width, in: geometry.size, colour: .white.opacity(0.35), label: nil)
                        ForEach(vors, id: \.0) { frequency, ident in
                            marker(at: (frequency - low) / width, in: geometry.size, colour: .white.opacity(0.9), label: ident)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .frame(height: 120)
            if waterfall.sampleRate > 0 {
                let half = Double(waterfall.sampleRate) / 2e6
                HStack {
                    Text(String(format: "%.3f", waterfall.centerMhz - half))
                    Spacer()
                    Text(String(format: "%.3f MHz", waterfall.centerMhz))
                    Spacer()
                    Text(String(format: "%.3f", waterfall.centerMhz + half))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func marker(at fraction: Double, in size: CGSize, colour: Color, label: String?) -> some View {
        if (0...1).contains(fraction) {
            let x = fraction * size.width
            Path { path in
                // The centre: a tick at the bottom; a frequency: from top to
                // bottom, fine, its label (if any) drawn over it.
                path.move(to: CGPoint(x: x, y: label == nil ? size.height - 8 : 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            .stroke(colour, style: StrokeStyle(lineWidth: label == nil ? 1 : 0.5, dash: label == nil ? [] : [2, 2]))
            // An empty label: the dashed line alone.
            if let label, !label.isEmpty {
                Text(label)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
                    .position(x: min(max(x, 12), size.width - 12), y: 6)
            }
        }
    }
}
