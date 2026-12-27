import SwiftUI
import VoraciousFFI

/// An SDR receiving VORs: gain, sample rate, the VORs attached, what they
/// keep on disk, and stop. Changes apply while it receives.
struct SdrPanel: View {
    @Bindable var state: AppState
    let sourceID: UUID

    /// The RTL-SDR's valid gains, dB, and the one chosen (by index), applied
    /// on release.
    private let tunerGains = rtlsdrGains()
    @State private var tunerGainIndex = 16.0
    /// The RTL-SDR's rate while the slider moves, MS/s.
    @State private var rtlRate = 2.4
    /// The band, while the panel is open.
    @State private var waterfall: Waterfall?
    @State private var lna = 10.0
    @State private var mixer = 10.0
    @State private var vga = 10.0

    var body: some View {
        if let reception = state.vorReceptions[sourceID] {
            content(reception)
                .padding(16)
                .frame(width: 360)
                .onAppear {
                    load(reception.gain)
                    rtlRate = Double(reception.sampleRate) / 1e6
                    waterfall = state.showWaterfall(sourceID)
                }
                .onDisappear {
                    state.hideWaterfall(sourceID)
                    waterfall = nil
                }
        } else {
            Text("Not receiving").padding(16)
        }
    }

    private func load(_ gain: SdrGain) {
        switch gain {
        case .auto: break
        case let .manual(db):
            tunerGainIndex = Double(tunerGains.indices.min { abs(tunerGains[$0] - db) < abs(tunerGains[$1] - db) } ?? 0)
        case let .stages(l, m, v): (lna, mixer, vga) = (l, m, v)
        }
    }

    @ViewBuilder private func content(_ reception: SdrVorReception) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(reception.name).font(.headline)
                Spacer()
                Text(String(format: "centre %.3f MHz", reception.centerMhz))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let waterfall {
                WaterfallView(waterfall: waterfall, vors: reception.vors.map { ($0, ident($0, reception)) })
            }

            // VORs
            VStack(alignment: .leading, spacing: 4) {
                Text("VORs").font(.caption).foregroundStyle(.secondary)
                if reception.vors.isEmpty {
                    Text("Starting…").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(reception.vors, id: \.self) { frequency in
                    HStack {
                        Text(label(frequency, reception)).font(.callout.monospacedDigit())
                        Spacer()
                        Button {
                            state.stopReceiving(frequency, on: sourceID)
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .help("Stop receiving this VOR")
                    }
                }
                Text("Add one from a VOR's card (antenna button).")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Divider()

            // Sample rate
            if reception.isRTL {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Sample rate").font(.caption)
                        Slider(value: $rtlRate, in: SdrVorReception.rtlRates, step: 0.1) { editing in
                            if !editing { state.setSampleRate(UInt32((rtlRate * 10).rounded()) * 100_000, on: sourceID) }
                        }
                        Text(String(format: "%.1f MS/s", rtlRate))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(rtlRate > SdrVorReception.rtlReliable ? Color.orange : Color.primary)
                            .frame(width: 58, alignment: .trailing)
                    }
                    Text(rtlRate > SdrVorReception.rtlReliable
                         ? "Above 2.4 MS/s many dongles drop samples."
                         : "Reopens the dongle: about a second without samples.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            } else {
                Picker("Sample rate", selection: Binding(
                    get: { reception.sampleRate },
                    set: { state.setSampleRate($0, on: sourceID) }
                )) {
                    ForEach(SdrVorReception.airspyRates, id: \.self) { rate in
                        Text(String(format: "%.3g MS/s", Double(rate) / 1e6)).tag(rate)
                    }
                }
                .help("The R2 takes 2.5 and 10 MS/s, the Mini 3 and 6. Reopens the device: about a second without samples.")
            }

            // Gain
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Automatic gain", isOn: Binding(
                    get: { reception.gain == .auto },
                    set: { auto in
                        state.setGain(auto ? .auto : (reception.isRTL ? .manual(tunerGain) : .stages(lna: lna, mixer: mixer, vga: vga)), on: sourceID)
                    }
                ))
                if reception.gain != .auto {
                    if reception.isRTL {
                        // The tuner's 29 gains, one notch each.
                        HStack {
                            Text("Tuner").font(.caption).frame(width: 44, alignment: .leading)
                            Slider(value: $tunerGainIndex, in: 0...Double(max(tunerGains.count - 1, 1)), step: 1) { editing in
                                if !editing { state.setGain(.manual(tunerGain), on: sourceID) }
                            }
                            Text(String(format: "%.1f dB", tunerGain))
                                .font(.caption.monospacedDigit())
                                .frame(width: 48, alignment: .trailing)
                        }
                    } else {
                        slider("LNA", $lna, 0...14) { applyStages() }
                        slider("Mixer", $mixer, 0...15) { applyStages() }
                        slider("VGA", $vga, 0...15) { applyStages() }
                    }
                }
            }

            Divider()

            // Recording
            VStack(alignment: .leading, spacing: 4) {
                Text("Keep, for each VOR").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 14) {
                    recordToggle("Radials", \.jsonl, reception)
                    recordToggle("Audio", \.wav, reception)
                    recordToggle("I/Q", \.iq, reception)
                }
                Text("\(History.displayFolder)/vor/ · JSONL, WAV (readable again), I/Q around each VOR (≈1.4 GB/h)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Stop", role: .destructive) { state.stopReception(sourceID) }
            }
        }
    }

    private func ident(_ frequency: Double, _ reception: SdrVorReception) -> String {
        let id = AppState.sessionID(reception.url, frequency)
        return state.vorSessions.first { $0.id == id }?.navaid?.ident ?? "VOR"
    }

    private func label(_ frequency: Double, _ reception: SdrVorReception) -> String {
        String(format: "%@  %.2f MHz", ident(frequency, reception), frequency)
    }

    private var tunerGain: Double {
        tunerGains.isEmpty ? 0 : tunerGains[min(max(Int(tunerGainIndex), 0), tunerGains.count - 1)]
    }

    private func applyStages() {
        state.setGain(.stages(lna: lna, mixer: mixer, vga: vga), on: sourceID)
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, apply: @escaping () -> Void) -> some View {
        HStack {
            Text(name).font(.caption).frame(width: 44, alignment: .leading)
            Slider(value: value, in: range, step: 1) { editing in
                if !editing { apply() }
            }
            Text(String(format: "%.0f dB", value.wrappedValue))
                .font(.caption.monospacedDigit())
                .frame(width: 40, alignment: .trailing)
        }
    }

    private func recordToggle(_ name: String, _ key: WritableKeyPath<SdrRecording, Bool>, _ reception: SdrVorReception) -> some View {
        Toggle(name, isOn: Binding(
            get: { reception.recording[keyPath: key] },
            set: { on in
                var recording = reception.recording
                recording[keyPath: key] = on
                state.setRecording(recording, on: sourceID)
            }
        ))
        .toggleStyle(.checkbox)
    }
}
