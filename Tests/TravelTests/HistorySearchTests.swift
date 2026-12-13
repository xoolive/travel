import Foundation
import Testing
@testable import Travel

@Suite struct HistorySearchTests {
    private func trip(_ id: String, from origin: String, to destination: String) -> History.Entry {
        History.Entry(id: id, date: 0, title: id, origin: origin, destination: destination, fromFlighty: true, files: [])
    }

    private var years: [History.Year] {
        [History.Year(year: 2026, entries: [trip("AF12", from: "TLS", to: "CDG"),
                                          trip("AF13", from: "CDG", to: "TLS")]),
         History.Year(year: 2024, entries: [trip("AF24", from: "TLS", to: "LHR")]),
         History.Year(year: 2006, entries: [trip("AF06", from: "CDG", to: "TLS")])]
    }

    private func ids(_ query: String) -> [String] {
        History.filter(years, query).flatMap(\.entries).map(\.id)
    }

    @Test func yearsLimitTheAirportSearchInclusively() {
        #expect(ids("TLS 2006") == ["AF06"])
        #expect(ids("TLS 2024-2026") == ["AF12", "AF13", "AF24"])
        #expect(ids("TLS 2024 – 2026") == ["AF12", "AF13", "AF24"])
        #expect(ids("2026") == ["AF12", "AF13"])
        #expect(History.Search("TLS 2006").result(in: years).airport == AirportStats.key("TLS"))
    }

    @Test func routesAreBidirectionalUnlessAnArrowSpecifiesTheDirection() {
        #expect(ids("TLS CDG") == ["AF12", "AF13", "AF06"])
        #expect(ids("TLS <-> CDG") == ids("TLS CDG"))
        #expect(ids("TLS -> CDG") == ["AF12"])
        #expect(ids("TLS > CDG 2024-2026") == ["AF12"])
        #expect(ids("CDG → TLS") == ["AF13", "AF06"])
        #expect(History.Search("TLS CDG").result(in: years).airport == nil)
    }

    @Test func aisNamesSurviveARescanWithoutRenamingAnyRecording() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TravelAIS-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "TravelAIS-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recording = folder.appendingPathComponent("ais/20241107_Bordeaux_ship162.jsonl")
        let other = folder.appendingPathComponent("rs1090/20241107_Bordeaux.jsonl")
        for path in [recording, other] {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "{}\n".write(to: path, atomically: true, encoding: .utf8)
        }
        var names = History.AISNames()
        let first = History.scan(flights: [], folder: folder, aisNames: names)
        #expect(first.flatMap(\.entries).count == 2)
        let ais = try #require(History.filter(first, "AIS Bordeaux 2024").first?.entries.first)
        #expect(ais.isAIS)
        #expect(ais.displayTitle == "Bordeaux")

        let custom = "Trajet Haruka 野洲 -> 関西空港"
        names.rename(ais, to: "  \(custom) ")
        names.save(to: defaults)
        var persisted = History.AISNames.load(from: defaults)
        let rescanned = History.scan(flights: [], folder: folder, aisNames: persisted)
        let renamed = try #require(History.filter(rescanned, "AIS 関西空港").first?.entries.first)
        #expect(renamed.displayTitle == custom)
        #expect(renamed.id == ais.id)
        #expect(renamed.files.map { $0.url.resolvingSymlinksInPath() } == [recording.resolvingSymlinksInPath()])
        #expect(FileManager.default.fileExists(atPath: recording.path))
        #expect(History.filter(rescanned, "AIS Bordeaux").flatMap(\.entries).map(\.id) == [ais.id])

        persisted.rename(renamed, to: "  ")
        persisted.save(to: defaults)
        let restored = History.AISNames.load(from: defaults).applying(to: renamed)
        #expect(restored.displayTitle == "Bordeaux")
    }
}
