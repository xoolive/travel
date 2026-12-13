import Foundation

extension History {
    /// A sidebar/CLI search: a subject, optionally followed by an inclusive year range.
    struct Search {
        struct Result {
            var years: [Year]
            /// A single, exact airport code, never a prefix or route.
            var airport: String?
        }

        private enum Subject {
            case all
            case text(String)
            case route(String, String, bothWays: Bool)
            case ais(String)
        }

        private let subject: Subject
        private let period: ClosedRange<Int>?

        init(_ query: String) {
            var text = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if let dated = text.wholeMatch(of: #/(?:(.*?)\s+)?((?:19|20)[0-9]{2})(?:\s*[-–—]\s*((?:19|20)[0-9]{2}))?/#),
               let first = Int(dated.2) {
                let last = dated.3.flatMap { Int($0) } ?? first
                period = min(first, last)...max(first, last)
                text = dated.1.map(String.init) ?? ""
            } else {
                period = nil
            }
            let words = text.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if words.isEmpty {
                subject = .all
            } else if words.first == "AIS" {
                subject = .ais(words.dropFirst().first.map(String.init) ?? "")
            } else if let route = text.wholeMatch(of: #/([A-Z0-9]{1,4})\s*(<->|↔|->|→|>|[-–—\/])\s*([A-Z0-9]{1,4})/#) {
                subject = .route(String(route.1), String(route.3), bothWays: route.2 == "<->" || route.2 == "↔")
            } else if let pair = text.wholeMatch(of: #/([A-Z]{1,4})\s+([A-Z]{1,4})/#) {
                subject = .route(String(pair.1), String(pair.2), bothWays: true)
            } else {
                subject = .text(text)
            }
        }

        /// Retain the active years when a map click replaces the text with an airport code.
        func replacingSubject(with text: String) -> String {
            guard let period else { return text }
            let years = period.lowerBound == period.upperBound ? String(period.lowerBound) : "\(period.lowerBound)-\(period.upperBound)"
            return text.isEmpty ? years : "\(text) \(years)"
        }

        func result(in years: [Year]) -> Result {
            let candidates = years.filter { period?.contains($0.year) ?? true }
            let airport = exactAirport(in: candidates)
            let filtered = candidates.compactMap { year -> Year? in
                let entries = year.entries.filter { matches($0, airport: airport) }
                return entries.isEmpty ? nil : Year(year: year.year, entries: entries)
            }
            return Result(years: filtered, airport: airport)
        }

        private func exactAirport(in years: [Year]) -> String? {
            guard case let .text(code) = subject, (3...4).contains(code.count),
                  code.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
            let airport = AirportStats.key(code)
            // Look at both ends using canonical codes, so IATA and ICAO are interchangeable.
            return years.contains { $0.entries.contains { Self.serves($0, airport: airport) } } ? airport : nil
        }

        private func matches(_ entry: Entry, airport: String?) -> Bool {
            switch subject {
            case .all:
                return true
            case let .ais(text):
                return entry.isAIS && (text.isEmpty || Self.aisNameMatches(entry, text))
            case let .route(from, to, bothWays):
                func follows(_ a: String, _ b: String) -> Bool {
                    Self.airportMatches(entry.origin, a) && Self.airportMatches(entry.destination, b)
                }
                return follows(from, to) || (bothWays && follows(to, from))
            case let .text(text):
                if let airport { return Self.serves(entry, airport: airport) }
                if entry.isAIS { return Self.aisNameMatches(entry, text) }
                if Self.airportMatches(entry.origin, text) || Self.airportMatches(entry.destination, text) { return true }
                // Flight numbers and callsigns also work with the airline and number separated.
                let word = text.filter { !$0.isWhitespace && $0 != "-" }
                let names = [entry.title.uppercased()] + entry.callsigns.map { $0.uppercased() }
                return !word.isEmpty && names.contains { word.allSatisfy(\.isLetter) ? $0.hasPrefix(word) : $0.contains(word) }
            }
        }

        private static func airportMatches(_ endpoint: String?, _ token: String) -> Bool {
            guard let endpoint, (1...4).contains(token.count),
                  token.allSatisfy({ $0.isLetter || $0.isNumber }) else { return false }
            let code = AirportStats.key(endpoint)
            return code.hasPrefix(token) || (3...4).contains(token.count) && AirportStats.key(token) == code
        }

        private static func serves(_ entry: Entry, airport: String) -> Bool {
            entry.origin.map(AirportStats.key) == airport || entry.destination.map(AirportStats.key) == airport
        }

        private static func aisNameMatches(_ entry: Entry, _ text: String) -> Bool {
            func fold(_ value: String) -> String {
                value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            let needle = fold(text)
            return [entry.displayTitle, entry.title].contains { fold($0).contains(needle) }
        }
    }

    static func filter(_ years: [Year], _ query: String) -> [Year] {
        Search(query).result(in: years).years
    }
}
