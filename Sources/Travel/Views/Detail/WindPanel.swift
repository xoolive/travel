import SwiftUI

/// The level of the wind layer, above the map's compass: a vertical slider,
/// high levels at the top, each with its flight level and pressure.
struct WindLevelSlider: View {
    @Bindable var state: AppState
    private let rowHeight: CGFloat = 22
    private let levels = Array(GFS.levels.reversed())

    private var selected: Int { levels.firstIndex { $0.hPa == state.windLevel } ?? 0 }

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .trailing, spacing: 0) {
                ForEach(levels, id: \.hPa) { level in
                    let isSelected = level.hPa == state.windLevel
                    HStack(spacing: 5) {
                        Text("FL\(String(format: "%03d", level.flightLevel))")
                            .font(.caption.monospacedDigit().weight(isSelected ? .bold : .regular))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        Text("\(level.hPa) hPa")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .frame(height: rowHeight)
                    .contentShape(Rectangle())
                    .onTapGesture { state.windLevel = level.hPa }
                }
            }
            ZStack(alignment: .top) {
                Capsule()
                    .fill(Color.secondary.opacity(0.4))
                    .frame(width: 3)
                    .padding(.vertical, rowHeight / 2)
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 12, height: 12)
                    .offset(y: CGFloat(selected) * rowHeight + (rowHeight - 12) / 2)
                    .animation(.snappy(duration: 0.15), value: selected)
            }
            .frame(width: 14, height: rowHeight * CGFloat(levels.count))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let k = min(levels.count - 1, max(0, Int(drag.location.y / rowHeight)))
                if levels[k].hPa != state.windLevel { state.windLevel = levels[k].hPa }
            })
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .help("Level of the wind: flight level and pressure (standard atmosphere)")
    }
}

/// The speed scale of the wind layer, left of the compass: the colours from
/// 0 to 200 kt, the shading's opacity, the GFS run shown.
struct WindScale: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            switch state.atmosphereShading {
            case .temperature: temperatureScale
            case .contrails: contrailLegend
            case nil: windScale
            }
            opacityRow
            Text(caption)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(width: 260)
    }

    private var temperatureScale: some View {
        VStack(spacing: 2) {
            LinearGradient(
                stops: AtmosphereOverlay.stops.map { stop in
                    let (r, g, b) = AtmosphereOverlay.color(celsius: stop.celsius)
                    return Gradient.Stop(color: Color(red: r, green: g, blue: b), location: (stop.celsius + 80) / 110)
                },
                startPoint: .leading, endPoint: .trailing
            )
            .frame(height: 8)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            HStack {
                ForEach([-80, -60, -40, -20, 0, 20], id: \.self) { celsius in
                    if celsius > -80 { Spacer() }
                    Text(celsius == 20 ? "20 °C" : "\(celsius)")
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    /// Schmidt–Appleman: the two kinds, the engines' efficiency, and what
    /// it means in a bubble.
    private var contrailLegend: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                ForEach([("Persistent", AtmosphereOverlay.persistent, 1.0), ("Short-lived", AtmosphereOverlay.shortLived, 0.6)], id: \.0) { name, rgb, alpha in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(red: rgb.0, green: rgb.1, blue: rgb.2).opacity(alpha))
                            .frame(width: 14, height: 8)
                        Text(name)
                    }
                }
                Spacer()
                Button {
                    showsContrailHelp.toggle()
                } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.borderless)
                .popover(isPresented: $showsContrailHelp, arrowEdge: .top) { contrailHelp }
            }
            .font(.caption2)
            HStack(spacing: 6) {
                Text("η").font(.caption2).foregroundStyle(.secondary)
                Picker("", selection: $state.contrailEfficiency) {
                    ForEach([0.3, 0.35, 0.4], id: \.self) { Text(String(format: "%.2f", $0)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
            }
        }
    }

    @State private var showsContrailHelp = false

    private var contrailHelp: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Schmidt–Appleman criterion").font(.headline)
            Text("Hot, moist exhaust mixes with the ambient air along a straight line in the temperature and vapour pressure plane. A contrail forms when that line reaches saturation over liquid water: cold enough and humid enough air. It persists where the air is supersaturated over ice; otherwise it evaporates within a minute or so.")
            Text("η, the engines' overall propulsion efficiency: the share of the fuel's heat that pushes the aircraft rather than warming the exhaust. The higher it is (0.40 for recent engines, 0.30 for older ones), the cooler the exhaust, and the warmer the air in which contrails still form, by about 1.5 °C.")
            Text("GFS temperature and humidity at the level shown, kriged between its nodes (0.25°). After Schumann (1996).")
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 340)
        .padding(14)
    }

    private var windScale: some View {
            VStack(spacing: 2) {
                LinearGradient(
                    stops: WindOverlay.stops.map { stop in
                        let (r, g, b) = WindOverlay.color(knots: stop.knots)
                        return Gradient.Stop(color: Color(red: r, green: g, blue: b), location: stop.knots / 200)
                    },
                    startPoint: .leading, endPoint: .trailing
                )
                .frame(height: 8)
                .clipShape(RoundedRectangle(cornerRadius: 2))
                HStack {
                    ForEach([0, 50, 100, 150, 200], id: \.self) { knots in
                        if knots > 0 { Spacer() }
                        Text(knots == 200 ? "200 kt" : "\(knots)")
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
    }

    private var opacityRow: some View {
            HStack(spacing: 6) {
                Text("Opacity").font(.caption2).foregroundStyle(.secondary)
                Slider(value: $state.windOpacity, in: 0...1)
                    .controlSize(.mini)
                Text("\(Int((state.windOpacity * 100).rounded())) %")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }
    }

    /// "GFS 12z +3 h · valid 26 Dec 15:00 UTC", or why there is nothing.
    private var caption: String {
        // Why, in the activities.
        guard let step = state.atmosphereShading == nil ? state.wind?.step : state.atmosphere?.step else { return "GFS · no data" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "d MMM HH:mm"
        let kind = step.hour == 0 ? "analysis" : "+\(step.hour) h"
        return "GFS \(step.cycle)z \(kind) · valid \(formatter.string(from: Date(timeIntervalSince1970: step.valid))) UTC"
    }
}
