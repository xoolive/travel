import Foundation

extension History {
    /// User labels keyed by the trip's stable history ID. Source files are never renamed.
    struct AISNames: Sendable {
        private static let key = "historyAISNames"
        private var labels: [String: String]

        init(labels: [String: String] = [:]) { self.labels = labels }

        static func load(from defaults: UserDefaults = .standard) -> Self {
            Self(labels: defaults.dictionary(forKey: key) as? [String: String] ?? [:])
        }

        func save(to defaults: UserDefaults) { defaults.set(labels, forKey: Self.key) }

        mutating func rename(_ entry: Entry, to name: String) {
            guard entry.isAIS else { return }
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            labels[entry.id] = name.isEmpty || name == entry.title ? nil : name
        }

        func applying(to entry: Entry) -> Entry {
            guard entry.isAIS else { return entry }
            var entry = entry
            entry.customTitle = labels[entry.id]
            return entry
        }

        func applying(to years: [Year]) -> [Year] {
            years.map { year in Year(year: year.year, entries: year.entries.map { applying(to: $0) }) }
        }
    }
}
