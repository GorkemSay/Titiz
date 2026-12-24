import Foundation

/// Judges which spelling of a word fits the words around it (`acar` or `açar`), up to seven words away.
///
/// A softmax regression over the spellings that share one ASCII form, trained by `scripts/train-context-model.cpp`.
/// The features must match that file. `context_model.bin` holds hashed weights only, no words:
/// a 16-byte header (`"TZCX"`, version `UInt16`, bits `UInt16`, limit `Float32`, zero) and `2^bits` `Int8` weights,
/// stored as `limit * (q / 127)^2` with the sign of `q`.
public struct ContextModel: Sendable {
    private static let headerSize = 16
    private static let bagRadius = 7
    /// How many features are weighed by the ending of a spelling instead of the whole spelling.
    private static let sharedFeatures = 5

    private let data: Data
    private let mask: UInt64
    /// The weight of every stored byte.
    private let weights: [Double]

    public static func loadBundled() throws -> ContextModel {
        guard let url = Bundle.module.url(forResource: "context_model", withExtension: "bin") else {
            throw CharacterEngineResourceError.missingResource(name: "context_model", extension: "bin")
        }
        return try ContextModel(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    init(data: Data) throws {
        func invalid(_ reason: String) -> CharacterEngineResourceError {
            .invalidResourceFormat(name: "context_model.bin", reason: reason)
        }
        guard data.count > Self.headerSize, data.prefix(4).elementsEqual("TZCX".utf8) else {
            throw invalid("Unexpected header.")
        }
        let (version, bits, limit) = data.withUnsafeBytes { raw in
            (
                UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self)),
                UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 6, as: UInt16.self)),
                Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
            )
        }
        guard version == 1, (1...30).contains(bits), limit.isFinite, limit > 0,
              data.count == Self.headerSize + 1 << Int(bits)
        else { throw invalid("Unsupported version or truncated payload.") }
        self.data = data
        self.mask = (1 << UInt64(bits)) - 1
        self.weights = (0...255).map {
            let stored = Double(Int8(bitPattern: UInt8($0))) / 127
            return Double(limit) * stored * abs(stored)
        }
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
        return data.withUnsafeBytes { raw in
            spellings.map { spelling in
                let (word, ending) = Self.hashes(of: spelling, folded: false)
                var sum = 0.0
                for (index, feature) in features.enumerated() {
                    let slot = Self.mix(feature, index < Self.sharedFeatures ? ending : word) & mask
                    sum += weights[Int(raw[Self.headerSize + Int(slot)])]
                }
                return sum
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

    private static func mix(_ a: UInt64, _ b: UInt64) -> UInt64 {
        var h = (a ^ (b &* 0x9E3779B97F4A7C15)) &* 0xBF58476D1CE4E5B9
        h ^= h >> 29
        h = h &* 0x94D049BB133111EB
        return h ^ (h >> 32)
    }
}
