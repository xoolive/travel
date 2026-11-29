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

    var id: String { "\(number)@\(Int(departure))" }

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
               f.departureGate, f.arrivalGate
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
    static func ownFlights() -> [OwnFlight] {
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
            guard departure > 0, arrival > departure else { continue }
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
                arrival: arrival,
                times: OwnFlight.Times(
                    offBlockScheduled: time(10), offBlockEstimated: time(11), offBlockActual: time(12),
                    takeOffEstimated: time(13), takeOffActual: time(14),
                    landingEstimated: time(15), landingActual: time(16),
                    inBlockScheduled: time(17), inBlockEstimated: time(18), inBlockActual: time(19)
                ),
                departureGate: text(20), arrivalGate: text(21)
            ))
        }
        return flights.sorted { $0.departure < $1.departure }
    }
}
