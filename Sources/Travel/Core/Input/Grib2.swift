import Foundation

/// A small GRIB2 reader for the fields of NOAA GFS: regular latitude and
/// longitude grids (grid template 3.0), packed simply (data template 5.0)
/// or with complex packing and spatial differencing (5.2, 5.3), without
/// bitmap. Enough for winds, temperatures and humidities on pressure levels.
enum Grib2 {
    struct Field: Sendable {
        /// GRIB2 discipline, parameter category and number (0, 2, 2 for U).
        var discipline: Int
        var category: Int
        var number: Int
        /// First fixed surface: type (100 isobaric) and value (Pa for it).
        var surfaceType: Int
        var surfaceValue: Double
        /// Reference time of the run, seconds since 1970 (UTC).
        var reference: Double
        /// Forecast time, hours.
        var forecastHours: Int
        var grid: Grid
        /// Row by row, from the first latitude, as the grid's scanning mode says.
        var values: [Float]
    }

    struct Grid: Sendable, Equatable {
        var ni: Int
        var nj: Int
        /// Degrees: first and last latitude and longitude, increments.
        var latitude1: Double
        var longitude1: Double
        var latitude2: Double
        var longitude2: Double
        var di: Double
        var dj: Double
        /// From north to south (scanning mode bit 2 clear).
        var southward: Bool { latitude1 > latitude2 }
    }

    enum Problem: Error {
        case notGrib, unsupported(String), truncated
    }

    /// The messages of a file one after the other: the header of each field
    /// read, its values only when `decode` says so (by discipline, category,
    /// number, surface value).
    static func fields(in data: Data, decode: (Int, Int, Int, Double) -> Bool = { _, _, _, _ in true }) throws -> [Field] {
        var result: [Field] = []
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = 0
            while offset + 16 <= bytes.count {
                guard bytes[offset] == 0x47, bytes[offset + 1] == 0x52, bytes[offset + 2] == 0x49, bytes[offset + 3] == 0x42
                else { throw Problem.notGrib }
                guard bytes[offset + 7] == 2 else { throw Problem.unsupported("GRIB edition \(bytes[offset + 7])") }
                let length = Int(read(bytes, offset + 8, 8))
                guard length > 16, offset + length <= bytes.count else { throw Problem.truncated }
                let message = UnsafeBufferPointer(rebasing: bytes[offset..<(offset + length)])
                if let field = try parse(message, discipline: Int(bytes[offset + 6]), decode: decode) {
                    result.append(field)
                }
                offset += length
            }
        }
        return result
    }

    // MARK: Message

    private static func parse(_ m: UnsafeBufferPointer<UInt8>, discipline: Int,
                              decode: (Int, Int, Int, Double) -> Bool) throws -> Field? {
        var p = 16
        var reference = 0.0
        var grid: Grid?
        var category = 0, number = 0, surfaceType = 0, forecast = 0
        var surfaceValue = 0.0
        var template5 = -1
        var section5: (start: Int, length: Int) = (0, 0)
        var points = 0
        while p + 5 <= m.count {
            if m[p] == 0x37, m[p + 1] == 0x37, m[p + 2] == 0x37, m[p + 3] == 0x37 { break } // "7777"
            let length = Int(read(m, p, 4))
            let section = Int(m[p + 4])
            guard length >= 5, p + length <= m.count else { throw Problem.truncated }
            switch section {
            case 1:
                var c = DateComponents()
                c.timeZone = TimeZone(identifier: "UTC")
                c.year = Int(read(m, p + 12, 2)); c.month = Int(m[p + 14]); c.day = Int(m[p + 15])
                c.hour = Int(m[p + 16]); c.minute = Int(m[p + 17]); c.second = Int(m[p + 18])
                reference = Calendar(identifier: .gregorian).date(from: c)?.timeIntervalSince1970 ?? 0
            case 3:
                let template = Int(read(m, p + 12, 2))
                guard template == 0 else { throw Problem.unsupported("grid template \(template)") }
                func micro(_ at: Int) -> Double { Double(signed(m, at, 4)) / 1e6 }
                grid = Grid(ni: Int(read(m, p + 30, 4)), nj: Int(read(m, p + 34, 4)),
                            latitude1: micro(p + 46), longitude1: micro(p + 50),
                            latitude2: micro(p + 55), longitude2: micro(p + 59),
                            di: micro(p + 63), dj: micro(p + 67))
            case 4:
                let template = Int(read(m, p + 7, 2))
                guard template == 0 || template == 8 else { throw Problem.unsupported("product template \(template)") }
                category = Int(m[p + 9]); number = Int(m[p + 10])
                forecast = Int(read(m, p + 18, 4))
                let unit = Int(m[p + 17])
                if unit == 0 { forecast /= 60 } // minutes
                surfaceType = Int(m[p + 22])
                let scale = Int(signed(m, p + 23, 1))
                surfaceValue = Double(signed(m, p + 24, 4)) / pow(10, Double(scale))
            case 5:
                points = Int(read(m, p + 5, 4))
                template5 = Int(read(m, p + 9, 2))
                section5 = (p, length)
            case 6:
                guard m[p + 5] == 255 else { throw Problem.unsupported("bitmap") }
            case 7:
                guard let grid else { throw Problem.truncated }
                var field = Field(discipline: discipline, category: category, number: number,
                                  surfaceType: surfaceType, surfaceValue: surfaceValue, reference: reference,
                                  forecastHours: forecast, grid: grid, values: [])
                guard decode(discipline, category, number, surfaceValue) else { return field }
                let data = UnsafeBufferPointer(rebasing: m[(p + 5)..<(p + length)])
                let s5 = UnsafeBufferPointer(rebasing: m[section5.start..<(section5.start + section5.length)])
                switch template5 {
                case 0: field.values = try simple(s5, data, points: points)
                case 2, 3: field.values = try complex(s5, data, points: points, spatial: template5 == 3)
                default: throw Problem.unsupported("data template \(template5)")
                }
                return field
            default: break
            }
            p += length
        }
        return nil
    }

    // MARK: Packing

    /// R, E, D and the bits per value, common to templates 5.0, 5.2, 5.3.
    private static func scaling(_ s5: UnsafeBufferPointer<UInt8>) -> (r: Float, e: Int, d: Int, bits: Int) {
        let r = Float(bitPattern: UInt32(read(s5, 11, 4)))
        return (r, Int(signed(s5, 15, 2)), Int(signed(s5, 17, 2)), Int(s5[19]))
    }

    private static func simple(_ s5: UnsafeBufferPointer<UInt8>, _ data: UnsafeBufferPointer<UInt8>, points: Int) throws -> [Float] {
        let (r, e, d, bits) = scaling(s5)
        let binary = Float(pow(2, Double(e))), decimal = Float(pow(10, Double(-d)))
        guard bits > 0 else { return [Float](repeating: r * decimal, count: points) }
        var reader = BitReader(data)
        var values = [Float](repeating: 0, count: points)
        for k in 0..<points {
            values[k] = (r + Float(try reader.next(bits)) * binary) * decimal
        }
        return values
    }

    /// Complex packing (5.2) and with spatial differencing (5.3), as NCEP's
    /// g2clib `comunpack`.
    private static func complex(_ s5: UnsafeBufferPointer<UInt8>, _ data: UnsafeBufferPointer<UInt8>,
                                points: Int, spatial: Bool) throws -> [Float] {
        let (r, e, d, bits) = scaling(s5)
        let missing = Int(s5[22])
        guard missing == 0 else { throw Problem.unsupported("missing values in complex packing") }
        let groups = Int(read(s5, 31, 4))
        let widthReference = Int(s5[35]), widthBits = Int(s5[36])
        let lengthReference = Int(read(s5, 37, 4)), lengthIncrement = Int(s5[41])
        let lastLength = Int(read(s5, 42, 4)), lengthBits = Int(s5[46])
        let order = spatial ? Int(s5[47]) : 0
        let extraBytes = spatial ? Int(s5[48]) : 0

        var reader = BitReader(data)
        // The first values and the minimum of the differences.
        var firsts: [Int] = []
        var minimum = 0
        if order > 0 {
            for _ in 0..<order { firsts.append(try reader.signedMagnitude(extraBytes * 8)) }
            minimum = try reader.signedMagnitude(extraBytes * 8)
        }
        reader.align()
        var references = [Int](repeating: 0, count: groups)
        if bits > 0 { for g in 0..<groups { references[g] = Int(try reader.next(bits)) } }
        reader.align()
        var widths = [Int](repeating: widthReference, count: groups)
        if widthBits > 0 { for g in 0..<groups { widths[g] += Int(try reader.next(widthBits)) } }
        reader.align()
        var lengths = [Int](repeating: lengthReference, count: groups)
        if lengthBits > 0 { for g in 0..<groups { lengths[g] += Int(try reader.next(lengthBits)) * lengthIncrement } }
        else { for g in 0..<groups { lengths[g] = lengthReference } }
        if groups > 0 { lengths[groups - 1] = lastLength }
        reader.align()

        var ints = [Int](repeating: 0, count: points)
        var k = 0
        for g in 0..<groups {
            let width = widths[g], reference = references[g]
            for _ in 0..<lengths[g] where k < points {
                ints[k] = reference + (width > 0 ? Int(try reader.next(width)) : 0)
                k += 1
            }
        }
        guard k == points else { throw Problem.truncated }

        if order == 1, points > 0 {
            ints[0] = firsts[0]
            for i in 1..<points { ints[i] += minimum + ints[i - 1] }
        } else if order == 2, points > 1 {
            ints[0] = firsts[0]; ints[1] = firsts[1]
            for i in 2..<points { ints[i] += minimum + 2 * ints[i - 1] - ints[i - 2] }
        }
        let binary = Double(pow(2, Double(e))), decimal = pow(10, Double(-d))
        let base = Double(r)
        return ints.map { Float((base + Double($0) * binary) * decimal) }
    }

    // MARK: Bytes

    private static func read(_ b: UnsafeBufferPointer<UInt8>, _ at: Int, _ count: Int) -> UInt64 {
        var value: UInt64 = 0
        for k in 0..<count { value = value << 8 | UInt64(b[at + k]) }
        return value
    }

    /// Signed by its first bit (GRIB's sign and magnitude), not two's complement.
    private static func signed(_ b: UnsafeBufferPointer<UInt8>, _ at: Int, _ count: Int) -> Int64 {
        let value = read(b, at, count)
        let sign = UInt64(1) << (count * 8 - 1)
        return value & sign != 0 ? -Int64(value & (sign - 1)) : Int64(value)
    }

    private struct BitReader {
        let bytes: UnsafeBufferPointer<UInt8>
        var bit = 0

        init(_ bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

        mutating func next(_ count: Int) throws -> UInt64 {
            guard count > 0 else { return 0 }
            guard (bit + count + 7) / 8 <= bytes.count else { throw Problem.truncated }
            var value: UInt64 = 0
            var remaining = count
            while remaining > 0 {
                let byte = bytes[bit >> 3]
                let used = bit & 7
                let take = min(8 - used, remaining)
                let part = (UInt64(byte) >> UInt64(8 - used - take)) & ((1 << UInt64(take)) - 1)
                value = value << UInt64(take) | part
                remaining -= take
                bit += take
            }
            return value
        }

        mutating func signedMagnitude(_ count: Int) throws -> Int {
            let value = try next(count)
            let sign = UInt64(1) << UInt64(count - 1)
            return value & sign != 0 ? -Int(value & (sign - 1)) : Int(value)
        }

        mutating func align() { bit = (bit + 7) & ~7 }
    }
}
