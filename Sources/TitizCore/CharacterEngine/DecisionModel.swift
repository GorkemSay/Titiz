import Foundation

/// Decides whether the best Turkish spelling of an ambiguous word replaces the typed one.
///
/// A logistic regression over `DecisionEvidence` and the products of its values. It is trained by
/// `scripts/train-decision-model.py` on the evidence the engine itself reports, so training and use cannot drift
/// apart. It knows no words, only how frequency, context, dictionary and language evidence are weighed.
public struct DecisionModel: Sendable {
    /// Lowest probability at which a correction is applied.
    let threshold: Double
    /// The same where a mistake costs more: possible names, and lines typed with Turkish characters.
    let carefulThreshold: Double
    private let bias: Double
    private let linear: [Double]
    /// Weights of `values[i] * values[j]` for `i <= j`, row by row.
    private let quadratic: [Double]

    private struct Payload: Decodable {
        let features: [String]
        let threshold: Double
        let carefulThreshold: Double
        let bias: Double
        let linear: [Double]
        let quadratic: [Double]
    }

    public static func loadBundled() throws -> DecisionModel {
        guard let url = Bundle.module.url(forResource: "decision_model", withExtension: "json") else {
            throw CharacterEngineResourceError.missingResource(name: "decision_model", extension: "json")
        }
        return try DecisionModel(data: Data(contentsOf: url))
    }

    init(data: Data) throws {
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        let count = DecisionEvidence.names.count
        guard payload.features == DecisionEvidence.names,
              payload.linear.count == count,
              payload.quadratic.count == count * (count + 1) / 2,
              payload.threshold > 0, payload.threshold <= payload.carefulThreshold, payload.carefulThreshold < 1
        else {
            throw CharacterEngineResourceError.invalidResourceFormat(
                name: "decision_model.json",
                reason: "It was trained for different evidence. Run scripts/train-decision-model.py."
            )
        }
        self.threshold = payload.threshold
        self.carefulThreshold = payload.carefulThreshold
        self.bias = payload.bias
        self.linear = payload.linear
        self.quadratic = payload.quadratic
    }

    /// Probability that replacing the typed word is right.
    func probability(_ evidence: DecisionEvidence) -> Double {
        let values = evidence.values
        let present = values.indices.filter { values[$0] != 0 }
        var sum = bias
        for (position, i) in present.enumerated() {
            sum += linear[i] * values[i]
            // Start of row `i`, shifted so that `row + j` is the weight of `(i, j)`.
            let row = i * values.count - i * (i - 1) / 2 - i
            for j in present[position...] {
                sum += quadratic[row + j] * values[i] * values[j]
            }
        }
        return 1 / (1 + exp(-sum))
    }
}

/// What the engine knows about one ambiguous word when it decides.
struct DecisionEvidence {
    static let names = [
        "leadOverTyped", "leadOverRunnerUp", "bestFrequency", "typedFrequency",
        "previousWordLead", "nextWordLead", "patternLead",
        "typedIsValid", "isEnglishWord", "isEnglishStemWithSuffix", "isTurkishInflection", "isTurkishEntity",
        "isCapitalized", "isAllCaps", "startsSentence", "length", "isShort", "hasAttestedPrefix",
        "previousIsForeign", "nextIsForeign", "previousIsTurkish", "nextIsTurkish",
        "turkishWords", "foreignWords", "typedWithTurkishCharacters",
        "typedIsAttested", "bestIsOnlySeenInText", "bestIsBuiltFromParts", "beginningLead",
        "contextLeadOverTyped", "contextLeadOverRunnerUp", "isKnownEntity", "bestIsGuess",
        "letterLead", "letterConfidence"
    ] + PassageEvidence.names

    /// In the order of `names`, each roughly between -3 and 3.
    let values: [Double]
}

/// One decision with its evidence, reported for training and debugging.
package struct DecisionReport: Sendable, Encodable {
    /// UTF-16 position of the typed word in the normalized text.
    package let location: Int
    package let typed: String
    package let best: String
    package let applied: Bool
    package let evidence: [Double]
}
