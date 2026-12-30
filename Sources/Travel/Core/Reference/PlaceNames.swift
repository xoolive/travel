import Foundation

/// The town at a position, from OpenStreetMap's Nominatim (reverse
/// geocoding), kept on disk: asked once per place, at most once a second
/// (Nominatim's usage policy).
actor PlaceNames {
    static let shared = PlaceNames()

    private let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Travel/place-names-2.json")
    private var names: [String: String]?
    private var asking: [String: Task<String?, Never>] = [:]
    private var last = Date.distantPast

    /// About 100 m: one name for a receiver, wherever its digits stop.
    static func key(_ position: LatLon) -> String {
        String(format: "%.3f,%.3f", position.latitude, position.longitude)
    }

    /// Known already, without asking.
    func cached(_ position: LatLon) -> String? {
        load()[Self.key(position)]
    }

    func name(of position: LatLon) async -> String? {
        let key = Self.key(position)
        if let name = load()[key] { return name }
        if let task = asking[key] { return await task.value }
        let task = Task { await self.ask(position) }
        asking[key] = task
        let name = await task.value
        asking[key] = nil
        if let name {
            names?[key] = name
            save()
        }
        return name
    }

    private func ask(_ position: LatLon) async -> String? {
        let wait = 1.1 - Date().timeIntervalSince(last)
        last = Date().addingTimeInterval(max(0, wait))
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        var components = URLComponents(string: "https://nominatim.openstreetmap.org/reverse")!
        components.queryItems = [
            .init(name: "format", value: "jsonv2"),
            .init(name: "lat", value: String(position.latitude)),
            .init(name: "lon", value: String(position.longitude)),
            .init(name: "zoom", value: "10"),
            .init(name: "accept-language", value: Locale.preferredLanguages.first ?? "en"),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Travel/0.1", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return Self.town(in: json)
    }

    /// The town (else village, municipality…) and its country, in full.
    static func town(in json: [String: Any]) -> String? {
        let address = json["address"] as? [String: Any] ?? [:]
        let place = ["city", "town", "village", "municipality", "hamlet", "suburb", "county", "state"]
            .lazy.compactMap { address[$0] as? String }.first ?? json["name"] as? String
        guard let place, !place.isEmpty else { return nil }
        if let country = address["country"] as? String, !country.isEmpty, country != place { return "\(place), \(country)" }
        return place
    }

    private func load() -> [String: String] {
        if let names { return names }
        let loaded = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        names = loaded
        return loaded
    }

    private func save() {
        guard let names, let data = try? JSONEncoder().encode(names) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
