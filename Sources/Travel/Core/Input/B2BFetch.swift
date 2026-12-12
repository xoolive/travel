import Foundation

/// Fetches the filed flight plan of one of the user's flights from the
/// EUROCONTROL B2B data collected in ATM Lab's database, by running
/// `atmlab b2b fetch` (the atmlab repository, with uv). atmlab checks first
/// that the AIRAC collection is fully indexed and refuses to query
/// otherwise; it writes the `.flight.json` file (and the raw archive) into
/// `directory(for:)` and prints where.
enum B2BFetch {
    enum Outcome: Sendable, Equatable {
        /// `cached`: the database could not be reached, atmlab returned the
        /// file saved earlier.
        case fetched(URL, cached: Bool)
        /// The AIRAC collection lacks an index or one is building: run
        /// `atmlab b2b reindex DATE`.
        case indexesNotReady(String)
        case notFound
        case failed(String)
    }

    /// `TRAVEL_ATMLAB`, else `~/Documents/code/atmlab`.
    static var project: URL {
        if let path = ProcessInfo.processInfo.environment["TRAVEL_ATMLAB"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/code/atmlab")
    }

    /// Where the files go: `TRAVEL_B2B_DIR`, else the data folder's
    /// `b2b/<year>/` (the year of departure, UTC), where the History finds
    /// them; created when missing.
    static func directory(for flight: OwnFlight) -> URL {
        directory(year: Calendar.utc.component(.year, from: Date(timeIntervalSince1970: flight.departure)))
    }

    static func directory(year: Int) -> URL {
        let url = ProcessInfo.processInfo.environment["TRAVEL_B2B_DIR"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? History.folder.appendingPathComponent("b2b/\(year)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// uv, looked up where it is usually installed: an app started from the
    /// Finder does not get the shell's PATH.
    static var uv: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/uv" }
            + ["\(home)/.local/bin/uv", "\(home)/.cargo/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv"]
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    private static let eobtFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    /// The app's environment, plus the usual tool folders on PATH and where
    /// atmlab keeps its configuration:
    /// started from the Finder, the app does not get the shell's
    /// `XDG_CONFIG_HOME`, and atmlab would look in ~/Library/Application
    /// Support, without the database settings.
    static var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Nor the shell's PATH: atmlab opens its SSH tunnel with sshpass
        // (Homebrew), next to uv.
        let extra = ["\(home.path)/.local/bin", "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin",
                     "\(home.path)/.nix-profile/bin", "/nix/var/nix/profiles/default/bin"]
        let path = (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        environment["PATH"] = (path + extra.filter { !path.contains($0) }).joined(separator: ":")
        if environment["ATMLAB_CONFIG"] == nil, environment["XDG_CONFIG_HOME"] == nil {
            let file = home.appendingPathComponent(".config/atmlab/atmlab.conf")
            if FileManager.default.fileExists(atPath: file.path) { environment["ATMLAB_CONFIG"] = file.path }
        }
        return environment
    }

    /// Whether the flight can be looked up: ICAO callsign and airports.
    static func canFetch(_ flight: OwnFlight) -> Bool {
        guard let callsign = flight.callsign, !callsign.isEmpty else { return false }
        return flight.origin.count == 4 && flight.destination.count == 4
    }

    /// Runs atmlab for this flight, its departure time standing for the EOBT
    /// (within three hours either side). Saved files are reused unless
    /// `refresh`, which downloads again (atmlab keeps the saved files when
    /// the database cannot be reached).
    static func fetch(_ flight: OwnFlight, refresh: Bool = false) async -> Outcome {
        guard let callsign = flight.callsign, canFetch(flight) else { return .failed("no ICAO callsign or airports") }
        return await fetch(
            callsign: callsign, departure: flight.origin, destination: flight.destination,
            eobt: eobtFormat.string(from: Date(timeIntervalSince1970: flight.departure)),
            directory: directory(for: flight), refresh: refresh, iata: flight.number,
            live: flight.departure > Date().timeIntervalSince1970 - liveDays * 86_400
        )
    }

    /// Flights older than this (days) are not asked of the live NM B2B
    /// services, which keep recent flights only: the ATM Lab database alone.
    static let liveDays = 3.0

    /// The same for a plan already loaded: downloaded again into the folder
    /// it came from.
    static func refresh(_ plan: FlightPlan) async -> Outcome {
        let year = eobtFormat.date(from: plan.eobt).map { Calendar.utc.component(.year, from: $0) }
            ?? Calendar.utc.component(.year, from: Date())
        let directory = plan.url?.deletingLastPathComponent() ?? directory(year: year)
        return await fetch(
            callsign: plan.callsign, departure: plan.departure, destination: plan.destination,
            eobt: plan.eobt, directory: directory, refresh: true,
            live: (eobtFormat.date(from: plan.eobt)?.timeIntervalSince1970 ?? .infinity) > Date().timeIntervalSince1970 - liveDays * 86_400
        )
    }

    /// `eobt`: "yyyy-MM-dd HH:mm", UTC.
    /// `iata` (AF7406) lets atmlab recognise the flight on NM B2B when its
    /// ATC callsign is not the airline code and number (AFR85KM).
    static func fetch(callsign: String, departure: String, destination: String, eobt: String,
                      directory: URL, refresh: Bool, iata: String? = nil, live: Bool = true) async -> Outcome {
        guard let uv else { return .failed("uv not found") }
        let process = Process()
        process.executableURL = uv
        process.currentDirectoryURL = project
        process.arguments = [
            "run", "-q", "--project", project.path, "atmlab", "b2b", "fetch",
            callsign, departure, destination, eobt, "--json",
            "--out-dir", directory.path,
        ] + (refresh ? ["--refresh"] : []) + (iata.map { ["--iata", $0] } ?? []) + (live ? [] : ["--no-live"])
        process.environment = environment
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        return await withCheckedContinuation { continuation in
            process.terminationHandler = { process in
                let out = output.fileHandleForReading.readDataToEndOfFile()
                let err = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let lastError = err.split(whereSeparator: \.isNewline).last.map(String.init) ?? "exit \(process.terminationStatus)"
                switch process.terminationStatus {
                case 0:
                    let json = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any]
                    if let path = json?["flight"] as? String {
                        let cached = json?["cached"] as? Bool ?? false
                        continuation.resume(returning: .fetched(URL(fileURLWithPath: path), cached: cached))
                    } else {
                        continuation.resume(returning: .failed("unexpected output"))
                    }
                case 2: continuation.resume(returning: .indexesNotReady(lastError))
                case 3: continuation.resume(returning: .notFound)
                case 4: continuation.resume(returning: .failed("B2B database unavailable, no saved plan"))
                default: continuation.resume(returning: .failed(lastError))
                }
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: .failed(error.localizedDescription))
            }
        }
    }

    /// What NM says of an ATFM regulation: why, where, when, at what rate
    /// (`atmlab b2b regulation ID DAY`, live NM B2B).
    struct RegulationInfo: Sendable, Equatable, Decodable {
        var id: String
        /// WEATHER, ATC_CAPACITY, AERODROME_CAPACITY…
        var reason: String?
        var remark: String?
        /// GROUND_DELAY…
        var type: String?
        var state: String?
        var location: String?
        var description: String?
        /// The aerodrome it protects.
        var protected: String?
        /// "yyyy-MM-dd HH:mm", UTC.
        var wef: String?
        var unt: String?
        var rates: [Rate] = []

        struct Rate: Sendable, Equatable, Decodable {
            var wef: String?
            var unt: String?
            /// Flights per hour.
            var rate: Int?
        }
    }

    /// Nil when NM does not know it, or cannot be reached. `day`:
    /// "yyyy-MM-dd".
    static func regulation(_ id: String, day: String) async -> RegulationInfo? {
        guard let uv else { return nil }
        let process = Process()
        process.executableURL = uv
        process.currentDirectoryURL = project
        process.arguments = ["run", "-q", "--project", project.path, "atmlab", "b2b", "regulation", id, day]
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        return await withCheckedContinuation { continuation in
            process.terminationHandler = { process in
                let data = output.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: process.terminationStatus == 0
                    ? try? JSONDecoder().decode(RegulationInfo.self, from: data) : nil)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: nil)
            }
        }
    }
}
