import Foundation

/// Magnetic declination from the World Magnetic Model (NOAA / BGS, public
/// domain): WMM-2020 and WMM-2025, degree and order 12, each for its five
/// years (the nearest model outside them). Used to compare a VOR's published
/// station declination with the local declination at the time of reception.
enum Magnetic {
    struct Model {
        var epoch: Double
        /// g, h and their yearly change, by [n][m].
        var g: [[Double]], h: [[Double]], dg: [[Double]], dh: [[Double]]
    }

    static let models: [Model] = [parse(wmm2020), parse(wmm2025)]

    /// Degrees east, at sea level, `time` in seconds since 1970.
    static func declination(at position: LatLon, time: Double) -> Double {
        let year = 1970 + time / (365.25 * 86400)
        let model = models.last { $0.epoch <= year } ?? models[0]
        return declination(latitude: position.latitude, longitude: position.longitude, altitude: 0, year: year, model: model)
    }

    /// The standard WMM synthesis (WMM technical report, 2025, section 1.2).
    static func declination(latitude: Double, longitude: Double, altitude: Double, year: Double, model: Model) -> Double {
        let n = 12
        let dt = year - model.epoch
        let a = 6378.137, f = 1 / 298.257223563, e2 = f * (2 - f)
        let re = 6371.2
        let lat = latitude * .pi / 180, lon = longitude * .pi / 180
        // Geodetic to geocentric spherical.
        let rc = a / sqrt(1 - e2 * sin(lat) * sin(lat))
        _ = f
        let p = (rc + altitude) * cos(lat)
        let z = (rc * (1 - e2) + altitude) * sin(lat)
        let r = sqrt(p * p + z * z)
        let phi = asin(z / r)
        // Schmidt semi-normalised associated Legendre functions of sin(phi) and their derivatives.
        let x = sin(phi), y = cos(phi)
        var P = Array(repeating: Array(repeating: 0.0, count: n + 2), count: n + 2)
        var dP = P
        P[0][0] = 1
        for k in 1...n {
            for m in 0...k {
                if k == m {
                    let factor = k == 1 ? 1.0 : sqrt(Double(2 * k - 1) / Double(2 * k))
                    P[k][k] = factor * y * P[k - 1][k - 1]
                    dP[k][k] = factor * (y * dP[k - 1][k - 1] - x * P[k - 1][k - 1])
                } else {
                    let k1 = Double(k), m1 = Double(m)
                    let a1 = (2 * k1 - 1) / sqrt(k1 * k1 - m1 * m1)
                    let b1 = k > m + 1 ? sqrt(((k1 - 1) * (k1 - 1) - m1 * m1) / (k1 * k1 - m1 * m1)) : 0
                    P[k][m] = a1 * x * P[k - 1][m] - b1 * (k > m + 1 ? P[k - 2][m] : 0)
                    dP[k][m] = a1 * (x * dP[k - 1][m] + y * P[k - 1][m]) - b1 * (k > m + 1 ? dP[k - 2][m] : 0)
                }
            }
        }
        // North, east and down components in the geocentric frame.
        var bx = 0.0, by = 0.0, bz = 0.0
        for k in 1...n {
            let ratio = pow(re / r, Double(k + 2))
            for m in 0...k {
                let g = model.g[k][m] + dt * model.dg[k][m]
                let h = model.h[k][m] + dt * model.dh[k][m]
                let cm = cos(Double(m) * lon), sm = sin(Double(m) * lon)
                bx -= ratio * (g * cm + h * sm) * dP[k][m]
                by += ratio * Double(m) * (g * sm - h * cm) * P[k][m]
                bz -= ratio * Double(k + 1) * (g * cm + h * sm) * P[k][m]
            }
        }
        by /= cos(phi)
        // Back to geodetic north; east is unchanged.
        let psi = phi - lat
        let north = bx * cos(psi) - bz * sin(psi)
        return atan2(by, north) * 180 / .pi
    }

    private static func parse(_ text: String) -> Model {
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        let epoch = Double(lines.next()!.split(separator: " ")[0])!
        let empty = Array(repeating: Array(repeating: 0.0, count: 14), count: 14)
        var model = Model(epoch: epoch, g: empty, h: empty, dg: empty, dh: empty)
        while let line = lines.next() {
            let v = line.split(separator: " ").compactMap { Double($0) }
            guard v.count == 6 else { continue }
            let k = Int(v[0]), m = Int(v[1])
            model.g[k][m] = v[2]; model.h[k][m] = v[3]; model.dg[k][m] = v[4]; model.dh[k][m] = v[5]
        }
        return model
    }

    private static let wmm2020 = """
    2020.0            WMM-2020        12/10/2019
  1  0  -29404.5       0.0        6.7        0.0
  1  1   -1450.7    4652.9        7.7      -25.1
  2  0   -2500.0       0.0      -11.5        0.0
  2  1    2982.0   -2991.6       -7.1      -30.2
  2  2    1676.8    -734.8       -2.2      -23.9
  3  0    1363.9       0.0        2.8        0.0
  3  1   -2381.0     -82.2       -6.2        5.7
  3  2    1236.2     241.8        3.4       -1.0
  3  3     525.7    -542.9      -12.2        1.1
  4  0     903.1       0.0       -1.1        0.0
  4  1     809.4     282.0       -1.6        0.2
  4  2      86.2    -158.4       -6.0        6.9
  4  3    -309.4     199.8        5.4        3.7
  4  4      47.9    -350.1       -5.5       -5.6
  5  0    -234.4       0.0       -0.3        0.0
  5  1     363.1      47.7        0.6        0.1
  5  2     187.8     208.4       -0.7        2.5
  5  3    -140.7    -121.3        0.1       -0.9
  5  4    -151.2      32.2        1.2        3.0
  5  5      13.7      99.1        1.0        0.5
  6  0      65.9       0.0       -0.6        0.0
  6  1      65.6     -19.1       -0.4        0.1
  6  2      73.0      25.0        0.5       -1.8
  6  3    -121.5      52.7        1.4       -1.4
  6  4     -36.2     -64.4       -1.4        0.9
  6  5      13.5       9.0       -0.0        0.1
  6  6     -64.7      68.1        0.8        1.0
  7  0      80.6       0.0       -0.1        0.0
  7  1     -76.8     -51.4       -0.3        0.5
  7  2      -8.3     -16.8       -0.1        0.6
  7  3      56.5       2.3        0.7       -0.7
  7  4      15.8      23.5        0.2       -0.2
  7  5       6.4      -2.2       -0.5       -1.2
  7  6      -7.2     -27.2       -0.8        0.2
  7  7       9.8      -1.9        1.0        0.3
  8  0      23.6       0.0       -0.1        0.0
  8  1       9.8       8.4        0.1       -0.3
  8  2     -17.5     -15.3       -0.1        0.7
  8  3      -0.4      12.8        0.5       -0.2
  8  4     -21.1     -11.8       -0.1        0.5
  8  5      15.3      14.9        0.4       -0.3
  8  6      13.7       3.6        0.5       -0.5
  8  7     -16.5      -6.9        0.0        0.4
  8  8      -0.3       2.8        0.4        0.1
  9  0       5.0       0.0       -0.1        0.0
  9  1       8.2     -23.3       -0.2       -0.3
  9  2       2.9      11.1       -0.0        0.2
  9  3      -1.4       9.8        0.4       -0.4
  9  4      -1.1      -5.1       -0.3        0.4
  9  5     -13.3      -6.2       -0.0        0.1
  9  6       1.1       7.8        0.3       -0.0
  9  7       8.9       0.4       -0.0       -0.2
  9  8      -9.3      -1.5       -0.0        0.5
  9  9     -11.9       9.7       -0.4        0.2
 10  0      -1.9       0.0        0.0        0.0
 10  1      -6.2       3.4       -0.0       -0.0
 10  2      -0.1      -0.2       -0.0        0.1
 10  3       1.7       3.5        0.2       -0.3
 10  4      -0.9       4.8       -0.1        0.1
 10  5       0.6      -8.6       -0.2       -0.2
 10  6      -0.9      -0.1       -0.0        0.1
 10  7       1.9      -4.2       -0.1       -0.0
 10  8       1.4      -3.4       -0.2       -0.1
 10  9      -2.4      -0.1       -0.1        0.2
 10 10      -3.9      -8.8       -0.0       -0.0
 11  0       3.0       0.0       -0.0        0.0
 11  1      -1.4      -0.0       -0.1       -0.0
 11  2      -2.5       2.6       -0.0        0.1
 11  3       2.4      -0.5        0.0        0.0
 11  4      -0.9      -0.4       -0.0        0.2
 11  5       0.3       0.6       -0.1       -0.0
 11  6      -0.7      -0.2        0.0        0.0
 11  7      -0.1      -1.7       -0.0        0.1
 11  8       1.4      -1.6       -0.1       -0.0
 11  9      -0.6      -3.0       -0.1       -0.1
 11 10       0.2      -2.0       -0.1        0.0
 11 11       3.1      -2.6       -0.1       -0.0
 12  0      -2.0       0.0        0.0        0.0
 12  1      -0.1      -1.2       -0.0       -0.0
 12  2       0.5       0.5       -0.0        0.0
 12  3       1.3       1.3        0.0       -0.1
 12  4      -1.2      -1.8       -0.0        0.1
 12  5       0.7       0.1       -0.0       -0.0
 12  6       0.3       0.7        0.0        0.0
 12  7       0.5      -0.1       -0.0       -0.0
 12  8      -0.2       0.6        0.0        0.1
 12  9      -0.5       0.2       -0.0       -0.0
 12 10       0.1      -0.9       -0.0       -0.0
 12 11      -1.1      -0.0       -0.0        0.0
 12 12      -0.3       0.5       -0.1       -0.1
"""

    private static let wmm2025 = """
    2025.0            WMM-2025     11/13/2024
  1  0  -29351.8       0.0       12.0        0.0
  1  1   -1410.8    4545.4        9.7      -21.5
  2  0   -2556.6       0.0      -11.6        0.0
  2  1    2951.1   -3133.6       -5.2      -27.7
  2  2    1649.3    -815.1       -8.0      -12.1
  3  0    1361.0       0.0       -1.3        0.0
  3  1   -2404.1     -56.6       -4.2        4.0
  3  2    1243.8     237.5        0.4       -0.3
  3  3     453.6    -549.5      -15.6       -4.1
  4  0     895.0       0.0       -1.6        0.0
  4  1     799.5     278.6       -2.4       -1.1
  4  2      55.7    -133.9       -6.0        4.1
  4  3    -281.1     212.0        5.6        1.6
  4  4      12.1    -375.6       -7.0       -4.4
  5  0    -233.2       0.0        0.6        0.0
  5  1     368.9      45.4        1.4       -0.5
  5  2     187.2     220.2        0.0        2.2
  5  3    -138.7    -122.9        0.6        0.4
  5  4    -142.0      43.0        2.2        1.7
  5  5      20.9     106.1        0.9        1.9
  6  0      64.4       0.0       -0.2        0.0
  6  1      63.8     -18.4       -0.4        0.3
  6  2      76.9      16.8        0.9       -1.6
  6  3    -115.7      48.8        1.2       -0.4
  6  4     -40.9     -59.8       -0.9        0.9
  6  5      14.9      10.9        0.3        0.7
  6  6     -60.7      72.7        0.9        0.9
  7  0      79.5       0.0       -0.0        0.0
  7  1     -77.0     -48.9       -0.1        0.6
  7  2      -8.8     -14.4       -0.1        0.5
  7  3      59.3      -1.0        0.5       -0.8
  7  4      15.8      23.4       -0.1        0.0
  7  5       2.5      -7.4       -0.8       -1.0
  7  6     -11.1     -25.1       -0.8        0.6
  7  7      14.2      -2.3        0.8       -0.2
  8  0      23.2       0.0       -0.1        0.0
  8  1      10.8       7.1        0.2       -0.2
  8  2     -17.5     -12.6        0.0        0.5
  8  3       2.0      11.4        0.5       -0.4
  8  4     -21.7      -9.7       -0.1        0.4
  8  5      16.9      12.7        0.3       -0.5
  8  6      15.0       0.7        0.2       -0.6
  8  7     -16.8      -5.2       -0.0        0.3
  8  8       0.9       3.9        0.2        0.2
  9  0       4.6       0.0       -0.0        0.0
  9  1       7.8     -24.8       -0.1       -0.3
  9  2       3.0      12.2        0.1        0.3
  9  3      -0.2       8.3        0.3       -0.3
  9  4      -2.5      -3.3       -0.3        0.3
  9  5     -13.1      -5.2        0.0        0.2
  9  6       2.4       7.2        0.3       -0.1
  9  7       8.6      -0.6       -0.1       -0.2
  9  8      -8.7       0.8        0.1        0.4
  9  9     -12.9      10.0       -0.1        0.1
 10  0      -1.3       0.0        0.1        0.0
 10  1      -6.4       3.3        0.0        0.0
 10  2       0.2       0.0        0.1       -0.0
 10  3       2.0       2.4        0.1       -0.2
 10  4      -1.0       5.3       -0.0        0.1
 10  5      -0.6      -9.1       -0.3       -0.1
 10  6      -0.9       0.4        0.0        0.1
 10  7       1.5      -4.2       -0.1        0.0
 10  8       0.9      -3.8       -0.1       -0.1
 10  9      -2.7       0.9       -0.0        0.2
 10 10      -3.9      -9.1       -0.0       -0.0
 11  0       2.9       0.0        0.0        0.0
 11  1      -1.5       0.0       -0.0       -0.0
 11  2      -2.5       2.9        0.0        0.1
 11  3       2.4      -0.6        0.0       -0.0
 11  4      -0.6       0.2        0.0        0.1
 11  5      -0.1       0.5       -0.1       -0.0
 11  6      -0.6      -0.3        0.0       -0.0
 11  7      -0.1      -1.2       -0.0        0.1
 11  8       1.1      -1.7       -0.1       -0.0
 11  9      -1.0      -2.9       -0.1        0.0
 11 10      -0.2      -1.8       -0.1        0.0
 11 11       2.6      -2.3       -0.1        0.0
 12  0      -2.0       0.0        0.0        0.0
 12  1      -0.2      -1.3        0.0       -0.0
 12  2       0.3       0.7       -0.0        0.0
 12  3       1.2       1.0       -0.0       -0.1
 12  4      -1.3      -1.4       -0.0        0.1
 12  5       0.6      -0.0       -0.0       -0.0
 12  6       0.6       0.6        0.1       -0.0
 12  7       0.5      -0.1       -0.0       -0.0
 12  8      -0.1       0.8        0.0        0.0
 12  9      -0.4       0.1        0.0       -0.0
 12 10      -0.2      -1.0       -0.1       -0.0
 12 11      -1.3       0.1       -0.0        0.0
 12 12      -0.7       0.2       -0.1       -0.1
"""
}
