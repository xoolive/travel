import Foundation

/// Downloads the trajectory of a flight no antenna recorded, from
/// Flightradar24 (`fr24_track.py`, in the fr24 project, with its saved
/// login: a point every 30 s or so, what FR24 keeps) or from the OpenSky
/// Network (`opensky_track.py`, in the pyopensky project, with its saved
/// Trino login: every ADS-B message OpenSky received, decoded with rs1090 as
/// a recording). The scripts are in the app's resources; each writes a file
/// Travel reads and prints its path.
enum TrackFetch {
    enum Source: String, Sendable {
        case flightradar24 = "Flightradar24"
        case opensky = "OpenSky"
    }

    enum Outcome: Sendable, Equatable {
        /// `count`: points (FR24) or messages (OpenSky); `last`: the time of
        /// the last one.
        case fetched(URL, count: Int, last: Double?)
        /// Unknown, or nothing yet.
        case notFound(String)
        case failed(String)
    }

    /// What is asked: from a flight plan, and the user's flight when it
    /// is one (Flighty gives the IATA flight number and block times).
    struct Request: Sendable {
        /// IATA flight number (KL1448), for FR24's flight list.
        var number: String?
        var registration: String?
        var icao24: String?
        var origin: String
        var destination: String
        /// Scheduled departure, UTC.
        var scheduled: Double
        /// The messages wanted, UTC: off-block to in-block, with a margin.
        var start: Double
        var stop: Double
        /// Near the origin, for surface positions.
        var reference: LatLon?
    }

    private static func project(_ variable: String, _ name: String) -> URL {
        if let path = ProcessInfo.processInfo.environment[variable] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/code/\(name)")
    }

    private static let utc: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd HH:mm"
        return format
    }()

    static func fetch(_ request: Request, from source: Source) async -> Outcome {
        switch source {
        case .flightradar24:
            guard request.number != nil || request.registration != nil else {
                return .failed("no flight number nor registration")
            }
            var arguments = [utc.string(from: Date(timeIntervalSince1970: request.scheduled)),
                             "--origin", request.origin, "--destination", request.destination]
            if let number = request.number { arguments += ["--number", number] }
            if let registration = request.registration { arguments += ["--reg", registration] }
            return await run("fr24_track", in: project("TRAVEL_FR24", "fr24"), arguments)
        case .opensky:
            guard let icao24 = request.icao24 else { return .failed("no ICAO 24-bit address") }
            var arguments = [icao24, String(Int(request.start)), String(Int(request.stop)),
                             "--origin", request.origin, "--destination", request.destination]
            if let number = request.number { arguments += ["--number", number] }
            return await run("opensky_track", in: project("TRAVEL_PYOPENSKY", "pyopensky"), arguments, extra: "rs1090")
        }
    }

    private static func run(_ script: String, in project: URL, _ arguments: [String], extra: String? = nil) async -> Outcome {
        guard let uv = B2BFetch.uv else { return .failed("uv not found") }
        guard let path = Bundle.main.url(forResource: script, withExtension: "py") else {
            return .failed("\(script).py missing from the app")
        }
        var environment = B2BFetch.environment
        // Where fr24 and pyopensky keep their logins: the shell's
        // XDG_CONFIG_HOME, which an app started from the Finder does not get.
        if environment["XDG_CONFIG_HOME"] == nil {
            environment["XDG_CONFIG_HOME"] = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config").path
        }
        do {
            let uvArguments = ["run", "-q", "--project", project.path] + (extra.map { ["--extra", $0] } ?? [])
            let output = try await CommandRunner.run(
                uv, arguments: uvArguments + [path.path] + arguments,
                directory: project, environment: environment, timeout: .seconds(600))
            switch output.status {
            case 0:
                let json = (try? JSONSerialization.jsonObject(with: output.stdout)) as? [String: Any]
                guard let file = json?["flight"] as? String else { return .failed("unexpected output") }
                let count = json?["points"] as? Int ?? json?["messages"] as? Int ?? 0
                return .fetched(URL(fileURLWithPath: file), count: count, last: json?["last"] as? Double)
            case 3: return .notFound(output.lastErrorLine)
            default:
                let message = output.lastErrorLine
                return .failed(message.contains("429") ? "rate limit, try again in a few minutes" : message)
            }
        } catch {
            return .failed(error is CancellationError ? "Command cancelled" : error.localizedDescription)
        }
    }
}
