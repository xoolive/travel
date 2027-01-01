import Foundation

/// The History's Data: the receivers' days in Parquet, and the passages
/// between them and the trips (a trip's traffic, a day's trips).
extension AppState {
    func scanParquetDays() {
        Task {
            let days = await Task.detached(priority: .utility) { ParquetDays.scan() }.value
            parquetDays = days
        }
    }

    /// Aircraft heard that day, counted once (DuckDB, in the background).
    func countAircraft(_ day: ParquetDays.Day) {
        guard parquetAircraft[day.id] == nil else { return }
        parquetAircraft[day.id] = -1
        Task {
            let count = await Task.detached(priority: .utility) { try? ParquetDays.aircraft(day) }.value
            parquetAircraft[day.id] = count ?? 0
        }
    }

    /// The day's bar; nothing read until an hour of it is clicked.
    func open(_ day: ParquetDays.Day) {
        if openDay?.id != day.id { closeDay() }
        openDay = day
    }

    /// When a trip happened: its flight with half an hour around, else
    /// its day.
    static func window(of entry: History.Entry) -> (from: Double, to: Double) {
        if let flight = entry.flight, flight.arrival > flight.departure {
            return (flight.departure - 1800, flight.arrival + 1800)
        }
        let day = (entry.date / 86_400).rounded(.down) * 86_400
        return (day, day + 86_400)
    }

    /// The receivers' files of a trip's time.
    func traffic(of entry: History.Entry) -> [URL] {
        let (from, to) = Self.window(of: entry)
        return ParquetDays.files(from: from, to: to, in: parquetDays ?? [])
    }

    /// The trip and every aircraft heard meanwhile.
    func openWithTraffic(_ entry: History.Entry) {
        let files = traffic(of: entry)
        guard !files.isEmpty else { return }
        open(entry, adding: files)
    }

    /// The trips of a day (UTC).
    func trips(of day: ParquetDays.Day) -> [History.Entry] {
        let (from, to) = (day.start, day.start + 86_400)
        return (history ?? []).flatMap(\.entries).filter { entry in
            let (start, end) = Self.window(of: entry)
            return start < to && end > from
        }
        .sorted { $0.date < $1.date }
    }
}
