import Datalink
import SwiftUI
import Uplink1030
import VoraciousFFI

/// A receiver's datalink settings: the region, the channels of each service,
/// the gain; kept with the receiver, applied to a reception running. While
/// it receives 1030 MHz: the band and the gain.
struct DatalinkPanel: View {
    @Bindable var state: AppState
    let sourceID: UUID
    @State private var waterfall: Waterfall?

    var body: some View {
        if let source = state.liveSources.first(where: { $0.id == sourceID }),
           let driver = state.driver(of: source) {
            content(source, driver)
                .padding(14)
                .frame(width: 340)
                .onAppear { waterfall = state.showWaterfall(sourceID) }
                // Started after the panel opened.
                .onChange(of: state.datalinkReceptions[sourceID] != nil) { _, running in
                    if running, waterfall == nil { waterfall = state.showWaterfall(sourceID) }
                }
                .onDisappear {
                    state.hideWaterfall(sourceID)
                    waterfall = nil
                }
        } else {
            Text("Unplugged").padding(14)
        }
    }

    @ViewBuilder private func content(_ source: LiveSource, _ driver: String) -> some View {
        if let reception = state.datalinkReceptions[sourceID], reception.task == .uplink {
            uplink(source, driver, reception)
        } else {
            datalink(source, driver)
        }
    }

    @ViewBuilder private func uplink(_ source: LiveSource, _ driver: String, _ reception: SdrDatalinkReception) -> some View {
        let settings = source.sdr ?? SdrSettings()
        VStack(alignment: .leading, spacing: 12) {
            Text("Uplink on \(source.name)").font(.headline)
            if let waterfall {
                WaterfallView(waterfall: waterfall, vors: [(Double(uplinkFrequency()) / 1e6, "")])
            }
            Divider()
            gain(driver, settings)
            Divider()
            Toggle("Publish on Redis", isOn: Binding(
                get: { settings.publishUplink == true },
                set: { on in state.updateSdrSettings(sourceID) { $0.publishUplink = on ? true : nil } }
            ))
            .help("Each interrogation also on \(state.redisAddress), channel uplink1030, as the uplink1030 CLI does (Travel's own Redis source leaves them out)")
            Text(reception.caption)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let line = reception.healthLine {
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(reception.healthWarnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Text("Interrogations go to \(History.displayFolder)/uplink1030/<year>/<day>_sdr.jsonl, and to the aircraft they address.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func gain(_ driver: String, _ settings: SdrSettings) -> some View {
        GainControls(driver: driver, gain: settings.gain ?? SdrDatalinkReception.defaultGain(driver)) { gain in
            state.updateSdrSettings(sourceID) { $0.gain = gain }
        }
    }

    @ViewBuilder private func datalink(_ source: LiveSource, _ driver: String) -> some View {
        let settings = source.sdr ?? SdrSettings()
        let region = state.datalinkRegion(settings)
        VStack(alignment: .leading, spacing: 12) {
            Text("Datalink on \(source.name)").font(.headline)
            if let waterfall, state.datalinkReceptions[sourceID] != nil {
                // The channels received, by their lines alone.
                let marks = state.datalinkChannels(state.datalinkReceptions[sourceID]!.task.services, settings)
                    .map { (Double($0.frequencyHz) / 1e6, "") }
                WaterfallView(waterfall: waterfall, vors: marks)
            }
            Picker("Region", selection: Binding(
                get: { region },
                set: { picked in
                    state.updateSdrSettings(sourceID) {
                        $0.region = Self.key(picked)
                        // The new region's channels, all of them.
                        $0.acars = nil
                        $0.vdl2 = nil
                    }
                }
            )) {
                Text("Europe").tag(DatalinkRegion.europe)
                Text("North America").tag(DatalinkRegion.northAmerica)
                Text("World").tag(DatalinkRegion.world)
            }
            .pickerStyle(.segmented)

            channels("VHF ACARS", .acars, settings, region)
            channels("VDL2", .vdl2, settings, region)

            Divider()
            gain(driver, settings)

            Divider()
            footer(source, driver, settings)
        }
    }

    /// One checkbox a channel, most used first; the rate follows the span.
    @ViewBuilder private func channels(
        _ title: String, _ service: DatalinkService, _ settings: SdrSettings, _ region: DatalinkRegion
    ) -> some View {
        let all = datalinkChannels(service: service, region: region)
        let picked = Set((service == .acars ? settings.acars : settings.vdl2) ?? all)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Button("All") { set(service, nil) }
                    .disabled(picked.count == all.count)
                Button("None") { set(service, []) }
                    .disabled(picked.isEmpty)
            }
            .buttonStyle(.link)
            .font(.caption)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), spacing: 2) {
                ForEach(all.sorted(), id: \.self) { frequency in
                    Toggle(String(format: "%.3f", Double(frequency) / 1e6), isOn: Binding(
                        get: { picked.contains(frequency) },
                        set: { on in
                            // Kept in the region's order (most used first).
                            let next = all.filter { $0 == frequency ? on : picked.contains($0) }
                            set(service, next.count == all.count ? nil : next)
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.callout.monospacedDigit())
                }
            }
        }
    }

    private func set(_ service: DatalinkService, _ channels: [UInt32]?) {
        state.updateSdrSettings(sourceID) {
            if service == .acars { $0.acars = channels } else { $0.vdl2 = channels }
        }
    }

    /// The rate the channels need, or what the reception runs with.
    @ViewBuilder private func footer(_ source: LiveSource, _ driver: String, _ settings: SdrSettings) -> some View {
        if let reception = state.datalinkReceptions[sourceID] {
            Text(reception.caption)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let tuning = reception.tuning {
                Text(String(format: "Centred on %.4f MHz", Double(tuning.centerHz) / 1e6))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            let lines = SdrDatalinkReception.Task.offered(driver).filter(\.isDatalink).map { task -> String in
                let channels = state.datalinkChannels(task.services, settings)
                guard !channels.isEmpty, let rate = SdrDatalinkReception.rates(driver, for: channels).first else {
                    return "\(task.rawValue): no channel"
                }
                return String(format: "%@: %d channels at %.3g MS/s", task.rawValue, channels.count, Double(rate) / 1e6)
            }
            Text(lines.joined(separator: "\n"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Text("Messages go to \(History.displayFolder)/vdl2/<year>/<day>_sdr.jsonl, and to the table's Datalink tab.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func key(_ region: DatalinkRegion) -> String {
        switch region {
        case .europe: "europe"
        case .northAmerica: "north-america"
        case .world: "world"
        }
    }
}

/// Tuner gain: automatic, or the RTL-SDR's tuner gain (its own steps), or
/// an Airspy's three stages.
struct GainControls: View {
    let driver: String
    let gain: SdrGain
    let apply: (SdrGain) -> Void

    private let tunerGains = rtlsdrGains()
    @State private var index = 0.0
    @State private var lna = 10.0
    @State private var mixer = 10.0
    @State private var vga = 10.0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Automatic gain", isOn: Binding(
                get: { gain == .auto },
                set: { auto in
                    apply(auto ? .auto : driver == "rtlsdr" ? .manual(tunerGain) : .stages(lna: lna, mixer: mixer, vga: vga))
                }
            ))
            if gain != .auto {
                if driver == "rtlsdr" {
                    HStack {
                        Slider(value: $index, in: 0...Double(max(tunerGains.count - 1, 1)), step: 1) { editing in
                            if !editing { apply(.manual(tunerGain)) }
                        }
                        Text(String(format: "%.1f dB", tunerGain))
                            .monospacedDigit()
                            .frame(width: 60, alignment: .trailing)
                    }
                } else {
                    stage("LNA", $lna)
                    stage("Mixer", $mixer)
                    stage("VGA", $vga)
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: gain) { load() }
    }

    private var tunerGain: Double {
        tunerGains.isEmpty ? 0 : tunerGains[min(max(Int(index), 0), tunerGains.count - 1)]
    }

    private func load() {
        switch gain {
        case .auto: break
        case let .manual(db):
            index = Double(tunerGains.indices.min { abs(tunerGains[$0] - db) < abs(tunerGains[$1] - db) } ?? 0)
        case let .stages(l, m, v):
            (lna, mixer, vga) = (l, m, v)
        }
    }

    private func stage(_ name: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(name).frame(width: 44, alignment: .leading)
            Slider(value: value, in: 0...15, step: 1) { editing in
                if !editing { apply(.stages(lna: lna, mixer: mixer, vga: vga)) }
            }
            Text("\(Int(value.wrappedValue))").monospacedDigit().frame(width: 24, alignment: .trailing)
        }
    }
}
