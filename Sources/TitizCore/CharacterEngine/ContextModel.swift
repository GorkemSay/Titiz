import Foundation

/// Judges which spelling of a word fits the words around it (`acar` or `açar`), up to seven words away.
///
/// A softmax regression over the spellings that share one ASCII form, trained by `scripts/train-context-model.cpp`.
/// The features must match that file.
public struct ContextModel: Sendable {
    private static let bagRadius = 7
    /// How many features are weighed by the ending of a spelling instead of the whole spelling.
    private static let sharedFeatures = 5

    private let weights: HashedWeights

    public static func loadBundled() throws -> ContextModel {
        ContextModel(weights: try HashedWeights.loadBundled("context_model", magic: "TZCX"))
    }

    /// One word of a sentence as the model sees it: lowercase and without Turkish characters.
    struct Word {
        fileprivate let hash: UInt64
        fileprivate let ending: UInt64

        /// Stands for any number.
        static let number = Word("0", isKnown: true)

        /// `isKnown` tells whether the frequency table has the word. All others share one hash, because the
        /// model learned nothing about them and their own hashes would hit the weights of unrelated words.
        init(_ text: String, isKnown: Bool) {
            let hashes = ContextModel.hashes(of: text, folded: true)
            hash = isKnown ? hashes.word : 2
            ending = hashes.ending
        }
    }

    /// Scores every spelling of the word at `position` of `sentence`. Differences between them are log odds.
    func scores(of spellings: [String], at position: Int, in sentence: [Word]) -> [Double] {
        let features = Self.features(at: position, in: sentence)
        return weights.read { weight in
            spellings.map { spelling in
                let (word, ending) = Self.hashes(of: spelling, folded: false)
                var sum = 0.0
                for (index, feature) in features.enumerated() {
                    sum += weight(Self.mix(feature, index < Self.sharedFeatures ? ending : word))
                }
                return sum
            }
        }
    }

    /// Scores every spelling of a suffix after an apostrophe (`Apple'ın`). It follows the pronunciation of `word`,
    /// which the model learned for common names and otherwise judges by the last letters.
    func suffixScores(of spellings: [String], after word: String, isKnown: Bool) -> [Double] {
        let scalars = String(String.UnicodeScalarView(word.unicodeScalars.map(Self.lowercase))).unicodeScalars
        func hash(_ length: Int) -> UInt64 {
            Self.hashes(of: String(String.UnicodeScalarView(scalars.suffix(length))), folded: false).word
        }
        let features = [Self.mix(0, 201), Self.mix(isKnown ? hash(scalars.count) : 2, 202)]
            + (1...4).map { Self.mix(hash($0), 202 + UInt64($0)) }
        return weights.read { weight in
            spellings.map { spelling in
                let suffix = Self.hashes(of: spelling, folded: false).word
                return features.reduce(0) { $0 + weight(Self.mix($1, suffix)) }
            }
        }
    }

    private static func features(at position: Int, in sentence: [Word]) -> [UInt64] {
        func word(_ offset: Int) -> UInt64 {
            sentence.indices.contains(position + offset) ? sentence[position + offset].hash : 1
        }
        func ending(_ offset: Int) -> UInt64 {
            sentence.indices.contains(position + offset) ? sentence[position + offset].ending : 1
        }
        var features: [UInt64] = []
        features.reserveCapacity(17 + 2 * bagRadius)
        features += [
            mix(word(-1), 101), mix(word(1), 102), mix(ending(-1), 103), mix(ending(1), 104),
            mix(mix(ending(-1), ending(1)), 105),
            mix(0, 1), mix(word(-1), 2), mix(word(1), 3), mix(word(-2), 4), mix(word(2), 5),
            mix(word(-3), 6), mix(word(3), 7),
            mix(mix(word(-2), word(-1)), 8), mix(mix(word(-1), word(1)), 9), mix(mix(word(1), word(2)), 10),
            mix(ending(-1), 11), mix(ending(1), 12)
        ]
        for distance in 1...bagRadius {
            if position - distance >= 0 { features.append(mix(word(-distance), 13)) }
            if position + distance < sentence.count { features.append(mix(word(distance), 13)) }
        }
        return features
    }

    /// FNV-1a hashes of the lowercase word and of its last three letters. `text` must be in NFC.
    private static func hashes(of text: String, folded: Bool) -> (word: UInt64, ending: UInt64) {
        let start: UInt64 = 14695981039346656037
        let scalars = text.unicodeScalars
        let endingStart = scalars.index(scalars.endIndex, offsetBy: -3, limitedBy: scalars.startIndex)
            ?? scalars.startIndex
        var word = start
        var ending = start
        for index in scalars.indices {
            for byte in UTF8.encode(folded ? foldedLowercase(scalars[index]) : lowercase(scalars[index]))! {
                word = (word ^ UInt64(byte)) &* 1099511628211
                if index >= endingStart { ending = (ending ^ UInt64(byte)) &* 1099511628211 }
            }
        }
        return (word, ending)
    }

    /// Like the trainer, only knows Turkish letters.
    private static func lowercase(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch scalar {
        case "I": "ı"
        case "İ": "i"
        case "Ç": "ç"
        case "Ğ": "ğ"
        case "Ö": "ö"
        case "Ş": "ş"
        case "Ü": "ü"
        case "A"..."Z": Unicode.Scalar(UInt8(scalar.value) + 32)
        default: scalar
        }
    }

    private static func foldedLowercase(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch lowercase(scalar) {
        case "ı": "i"
        case "ç": "c"
        case "ğ": "g"
        case "ö": "o"
        case "ş": "s"
        case "ü": "u"
        case let other: other
        }
    }

    private static func mix(_ a: UInt64, _ b: UInt64) -> UInt64 { HashedWeights.mix(a, b) }
}
