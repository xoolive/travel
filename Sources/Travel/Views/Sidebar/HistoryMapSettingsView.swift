import SwiftUI

/// The bundling and drawing settings of the history map, while trying them.
struct HistoryMapSettingsView: View {
    @Binding var settings: HistoryMapSettings

    var body: some View {
        Form {
            Section("Bundling") {
                row("Radius", value: $settings.bundling.radius, in: 5...150, step: 5, format: "%.0f km",
                    help: "How far flights pull each other")
                row("Angle", value: $settings.bundling.angle, in: 10...180, step: 5, format: "%.0f°",
                    help: "Flights pull each other when their directions are this close")
                row("Iterations", value: iterations, in: 1...80, step: 1, format: "%.0f",
                    help: "Bundling steps")
                row("Smoothing", value: $settings.bundling.smooth, in: 0...1, step: 0.05, format: "%.2f",
                    help: "Pull towards the neighbouring points, at each step")
                row("Spacing", value: $settings.bundling.spacing, in: 2...50, step: 1, format: "%.0f km",
                    help: "Points along each trajectory")
                row("Alone", value: $settings.bundling.alone, in: 1...3, step: 0.05, format: "%.2f×",
                    help: "A point moves only where the traffic going its way is this many times its own trail's")
                row("Final smoothing", value: finalSmoothing, in: 0...20, step: 1, format: "%.0f",
                    help: "Smoothing passes after bundling")
            }
            Section("Drawing") {
                row("Colour cap", value: colorCap, in: 2...100, step: 1, format: "%.0f flights",
                    help: "Streams of this many flights or more get the top colour")
                row("Bundled until zoom", value: $settings.bundledUntilZoom, in: 2...12, step: 0.5, format: "%.1f",
                    help: "Fully bundled up to this zoom level")
                row("Relaxed over", value: $settings.relaxOverZooms, in: 0.5...6, step: 0.5, format: "%.1f zooms",
                    help: "Then relaxed into the real trajectories over this many zoom levels")
            }
            Button("Defaults") { settings = HistoryMapSettings() }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .controlSize(.small)
    }

    private var iterations: Binding<Double> {
        Binding { Double(settings.bundling.iterations) } set: { settings.bundling.iterations = Int($0) }
    }

    private var finalSmoothing: Binding<Double> {
        Binding { Double(settings.bundling.finalSmoothing) } set: { settings.bundling.finalSmoothing = Int($0) }
    }

    private var colorCap: Binding<Double> {
        Binding { Double(settings.colorCap) } set: { settings.colorCap = Int($0) }
    }

    private func row(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double,
                     format: String, help: String) -> some View {
        LabeledContent {
            HStack {
                Slider(value: value, in: range, step: step)
                Text(String(format: format, value.wrappedValue))
                    .monospacedDigit()
                    .frame(width: 72, alignment: .trailing)
            }
        } label: {
            Text(title)
        }
        .help(help)
    }
}
