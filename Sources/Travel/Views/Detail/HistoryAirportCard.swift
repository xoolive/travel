import Charts
import SwiftUI

/// An airport clicked on the history map: what the trips shown say about
/// it. Stays open until closed, as the radar card.
struct HistoryAirportCard: View {
    let stats: AirportStats
    /// Of all the trips on the map, or of a filter.
    let scope: String
    /// What of the airport's flights is on the map.
    var filter: HistoryAirportFilter?
    var toggle: (_ departures: Bool) -> Void = { _ in }
    /// A runway's flights shown or hidden (departures: its takeoffs).
    var toggleRunway: (_ runway: String, _ departures: Bool) -> Void = { _, _ in }
    let close: () -> Void

    @State private var arrivals = false
    @State private var hoveredYear: Int?

    private func name(_ code: String) -> String {
        Airports.entry(code: code)?.iata ?? code
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(stats.airport?.iata ?? stats.code)
                    .font(.title3.weight(.semibold).monospaced())
                if stats.airport?.iata != nil {
                    Text(stats.code)
                        .font(.title3.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            if let airport = stats.airport {
                Text([Countries.flag(country: airport.country), airport.name].compactMap { $0 }.joined(separator: " "))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(airport.country)
            }
            Text(scope)
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            if stats.flights == 0 {
                Text("No trip on the map from or to here")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        counts
                        if stats.years.count > 1 { histogram }
                        if !stats.takeoffRunways.isEmpty || !stats.landingRunways.isEmpty { runways }
                        punctuality
                        if !stats.connections.isEmpty { connections }
                        if !stats.airlines.isEmpty {
                            section("Airlines", stats.airlines.prefix(6).map { ($0.code, $0.count) }, columns: 3)
                        }
                    }
                }
                .frame(maxHeight: 560)
            }
        }
        .padding(14)
    }

    // MARK: Parts

    private var counts: some View {
        HStack(spacing: 14) {
            toggleButton(stats.departures, icon: "airplane.departure", on: filter?.departures ?? true, departures: true)
            toggleButton(stats.arrivals, icon: "airplane.arrival", on: filter?.arrivals ?? true, departures: false)
            Spacer()
            Text("\(Int(stats.distance).formatted()) km")
                .foregroundStyle(.secondary)
                .help("Distance flown from and to here, great circle")
        }
        .font(.callout.monospacedDigit())
    }

    /// A count that shows or hides its flights on the map.
    private func toggleButton(_ count: Int, icon: String, on: Bool, departures: Bool) -> some View {
        Button {
            toggle(departures)
        } label: {
            Label("\(count)", systemImage: icon)
                .opacity(on ? 1 : 0.35)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(departures ? (on ? "Hide the departures on the map" : "Show the departures on the map")
              : (on ? "Hide the arrivals on the map" : "Show the arrivals on the map"))
    }

    /// Flights by year, one thin bar each, from the first trip of all to
    /// this year.
    private var histogram: some View {
        let years = stats.years
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                heading("Flights by year")
                Spacer()
                if let year = hoveredYear, let count = years.first(where: { $0.year == year })?.count {
                    Text("\(String(year)) · \(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Chart(years, id: \.year) { item in
                BarMark(x: .value("Year", Double(item.year) + 0.5), y: .value("Flights", item.count),
                        width: .fixed(max(1.5, 270 / CGFloat(years.count) * 0.65)))
                    .foregroundStyle(item.year == hoveredYear ? Color.accentColor : Color.accentColor.opacity(0.75))
            }
            .chartXScale(domain: Double(years.first!.year)...Double(years.last!.year + 1))
            .chartXAxis {
                // Every five years, inside the range so that no label is cut.
                AxisMarks(values: stride(from: (years.first!.year + 4) / 5 * 5, through: years.last!.year - 1, by: 5).map { Double($0) + 0.5 }) { value in
                    AxisTick()
                    AxisValueLabel(anchor: .top, collisionResolution: .disabled) { if let year = value.as(Double.self) { Text(String(Int(year))) } }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine().foregroundStyle(.quaternary)
                    AxisValueLabel()
                }
            }
            .chartOverlay { proxy in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            hoveredYear = proxy.value(atX: point.x, as: Double.self).map { Int($0.rounded(.down)) }
                        case .ended:
                            hoveredYear = nil
                        }
                    }
            }
            .frame(height: 80)
            .font(.caption2)
        }
    }

    /// Runways used, count and share of the flights whose runway was found.
    private var runways: some View {
        VStack(alignment: .leading, spacing: 4) {
            heading("Runways")
            if !stats.takeoffRunways.isEmpty {
                runwayRows(stats.takeoffRunways, icon: "airplane.departure", help: "Takeoffs", departures: true)
            }
            if !stats.landingRunways.isEmpty {
                runwayRows(stats.landingRunways, icon: "airplane.arrival", help: "Landings", departures: false)
            }
            if stats.goArounds > 0 || stats.holdings > 0 {
                Text([stats.goArounds > 0 ? "\(stats.goArounds) go-around\(stats.goArounds == 1 ? "" : "s")" : nil,
                      stats.holdings > 0 ? "\(stats.holdings) holding\(stats.holdings == 1 ? "" : "s")" : nil]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func runwayRows(_ rows: [(runway: String, count: Int)], icon: String, help: String, departures: Bool) -> some View {
        let hidden = (departures ? filter?.hiddenTakeoffRunways : filter?.hiddenLandingRunways) ?? []
        let total = rows.reduce(0) { $0 + $1.count }
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .help(help)
            VStack(spacing: 3) {
                ForEach(rows, id: \.runway) { row in
                    // Clicked: its flights hidden on the map, or shown again.
                    bar(label: row.runway, count: row.count, total: total, color: .accentColor, monospaced: true)
                        .opacity(hidden.contains(row.runway) ? 0.35 : 1)
                        .contentShape(Rectangle())
                        .onTapGesture { toggleRunway(row.runway, departures) }
                        .help(hidden.contains(row.runway) ? "Show these flights on the map" : "Hide these flights on the map")
                }
            }
        }
    }

    /// As Flighty shows it: off-block for the departures, in-block for the
    /// arrivals, against the schedule.
    private var punctuality: some View {
        let counts = arrivals ? stats.arrivalPunctuality : stats.departurePunctuality
        let total = counts.values.reduce(0, +)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                heading("Punctuality")
                Spacer()
                Picker("", selection: $arrivals) {
                    Image(systemName: "airplane.departure").tag(false).help("Departures: off-block")
                    Image(systemName: "airplane.arrival").tag(true).help("Arrivals: in-block")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
            }
            if total == 0 {
                Text("No times known")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(AirportStats.Punctuality.allCases, id: \.self) { kind in
                    bar(label: kind.rawValue, count: counts[kind] ?? 0, total: total, color: Self.color(kind), monospaced: false)
                }
                Text("\(total) flight\(total == 1 ? "" : "s") with times known")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func color(_ kind: AirportStats.Punctuality) -> Color {
        switch kind {
        case .early: Color(red: 0.30, green: 0.62, blue: 0.40)
        case .onTime: Color(red: 0.45, green: 0.82, blue: 0.45)
        case .late15: Color(red: 0.98, green: 0.80, blue: 0.25)
        case .late30: Color(red: 0.96, green: 0.58, blue: 0.20)
        case .late45: Color(red: 0.90, green: 0.30, blue: 0.24)
        case .cancelled: Color.gray
        case .diverted: Color(red: 0.55, green: 0.12, blue: 0.10)
        }
    }

    /// A label, a bar of its share on a track, the count and percentage.
    private func bar(label: String, count: Int, total: Int, color: Color, monospaced: Bool) -> some View {
        let share = total > 0 ? Double(count) / Double(total) : 0
        return HStack(spacing: 8) {
            Text(label)
                .font(monospaced ? .callout.monospaced() : .callout)
                .frame(width: monospaced ? 36 : 76, alignment: .leading)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    if count > 0 {
                        Capsule().fill(color)
                            .frame(width: max(6, geometry.size.width * share))
                    }
                }
            }
            .frame(height: 10)
            Text("\(count)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .trailing)
            Text("\(Int((share * 100).rounded()))%")
                .font(.callout.monospacedDigit())
                .frame(width: 36, alignment: .trailing)
        }
    }

    @ViewBuilder private var connections: some View {
        let plotted = stats.connections.map { item -> AirportConnectionsRose.Destination? in
            guard let origin = stats.airport, let airport = Airports.entry(code: item.code) else { return nil }
            return AirportConnectionsRose.Destination(code: airport.iata ?? item.code, count: item.count,
                                                      origin: origin.position, position: airport.position)
        }
        let destinations = plotted.compactMap { $0 }
        if let origin = stats.airport, !destinations.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                heading("Connections")
                AirportConnectionsRose(origin: origin.iata ?? stats.code, destinations: destinations)
                let unmapped = zip(stats.connections, plotted).compactMap { item, point in
                    point == nil ? (name(item.code), item.count) : nil
                }
                if !unmapped.isEmpty { section("Unmapped", Array(unmapped.prefix(12)), columns: 3) }
            }
        } else {
            section("Connections", stats.connections.prefix(12).map { (name($0.code), $0.count) }, columns: 3)
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private func section(_ title: String, _ items: [(String, Int)], columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            heading(title)
            // Columns of label and count.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: columns),
                      alignment: .leading, spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 6) {
                        Text(item.0).font(.callout.monospaced())
                        Text("\(item.1)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
