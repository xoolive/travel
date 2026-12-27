import Foundation

/// Coordinates pasted in ⌘G: decimal degrees ("43.604, 1.444",
/// "-33.9 151.2"), degrees and minutes or degrees, minutes and seconds with
/// the hemispheres before or after ("43°36'15"N 1°26'38"E",
/// "N43 36.25 E001 26.63", "43 36 15 N 1 26 38 O": O for ouest), or the
/// compact form of the AIPs ("433615N0012638E"). Latitude first unless the
/// hemispheres say otherwise.
enum CoordinatesText {
    static func parse(_ text: String) -> LatLon? {
        let text = text.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // nothing else than numbers, hemispheres and their separators
        let allowed = CharacterSet(charactersIn: "0123456789+-.,; NSEWO°º˚'’′\"”″:/\t")
        guard !text.isEmpty, text.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        let tokens = tokenize(text)
        let numbers = tokens.filter { if case .number = $0 { true } else { false } }.count
        guard numbers >= 1, numbers <= 6 else { return nil }
        let groups: [(numbers: [String], hemisphere: Character?)]
        if case .hemisphere = tokens.first {
            // N43 36.25 E001 26.63: a hemisphere opens each group
            var all: [(numbers: [String], hemisphere: Character?)] = []
            for token in tokens {
                switch token {
                case .hemisphere(let h): all.append(([], h))
                case .number(let n): all[all.count - 1].numbers.append(n)
                }
            }
            groups = all
        } else if tokens.contains(where: { if case .hemisphere = $0 { true } else { false } }) {
            // 43 36 15 N 1 26 38 E: a hemisphere closes each group
            var all: [(numbers: [String], hemisphere: Character?)] = []
            var current: [String] = []
            for token in tokens {
                switch token {
                case .number(let n): current.append(n)
                case .hemisphere(let h):
                    all.append((current, h))
                    current = []
                }
            }
            guard current.isEmpty else { return nil }
            groups = all
        } else {
            // signed numbers: the halves
            let all = tokens.compactMap { if case .number(let n) = $0 { n } else { nil } }
            guard all.count % 2 == 0 else { return nil }
            groups = [(Array(all.prefix(all.count / 2)), nil), (Array(all.suffix(all.count / 2)), nil)]
        }
        guard groups.count == 2, groups.allSatisfy({ !$0.numbers.isEmpty }) else { return nil }
        let first = groups[0], second = groups[1]
        let firstIsLongitude = first.hemisphere.map { "EWO".contains($0) } ?? false
        if let a = first.hemisphere, let b = second.hemisphere, "NS".contains(a) == "NS".contains(b) { return nil }
        let (lat, lon) = firstIsLongitude ? (second, first) : (first, second)
        guard let latitude = value(lat.numbers, hemisphere: lat.hemisphere, longitude: false),
              let longitude = value(lon.numbers, hemisphere: lon.hemisphere, longitude: true),
              abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        if let h = lat.hemisphere, !"NS".contains(h) { return nil }
        if let h = lon.hemisphere, !"EWO".contains(h) { return nil }
        return LatLon(latitude: latitude, longitude: longitude)
    }

    /// "43.6040°N 1.4440°E".
    static func format(_ position: LatLon) -> String {
        String(format: "%.4f°%@ %.4f°%@", abs(position.latitude), position.latitude >= 0 ? "N" : "S",
               abs(position.longitude), position.longitude >= 0 ? "E" : "W")
    }

    private enum Token {
        case number(String)
        case hemisphere(Character)
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var number = ""
        var previous: Character = " "
        func flush() {
            if !number.isEmpty { tokens.append(.number(number)) }
            number = ""
        }
        for character in text {
            if character.isASCII, character.isNumber {
                number.append(character)
            } else if (character == "." || character == ","), previous.isNumber, !number.contains(".") {
                // a decimal point (or comma) after digits; the comma of
                // "43.6,1.45" separates
                number.append(".")
            } else if (character == "-" || character == "+"), number.isEmpty {
                number.append(character)
            } else if "NSEWO".contains(character) {
                flush()
                tokens.append(.hemisphere(character))
            } else {
                flush()
            }
            previous = character
        }
        flush()
        // "43.6," : a separator after all
        return tokens.map { token in
            if case .number(let n) = token, n.hasSuffix(".") { return .number(String(n.dropLast())) }
            return token
        }
    }

    /// Degrees, minutes, seconds; or a single number in the compact form
    /// (DDMM[SS] for a latitude, DDDMM[SS] for a longitude).
    private static func value(_ numbers: [String], hemisphere: Character?, longitude: Bool) -> Double? {
        var parts = numbers
        var negative = false
        if let first = parts.first, first.hasPrefix("-") || first.hasPrefix("+") {
            negative = first.hasPrefix("-")
            parts[0].removeFirst()
        }
        guard parts.dropFirst().allSatisfy({ !$0.hasPrefix("-") && !$0.hasPrefix("+") }) else { return nil }
        if parts.count == 1, hemisphere != nil {
            let whole = parts[0].split(separator: ".", maxSplits: 1)
            let digits = String(whole[0])
            let fraction = whole.count > 1 ? "." + whole[1] : ""
            let degreeDigits = longitude ? 3 : 2
            if digits.count == degreeDigits + 2 || digits.count == degreeDigits + 4 {
                var rest = Substring(digits)
                let d = String(rest.prefix(degreeDigits)); rest = rest.dropFirst(degreeDigits)
                let m = String(rest.prefix(2)); rest = rest.dropFirst(2)
                parts = rest.isEmpty ? [d, m + fraction] : [d, m, String(rest) + fraction]
            }
        }
        let values = parts.compactMap(Double.init)
        guard values.count == parts.count, (1...3).contains(values.count) else { return nil }
        // a fraction only on the last part; minutes and seconds under 60
        guard parts.dropLast().allSatisfy({ !$0.contains(".") }), values.dropFirst().allSatisfy({ $0 < 60 }) else { return nil }
        var degrees = values[0] + (values.count > 1 ? values[1] / 60 : 0) + (values.count > 2 ? values[2] / 3600 : 0)
        if negative { degrees = -degrees }
        if let h = hemisphere, "SWO".contains(h) {
            guard !negative else { return nil }
            degrees = -degrees
        }
        return degrees
    }
}
