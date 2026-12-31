import Foundation
import SQLite3

/// One of the user's own flights, as the Flighty app knows it.
struct OwnFlight: Sendable, Equatable {
    /// Airline IATA code and number, such as AF7403.
    var number: String
    var origin: String
    var destination: String
    var destinationPosition: LatLon
    var tail: String?
    /// Airline ICAO code and number (AFR162), often but not always the ADS-B callsign.
    var callsign: String?
    var aircraftType: String?
    /// Best known departure and arrival times (actual, else estimated, else scheduled).
    var departure: Double
    var arrival: Double
    /// Flighty's times one by one, seconds since 1970; nil when unknown.
    var times = Times()
    /// Gates as Flighty gives them: often the stand.
    var departureGate: String?
    var arrivalGate: String?
    var originPosition: LatLon?
    /// The departure airport's time zone: Flighty's dates are local there
    /// (a flight entered by hand without times is at local midnight).
    var originTimeZone: TimeZone?
    var isCancelled = false
    /// Flighty's own identifier of the flight (a UUID), when read from it.
    var flightyID: String?

    /// Entered by hand with a date only: Flighty stores local midnight at the
    /// departure airport, and no other time.
    var isDateOnly: Bool {
        let t = times
        guard let scheduled = t.offBlockScheduled, let zone = originTimeZone,
              [t.offBlockEstimated, t.offBlockActual, t.takeOffEstimated, t.takeOffActual, t.landingEstimated,
               t.landingActual, t.inBlockScheduled, t.inBlockEstimated, t.inBlockActual].allSatisfy({ $0 == nil })
        else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let date = Date(timeIntervalSince1970: scheduled)
        return calendar.startOfDay(for: date) == date
    }

    /// Gate times, best known: what timetables and B2B's EOBT refer to.
    var offBlock: Double { times.offBlockActual ?? times.offBlockEstimated ?? times.offBlockScheduled ?? departure }
    var inBlock: Double { times.inBlockActual ?? times.inBlockEstimated ?? times.inBlockScheduled ?? arrival }

    struct Times: Sendable, Equatable {
        var offBlockScheduled: Double?
        var offBlockEstimated: Double?
        var offBlockActual: Double?
        var takeOffEstimated: Double?
        var takeOffActual: Double?
        var landingEstimated: Double?
        var landingActual: Double?
        var inBlockScheduled: Double?
        var inBlockEstimated: Double?
        var inBlockActual: Double?
    }

    /// The number and departure. Flights without a number take Flighty's
    /// identifier: two legs entered by hand on the same day, in the same time
    /// zone, have the same local midnight (NCE–FRA and FRA–PEK on 26 June
    /// 1998), the same route at times too (NCE–ORY twice on 1 June 1996).
    var id: String {
        guard number.isEmpty else { return "\(number)@\(Int(departure))" }
        return flightyID ?? "\(origin)-\(destination)@\(Int(departure))"
    }

    /// Whether `t` falls during the flight, with half an hour either side.
    func covers(_ t: Double) -> Bool {
        t >= departure - 1800 && t <= arrival + 1800
    }
}

/// Reads the user's own flights from the Flighty app's local database,
/// read-only. The database is private to Flighty and may change with its
/// updates; only the main account's own flights are read, nothing else.
enum Flighty {
    static let database = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Containers/com.flightyapp.flighty/Data/Documents/MainFlightyDatabase.db")

    private static let query = """
        SELECT coalesce(l.iata, l.icao, '') || f.number, l.icao,
               coalesce(a.icao, a.iata, ''), coalesce(b.icao, b.iata, ''), b.latitude, b.longitude,
               f.equipmentTailNumber, f.equipmentIcao,
               coalesce(f.departureScheduleRunwayActual, f.departureScheduleGateActual,
                        f.departureScheduleRunwayEstimated, f.departureScheduleGateEstimated,
                        f.departureScheduleGateOriginal, f.lastKnownDepartureDate),
               coalesce(f.arrivalScheduleRunwayActual, f.arrivalScheduleGateActual,
                        f.arrivalScheduleRunwayEstimated, f.arrivalScheduleGateEstimated,
                        f.arrivalScheduleGateOriginal, f.lastKnownArrivalDate),
               f.departureScheduleGateOriginal, f.departureScheduleGateEstimated, f.departureScheduleGateActual,
               f.departureScheduleRunwayEstimated, f.departureScheduleRunwayActual,
               f.arrivalScheduleRunwayEstimated, f.arrivalScheduleRunwayActual,
               f.arrivalScheduleGateOriginal, f.arrivalScheduleGateEstimated, f.arrivalScheduleGateActual,
               f.departureGate, f.arrivalGate, a.latitude, a.longitude, a.timeZoneIdentifier, coalesce(f.isCancelled, 0), f.id
        FROM Flight f
        JOIN UserFlight u ON u.flightId = f.id AND u.isMyFlight = 1 AND u.deleted IS NULL
        JOIN User me ON me.remoteId = u.userId
        JOIN Account account ON account.id = me.accountId AND account.rawKind = 'main'
        JOIN Airport a ON a.id = f.departureAirportId
        JOIN Airport b ON b.id = f.scheduledArrivalAirportId
        LEFT JOIN Airline l ON l.id = f.airlineId
        GROUP BY f.id
        """

    /// The user's own flights; empty when Flighty is absent or unreadable.
    /// Flights entered by hand in Flighty (past trips mostly): same columns,
    /// without estimates.
    private static let manualQuery = """
        SELECT coalesce(l.iata, l.icao, '') || replace(f.number, char(160), ''), l.icao,
               coalesce(a.icao, a.iata, ''), coalesce(b.icao, b.iata, ''), b.latitude, b.longitude,
               f.equipmentTailNumber, f.equipmentIcao,
               coalesce(f.departureScheduleRunwayActual, f.departureScheduleGateActual,
                        f.departureScheduleGateOriginal, f.lastKnownDepartureDate),
               coalesce(f.arrivalScheduleRunwayActual, f.arrivalScheduleGateActual,
                        f.arrivalScheduleGateOriginal, f.lastKnownArrivalDate),
               f.departureScheduleGateOriginal, NULL, f.departureScheduleGateActual,
               NULL, f.departureScheduleRunwayActual,
               NULL, f.arrivalScheduleRunwayActual,
               f.arrivalScheduleGateOriginal, NULL, f.arrivalScheduleGateActual,
               f.departureGate, f.arrivalGate, a.latitude, a.longitude, a.timeZoneIdentifier, coalesce(f.isCancelled, 0), f.id
        FROM ManualFlight f
        JOIN UserManualFlight u ON u.flightId = f.id AND u.isMyFlight = 1 AND u.deleted IS NULL
        JOIN User me ON me.remoteId = u.userId
        JOIN Account account ON account.id = me.accountId AND account.rawKind = 'main'
        JOIN Airport a ON a.id = f.departureAirportId
        JOIN Airport b ON b.id = f.scheduledArrivalAirportId
        LEFT JOIN Airline l ON l.id = f.airlineId
        GROUP BY f.id
        """

    /// Flighty is on this Mac (its database is there).
    static let isInstalled = FileManager.default.fileExists(atPath: database.path)

    /// Own flights tracked by Flighty, and with `manual` those entered by hand.
    static func ownFlights(manual: Bool = false) -> [OwnFlight] {
        (read(query) + (manual ? read(manualQuery) : [])).sorted { $0.departure < $1.departure }
    }

    /// An airport's city, as Flighty names it ("Osaka" for KIX), and
    /// whether the city has other main airports (then its IATA code tells
    /// which: Paris CDG, Paris ORY).
    struct City: Sendable {
        var city: String
        var iata: String?
        var isAmbiguous: Bool
        var timeZone: TimeZone?
    }

    /// Flighty's airport reference (not the user's data), by ICAO and IATA
    /// code; empty without Flighty.
    static let cities: [String: City] = {
        var url = URLComponents(url: database, resolvingAgainstBaseURL: false)!
        url.scheme = "file"
        url.queryItems = [URLQueryItem(name: "mode", value: "ro"), URLQueryItem(name: "immutable", value: "1")]
        var connection: OpaquePointer?
        guard FileManager.default.isReadableFile(atPath: database.path),
              sqlite3_open_v2(url.string, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
        else {
            sqlite3_close(connection)
            return [:]
        }
        defer { sqlite3_close(connection) }
        var statement: OpaquePointer?
        let query = """
            SELECT icao, iata, city, coalesce(countryCode, ''), coalesce(relevance, 0), timeZoneIdentifier FROM Airport
            WHERE deleted IS NULL AND city IS NOT NULL AND city != ''
            """
        guard sqlite3_prepare_v2(connection, query, -1, &statement, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(statement) }
        func text(_ column: Int32) -> String? {
            guard let bytes = sqlite3_column_text(statement, column) else { return nil }
            let value = String(cString: bytes).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        // Main airports: what Flighty ranks among the most relevant.
        let main = 29_000.0
        var rows: [(icao: String?, iata: String?, city: String, country: String, main: Bool, zone: String?)] = []
        var mains: [String: Int] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let city = text(2) else { continue }
            let row = (icao: text(0), iata: text(1), city: city, country: text(3) ?? "", main: sqlite3_column_double(statement, 4) >= main, zone: text(5))
            rows.append(row)
            if row.main && row.iata != nil { mains["\(row.city)|\(row.country)", default: 0] += 1 }
        }
        var result: [String: City] = [:]
        for row in rows {
            let city = City(city: row.city, iata: row.iata, isAmbiguous: (mains["\(row.city)|\(row.country)"] ?? 0) > 1,
                            timeZone: row.zone.flatMap(TimeZone.init(identifier:)))
            if let icao = row.icao, result[icao] == nil { result[icao] = city }
            if let iata = row.iata, result[iata] == nil { result[iata] = city }
        }
        return result
    }()

    /// Flighty's city of a code; for an airport closed since (VHHX), that of
    /// the airport which took its codes, under the old airport's name.
    static func city(_ code: String) -> City? {
        let code = code.uppercased()
        if let city = cities[code] { return city }
        guard let move = Airports.moves.first(where: { $0.old.icao == code }),
              var city = move.codes.lazy.compactMap({ cities[$0] }).first
        else { return nil }
        city.city = move.old.name
        city.isAmbiguous = false
        return city
    }

    /// "Paris CDG", "Toulouse": the city, with the IATA code when the city
    /// has several main airports; the code itself when Flighty does not know it.
    static func place(_ code: String) -> String {
        guard let city = city(code) else { return code }
        guard city.isAmbiguous, let iata = city.iata else { return city.city }
        return "\(city.city) \(iata)"
    }

    private static func read(_ query: String) -> [OwnFlight] {
        // immutable=1: never take a lock or write, even while Flighty runs.
        var url = URLComponents(url: database, resolvingAgainstBaseURL: false)!
        url.scheme = "file"
        url.queryItems = [URLQueryItem(name: "mode", value: "ro"), URLQueryItem(name: "immutable", value: "1")]
        var connection: OpaquePointer?
        guard FileManager.default.isReadableFile(atPath: database.path),
              sqlite3_open_v2(url.string, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
        else {
            sqlite3_close(connection)
            return []
        }
        defer { sqlite3_close(connection) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, query, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        func text(_ column: Int32) -> String? {
            guard let bytes = sqlite3_column_text(statement, column) else { return nil }
            let value = String(cString: bytes).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        func time(_ column: Int32) -> Double? {
            guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
            let value = sqlite3_column_double(statement, column)
            return value > 0 ? value : nil
        }
        var flights: [OwnFlight] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let departure = sqlite3_column_double(statement, 8)
            let arrival = sqlite3_column_double(statement, 9)
            guard departure > 0 else { continue }
            flights.append(OwnFlight(
                number: text(0) ?? "",
                origin: text(2) ?? "",
                destination: text(3) ?? "",
                destinationPosition: LatLon(latitude: sqlite3_column_double(statement, 4),
                                            longitude: sqlite3_column_double(statement, 5)),
                tail: text(6),
                callsign: text(1).flatMap { icao in text(0).map { icao + $0.drop { !$0.isNumber } } },
                aircraftType: text(7),
                departure: departure,
                arrival: max(arrival, departure),
                times: OwnFlight.Times(
                    offBlockScheduled: time(10), offBlockEstimated: time(11), offBlockActual: time(12),
                    takeOffEstimated: time(13), takeOffActual: time(14),
                    landingEstimated: time(15), landingActual: time(16),
                    inBlockScheduled: time(17), inBlockEstimated: time(18), inBlockActual: time(19)
                ),
                departureGate: text(20), arrivalGate: text(21),
                originPosition: LatLon(latitude: sqlite3_column_double(statement, 22),
                                       longitude: sqlite3_column_double(statement, 23)),
                originTimeZone: text(24).flatMap(TimeZone.init(identifier:)),
                isCancelled: sqlite3_column_int(statement, 25) != 0,
                flightyID: text(26)
            ).movedAirports())
        }
        return flights
    }
}

extension OwnFlight {
    /// The airports as they were on the day: Flighty stores a flight to HKG
    /// of 4 July 1998 at Chek Lap Kok, which opened on the 6th; it becomes
    /// Kai Tak (VHHX).
    func movedAirports() -> OwnFlight {
        var flight = self
        if let old = Airports.replaced(code: origin, at: departure) {
            flight.origin = old.icao
            flight.originPosition = old.position
        }
        if let old = Airports.replaced(code: destination, at: arrival) {
            flight.destination = old.icao
            flight.destinationPosition = old.position
        }
        return flight
    }
}
