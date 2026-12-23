/// How a written number is read aloud, which decides the vowels of the suffix after it.
enum TurkishNumeralReading {
    private static let ones = ["", "bir", "iki", "üç", "dört", "beş", "altı", "yedi", "sekiz", "dokuz"]
    private static let tens = ["", "on", "yirmi", "otuz", "kırk", "elli", "altmış", "yetmiş", "seksen", "doksan"]

    /// The last word of `stem` when read in Turkish: `2024` gives `dört`, `1.000` gives `bin`, `10:30` gives
    /// `otuz`. Returns `nil` when `stem` is not made of digits and separators.
    static func lastWord(of stem: String) -> String? {
        guard stem.first?.isNumber == true,
              stem.allSatisfy({ ("0"..."9").contains($0) || ".,:".contains($0) }) else {
            return nil
        }

        // `10:00` is read as `on`.
        var part = stem[...]
        while let colon = part.lastIndex(of: ":") {
            let minutes = part[part.index(after: colon)...]
            part = minutes.allSatisfy({ $0 == "0" }) ? part[..<colon] : minutes
        }
        if let comma = part.lastIndex(of: ",") {
            part = part[part.index(after: comma)...]
        }

        // Dots group thousands (`1.000`) or separate the parts of a date or version (`15.03.2024`, `17.4`).
        let groups = part.split(separator: ".")
        let isGrouped = groups.count > 1 && groups[0].count <= 3 && groups.dropFirst().allSatisfy { $0.count == 3 }
        let digits = isGrouped ? groups.joined() : String(groups.last ?? "")
        guard let lastNonZero = digits.lastIndex(where: { $0 != "0" }) else {
            return digits.isEmpty ? nil : "sıfır"
        }

        let digit = digits[lastNonZero].wholeNumberValue ?? 0
        switch digits.distance(from: lastNonZero, to: digits.endIndex) - 1 {
        case 0: return ones[digit]
        case 1: return tens[digit]
        case 2: return "yüz"
        case 3...5: return "bin"
        case 6...8: return "milyon"
        case 9...11: return "milyar"
        default: return nil
        }
    }
}
