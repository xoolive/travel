import Foundation

/// The country of a point (the fixes of ⌘G): the borders of Natural Earth at
/// 1:50m, as visionscarto-world-atlas publishes them (`world/50m.json`,
/// TopoJSON, BSD-3; Natural Earth in the public domain), in
/// `Resources/countries-50m.json`. As which-polygon does it: the rings of
/// the countries in cells of one degree, then the point in the rings of the
/// cell's countries.
final class CountryBorders: Sendable {
    struct Country: Sendable {
        /// "France".
        let name: String
        /// ISO 3166 alpha-3, "FRA".
        let a3: String
        fileprivate let rings: [Ring]
    }

    fileprivate struct Ring: Sendable {
        let minLon, minLat, maxLon, maxLat: Double
        let lons: [Double]
        let lats: [Double]

        /// Even–odd ray casting, eastwards.
        func contains(_ lon: Double, _ lat: Double) -> Bool {
            guard lon >= minLon, lon <= maxLon, lat >= minLat, lat <= maxLat else { return false }
            var inside = false
            var j = lons.count - 1
            for i in 0..<lons.count {
                let (xi, yi, xj, yj) = (lons[i], lats[i], lons[j], lats[j])
                if (yi > lat) != (yj > lat), lon < (xj - xi) * (lat - yi) / (yj - yi) + xi {
                    inside.toggle()
                }
                j = i
            }
            return inside
        }
    }

    let countries: [Country]
    /// Cell (one degree) → the countries with a ring over it.
    private let cells: [Int: [Int]]

    /// The table of the app's resources, read once (a tenth of a second).
    static let shared: CountryBorders? = Bundle.main.url(forResource: "countries-50m", withExtension: "json").flatMap(CountryBorders.init)

    /// The name of the country of a point, nil at sea.
    static func name(at position: LatLon) -> String? { shared?.country(at: position)?.name }

    /// The flight information regions of the EUROCONTROL data (worldwide),
    /// read once (seconds): the place of a point at sea. Blocking.
    static let firs: CountryBorders = {
        let volumes = (try? RouteResolver.shared.firs(when: nil)) ?? []
        return CountryBorders(regions: volumes.map { fir in
            (firName(fir.name ?? fir.designator), fir.designator, [Array(zip(fir.longitudes, fir.latitudes))])
        })
    }()

    /// "GANDER FLIGHT INFORMATION REGION" → "Gander FIR"; "MIAMI FIR / UIR"
    /// → "Miami FIR".
    static func firName(_ name: String) -> String {
        var name = name.uppercased().replacingOccurrences(of: "FLIGHT INFORMATION REGION", with: "FIR")
        if let slash = name.range(of: " / UIR") { name.removeSubrange(slash.lowerBound...) }
        if !name.hasSuffix("FIR") { name += " FIR" }
        return name.dropLast(3).trimmingCharacters(in: .whitespaces).titleCased + " FIR"
    }

    /// The country of a point, else (at sea) its flight information region.
    static func place(at position: LatLon) -> String? {
        name(at: position) ?? firs.country(at: position)?.name
    }

    /// Regions by their rings (longitude, latitude): the flight information
    /// regions.
    init(regions: [(name: String, a3: String, rings: [[(Double, Double)]])]) {
        var table: [Country] = []
        var cells: [Int: [Int]] = [:]
        for region in regions {
            let rings = region.rings.compactMap(Self.ring)
            guard !rings.isEmpty else { continue }
            Self.index(rings, as: table.count, in: &cells)
            table.append(Country(name: region.name, a3: region.a3, rings: rings))
        }
        self.countries = table
        self.cells = cells
    }

    private static func ring(_ points: [(Double, Double)]) -> Ring? {
        guard points.count >= 3 else { return nil }
        let lons = points.map(\.0), lats = points.map(\.1)
        return Ring(minLon: lons.min()!, minLat: lats.min()!, maxLon: lons.max()!, maxLat: lats.max()!,
                    lons: lons, lats: lats)
    }

    private static func index(_ rings: [Ring], as index: Int, in cells: inout [Int: [Int]]) {
        var covered = Set<Int>()
        for ring in rings {
            for lat in cell(ring.minLat, 90)...cell(ring.maxLat, 90) {
                for lon in cell(ring.minLon, 180)...cell(ring.maxLon, 180) {
                    covered.insert(lat * 360 + lon)
                }
            }
        }
        for key in covered { cells[key, default: []].append(index) }
    }

    convenience init?(url: URL) {
        guard let data = try? Data(contentsOf: url),
              let topology = try? JSONDecoder().decode(Topology.self, from: data),
              let countries = topology.objects["countries"] else { return nil }
        let (scale, translate) = (topology.transform.scale, topology.transform.translate)
        // the arcs, delta-encoded and quantized
        let arcs: [[(Double, Double)]] = topology.arcs.map { arc in
            var x = 0, y = 0
            return arc.map { point in
                x += point[0]
                y += point[1]
                return (Double(x) * scale[0] + translate[0], Double(y) * scale[1] + translate[1])
            }
        }
        func ring(_ indices: [Int]) -> [(Double, Double)] {
            var points: [(Double, Double)] = []
            for index in indices {
                let arc = index >= 0 ? arcs[index] : arcs[~index].reversed()
                points.append(contentsOf: points.isEmpty ? arc[...] : arc.dropFirst())
            }
            return points
        }
        var regions: [(name: String, a3: String, rings: [[(Double, Double)]])] = []
        for geometry in countries.geometries {
            let polygons: [[[Int]]]
            switch geometry.arcs {
            case .polygon(let rings): polygons = [rings]
            case .multiPolygon(let all): polygons = all
            case .none: continue
            }
            regions.append((geometry.properties?["name"] ?? "", geometry.properties?["a3"] ?? "",
                            polygons.flatMap { $0.map(ring) }))
        }
        self.init(regions: regions)
    }

    func country(at position: LatLon) -> Country? {
        let (lon, lat) = (position.longitude, position.latitude)
        let key = Self.cell(lat, 90) * 360 + Self.cell(lon, 180)
        for index in cells[key] ?? [] {
            // inside an odd number of rings: in the outer one, not in a hole
            let rings = countries[index].rings.filter { $0.contains(lon, lat) }.count
            if rings % 2 == 1 { return countries[index] }
        }
        return nil
    }

    private static func cell(_ degrees: Double, _ offset: Int) -> Int {
        min(max(Int((degrees + Double(offset)).rounded(.down)), 0), 2 * offset - 1)
    }

    // MARK: TopoJSON

    private struct Topology: Decodable {
        struct Transform: Decodable {
            let scale: [Double]
            let translate: [Double]
        }

        struct Object: Decodable {
            let geometries: [Geometry]
        }

        let transform: Transform
        let arcs: [[[Int]]]
        let objects: [String: Object]
    }

    private struct Geometry: Decodable {
        enum Arcs {
            case polygon([[Int]])
            case multiPolygon([[[Int]]])
        }

        let arcs: Arcs?
        let properties: [String: String]?

        private enum CodingKeys: String, CodingKey { case type, arcs, properties }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            properties = try c.decodeIfPresent([String: String].self, forKey: .properties)
            switch try c.decodeIfPresent(String.self, forKey: .type) {
            case "Polygon": arcs = .polygon(try c.decode([[Int]].self, forKey: .arcs))
            case "MultiPolygon": arcs = .multiPolygon(try c.decode([[[Int]]].self, forKey: .arcs))
            default: arcs = nil
            }
        }
    }
}
