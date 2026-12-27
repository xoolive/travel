import Foundation

/// Airport positions by ICAO code, from jet1090's `airports.json` (rs1090
/// data, copied into the app bundle).
enum Airports {
    private struct Airport: Decodable {
        let icao: String
        let lat: Double
        let lon: Double
        let alt: Double?
        let iata: String?

        private enum CodingKeys: String, CodingKey { case icao, lat, lon, alt, iata }

        // A few entries give the elevation as text: read it as a number when
        // it is one, rather than failing the whole table.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            icao = try c.decode(String.self, forKey: .icao)
            lat = try c.decode(Double.self, forKey: .lat)
            lon = try c.decode(Double.self, forKey: .lon)
            alt = (try? c.decode(Double.self, forKey: .alt))
                ?? (try? c.decode(String.self, forKey: .alt)).flatMap(Double.init)
            iata = try? c.decode(String.self, forKey: .iata)
        }
    }

    /// Elevation in feet, by ICAO code.
    private static let elevations: [String: Double] = {
        guard let url = Bundle.main.url(forResource: "airports", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let airports = try? JSONDecoder().decode([Airport].self, from: data)
        else { return [:] }
        var result: [String: Double] = [:]
        for airport in airports where airport.icao.count == 4 { result[airport.icao] = airport.alt }
        return result
    }()

    /// IATA codes, by ICAO code.
    private static let iataCodes: [String: String] = {
        guard let url = Bundle.main.url(forResource: "airports", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let airports = try? JSONDecoder().decode([Airport].self, from: data)
        else { return [:] }
        var result: [String: String] = [:]
        for airport in airports where airport.icao.count == 4 {
            if let iata = airport.iata, !iata.isEmpty { result[airport.icao] = iata }
        }
        return result
    }()

    /// The IATA code (TLS for LFBO), if known.
    static func iata(of code: String) -> String? {
        let code = code.trimmingCharacters(in: .whitespaces).uppercased()
        return iataCodes[code] ?? closedByICAO[code]?.iata
    }

    /// Elevation (ft) of the airport with this ICAO code, if known.
    static func elevation(of code: String) -> Double? {
        let code = code.trimmingCharacters(in: .whitespaces).uppercased()
        return elevations[code] ?? closedByICAO[code]?.altitude
    }

    // MARK: Airports replaced under the same code

    /// An airport closed when a new one took its codes: Kai Tak was VHHH/HKG
    /// until Chek Lap Kok opened; it is VHHX since.
    struct Move: Sendable {
        /// The codes the new airport took (ICAO, IATA).
        var codes: [String]
        /// Seconds since 1970: the first moment the new airport was in use.
        var since: Double
        /// The old airport, under its code since closing.
        var old: Entry
    }

    /// Positions and elevations from OurAirports' closed airports
    /// (HK-0099, GR-0098). Flighty knows only the new airports: a 1998 flight
    /// to HKG is stored as Chek Lap Kok.
    static let moves: [Move] = [
        // Kai Tak closed after its last departure in the night of 5 to
        // 6 July 1998; Chek Lap Kok opened that morning (6 July 00:00 HKT).
        Move(codes: ["VHHH", "HKG"], since: 899_654_400,
             old: closed("VHHX", "HKG", "Hong Kong Kai Tak", "Hong Kong", 22.320304, 114.198074, 28)),
        // Hellinikon closed in the night of 27 to 28 March 2001; Spata opened
        // on the 28th (00:00 EEST).
        Move(codes: ["LGAV", "ATH"], since: 985_726_800,
             old: closed("LGAT", "ATH", "Athens Hellinikon", "Greece", 37.891620, 23.730211, 69)),
    ]

    private static func closed(_ icao: String, _ iata: String, _ name: String, _ country: String,
                               _ latitude: Double, _ longitude: Double, _ altitude: Double) -> Entry {
        Entry(icao: icao, iata: iata, name: name, country: country,
              position: LatLon(latitude: latitude, longitude: longitude), altitude: altitude,
              closed: true, folded: fold(name + " " + country))
    }

    private static let closedByICAO: [String: Entry] = Dictionary(moves.map { ($0.old.icao, $0.old) }) { first, _ in first }

    /// The airport a code meant at `time`: the closed one when the code
    /// belonged to it then (VHHX for VHHH on 4 July 1998), else nil.
    static func replaced(code: String, at time: Double) -> Entry? {
        let code = code.trimmingCharacters(in: .whitespaces).uppercased()
        return moves.first { $0.codes.contains(code) && time < $0.since }?.old
    }

    private static let positions: [String: LatLon] = {
        guard let url = Bundle.main.url(forResource: "airports", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let airports = try? JSONDecoder().decode([Airport].self, from: data)
        else { return [:] }
        var result: [String: LatLon] = [:]
        for airport in airports where airport.icao.count == 4 {
            result[airport.icao] = LatLon(latitude: airport.lat, longitude: airport.lon)
        }
        return result
    }()

    /// An airport as the "Go to" search lists it.
    struct Entry: Sendable, Equatable, Identifiable {
        var icao: String
        var iata: String?
        var name: String
        var country: String
        var position: LatLon
        /// Elevation, feet.
        var altitude: Double?
        /// Closed: its codes are the ones it had (LFIO for Montaudran), some
        /// taken since by another airport (EDDM for Riem).
        var closed = false
        /// A heliport (Lausanne CHUV), as the AIXM data say: an H for symbol.
        var heliport = false
        var id: String { closed ? "closed \(icao)" : icao }
        /// The name and country, lowercased and without accents, for matching.
        fileprivate var folded: String
    }

    private struct Listed: Decodable {
        let icao: String
        let iata: String?
        let name: String?
        let country: String?
        let lat: Double
        let lon: Double
        let alt: Double?

        private enum CodingKeys: String, CodingKey { case icao, iata, name, country, lat, lon, alt }

        // The elevation is sometimes text, as in `Airport`.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            icao = try c.decode(String.self, forKey: .icao)
            iata = try c.decodeIfPresent(String.self, forKey: .iata)
            name = try c.decodeIfPresent(String.self, forKey: .name)
            country = try c.decodeIfPresent(String.self, forKey: .country)
            lat = try c.decode(Double.self, forKey: .lat)
            lon = try c.decode(Double.self, forKey: .lon)
            alt = (try? c.decode(Double.self, forKey: .alt))
                ?? (try? c.decode(String.self, forKey: .alt)).flatMap(Double.init)
        }
    }

    /// Every airport of the table, as the map shows them.
    static var all: [Entry] { entries }

    /// Airports of the resolver's providers missing from the table (LFCX),
    /// added once they are read.
    static var added: [Entry] {
        addedLock.lock()
        defer { addedLock.unlock() }
        return addedEntries
    }

    private static let addedLock = NSLock()
    nonisolated(unsafe) private static var addedEntries: [Entry] = []
    nonisolated(unsafe) private static var addedByICAO: [String: Entry] = [:]

    /// Adds the airports of these ICAO codes missing from the table; returns
    /// how many were.
    static func add(_ airports: [(icao: String, iata: String?, name: String?, latitude: Double, longitude: Double, heliport: Bool)]) -> Int {
        var new: [Entry] = []
        var seen = Set<String>()
        for airport in airports {
            let icao = airport.icao.uppercased()
            guard Self.isCode(icao), byICAO[icao] == nil, seen.insert(icao).inserted else { continue }
            let name = airport.name.map(\.titleCased) ?? icao
            new.append(Entry(icao: icao, iata: airport.iata.flatMap { $0.isEmpty ? nil : $0.uppercased() },
                             name: name, country: country(icao: icao),
                             position: LatLon(latitude: airport.latitude, longitude: airport.longitude),
                             altitude: nil, heliport: airport.heliport, folded: fold(name)))
        }
        addedLock.lock()
        addedEntries = new
        addedByICAO = Dictionary(new.map { ($0.icao, $0) }) { first, _ in first }
        addedLock.unlock()
        return new.count
    }

    /// An ICAO code (LFBO), or the identifier given by the AIP to an
    /// aerodrome without one, the heliports mostly (LF0153): two letters of
    /// the country, then letters or digits.
    static func isCode(_ code: String) -> Bool {
        (4...7).contains(code.count) && code.prefix(2).allSatisfy { $0.isASCII && $0.isLetter }
            && code.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// The country of an ICAO code, from the airports of the table sharing
    /// its first two letters (LF: France), or its first letter (K: United
    /// States) when they all agree.
    static func country(icao: String) -> String {
        let two = String(icao.prefix(2)), one = String(icao.prefix(1))
        return countryByPrefix[two] ?? countryByPrefix[one] ?? ""
    }

    private static let countryByPrefix: [String: String] = {
        var counts: [String: [String: Int]] = [:]
        for entry in all where !entry.country.isEmpty {
            counts[String(entry.icao.prefix(2)), default: [:]][entry.country, default: 0] += 1
            counts[String(entry.icao.prefix(1)), default: [:]][entry.country, default: 0] += 1
        }
        var result: [String: String] = [:]
        for (prefix, countries) in counts {
            let total = countries.values.reduce(0, +)
            guard let (country, count) = countries.max(by: { $0.value < $1.value }) else { continue }
            // Two letters: the majority (EG mostly the United Kingdom);
            // one letter: only when nearly all agree (K, Y, Z…).
            if prefix.count == 2 ? count * 2 > total : count * 10 >= total * 9 { result[prefix] = country }
        }
        return result
    }()

    private static func addedEntry(_ code: String) -> Entry? {
        addedLock.lock()
        defer { addedLock.unlock() }
        return addedByICAO[code]
    }

    /// The closed airports with their former codes (`closed-airports.json`,
    /// from OurAirports by `scripts/make-closed-airports.py`).
    static let closedAirports: [Entry] = {
        struct Closed: Decodable {
            let icao: String
            let iata: String?
            let name: String
            let lat: Double
            let lon: Double
            let alt: Double?
            let country: String
        }
        guard let url = Bundle.main.url(forResource: "closed-airports", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let closed = try? JSONDecoder().decode([Closed].self, from: data)
        else { return [] }
        let english = Locale(identifier: "en_GB")
        return closed.map { airport in
            let country = english.localizedString(forRegionCode: airport.country) ?? airport.country
            return Entry(icao: airport.icao, iata: airport.iata, name: airport.name, country: country,
                         position: LatLon(latitude: airport.lat, longitude: airport.lon), altitude: airport.alt,
                         closed: true, folded: fold(airport.name + " " + country))
        }
    }()

    private static let entries: [Entry] = {
        guard let url = Bundle.main.url(forResource: "airports", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let listed = try? JSONDecoder().decode([FailableListed].self, from: data)
        else { return [] }
        return listed.compactMap(\.value).filter { $0.icao.count == 4 }.map { airport in
            let name = airport.name ?? airport.icao
            let country = airport.country ?? ""
            return Entry(icao: airport.icao.uppercased(), iata: airport.iata.flatMap { $0.isEmpty ? nil : $0.uppercased() },
                         name: name, country: country,
                         position: LatLon(latitude: airport.lat, longitude: airport.lon),
                         altitude: airport.alt,
                         folded: fold(name + " " + country))
        }
    }()

    private static let byICAO: [String: Entry] = Dictionary(entries.map { ($0.icao, $0) }) { first, _ in first }
    private static let byIATA: [String: Entry] = Dictionary(entries.compactMap { entry in entry.iata.map { ($0, entry) } }) { first, _ in first }

    /// The airport of an ICAO code, else of an IATA code (Flighty gives the
    /// IATA code of airports without an ICAO one in its data, MLH for LFSB).
    /// Closed airports (VHHX) by their own ICAO code only: HKG is the new one.
    static func entry(code: String) -> Entry? {
        let code = code.uppercased()
        return byICAO[code] ?? closedByICAO[code] ?? byIATA[code] ?? addedEntry(code)
    }

    /// The closest airport to a position, if any is that close (metres).
    static func nearest(_ position: LatLon, within distance: Double) -> Entry? {
        let degrees = distance / 111_000 / max(0.1, cos(position.latitude * .pi / 180))
        return entries
            .filter { abs($0.position.latitude - position.latitude) < degrees && abs($0.position.longitude - position.longitude) < degrees }
            .map { ($0, Geo.distance($0.position, position)) }
            .filter { $0.1 < distance }
            .min { $0.1 < $1.1 }?.0
    }

    private struct FailableListed: Decodable {
        let value: Listed?
        init(from decoder: Decoder) throws { value = try? Listed(from: decoder) }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }

    /// Airports matching what is typed, best first: the ICAO code, then the
    /// IATA code, then the start of a word of the name (or country), then
    /// anywhere in it. "lfbo", "tls", "toulouse", "blagnac" all find LFBO.
    static func search(_ query: String, limit: Int = 8) -> [Entry] {
        let text = fold(query.trimmingCharacters(in: .whitespaces))
        guard !text.isEmpty else { return [] }
        let code = text.uppercased()
        let words = text.split(separator: " ").map(String.init)
        var scored: [(Int, Entry)] = []
        // the table, and the airports of the AIRAC data added to it
        for entry in entries + added {
            var score: Int?
            if entry.icao == code { score = 0 }
            else if entry.iata == code { score = 1 }
            else if entry.icao.hasPrefix(code) { score = 2 }
            else if entry.iata?.hasPrefix(code) == true { score = 3 }
            else {
                // Every typed word starts a word of the name, or else appears in it.
                let nameWords = entry.folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                if entry.folded.hasPrefix(text) { score = 4 }
                else if words.allSatisfy({ word in nameWords.contains { $0.hasPrefix(word) } }) { score = 5 }
                else if words.allSatisfy({ entry.folded.contains($0) }) { score = 6 }
            }
            // Airports with an IATA code (airline service) before airfields.
            if let score { scored.append((2 * score + (entry.iata == nil ? 1 : 0), entry)) }
        }
        return scored
            .sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1.icao < $1.1.icao }
            .prefix(limit).map(\.1)
    }

    /// Where the airport with this four-letter ICAO code is, if known.
    static func position(of code: String) -> LatLon? {
        let code = code.trimmingCharacters(in: .whitespaces).uppercased()
        guard code.count == 4, code.allSatisfy({ $0.isLetter }) else { return nil }
        return positions[code] ?? closedByICAO[code]?.position
    }
}
