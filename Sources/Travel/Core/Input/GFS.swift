import Foundation

/// Winds, temperatures and humidities of NOAA's GFS at 0.25°, on eight
/// pressure levels, from its public copy on AWS (`noaa-gfs-bdp-pds`).
///
/// Only the fields wanted are downloaded, by byte ranges found in the
/// `.idx` index of each file: 32 fields (U, V, T, RH × 8 levels), about
/// 23 MB per time. As for the aurora, the days the layer is used are kept:
/// for each run of the day (00, 06, 12, 18 UTC) its analysis and 3-hour
/// forecast, so eight times three hours apart; for the latest run, its
/// 6-hour forecast too, until the next run is out (about 3.5 hours after
/// its time).
enum GFS {
    /// Pressure levels (hPa) with the flight level they are near in the
    /// standard atmosphere, from low to high.
    static let levels: [(hPa: Int, flightLevel: Int)] = [
        (850, 50), (700, 100), (500, 180), (400, 240), (300, 300), (250, 340), (200, 390), (150, 450),
    ]

    static let variables = ["UGRD", "VGRD", "TMP", "RH"]
    static let bucket = URL(string: "https://noaa-gfs-bdp-pds.s3.amazonaws.com")!

    static var directory: URL {
        if let path = ProcessInfo.processInfo.environment["TRAVEL_GFS_DIR"] {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return History.folder.appendingPathComponent("gfs")
    }

    /// One file of a run: its time (seconds since 1970) and forecast hour.
    struct Step: Hashable, Sendable {
        var run: Double
        var hour: Int
        var valid: Double { run + Double(hour) * 3600 }

        private static let day: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyyMMdd"
            return formatter
        }()

        var date: String { Self.day.string(from: Date(timeIntervalSince1970: run)) }
        var cycle: String { String(format: "%02d", Int(run.truncatingRemainder(dividingBy: 86400)) / 3600) }
        var name: String { "gfs.t\(cycle)z.pgrb2.0p25.f\(String(format: "%03d", hour))" }

        /// On AWS.
        var remote: URL { GFS.bucket.appendingPathComponent("gfs.\(date)/\(cycle)/atmos/\(name)") }
        /// Kept locally: the fields of `variables` at `levels` only.
        var local: URL { GFS.directory.appendingPathComponent(date).appendingPathComponent(name + ".grib2") }

        /// From a local file name, in its day's folder.
        init?(local url: URL) {
            let day = url.deletingLastPathComponent().lastPathComponent
            let name = url.lastPathComponent
            guard let date = Self.day.date(from: day),
                  let match = name.wholeMatch(of: #/gfs\.t(\d\d)z\.pgrb2\.0p25\.f(\d{3})\.grib2/#),
                  let cycle = Int(match.1), let hour = Int(match.2)
            else { return nil }
            self.init(run: date.timeIntervalSince1970 + Double(cycle) * 3600, hour: hour)
        }

        init(run: Double, hour: Int) {
            self.run = run
            self.hour = hour
        }
    }

    // MARK: Saved files

    /// The files saved, all days.
    static func saved() -> [Step] {
        let manager = FileManager.default
        let days = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return days.flatMap { day in
            ((try? manager.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []).compactMap(Step.init(local:))
        }
    }

    /// The saved step for `t`: valid within 1.5 hours of it, the shortest
    /// forecast first (an analysis rather than the forecast for the same time).
    static func nearest(_ t: Double, in steps: [Step]) -> Step? {
        steps.filter { abs($0.valid - t) <= 5400 }
            .min { (abs($0.valid - t), $0.hour) < (abs($1.valid - t), $1.hour) }
    }

    // MARK: Download

    /// The files of the day of `t` (UTC): analysis and 3-hour forecast of
    /// each run, and the 6-hour forecast of the latest run out.
    static func steps(forDayOf t: Double, latestRun: Double?) -> [Step] {
        let day = (t / 86400).rounded(.down) * 86400
        var steps: [Step] = []
        for cycle in stride(from: 0.0, to: 24, by: 6) {
            let run = day + cycle * 3600
            guard latestRun.map({ run <= $0 }) ?? true else { continue }
            steps += [Step(run: run, hour: 0), Step(run: run, hour: 3)]
        }
        // Until the next run is out (some 4 hours after its time): the
        // forecasts of the latest one, 6 to 12 hours ahead.
        if let latestRun, latestRun >= day, latestRun < day + 86400 {
            steps += [6, 9, 12].map { Step(run: latestRun, hour: $0) }
        }
        return steps
    }

    /// The latest run whose 6-hour forecast is on AWS, looking back a day
    /// from `now`.
    static func latestRun(before now: Double, session: URLSession = .shared) async -> Double? {
        var run = (now / 21600).rounded(.down) * 21600
        for _ in 0..<5 {
            if await index(Step(run: run, hour: 6), session: session) != nil { return run }
            run -= 21600
        }
        return nil
    }

    /// Saves the steps not saved yet; returns how many were.
    static func fetch(_ steps: [Step], session: URLSession = .shared) async -> Int {
        var saved = 0
        for step in steps where !FileManager.default.fileExists(atPath: step.local.path) {
            if await fetch(step, session: session) { saved += 1 }
        }
        return saved
    }

    /// The fields of one step, saved in one file; false when the step is
    /// not out yet or a download failed.
    static func fetch(_ step: Step, session: URLSession = .shared) async -> Bool {
        guard let ranges = await index(step, session: session) else { return false }
        var data = Data()
        for range in ranges {
            var request = URLRequest(url: step.remote)
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
            guard let (part, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 206, part.count == range.count
            else { return false }
            data.append(part)
        }
        let manager = FileManager.default
        try? manager.createDirectory(at: step.local.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: step.local, options: .atomic)) != nil
    }

    /// The byte ranges of the wanted fields in a remote file, adjacent ones
    /// merged (U and V, T and RH follow each other); nil when the file is
    /// not out yet.
    static func index(_ step: Step, session: URLSession = .shared) async -> [Range<Int>]? {
        guard let (data, response) = try? await session.data(from: step.remote.appendingPathExtension("idx")),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return ranges(index: String(decoding: data, as: UTF8.self))
    }

    /// From an index: `n:offset:d=YYYYMMDDHH:VAR:LEVEL mb:…` lines, each
    /// field running to the next one's offset (the last one to the end of
    /// the file: never wanted, it is not a pressure level).
    static func ranges(index: String) -> [Range<Int>]? {
        let lines = index.split(separator: "\n").map { $0.split(separator: ":", omittingEmptySubsequences: false) }
        let wantedLevels = Set(levels.map { "\($0.hPa) mb" })
        var ranges: [Range<Int>] = []
        for (k, line) in lines.enumerated() where line.count >= 5 {
            guard variables.contains(String(line[3])), wantedLevels.contains(String(line[4])),
                  let start = Int(line[1]), k + 1 < lines.count, lines[k + 1].count > 1, let end = Int(lines[k + 1][1])
            else { continue }
            if let last = ranges.last, last.upperBound == start {
                ranges[ranges.count - 1] = last.lowerBound..<end
            } else {
                ranges.append(start..<end)
            }
        }
        return ranges.isEmpty ? nil : ranges
    }
}

/// The wind of one pressure level at one time, on GFS's grid.
struct WindField: Sendable {
    var step: GFS.Step
    var hPa: Int
    var grid: Grib2.Grid
    /// m/s, eastward and northward, row by row from the north.
    var u: [Float]
    var v: [Float]

    /// Reads it from a saved step; nil when the level is missing.
    static func read(_ step: GFS.Step, hPa: Int) -> WindField? {
        guard let data = try? Data(contentsOf: step.local) else { return nil }
        let pascals = Double(hPa * 100)
        // Meteorology (0), momentum (2): u (2) and v (3).
        guard let fields = try? Grib2.fields(in: data, decode: { d, c, n, level in
            d == 0 && c == 2 && (n == 2 || n == 3) && level == pascals
        }) else { return nil }
        let level = fields.filter { $0.surfaceType == 100 && $0.surfaceValue == pascals && !$0.values.isEmpty }
        guard let u = level.first(where: { $0.category == 2 && $0.number == 2 }),
              let v = level.first(where: { $0.category == 2 && $0.number == 3 }),
              u.grid == v.grid, u.grid.southward
        else { return nil }
        return WindField(step: step, hPa: hPa, grid: u.grid, u: u.values, v: v.values)
    }

    /// Eastward and northward wind (m/s) at a position, bilinear between
    /// the grid points around it.
    func wind(latitude: Double, longitude: Double) -> (u: Double, v: Double) {
        let g = grid
        var x = (longitude - g.longitude1) / g.di
        x = x.truncatingRemainder(dividingBy: Double(g.ni))
        if x < 0 { x += Double(g.ni) }
        let y = min(Double(g.nj - 1), max(0, (g.latitude1 - latitude) / g.dj))
        let i0 = Int(x), j0 = min(g.nj - 2, Int(y))
        let i1 = (i0 + 1) % g.ni
        let fx = x - Double(i0), fy = y - Double(j0)
        func bilinear(_ a: [Float]) -> Double {
            let top = Double(a[j0 * g.ni + i0]) * (1 - fx) + Double(a[j0 * g.ni + i1]) * fx
            let bottom = Double(a[(j0 + 1) * g.ni + i0]) * (1 - fx) + Double(a[(j0 + 1) * g.ni + i1]) * fx
            return top * (1 - fy) + bottom * fy
        }
        return (bilinear(u), bilinear(v))
    }
}

/// Temperature and humidity of one pressure level at one time, on GFS's grid.
struct AtmosphereField: Sendable {
    var step: GFS.Step
    var hPa: Int
    var grid: Grib2.Grid
    /// Kelvin, row by row from the north.
    var temperature: [Float]
    /// Percent, as NCEP gives it (over ice below −20 °C).
    var humidity: [Float]

    /// Reads it from a saved step; nil when the level is missing.
    static func read(_ step: GFS.Step, hPa: Int) -> AtmosphereField? {
        guard let data = try? Data(contentsOf: step.local) else { return nil }
        let pascals = Double(hPa * 100)
        // Meteorology (0): temperature (0, 0), relative humidity (1, 1).
        guard let fields = try? Grib2.fields(in: data, decode: { d, c, n, level in
            d == 0 && ((c == 0 && n == 0) || (c == 1 && n == 1)) && level == pascals
        }) else { return nil }
        let level = fields.filter { $0.surfaceType == 100 && $0.surfaceValue == pascals && !$0.values.isEmpty }
        guard let t = level.first(where: { $0.category == 0 && $0.number == 0 }),
              let rh = level.first(where: { $0.category == 1 && $0.number == 1 }),
              t.grid == rh.grid, t.grid.southward
        else { return nil }
        return AtmosphereField(step: step, hPa: hPa, grid: t.grid, temperature: t.values, humidity: rh.values)
    }

    /// Temperature (K) and humidity (%) at a position, bilinear.
    func sample(latitude: Double, longitude: Double) -> (temperature: Double, humidity: Double) {
        let g = grid
        var x = (longitude - g.longitude1) / g.di
        x = x.truncatingRemainder(dividingBy: Double(g.ni))
        if x < 0 { x += Double(g.ni) }
        let y = min(Double(g.nj - 1), max(0, (g.latitude1 - latitude) / g.dj))
        let i0 = Int(x), j0 = min(g.nj - 2, Int(y))
        let i1 = (i0 + 1) % g.ni
        let fx = x - Double(i0), fy = y - Double(j0)
        func bilinear(_ a: [Float]) -> Double {
            let top = Double(a[j0 * g.ni + i0]) * (1 - fx) + Double(a[j0 * g.ni + i1]) * fx
            let bottom = Double(a[(j0 + 1) * g.ni + i0]) * (1 - fx) + Double(a[(j0 + 1) * g.ni + i1]) * fx
            return top * (1 - fy) + bottom * fy
        }
        return (bilinear(temperature), bilinear(humidity))
    }

    /// At each node: the contrails' margins (`Contrails.Criterion.margins`).
    func contrailMargins(_ criterion: Contrails.Criterion) -> (formation: [Float], persistence: [Float]) {
        var formation = [Float](repeating: 0, count: temperature.count)
        var persistence = [Float](repeating: 0, count: temperature.count)
        for k in temperature.indices {
            let t = Double(temperature[k])
            let e = Contrails.vapourPressure(temperature: t, gfsHumidity: Double(humidity[k]))
            let m = criterion.margins(temperature: t, vapourPressure: e)
            formation[k] = Float(m.formation)
            persistence[k] = Float(m.persistence)
        }
        return (formation, persistence)
    }

    /// The contrail an aircraft leaves there (Schmidt–Appleman).
    func contrail(latitude: Double, longitude: Double, criterion: Contrails.Criterion) -> Contrails.Kind {
        let (t, rh) = sample(latitude: latitude, longitude: longitude)
        return criterion.kind(temperature: t, vapourPressure: Contrails.vapourPressure(temperature: t, gfsHumidity: rh))
    }
}
