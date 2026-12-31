import Foundation

/// Ordinary kriging on a regular grid, from the 4 × 4 nodes around a
/// point: an exponential covariance of a few cells' range, no nugget (the
/// nodes are kept as they are). On a regular grid the weights depend only
/// on where the point falls in its cell: they are solved once for a
/// 16 × 16 subdivision of the cell, and looked up.
struct GridKriging: Sendable {
    /// Subdivisions of a cell, each way.
    static let steps = 16
    /// The 16 weights of each subdivision, row by row of the 4 × 4 nodes.
    let weights: [[Double]]

    static let shared = GridKriging(range: 3)

    /// `range`: the covariance's practical range, in cells.
    init(range: Double) {
        let nodes: [(x: Double, y: Double)] = (0..<16).map { k -> (x: Double, y: Double) in
            let column = k % 4 - 1, row = k / 4 - 1
            return (Double(column), Double(row))
        }
        func covariance(_ h: Double) -> Double { exp(-3 * h / range) }
        var table: [[Double]] = []
        for sy in 0..<Self.steps {
            for sx in 0..<Self.steps {
                let px = (Double(sx) + 0.5) / Double(Self.steps), py = (Double(sy) + 0.5) / Double(Self.steps)
                // [C 1; 1ᵀ 0] [w; μ] = [c₀; 1]
                var a = [[Double]](repeating: [Double](repeating: 0, count: 18), count: 17)
                for i in 0..<16 {
                    for j in 0..<16 {
                        a[i][j] = covariance(hypot(nodes[i].x - nodes[j].x, nodes[i].y - nodes[j].y))
                    }
                    a[i][16] = 1
                    a[16][i] = 1
                    a[i][17] = covariance(hypot(nodes[i].x - px, nodes[i].y - py))
                }
                a[16][17] = 1
                table.append(Array(Self.solve(a).prefix(16)))
            }
        }
        weights = table
    }

    /// Gaussian elimination with partial pivoting of an augmented matrix.
    private static func solve(_ matrix: [[Double]]) -> [Double] {
        var a = matrix
        let n = a.count
        for k in 0..<n {
            let pivot = (k..<n).max { abs(a[$0][k]) < abs(a[$1][k]) }!
            a.swapAt(k, pivot)
            for i in (k + 1)..<n where a[k][k] != 0 {
                let f = a[i][k] / a[k][k]
                if f == 0 { continue }
                for j in k...n { a[i][j] -= f * a[k][j] }
            }
        }
        var x = [Double](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var sum = a[i][n]
            for j in (i + 1)..<n { sum -= a[i][j] * x[j] }
            x[i] = a[i][i] == 0 ? 0 : sum / a[i][i]
        }
        return x
    }

    /// The kriged value at fractional grid coordinates (x along a row,
    /// wrapping; y down the rows, clamped). The weights are blended
    /// between the four subdivisions around the point: no steps.
    func value(_ values: UnsafeBufferPointer<Float>, ni: Int, nj: Int, x: Double, y: Double) -> Double {
        let i0 = Int(x.rounded(.down)), j0 = Int(y.rounded(.down))
        let n = Double(Self.steps)
        let u = min(n - 1, max(0, (x - Double(i0)) * n - 0.5)), v = min(n - 1, max(0, (y - Double(j0)) * n - 0.5))
        let s0 = Int(u), t0 = Int(v)
        let s1 = min(Self.steps - 1, s0 + 1), t1 = min(Self.steps - 1, t0 + 1)
        let fu = u - Double(s0), fv = v - Double(t0)
        let w00 = weights[t0 * Self.steps + s0], w01 = weights[t0 * Self.steps + s1]
        let w10 = weights[t1 * Self.steps + s0], w11 = weights[t1 * Self.steps + s1]
        var sum = 0.0
        for dy in 0..<4 {
            let j = min(nj - 1, max(0, j0 + dy - 1))
            for dx in 0..<4 {
                var i = (i0 + dx - 1) % ni
                if i < 0 { i += ni }
                let k = dy * 4 + dx
                let w = (w00[k] * (1 - fu) + w01[k] * fu) * (1 - fv) + (w10[k] * (1 - fu) + w11[k] * fu) * fv
                sum += w * Double(values[j * ni + i])
            }
        }
        return sum
    }
}
