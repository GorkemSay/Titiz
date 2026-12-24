import Foundation

/// Judges how a word is probably spelled from its letters alone, for names and words that no list has.
///
/// Decides from left to right whether each `c g i o s u` is `ç ğ ı ö ş ü`, from the letters around it and the vowels
/// chosen so far. Trained by `scripts/train-letter-model.cpp`; the features must match that file.
public struct LetterModel: Sendable {
    private static let beamWidth = 8
    private static let windows: [(left: Int, right: Int)] = [
        (0, 2), (2, 0), (1, 1), (0, 3), (3, 0), (1, 2), (2, 1), (2, 2), (1, 3), (3, 1), (0, 5),
        (5, 0), (3, 2), (2, 3), (3, 3), (1, 5), (5, 1), (4, 2), (2, 4), (4, 4), (6, 6)
    ]

    private let weights: HashedWeights

    public static func loadBundled() throws -> LetterModel {
        LetterModel(weights: try HashedWeights.loadBundled("letter_model", magic: "TZLT"))
    }

    private struct Letter {
        /// `a-z`, or `?` for any other letter.
        let folded: UInt8
        /// Whether the typed letter is one of `ç ğ ı ö ş ü`.
        let isMarked: Bool
        let typed: Character
        /// What the letter may become instead.
        let alternative: Character?
    }

    private struct Beam {
        var word: [Character] = []
        var lastVowel: UInt64 = 0
        var vowelBefore: UInt64 = 0
        var score = 0.0

        mutating func append(_ character: Character, folded: UInt8, isMarked: Bool) {
            word.append(character)
            if "aeiou".utf8.contains(folded) {
                vowelBefore = lastVowel
                lastVowel = 2 * UInt64(folded) + (isMarked ? 1 : 0)
            }
        }
    }

    /// The most likely spellings of `typed`, best first. Turkish characters that were typed stay.
    func likelySpellings(of typed: String, count: Int) -> [String] {
        let letters = Self.letters(of: typed)
        let padded = Self.padded(letters)
        let isCapitalized = typed.first?.isUppercase == true
        return weights.read { weight in
            var beams = [Beam()]
            for (position, letter) in letters.enumerated() {
                var next: [Beam] = []
                for var beam in beams {
                    guard let alternative = letter.alternative else {
                        beam.append(letter.typed, folded: letter.folded, isMarked: letter.isMarked)
                        next.append(beam)
                        continue
                    }
                    let odds = Self.logOdds(at: position, padded, beam, isCapitalized, weight)
                    for (character, isMarked) in [(letter.typed, letter.isMarked), (alternative, !letter.isMarked)] {
                        var branch = beam
                        branch.score -= log1p(exp(isMarked ? -odds : odds))
                        branch.append(character, folded: letter.folded, isMarked: isMarked)
                        next.append(branch)
                    }
                }
                beams = Array(next.sorted { $0.score > $1.score }.prefix(Self.beamWidth))
            }
            return beams.prefix(count).map { String($0.word) }
        }
    }

    /// Log probability of `word` among all words with the same ASCII letters.
    func score(of word: String) -> Double {
        let letters = Self.letters(of: word)
        let padded = Self.padded(letters)
        let isCapitalized = word.first?.isUppercase == true
        return weights.read { weight in
            var beam = Beam()
            for (position, letter) in letters.enumerated() {
                if "cgiosu".utf8.contains(letter.folded) {
                    let odds = Self.logOdds(at: position, padded, beam, isCapitalized, weight)
                    beam.score -= log1p(exp(letter.isMarked ? -odds : odds))
                }
                beam.append(letter.typed, folded: letter.folded, isMarked: letter.isMarked)
            }
            return beam.score
        }
    }

    private static func letters(of word: String) -> [Letter] {
        word.map { character in
            let (folded, isMarked): (Character, Bool) = switch character {
            case "ç", "Ç": ("c", true)
            case "ğ", "Ğ": ("g", true)
            case "ı", "I": ("i", true)
            case "İ": ("i", false)
            case "ö", "Ö": ("o", true)
            case "ş", "Ş": ("s", true)
            case "ü", "Ü": ("u", true)
            default: (character, false)
            }
            let ascii = folded.asciiValue.map { (65...90).contains($0) ? $0 + 32 : $0 } ?? 0
            return Letter(
                folded: (97...122).contains(ascii) ? ascii : UInt8(ascii: "?"),
                isMarked: isMarked,
                typed: character,
                alternative: CandidateGenerator.turkishCounterpart(for: character)
            )
        }
    }

    private static func padded(_ letters: [Letter]) -> [UInt8] {
        [UInt8(ascii: "^")] + letters.map(\.folded) + [UInt8(ascii: "$")]
    }

    private static func logOdds(
        at position: Int,
        _ padded: [UInt8],
        _ beam: Beam,
        _ isCapitalized: Bool,
        _ weight: (UInt64) -> Double
    ) -> Double {
        func window(_ left: Int, _ right: Int) -> UInt64 {
            var hash = UInt64(left * 16 + right)
            for index in (position + 1 - left)...(position + 1 + right) {
                hash = HashedWeights.mix(hash, UInt64(padded.indices.contains(index) ? padded[index] : UInt8(ascii: "_")))
            }
            return hash
        }
        func mix(_ a: UInt64, _ b: UInt64) -> UInt64 { HashedWeights.mix(a, b) }

        var sum = 0.0
        for (left, right) in windows { sum += weight(window(left, right)) }
        let near = window(1, 1)
        sum += weight(mix(mix(window(0, 0), beam.lastVowel), 1001))
        sum += weight(mix(mix(near, beam.lastVowel), 1002))
        sum += weight(mix(mix(window(0, 3), beam.lastVowel), 1003))
        sum += weight(mix(mix(mix(near, beam.lastVowel), beam.vowelBefore), 1004))
        sum += weight(mix(mix(window(2, 2), beam.lastVowel), 1005))
        sum += weight(mix(mix(near, isCapitalized ? 1 : 0), 1006))
        return sum
    }
}
