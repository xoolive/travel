import Foundation

/// Edge bundling of trajectories, after the 30 Day Map Challenge 2026,
/// day 27 (xoolive on Observable), on the CPU: each point is pulled towards
/// where more trajectories pass in the same direction (within `radius`, at
/// most `angle` apart), sideways only, step by step, its ends fixed, until
/// the traffic gathers into streams. Then each segment is given the number
/// of flights its stream carries.
///
/// Computed in Web Mercator units (0…1 over the world, y down), each
/// distance scaled by the latitude, as the notebook does.
enum Bundling {
    struct Settings: Sendable, Codable, Equatable {
        /// Kilometres.
        var radius = 40.0
        /// Degrees between directions pulled together.
        var angle = 90.0
        var iterations = 30
        /// Pulled towards the neighbours' midpoint by this much each step.
        var smooth = 0.85
        /// Kilometres between resampled points.
        var spacing = 10.0
        /// A point moves only where the traffic going its way is this many
        /// times what its own trail makes: a lone trail stays put (else the
        /// noise of its own density makes it zigzag).
        var alone = 1.3
        /// Smoothing passes after bundling (ends fixed).
        var finalSmoothing = 3
    }

    /// Trajectories resampled (`seed`), bundled (`bundled`), in Mercator
    /// units; `count[i][j]`: flights along segment j of trail i.
    struct Result: Sendable {
        /// Kilometres between seed stations, except for the final segment.
        let spacing: Double
        var seed: [[Point]]
        var bundled: [[Point]]
        var count: [[Int]]
        var maxCount: Int
    }

    struct Point: Sendable, Equatable {
        var x: Double
        var y: Double
    }

    static let earthKm = 40_075.016_686

    static func mercator(_ p: LatLon) -> Point {
        let lat = max(-85, min(85, p.latitude)) * .pi / 180
        return Point(x: (p.longitude + 180) / 360, y: (1 - log(tan(lat) + 1 / cos(lat)) / .pi) / 2)
    }

    /// Kilometres in one Mercator unit at this point.
    private static func kmPerUnit(_ p: Point) -> Double {
        earthKm / cosh(.pi * (1 - 2 * p.y))
    }

    /// Points every `spacing` km along the trail, both ends kept, as the
    /// day 27 pipeline's to_trails.py does; longitudes unwrapped, so that a
    /// trail across the antimeridian stays in one piece (x beyond 0…1).
    /// Empty when the trail is shorter than `spacing`.
    static func resample(_ trail: [LatLon], spacing: Double) -> [Point] {
        guard trail.count >= 2 else { return [] }
        let step = spacing * 1000
        var lengths = [0.0]
        for n in 1..<trail.count { lengths.append(lengths[n - 1] + Geo.distance(trail[n - 1], trail[n])) }
        guard let total = lengths.last, total >= step else { return [] }
        var stations = Array(stride(from: 0, to: total, by: step))
        stations.append(total)
        var result: [Point] = []
        var n = 1
        for s in stations {
            while n < trail.count - 1, lengths[n] < s { n += 1 }
            let span = lengths[n] - lengths[n - 1]
            let f = span > 0 ? max(0, min(1, (s - lengths[n - 1]) / span)) : 0
            result.append(mercator(Geo.interpolate(trail[n - 1], trail[n], fraction: f)))
        }
        var shift = 0.0
        for i in result.indices.dropFirst() {
            let d = result[i].x + shift - result[i - 1].x
            if d > 0.5 { shift -= 1 } else if d < -0.5 { shift += 1 }
            result[i].x += shift
        }
        return result
    }

    /// Blocking: a second or so for a few hundred flights.
    static func bundle(_ trails: [[LatLon]], settings: Settings = Settings()) -> Result {
        let seed = trails.map { resample($0, spacing: settings.spacing) }
        // Flattened: point i of the whole set, its trail and index.
        var owner: [Int] = [], index: [Int] = []
        for (t, trail) in seed.enumerated() {
            for j in trail.indices {
                owner.append(t)
                index.append(j)
            }
        }
        let seedFlat = seed.flatMap { $0 }
        var offsets: [Int] = []
        var total = 0
        for trail in seed {
            offsets.append(total)
            total += trail.count
        }
        // Directions along the seed.
        let direction: [Point] = (0..<total).map { i in
            let t = owner[i], j = index[i], trail = seed[t]
            let a = trail[max(0, j - 1)], b = trail[min(trail.count - 1, j + 1)]
            let dx = b.x - a.x, dy = b.y - a.y, norm = max(hypot(dx, dy), 1e-15)
            return Point(x: dx / norm, y: dy / norm)
        }
        let scale = seedFlat.map(kmPerUnit)
        let cosAngle = cos(settings.angle * .pi / 180)
        var state = seedFlat
        let neighbours = (0..<total).map { i in
            let j = index[i], n = seed[owner[i]].count
            return (j == 0 ? i : i - 1, j == n - 1 ? i : i + 1)
        }
        let gpu = BundlingGPU.run(seed: seedFlat, direction: direction, neighbours: neighbours, settings: settings)
        if var gpu {
            // Single precision on the GPU: the ends exactly where they were.
            for i in 0..<total where neighbours[i].0 == i || neighbours[i].1 == i { gpu[i] = seedFlat[i] }
            state = gpu
        }

        for iteration in 0..<(gpu == nil ? settings.iterations : 0) {
            let progress = Double(iteration) / Double(max(1, settings.iterations - 1))
            let radiusKm = settings.radius * pow(0.4, progress)
            let grid = Grid(state, cellKm: radiusKm)
            var next = state
            for i in 0..<total {
                let t = owner[i], j = index[i], n = seed[t].count
                if j == 0 || j == n - 1 { continue }
                let p = state[i], k = scale[i]
                let h = radiusKm / k  // radius in units here
                // Mean shift towards the neighbours going the same way.
                var sx = 0.0, sy = 0.0, sw = 0.0
                grid.near(p, radius: h) { q in
                    guard owner[q] != t else { return }
                    let d = direction[i], e = direction[q]
                    guard d.x * e.x + d.y * e.y >= cosAngle else { return }
                    let dx = state[q].x - p.x, dy = state[q].y - p.y
                    let r = (dx * dx + dy * dy) / (h * h)
                    guard r < 1 else { return }
                    let w = (1 - r) * (1 - r)
                    sx += w * dx
                    sy += w * dy
                    sw += w
                }
                var move = Point(x: 0, y: 0)
                if sw > 0 {
                    // Weighted by how many pull: a lone neighbour moves it less.
                    let gain = min(1, sw / 2)
                    move = Point(x: sx / sw * 0.5 * gain, y: sy / sw * 0.5 * gain)
                }
                // Sideways only: across the trajectory here.
                let prev = state[i - 1], following = state[i + 1]
                var tx = following.x - prev.x, ty = following.y - prev.y
                let tl = hypot(tx, ty)
                if tl > 1e-15 {
                    tx /= tl
                    ty /= tl
                    let along = move.x * tx + move.y * ty
                    move.x -= along * tx
                    move.y -= along * ty
                }
                let mid = Point(x: (prev.x + following.x) / 2, y: (prev.y + following.y) / 2)
                var proposed = Point(x: p.x + move.x + settings.smooth * (mid.x - p.x),
                                     y: p.y + move.y + settings.smooth * (mid.y - p.y))
                // Never further than 0.8 radius from where it was.
                let s = seedFlat[i], maxDrift = settings.radius * 0.8 / k
                let dx = proposed.x - s.x, dy = proposed.y - s.y, dl = hypot(dx, dy)
                if dl > maxDrift {
                    proposed = Point(x: s.x + dx * maxDrift / dl, y: s.y + dy * maxDrift / dl)
                }
                next[i] = proposed
            }
            state = next
        }

        // A few smoothing passes, the ends fixed.
        for _ in 0..<settings.finalSmoothing {
            var next = state
            for i in 0..<total where neighbours[i].0 != i && neighbours[i].1 != i {
                let a = state[neighbours[i].0], b = state[neighbours[i].1], p = state[i]
                next[i] = Point(x: (a.x + 2 * p.x + b.x) / 4, y: (a.y + 2 * p.y + b.y) / 4)
            }
            state = next
        }

        // Flights along each segment: distinct trails near its middle.
        let countKm = max(4, settings.radius * 0.25)
        let grid = Grid(state, cellKm: countKm)
        var count: [[Int]] = []
        var maxCount = 1
        for (t, trail) in seed.enumerated() {
            var counts: [Int] = []
            for j in 0..<max(0, trail.count - 1) {
                let a = state[offsets[t] + j], b = state[offsets[t] + j + 1]
                let mid = Point(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                let h = countKm / kmPerUnit(mid)
                var seen = Set<Int>()
                grid.near(mid, radius: h) { q in
                    let dx = state[q].x - mid.x, dy = state[q].y - mid.y
                    if dx * dx + dy * dy < h * h { seen.insert(owner[q]) }
                }
                seen.insert(t)
                counts.append(seen.count)
                maxCount = max(maxCount, seen.count)
            }
            count.append(counts)
        }
        let bundled = seed.indices.map { t in Array(state[offsets[t]..<(offsets[t] + seed[t].count)]) }
        return Result(spacing: settings.spacing, seed: seed, bundled: bundled, count: count, maxCount: maxCount)
    }

    /// Points hashed in cells of `cellKm` at the equator; a query looks as
    /// many cells around as the latitude stretches the radius.
    private struct Grid {
        let points: [Point]
        let cell: Double
        var cells: [Int64: [Int]] = [:]

        init(_ points: [Point], cellKm: Double) {
            self.points = points
            cell = cellKm / earthKm
            for (i, p) in points.enumerated() { cells[key(Int(floor(p.x / cell)), Int(floor(p.y / cell))), default: []].append(i) }
        }

        private func key(_ cx: Int, _ cy: Int) -> Int64 { Int64(cx) << 32 | Int64(UInt32(bitPattern: Int32(truncatingIfNeeded: cy))) }

        func near(_ p: Point, radius: Double, _ visit: (Int) -> Void) {
            let r = Int((radius / cell).rounded(.up))
            let cx = Int(floor(p.x / cell)), cy = Int(floor(p.y / cell))
            for x in (cx - r)...(cx + r) {
                for y in (cy - r)...(cy + r) {
                    guard let list = cells[key(x, y)] else { continue }
                    for q in list { visit(q) }
                }
            }
        }
    }
}
