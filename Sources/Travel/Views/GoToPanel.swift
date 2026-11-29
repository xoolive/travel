import SwiftUI

/// "Go to airport" (⇧⌘G): type an ICAO or IATA code, or part of a name,
/// pick with the arrows, Return zooms on it, Escape closes.
struct GoToPanel: View {
    let state: AppState
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    private var results: [Airports.Entry] { Airports.search(query) }

    var body: some View {
        let results = results
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "airplane.departure").foregroundStyle(.secondary)
                TextField("Airport: ICAO, IATA or name", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { go(results) }
                    .onKeyPress(.downArrow) {
                        selection = min(selection + 1, max(results.count - 1, 0))
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        selection = max(selection - 1, 0)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        state.showsGoTo = false
                        return .handled
                    }
            }
            .padding(12)
            if !results.isEmpty {
                Divider()
                VStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, airport in
                        row(airport, selected: index == selection)
                            .contentShape(Rectangle())
                            .onTapGesture { state.goTo(airport) }
                            .onHover { if $0 { selection = index } }
                    }
                }
                .padding(6)
            }
        }
        .frame(width: 460)
        .floatingPanel(corner: 14)
        .onAppear { focused = true }
        .onChange(of: query) { selection = 0 }
    }

    private func row(_ airport: Airports.Entry, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Text(airport.icao).font(.body.monospaced().weight(.semibold))
            Text(airport.iata ?? "").font(.body.monospaced()).foregroundStyle(.secondary)
                .frame(width: 32, alignment: .leading)
            Text(airport.name).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            Text(airport.country).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(selected ? Color.accentColor.opacity(0.35) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func go(_ results: [Airports.Entry]) {
        guard results.indices.contains(selection) else { return }
        state.goTo(results[selection])
    }
}
