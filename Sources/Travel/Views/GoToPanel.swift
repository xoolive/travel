import SwiftUI
import ThrustFFI

/// "Go to" (⌘G): type an ICAO or IATA code or part of a name for an
/// airport (those of the AIRAC data too), the identifier of a navaid
/// (VOR, DME, TACAN) or of a fix; pick with the arrows, Return goes there,
/// Escape closes. A navaid opens its card; a fix shows on the map until
/// clicked. The airports first, then the navaids, then the fixes; the menu
/// at the left limits the search to one of them.
struct GoToPanel: View {
    let state: AppState
    @State private var query = ""
    @State private var selection = 0
    /// The navaids and fixes of the query, looked up off the main thread.
    @State private var points: [Found] = []
    @FocusState private var focused: Bool
    @AppStorage("goTo.scope") private var scope = Scope.all

    /// What is looked up.
    enum Scope: String, CaseIterable {
        case all, airports, navaids, fixes

        var title: String {
            switch self {
            case .all: "Everything"
            case .airports: "Airports"
            case .navaids: "Navaids"
            case .fixes: "Fixes"
            }
        }

        /// The icons of the map's layers for the airports and the navaids.
        @MainActor var icon: Image {
            switch self {
            case .all: Image(systemName: "magnifyingglass")
            case .airports: Image(nsImage: AirportSymbol.toolbarIcon)
            case .navaids: Image(nsImage: NavaidSymbol.toolbarIcon)
            case .fixes: Image(systemName: "triangle")
            }
        }

        var prompt: String {
            switch self {
            case .all: "Airport, navaid, fix, or coordinates"
            case .airports: "Airport: ICAO, IATA or name"
            case .navaids: "Navaid: identifier"
            case .fixes: "Fix: name"
            }
        }
    }

    /// A result: an airport, a navaid, a fix.
    enum Found: Identifiable {
        case airport(Airports.Entry)
        case navaid(Navaid, country: String?)
        case fix(name: String, position: LatLon, country: String?)
        /// Coordinates pasted.
        case coordinates(LatLon)

        var isFix: Bool { if case .fix = self { true } else { false } }

        var id: String {
            switch self {
            case .airport(let entry): "a " + entry.id
            case .navaid(let navaid, _): "n " + navaid.id
            case .coordinates(let p): "c \(p.latitude) \(p.longitude)"
            case .fix(let name, let position, _): "f \(name) \(position.latitude) \(position.longitude)"
            }
        }
    }

    /// The airports first, then the navaids and the fixes.
    private var results: [Found] {
        if let position = CoordinatesText.parse(query) { return [.coordinates(position)] }
        let airports = scope == .all || scope == .airports ? Airports.search(query).map(Found.airport) : []
        let navaids = points.filter { if case .navaid = $0 { scope != .airports && scope != .fixes } else { false } }
        let fixes = points.filter { if case .fix = $0 { scope != .airports && scope != .navaids } else { false } }
        return airports + navaids + fixes
    }

    var body: some View {
        let results = results
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Menu {
                    Picker("Search", selection: $scope) {
                        ForEach(Scope.allCases, id: \.self) { scope in
                            Label { Text(scope.title) } icon: { scope.icon }.tag(scope)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    scope.icon.foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .fixedSize()
                .help("What to look up")
                TextField(scope.prompt, text: $query)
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
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, found in
                        row(found, selected: index == selection)
                            .contentShape(Rectangle())
                            .onTapGesture { go(found) }
                            .onHover { if $0 { selection = index } }
                    }
                }
                .padding(6)
            }
        }
        .frame(width: 540)
        .floatingPanel(corner: 14)
        // the field focused once the panel is in the window
        .onAppear { DispatchQueue.main.async { focused = true } }
        .task {
            focused = true
            // the navaids and the points read while typing (seconds, once)
            _ = await Task.detached(priority: .userInitiated) {
                _ = Navaids.all()
                _ = try? RouteResolver.shared.fixes(prefix: "ZZZZZ", when: nil)
                _ = CountryBorders.firs
            }.value
        }
        .onChange(of: query) { selection = 0 }
        .onChange(of: scope) {
            selection = 0
            focused = true
        }
        .task(id: query) { await lookUp(query) }
    }

    /// The navaids and fixes whose identifier starts with the query (two
    /// letters at least), the exact ones first.
    private func lookUp(_ query: String) async {
        let code = query.trimmingCharacters(in: .whitespaces).uppercased()
        guard code.count >= 2, code.count <= 5, code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            points = []
            return
        }
        // typing: wait for a pause
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        let found = await Task.detached(priority: .userInitiated) { () -> [Found] in
            let navaids = Navaids.all()
                .filter { $0.ident.hasPrefix(code) }
                .sorted { ($0.ident == code ? 0 : 1, $0.ident) < ($1.ident == code ? 0 : 1, $1.ident) }
                .prefix(5)
                .map { Found.navaid($0, country: CountryBorders.place(at: $0.position)) }
            let idents = Set(navaids.compactMap { if case .navaid(let n, _) = $0 { n.ident } else { nil } })
            // one per name and place: the same point twice in the data
            // (BOARD, about the same coordinates) once
            var seen: [(String, LatLon)] = []
            let all = ((try? RouteResolver.shared.fixes(prefix: code, when: nil)) ?? [])
                .filter { !idents.contains($0.code) }
            // a point of X-Plane (its cycle may be years old: 1901) left out
            // when a source of the cycle has the name within 50 km (TOU27)
            let official = all.filter { $0.source != "xplane" }
            let fixes = all
                .filter { fix in
                    fix.source != "xplane" || !official.contains { $0.code == fix.code
                        && Geo.distance(LatLon(latitude: $0.latitude, longitude: $0.longitude),
                                        LatLon(latitude: fix.latitude, longitude: fix.longitude)) < 50_000 }
                }
                .sorted { ($0.code == code ? 0 : 1, $0.code) < ($1.code == code ? 0 : 1, $1.code) }
                .compactMap { fix -> Found? in
                    let position = LatLon(latitude: fix.latitude, longitude: fix.longitude)
                    guard !seen.contains(where: { $0.0 == fix.code && Geo.distance($0.1, position) < 5_000 }) else { return nil }
                    seen.append((fix.code, position))
                    return Found.fix(name: fix.code, position: position, country: CountryBorders.place(at: position))
                }
                .prefix(8)
            return Array(navaids) + Array(fixes)
        }.value
        guard !Task.isCancelled else { return }
        points = found
    }

    /// The columns: the symbol of the map, the code, the IATA code or the
    /// frequency, the name (the coordinates of a fix), the country.
    private func row(_ found: Found, selected: Bool) -> some View {
        let (code, second, name, country): (String, String, String, String?) = switch found {
        case .airport(let airport):
            (airport.icao, airport.iata ?? "", airport.name,
             airport.country.isEmpty ? CountryBorders.name(at: airport.position) : airport.country)
        case .navaid(let navaid, let country):
            (navaid.ident, navaid.frequency.map { String(format: "%.2f", $0) } ?? "", navaid.name, country)
        case .fix(let name, _, let country):
            (name, "", "", country)
        case .coordinates(let position):
            ("", "", CoordinatesText.format(position), CountryBorders.place(at: position))
        }
        return HStack(spacing: 10) {
            symbol(found)
                .frame(width: 18, height: 18)
            Text(code).font(.body.monospaced().weight(.semibold))
                .frame(width: 62, alignment: .leading)
            Text(second).font(.body.monospaced()).foregroundStyle(.secondary)
                .frame(width: 58, alignment: .leading)
            Text(name).lineLimit(1).truncationMode(.tail)
                .foregroundStyle(found.isFix ? .secondary : .primary)
            Spacer(minLength: 8)
            Text(country ?? "").foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(selected ? Color.accentColor.opacity(0.35) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    /// The symbols of the map: the runway of an airport, the H of a
    /// heliport, the navaid's of its kind, the triangle of a fix.
    @ViewBuilder
    private func symbol(_ found: Found) -> some View {
        switch found {
        case .airport(let airport):
            Image(nsImage: AirportSymbol.image(angle: AirportSymbol.defaultBearing, closed: airport.closed,
                                               heliport: airport.heliport))
                .resizable().scaledToFit()
        case .navaid(let navaid, _):
            Image(nsImage: NavaidSymbol.image(for: navaid, label: false, selected: false))
                .resizable().scaledToFit()
        case .coordinates:
            Image(systemName: "mappin").font(.system(size: 12, weight: .semibold)).foregroundStyle(.red)
        case .fix:
            Image(systemName: "triangle").font(.system(size: 11, weight: .semibold)).foregroundStyle(.purple)
        }
    }

    private func go(_ results: [Found]) {
        guard results.indices.contains(selection) else { return }
        go(results[selection])
    }

    private func go(_ found: Found) {
        switch found {
        case .airport(let airport): state.goTo(airport)
        case .navaid(let navaid, _): state.goTo(navaid)
        case .fix(let name, let position, _): state.goTo(fix: name, at: position)
        case .coordinates(let position): state.goTo(fix: CoordinatesText.format(position), at: position)
        }
    }
}
