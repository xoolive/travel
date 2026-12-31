import Foundation
import Testing
@testable import Travel

struct KrigingTests {
    @Test func weights() {
        for w in GridKriging.shared.weights {
            #expect(abs(w.reduce(0, +) - 1) < 1e-9)
        }
    }

    /// A plane is kept within a few hundredths of a cell's step; a constant exactly.
    @Test func planeAndConstant() {
        let ni = 8, nj = 8
        let plane = (0..<(ni * nj)).map { Float(2 * ($0 % ni) + 3 * ($0 / ni)) }
        let constant = [Float](repeating: 5, count: ni * nj)
        for (x, y) in [(3.3, 2.7), (4.5, 4.5), (2.05, 5.9)] {
            let p = plane.withUnsafeBufferPointer { GridKriging.shared.value($0, ni: ni, nj: nj, x: x, y: y) }
            #expect(abs(p - (2 * x + 3 * y)) < 0.15)
            let c = constant.withUnsafeBufferPointer { GridKriging.shared.value($0, ni: ni, nj: nj, x: x, y: y) }
            #expect(abs(c - 5) < 1e-9)
        }
    }
}
