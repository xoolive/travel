import Foundation
import ThrustFFI

/// The open data of the FAA, downloaded by thrust into the folders of the
/// settings: the NASR subscription and the CIFP of the cycle in effect and
/// of the next one when already published (a file already there is kept),
/// and the layers of the open data portal (ArcGIS), replaced.
enum FaaDownloads {
    /// The files written, of the latest cycles.
    static func latest(settings: ResolverSettings, now: Date = Date()) async throws -> [String] {
        try await Task.detached(priority: .utility) {
            let cycles = AiracInventory.cycles(around: now)
            var written: [String] = []
            for (index, cycle) in cycles.enumerated() {
                // the next cycle may not be published yet
                let required = index == 0
                if settings.isEnabled(.nasr) {
                    do { written.append(try downloadNasr(folder: settings.url(.nasr).path, airac: cycle)) } catch where !required {}
                }
                if settings.isEnabled(.cifp) {
                    do { written.append(try downloadCifp(folder: settings.url(.cifp).path, airac: cycle)) } catch where !required {}
                }
            }
            return written
        }.value
    }

    /// The layers of the open data portal of the FAA, replaced (a few
    /// minutes: some hundreds of MB).
    static func arcgis(settings: ResolverSettings) async throws -> [String] {
        try await Task.detached(priority: .utility) {
            try downloadFaaArcgis(folder: settings.url(.arcgis).path)
        }.value
    }
}
