import Foundation
import Testing
@testable import Travel

@Suite struct AirportConnectionsRoseTests {
    @Test func directionsAndDistancesComeFromTheAirports() throws {
        let origin = LatLon(latitude: 0, longitude: 179)
        let east = try #require(AirportConnectionsRose.Destination(
            code: "EAST", count: 3, origin: origin, position: LatLon(latitude: 0, longitude: -179)))
        let north = try #require(AirportConnectionsRose.Destination(
            code: "NTH", count: 12, origin: origin, position: LatLon(latitude: 1, longitude: 179)))
        #expect(abs(east.bearing - 90) < 0.01)
        #expect(abs(east.distanceKm - 222.4) < 0.2)
        #expect(north.bearing == 0)
        #expect(north.distanceKm < east.distanceKm)
        #expect(north.label == "NTH 12")
        #expect(AirportConnectionsRose.Destination(code: "HERE", count: 1, origin: origin, position: origin) == nil)

        let plotted = AirportConnectionsRose.point(from: .zero, bearing: north.bearing, radius: 25)
        #expect(plotted == CGPoint(x: 0, y: -25))
    }

    @Test func intensityCompressesLargeDifferencesInCounts() {
        #expect(AirportConnectionsRose.intensity(for: 0, cap: 100) == 0)
        #expect(AirportConnectionsRose.intensity(for: 100, cap: 100) == 1)
        #expect(AirportConnectionsRose.intensity(for: 10, cap: 100) > 0.5)
    }

    private let bounds = CGRect(x: 0, y: 0, width: 302, height: 252)

    private func labels(for sectors: [AirportConnectionsRose.Sector]) -> [CGRect?] {
        AirportConnectionsRose.labelFrames(for: sectors,
                                           sizes: Array(repeating: CGSize(width: 42, height: 14), count: sectors.count),
                                           in: bounds.insetBy(dx: 4, dy: 4),
                                           hub: CGRect(x: bounds.midX - 14, y: bounds.midY - 14, width: 28, height: 28))
    }

    @Test func toulouseKeepsOrlyCharlesDeGaulleAndAmsterdamLabels() {
        let toulouse = LatLon(latitude: 43.63, longitude: 1.37)
        let connections = [("ORY", 66, 48.72, 2.37), ("AMS", 58, 52.31, 4.77), ("CDG", 52, 49.01, 2.55),
                           ("BRU", 8, 50.90, 4.48), ("FRA", 8, 50.03, 8.57), ("LHR", 4, 51.47, -0.46),
                           ("MAD", 3, 40.49, -3.56), ("LYS", 3, 45.73, 5.08), ("MUC", 2, 48.35, 11.79),
                           ("LIS", 2, 38.77, -9.13), ("NCE", 1, 43.66, 7.21), ("RNS", 1, 48.07, -1.73)]
        let destinations = connections.compactMap { code, count, latitude, longitude in
            AirportConnectionsRose.Destination(code: code, count: count, origin: toulouse,
                                               position: LatLon(latitude: latitude, longitude: longitude))
        }
        let sectors = AirportConnectionsRose.sectors(for: destinations, in: bounds)
        let frames = labels(for: sectors)
        #expect(sectors.count == connections.count)
        let visible = Set(zip(sectors, frames).compactMap { $1 == nil ? nil : $0.destination.code })
        #expect(visible.isSuperset(of: ["ORY", "CDG", "AMS"]))
        for (index, frame) in frames.compactMap({ $0 }).enumerated() {
            #expect(bounds.contains(frame))
            #expect(!frames.compactMap({ $0 }).prefix(index).contains { $0.intersects(frame) })
        }
    }

    @Test func ljubljanaLabelDoesNotDriftOntoTheLongHaulSectorsFromParis() throws {
        let paris = LatLon(latitude: 49.012516, longitude: 2.555752)
        let connections = [("TLS", 52, 43.628, 1.367), ("KIX", 22, 34.427, 135.244), ("HEL", 6, 60.326, 24.969),
                           ("FRA", 5, 50.038, 8.556), ("AMS", 4, 52.309, 4.764), ("HAJ", 4, 52.462, 9.687),
                           ("ZRH", 3, 47.465, 8.549), ("NCE", 3, 43.661, 7.217), ("LJU", 2, 46.224, 14.458),
                           ("SIN", 2, 1.350, 103.994), ("BCN", 2, 41.297, 2.078), ("LIS", 2, 38.781, -9.136),
                           ("GVA", 2, 46.238, 6.109), ("CAY", 2, 4.820, -52.362), ("HND", 2, 35.552, 139.780),
                           ("PEK", 2, 40.084, 116.593), ("YUL", 2, 45.471, -73.741), ("ATL", 2, 33.637, -84.428),
                           ("NRT", 1, 35.765, 140.386), ("BKK", 1, 13.681, 100.747), ("HKG", 1, 22.310, 113.916),
                           ("HAM", 1, 53.630, 9.988), ("LAX", 1, 33.943, -118.407), ("DTW", 1, 42.212, -83.353),
                           ("BOS", 1, 42.363, -71.006), ("MCO", 1, 28.429, -81.308)]
        let destinations = connections.compactMap { code, count, latitude, longitude in
            AirportConnectionsRose.Destination(code: code, count: count, origin: paris,
                                               position: LatLon(latitude: latitude, longitude: longitude))
        }
        let sectors = AirportConnectionsRose.sectors(for: destinations, in: bounds)
        let lju = try #require(sectors.firstIndex { $0.destination.code == "LJU" })
        #expect(sectors.count == connections.count)
        #expect(sectors[lju].tip.x > bounds.midX)
        #expect(sectors[lju].tip.y > bounds.midY)
        let sizes = sectors.map { CGSize(width: 4 + Double($0.destination.label.count) * 6, height: 14) }
        let frames = AirportConnectionsRose.labelFrames(for: sectors, sizes: sizes, in: bounds.insetBy(dx: 4, dy: 4),
                                                         hub: CGRect(x: bounds.midX - 14, y: bounds.midY - 14, width: 28, height: 28))
        if let frame = frames[lju] {
            let distance = AirportConnectionsRose.distanceToLabel(at: sectors[lju].tip, frame: frame)
            for sector in sectors where ["BKK", "SIN", "HKG"].contains(sector.destination.code) {
                #expect(distance < AirportConnectionsRose.distanceToLabel(at: sector.tip, frame: frame))
            }
        }
    }

    @Test func crowdingDropsOnlyLabelsAndKeepsTheBusiestOne() {
        let overlap = (1...30).compactMap { count in
            AirportConnectionsRose.Destination(code: "A\(count)", count: count,
                                               origin: LatLon(latitude: 43.63, longitude: 1.37),
                                               position: LatLon(latitude: 48.72, longitude: 2.37))
        }
        let sectors = AirportConnectionsRose.sectors(for: overlap, in: bounds)
        let frames = labels(for: sectors)
        #expect(sectors.count == 30)
        #expect(sectors.first?.destination.code == "A30")
        #expect(frames.first.flatMap { $0 } != nil)
        #expect(frames.contains { $0 == nil })
    }
}
