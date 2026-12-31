import Foundation

/// Whether an aircraft leaves a contrail, by the Schmidt–Appleman
/// criterion (Schumann 1996): the exhaust mixes with ambient air along a
/// straight line in the (temperature, water vapour pressure) plane, of
/// slope G; a contrail forms if that line reaches saturation over liquid
/// water. It persists if the ambient air is supersaturated over ice.
enum Contrails {
    enum Kind: Int, Sendable {
        case none
        /// Forms, then evaporates: the air is not supersaturated over ice.
        case shortLived
        /// Forms and persists (ice-supersaturated air).
        case persistent
    }

    /// Kerosene: water emission index (kg/kg) and specific combustion heat (J/kg).
    static let emissionIndex = 1.23
    static let combustionHeat = 43.2e6
    /// Specific heat of air at constant pressure (J/kg/K), ratio of the
    /// molar masses of water and air.
    static let cp = 1004.0
    static let epsilon = 0.622

    /// Slope of the mixing line (Pa/K) at a pressure (Pa) for an overall
    /// propulsion efficiency η (0.3 for older engines, 0.4 for recent ones).
    static func slope(pressure: Double, efficiency: Double) -> Double {
        emissionIndex * cp * pressure / (epsilon * combustionHeat * (1 - efficiency))
    }

    /// Saturation vapour pressure over liquid water and over ice (Pa), Sonntag (1994).
    static func saturationWater(_ t: Double) -> Double {
        exp(-6096.9385 / t + 21.2409642 - 2.711193e-2 * t + 1.673952e-5 * t * t + 2.433502 * log(t))
    }

    static func saturationIce(_ t: Double) -> Double {
        exp(-6024.5282 / t + 29.32707 + 1.0613868e-2 * t - 1.3198825e-5 * t * t - 0.49382577 * log(t))
    }

    private static func saturationWaterSlope(_ t: Double) -> Double {
        saturationWater(t) * (6096.9385 / (t * t) - 2.711193e-2 + 2 * 1.673952e-5 * t + 2.433502 / t)
    }

    /// Threshold for a contrail in saturated air: where the saturation
    /// curve over water has the slope of the mixing line (K).
    static func maximumThreshold(slope g: Double) -> Double {
        var low = 180.0, high = 290.0
        for _ in 0..<60 {
            let middle = (low + high) / 2
            if saturationWaterSlope(middle) < g { low = middle } else { high = middle }
        }
        return (low + high) / 2
    }

    /// Vapour pressure (Pa) from a relative humidity (%) as NCEP's GFS
    /// gives it: over water above 0 °C, over ice below −20 °C, blended
    /// between.
    static func vapourPressure(temperature t: Double, gfsHumidity rh: Double) -> Double {
        let ice = min(1, max(0, (273.15 - t) / 20))
        let saturation = saturationWater(t) * (1 - ice) + saturationIce(t) * ice
        return max(0, rh) / 100 * saturation
    }

    /// The criterion at one pressure: its mixing line computed once.
    struct Criterion: Sendable {
        let slope: Double
        let threshold: Double
        let saturationAtThreshold: Double

        init(pressure: Double, efficiency: Double = 0.3) {
            slope = Contrails.slope(pressure: pressure, efficiency: efficiency)
            threshold = Contrails.maximumThreshold(slope: slope)
            saturationAtThreshold = Contrails.saturationWater(threshold)
        }

        /// The contrail of an aircraft in air at a temperature (K) and
        /// vapour pressure (Pa).
        func kind(temperature t: Double, vapourPressure e: Double) -> Kind {
            // The mixing line from the ambient air, at its closest to saturation.
            let reaches = t < threshold
                ? e + slope * (threshold - t) >= saturationAtThreshold
                : e >= Contrails.saturationWater(t)
            guard reaches else { return .none }
            return e >= Contrails.saturationIce(t) ? .persistent : .shortLived
        }

        /// How far the air is from each threshold, continuous (to be
        /// interpolated): the mixing line's excess over saturation, in
        /// kelvins of the line (≥ 0: a contrail forms), and the relative
        /// humidity over ice above 100 % (≥ 0: it persists).
        func margins(temperature t: Double, vapourPressure e: Double) -> (formation: Double, persistence: Double) {
            let formation = t < threshold
                ? (e + slope * (threshold - t) - saturationAtThreshold) / slope
                : (e - Contrails.saturationWater(t)) / slope
            return (formation, 100 * e / Contrails.saturationIce(t) - 100)
        }
    }

    static func kind(temperature t: Double, vapourPressure e: Double, pressure p: Double, efficiency: Double = 0.3) -> Kind {
        Criterion(pressure: p, efficiency: efficiency).kind(temperature: t, vapourPressure: e)
    }
}
