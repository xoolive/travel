import Foundation

/// VDL2 ground stations by ICAO address, from datalink's table
/// (`crates/datalink/data/vdl2_stations.json`, from the acars-vdl2
/// community's VDL2_Ground_Stations.txt), read where datalink keeps it:
/// `TRAVEL_VDL2_STATIONS`, else the datalink repository next to this one.
/// Used to place the stations of messages relayed by Airframes.io, which
/// give only their address.
enum GroundStations {
    struct Station: Sendable {
        var name: String
        var fullName: String?
        var position: LatLon
    }

    static var url: URL {
        if let path = ProcessInfo.processInfo.environment["TRAVEL_VDL2_STATIONS"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/code/datalink/crates/datalink/data/vdl2_stations.json")
    }

    static let table: [String: Station] = {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stations = root["stations"] as? [String: [String: Any]]
        else { return [:] }
        var result: [String: Station] = [:]
        for (address, entry) in stations {
            let name = entry["short_name"] as? String
            // Over half the entries have no coordinates, only the ICAO code
            // of the airport the station serves (KIAD, LFQQ): placed there.
            let position: LatLon
            if let latitude = (entry["latitude"] as? NSNumber)?.doubleValue,
               let longitude = (entry["longitude"] as? NSNumber)?.doubleValue {
                position = LatLon(latitude: latitude, longitude: longitude)
            } else if let name, let airport = Airports.position(of: name) {
                position = airport
            } else {
                continue
            }
            result[address.lowercased()] = Station(
                name: name ?? address.uppercased(),
                fullName: entry["full_name"] as? String,
                position: position
            )
        }
        return result
    }()

    static func station(_ address: String?) -> Station? {
        address.flatMap { table[$0.lowercased()] }
    }
}
