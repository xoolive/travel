import Foundation

extension String {
    /// The names of the AIRAC data, in capitals, in title case:
    /// "NICE HOPITAL L'ARCHET 2" → "Nice Hopital L'Archet 2",
    /// "SAINT-ETIENNE BOUTHEON" → "Saint-Etienne Boutheon". A capital after a
    /// space, a hyphen, a slash, a parenthesis, and after an elided letter
    /// (L', D'), not otherwise ("AIRMAN'S" → "Airman's"; "2ND" → "2nd").
    var titleCased: String {
        var result = ""
        result.reserveCapacity(count)
        // letters since the last word boundary
        var run = 0
        var capital = true
        for character in lowercased() {
            if character.isLetter {
                result.append(capital ? Character(String(character).uppercased()) : character)
                capital = false
                run += 1
            } else {
                result.append(character)
                if character == "'" || character == "’" {
                    capital = run == 1
                } else {
                    capital = " -/(\t".contains(character)
                }
                if !character.isNumber { run = 0 } else { capital = false }
            }
        }
        return result
    }
}
