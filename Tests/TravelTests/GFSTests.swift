import Foundation
import Testing
@testable import Travel

struct GFSTests {
    /// The 250 hPa lines of the index of gfs.t00z.pgrb2.0p25.f006, 25 December 2026.
    private let index = """
        269:202283651:d=2026122500:HGT:250 mb:6 hour fcst:
        270:203021807:d=2026122500:TMP:250 mb:6 hour fcst:
        271:203764494:d=2026122500:RH:250 mb:6 hour fcst:
        272:204563634:d=2026122500:TCDC:250 mb:6 hour fcst:
        273:204976620:d=2026122500:SPFH:250 mb:6 hour fcst:
        274:206157736:d=2026122500:VVEL:250 mb:6 hour fcst:
        275:207243847:d=2026122500:DZDT:250 mb:6 hour fcst:
        276:208333302:d=2026122500:UGRD:250 mb:6 hour fcst:
        277:208923463:d=2026122500:VGRD:250 mb:6 hour fcst:
        278:209517856:d=2026122500:ABSV:250 mb:6 hour fcst:
        279:210457638:d=2026122500:UGRD:255 mb:6 hour fcst:
        """

    @Test func wantedFieldsInAdjacentRanges() throws {
        let ranges = try #require(GFS.ranges(index: index))
        // T and RH together, U and V together; the other fields left out.
        #expect(ranges == [203_021_807..<204_563_634, 208_333_302..<209_517_856])
    }

    @Test func fileNamesOfASteps() throws {
        let run = try #require(ISO8601DateFormatter().date(from: "2026-12-25T12:00:00Z")).timeIntervalSince1970
        let step = GFS.Step(run: run, hour: 3)
        #expect(step.remote.absoluteString
            == "https://noaa-gfs-bdp-pds.s3.amazonaws.com/gfs.20261225/12/atmos/gfs.t12z.pgrb2.0p25.f003")
        #expect(step.local.lastPathComponent == "gfs.t12z.pgrb2.0p25.f003.grib2")
        #expect(GFS.Step(local: step.local) == step)
    }

    @Test func aDayIsEightTimesAndTheLatestForecast() throws {
        let day = try #require(ISO8601DateFormatter().date(from: "2026-12-26T00:00:00Z")).timeIntervalSince1970
        // At 17:00, the 12z run is the latest out.
        let steps = GFS.steps(forDayOf: day + 17 * 3600, latestRun: day + 12 * 3600)
        #expect(steps.count == 9)
        #expect(steps.map(\.valid).max() == day + 24 * 3600)
        // A day gone by: its eight times.
        #expect(GFS.steps(forDayOf: day - 3600, latestRun: day + 12 * 3600).count == 8)
    }

    @Test func theAnalysisRatherThanAForecast() {
        let forecast = GFS.Step(run: 0, hour: 6), analysis = GFS.Step(run: 21600, hour: 0)
        #expect(GFS.nearest(21600, in: [forecast, analysis]) == analysis)
        #expect(GFS.nearest(30000, in: [analysis]) == nil)
    }

    @Test func windBetweenGridPointsAndAcrossTheMeridian() {
        // 4 × 3 points, 90° apart: u is the longitude index, v the row.
        let grid = Grib2.Grid(ni: 4, nj: 3, latitude1: 90, longitude1: 0, latitude2: -90, longitude2: 270, di: 90, dj: 90)
        let u: [Float] = [0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3]
        let v: [Float] = [0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2]
        let field = WindField(step: GFS.Step(run: 0, hour: 0), hPa: 250, grid: grid, u: u, v: v)
        let middle = field.wind(latitude: 45, longitude: 45)
        #expect(abs(middle.u - 0.5) < 1e-9 && abs(middle.v - 0.5) < 1e-9)
        // Between 270° (3) and 360° (0 again).
        #expect(abs(field.wind(latitude: 0, longitude: -45).u - 1.5) < 1e-9)
    }
}
