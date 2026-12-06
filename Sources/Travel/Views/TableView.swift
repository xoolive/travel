import SwiftUI

/// The table's tabs: aircraft heard here, aircraft with datalink messages
/// (received or relayed by Airframes.io), aircraft interrogated on 1030 MHz,
/// ships.
enum TableTab: Hashable { case aircraft, datalink, uplink, ships }

private typealias Column = TableColumn<Entity, KeyPathComparator<Entity>, Text, Text>

private let clockFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "HH:mm:ss"
    return formatter
}()

/// Sortable state table, with the columns of the jet1090 terminal interface.
struct EntityTable: View {
    /// Rows shown without scrolling.
    private static let visibleRows = 20
    private static let rowHeight: CGFloat = 24
    /// Filter bar plus column headers.
    private static let chrome: CGFloat = 76

    @Bindable var state: AppState
    /// The table never grows beyond this.
    var maxHeight: CGFloat = .infinity

    /// Busiest targets first.
    @State private var order = [KeyPathComparator(\Entity.count, order: .reverse)]
    @State private var search = ""

    private var rows: [Entity] {
        state.panelEntities
            .filter { entity in
                switch state.tableTab {
                // Aircraft only interrogated, never heard: the uplink tab.
                case .aircraft: entity.kind == .aircraft && !entity.relayedOnly && !entity.interrogatedOnly
                // The user's own flight always, even before its first message.
                case .datalink: entity.kind == .aircraft && !entity.interrogatedOnly && (entity.datalinkCount > 0 || entity.id == state.mineID)
                // Every address interrogated, heard or not.
                case .uplink: entity.kind == .aircraft && entity.uplinkCount > 0
                case .ships: entity.kind == .ship
                }
            }
            .filter {
                search.isEmpty
                    || $0.nameKey.localizedCaseInsensitiveContains(search)
                    || $0.id.localizedCaseInsensitiveContains(search)
            }
            .sorted(using: order)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Kind", selection: $state.tableTab) {
                    Text("Aircraft").tag(TableTab.aircraft)
                    Text("Datalink").tag(TableTab.datalink)
                    Text("Uplink").tag(TableTab.uplink)
                    Text("Ships").tag(TableTab.ships)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Text("\(rows.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                TextField("Filter", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
            }
            .padding(8)

            switch state.tableTab {
            case .aircraft:
                Table(rows, selection: $state.selectedID, sortOrder: $order) {
                    aircraftIdentity
                    aircraftMotion
                    activity
                }
            case .datalink:
                Table(rows, selection: $state.selectedID, sortOrder: $order) {
                    datalinkColumns
                    datalinkMessages
                }
            case .uplink:
                Table(rows, selection: $state.selectedID, sortOrder: $order) {
                    datalinkColumns
                    uplinkColumns
                }
            case .ships:
                Table(rows, selection: $state.selectedID, sortOrder: $order) {
                    shipColumns
                    activity
                }
            }
        }
        .font(.callout.monospacedDigit())
        .scrollContentBackground(.hidden)
        // Always the same size, whatever the number of rows.
        .frame(height: min(maxHeight, Self.chrome + CGFloat(Self.visibleRows) * Self.rowHeight))
        .onChange(of: state.dataset?.id, initial: true) {
            guard let dataset = state.dataset, !dataset.isLive else { return }
            // What the recording has: heard aircraft first, then datalink,
            // interrogations, ships.
            state.tableTab = dataset.hasReceivedAircraft ? .aircraft
                : dataset.hasDatalink ? .datalink
                : dataset.hasUplinks ? .uplink
                : dataset.count(of: .ship) > 0 ? .ships : .aircraft
        }
    }

    private func number(_ title: String, _ channel: Channel, _ format: String = "%.0f") -> Column {
        TableColumn(title, value: \Entity[sort: channel]) { entity in
            Text(entity[channel].map { String(format: format, $0) } ?? "")
        }
        .width(min: 40, ideal: 58)
    }

    @TableColumnBuilder<Entity, KeyPathComparator<Entity>>
    private var aircraftIdentity: some TableColumnContent<Entity, KeyPathComparator<Entity>> {
        TableColumn("icao24", value: \Entity.id) { entity in
            Text(entity.id)
                .foregroundStyle(entity.interrogatedOnly ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        }
            .width(min: 40, ideal: 64)
        TableColumn("", value: \Entity.flagKey) { Text($0.info.flag ?? "") }
            .width(22)
        TableColumn("tail", value: \Entity.registrationKey) { Text($0.registrationKey) }
            .width(min: 40, ideal: 70)
        TableColumn("callsign", value: \Entity.nameKey) { entity in
            Text(entity.interrogatedOnly ? "(interrogated)" : entity.nameKey)
                .foregroundStyle(entity.interrogatedOnly ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        }
        TableColumn("type", value: \Entity.typecodeKey) { Text($0.typecodeKey) }
            .width(min: 40, ideal: 48)
        TableColumn("sqwk", value: \Entity.squawkKey) { Text($0.squawkKey) }
            .width(min: 40, ideal: 48)
        TableColumn("lat", value: \Entity.latitudeKey) { Text($0.latitude.map { String(format: "%.3f", $0) } ?? "") }
            .width(min: 40, ideal: 70)
        TableColumn("lon", value: \Entity.longitudeKey) { Text($0.longitude.map { String(format: "%.3f", $0) } ?? "") }
            .width(min: 40, ideal: 70)
        number("alt", .altitude)
        number("sel", .selectedAltitude)
    }

    @TableColumnBuilder<Entity, KeyPathComparator<Entity>>
    private var aircraftMotion: some TableColumnContent<Entity, KeyPathComparator<Entity>> {
        number("gs", .groundspeed)
        number("tas", .tas)
        number("ias", .ias)
        number("mach", .mach, "%.2f")
        number("vrate", .verticalRate)
        number("trk", .track)
        number("hdg", .heading)
        number("roll", .roll, "%.1f")
        number("nac", .nacp)
    }

    @TableColumnBuilder<Entity, KeyPathComparator<Entity>>
    private var datalinkColumns: some TableColumnContent<Entity, KeyPathComparator<Entity>> {
        TableColumn("icao24", value: \Entity.id) { entity in
            Text(entity.id == state.mineID ? "\(entity.id) ★" : entity.id)
        }
        .width(min: 40, ideal: 72)
        TableColumn("", value: \Entity.flagKey) { Text($0.info.flag ?? "") }
            .width(22)
        TableColumn("tail", value: \Entity.registrationKey) { Text($0.registrationKey) }
            .width(min: 40, ideal: 70)
        TableColumn("callsign", value: \Entity.nameKey) { Text($0.nameKey) }
            .width(min: 40, ideal: 70)
        TableColumn("type", value: \Entity.typecodeKey) { Text($0.typecodeKey) }
            .width(min: 40, ideal: 48)
    }

    @TableColumnBuilder<Entity, KeyPathComparator<Entity>>
    private var datalinkMessages: some TableColumnContent<Entity, KeyPathComparator<Entity>> {
        TableColumn("source", value: \Entity.datalinkSourceKey) { Text($0.datalinkSourceKey) }
            .width(min: 40, ideal: 80)
        TableColumn("msgs", value: \Entity.datalinkCount) { Text("\($0.datalinkCount)") }
            .width(min: 40, ideal: 48)
        TableColumn("dir", value: \Entity.datalinkDirectionKey) { Text($0.datalinkDirectionKey) }
            .width(min: 30, ideal: 36)
        TableColumn("last message", value: \Entity.datalinkSummaryKey) { Text($0.datalinkSummaryKey) }
            .width(min: 120, ideal: 260)
        TableColumn("ago", value: \Entity.datalinkTimeKey) { entity in
            Text(entity.lastDatalink.map { "\(Int(max(0, state.panelTime - $0.t)))s" } ?? "")
        }
        .width(min: 40, ideal: 56)
        TableColumn("lat", value: \Entity.latitudeKey) { Text($0.latitude.map { String(format: "%.2f", $0) } ?? "") }
            .width(min: 40, ideal: 60)
        TableColumn("lon", value: \Entity.longitudeKey) { Text($0.longitude.map { String(format: "%.2f", $0) } ?? "") }
            .width(min: 40, ideal: 66)
    }

    /// An address seen only in interrogations (no reply heard) may be wrong:
    /// the uplink's address parity is no checksum.
    @TableColumnBuilder<Entity, KeyPathComparator<Entity>>
    private var uplinkColumns: some TableColumnContent<Entity, KeyPathComparator<Entity>> {
        TableColumn("heard", value: \Entity.heardKey) { Text($0.interrogatedOnly ? "" : "✓") }
            .width(min: 30, ideal: 40)
        TableColumn("uplinks", value: \Entity.uplinkCount) { Text("\($0.uplinkCount)") }
            .width(min: 40, ideal: 56)
        TableColumn("last interrogation", value: \Entity.uplinkSummaryKey) { Text($0.uplinkSummaryKey) }
            .width(min: 120, ideal: 200)
        TableColumn("ago", value: \Entity.uplinkTimeKey) { entity in
            Text(entity.lastUplink.map { "\(Int(max(0, state.panelTime - $0.t)))s" } ?? "")
        }
        .width(min: 40, ideal: 56)
        TableColumn("lat", value: \Entity.latitudeKey) { Text($0.latitude.map { String(format: "%.2f", $0) } ?? "") }
            .width(min: 40, ideal: 60)
        TableColumn("lon", value: \Entity.longitudeKey) { Text($0.longitude.map { String(format: "%.2f", $0) } ?? "") }
            .width(min: 40, ideal: 66)
    }

    @TableColumnBuilder<Entity, KeyPathComparator<Entity>>
    private var shipColumns: some TableColumnContent<Entity, KeyPathComparator<Entity>> {
        TableColumn("mmsi", value: \Entity.id) { Text($0.id) }
            .width(min: 40, ideal: 84)
        TableColumn("name", value: \Entity.nameKey) { Text($0.nameKey) }
        TableColumn("flag", value: \Entity.flagKey) { Text([$0.info.flag, $0.info.country].compactMap { $0 }.joined(separator: " ")) }
        TableColumn("type", value: \Entity.shipTypeKey) { Text($0.shipTypeKey) }
        TableColumn("status", value: \Entity.statusKey) { Text($0.statusKey) }
        TableColumn("lat", value: \Entity.latitudeKey) { Text($0.latitude.map { String(format: "%.4f", $0) } ?? "") }
            .width(min: 40, ideal: 70)
        TableColumn("lon", value: \Entity.longitudeKey) { Text($0.longitude.map { String(format: "%.4f", $0) } ?? "") }
            .width(min: 40, ideal: 70)
        number("speed", .groundspeed, "%.1f")
        number("course", .track)
        number("hdg", .heading)
    }

    @TableColumnBuilder<Entity, KeyPathComparator<Entity>>
    private var activity: some TableColumnContent<Entity, KeyPathComparator<Entity>> {
        TableColumn("dest", value: \Entity.destinationKey) { Text($0.destinationKey) }
        TableColumn("count", value: \Entity.count) { Text("\($0.count)") }
            .width(min: 40, ideal: 56)
        TableColumn("last", value: \Entity.lastSeen) { entity in
            Text("\(Int(max(0, state.panelTime - entity.lastSeen)))s")
        }
        TableColumn("first", value: \Entity.firstSeen) { entity in
            Text(clockFormatter.string(from: Date(timeIntervalSince1970: entity.firstSeen)))
        }
    }
}
