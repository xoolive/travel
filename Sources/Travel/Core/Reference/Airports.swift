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
        iataCodes[code.trimmingCharacters(in: .whitespaces).uppercased()]
    }

    /// Elevation (ft) of the airport with this ICAO code, if known.
    static func elevation(of code: String) -> Double? {
        elevations[code.trimmingCharacters(in: .whitespaces).uppercased()]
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

    /// Where the airport with this four-letter ICAO code is, if known.
    static func position(of code: String) -> LatLon? {
        let code = code.trimmingCharacters(in: .whitespaces).uppercased()
        guard code.count == 4, code.allSatisfy({ $0.isLetter }) else { return nil }
        return positions[code]
    }
}
