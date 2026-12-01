import Foundation

/// Example pair illustrating a deterministic proofreading rule.
public struct RuleExample: Codable, Sendable, Equatable {
    public let before: String
    public let after: String

    public init(before: String, after: String) {
        self.before = before
        self.after = after
    }
}

/// Human-readable metadata for a deterministic rule displayed in the Titiz UI popover.
public struct SpellingRuleMetadata: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let explanationTR: String
    public let tdkReferenceURL: String
    public let examples: [RuleExample]

    public init(
        id: String,
        name: String,
        explanationTR: String,
        tdkReferenceURL: String,
        examples: [RuleExample]
    ) {
        self.id = id
        self.name = name
        self.explanationTR = explanationTR
        self.tdkReferenceURL = tdkReferenceURL
        self.examples = examples
    }
}

/// Closed-set high-precision TDK spelling fix loaded from `rules.json`.
public struct ClosedTDKFixEntry: Codable, Sendable, Equatable {
    public let wrong: String
    public let correct: String
    public let ruleID: String
    public let asciiVariantOnly: Bool

    public init(wrong: String, correct: String, ruleID: String, asciiVariantOnly: Bool) {
        self.wrong = wrong
        self.correct = correct
        self.ruleID = ruleID
        self.asciiVariantOnly = asciiVariantOnly
    }
}

/// Catalog of rule explanations and closed TDK spelling fixes loaded from `rules.json`.
public struct SpellingRuleCatalog: Sendable, Equatable {
    private struct Payload: Codable {
        let schemaVersion: String
        let rules: [SpellingRuleMetadata]
        let closedTDKFixes: [ClosedTDKFixEntry]
    }

    public let rulesByID: [String: SpellingRuleMetadata]
    public let closedTDKFixesByWrongLower: [String: ClosedTDKFixEntry]

    public init(rules: [SpellingRuleMetadata], closedTDKFixes: [ClosedTDKFixEntry]) {
        self.rulesByID = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })
        self.closedTDKFixesByWrongLower = Dictionary(
            uniqueKeysWithValues: closedTDKFixes.map { ($0.wrong.precomposedStringWithCanonicalMapping, $0) }
        )
    }

    /// Loads `rules.json` from `TitizCore` module resources.
    public static func loadBundled() throws -> SpellingRuleCatalog {
        guard let url = Bundle.module.url(forResource: "rules", withExtension: "json") else {
            throw CharacterEngineResourceError.missingResource(name: "rules", extension: "json")
        }
        let data = try Data(contentsOf: url)
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        return SpellingRuleCatalog(rules: payload.rules, closedTDKFixes: payload.closedTDKFixes)
    }

    public func metadata(for ruleID: String) -> SpellingRuleMetadata? {
        rulesByID[ruleID]
    }

    /// Looks up a closed-set TDK replacement preserving initial sentence/TitleCase capitalization.
    public func closedFix(for word: String, includeASCIIJointVariants: Bool) -> (replacement: String, ruleID: String)? {
        let nfc = word.precomposedStringWithCanonicalMapping
        guard !nfc.isEmpty else { return nil }

        let lowered = TurkishLocale.lowercased(nfc)
        guard let entry = closedTDKFixesByWrongLower[lowered] else {
            return nil
        }

        if entry.asciiVariantOnly && !includeASCIIJointVariants {
            return nil
        }

        let isTitleCase = nfc.first?.isUppercase == true && nfc.dropFirst().allSatisfy(\.isLowercase)
        let isAllLower = nfc == lowered

        guard isTitleCase || isAllLower else {
            // Preserve unexpected mixed/all-caps casing conservatively.
            return nil
        }

        let rendered = isTitleCase
            ? TurkishLocale.capitalizedFirstCharacter(entry.correct)
            : entry.correct
        return (rendered, entry.ruleID)
    }

    private struct SplitPrefixRule {
        let wrongPrefix: String
        let firstWord: String
        let secondStem: String
        let asciiOnly: Bool
    }

    private struct SingleStemPrefixRule {
        let wrongPrefix: String
        let correctPrefix: String
        let asciiOnly: Bool
    }

    private static let splitPrefixRules: [SplitPrefixRule] = [
        SplitPrefixRule(wrongPrefix: "hiçbirşey", firstWord: "hiçbir", secondStem: "şey", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "hicbirsey", firstWord: "hiçbir", secondStem: "şey", asciiOnly: true),
        SplitPrefixRule(wrongPrefix: "herşey", firstWord: "her", secondStem: "şey", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "hersey", firstWord: "her", secondStem: "şey", asciiOnly: true),
        SplitPrefixRule(wrongPrefix: "birşey", firstWord: "bir", secondStem: "şey", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "birsey", firstWord: "bir", secondStem: "şey", asciiOnly: true),
        SplitPrefixRule(wrongPrefix: "farket", firstWord: "fark", secondStem: "et", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "terket", firstWord: "terk", secondStem: "et", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "haket", firstWord: "hak", secondStem: "et", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "sağol", firstWord: "sağ", secondStem: "ol", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "sagol", firstWord: "sağ", secondStem: "ol", asciiOnly: true),
        SplitPrefixRule(wrongPrefix: "hoşçakal", firstWord: "hoşça", secondStem: "kal", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "hoscakal", firstWord: "hoşça", secondStem: "kal", asciiOnly: true),
        SplitPrefixRule(wrongPrefix: "hoşgeldin", firstWord: "hoş", secondStem: "geldin", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "hosgeldin", firstWord: "hoş", secondStem: "geldin", asciiOnly: true),
        SplitPrefixRule(wrongPrefix: "haftasonu", firstWord: "hafta", secondStem: "sonu", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "işbirliğ", firstWord: "iş", secondStem: "birliğ", asciiOnly: false),
        SplitPrefixRule(wrongPrefix: "isbirlig", firstWord: "iş", secondStem: "birliğ", asciiOnly: true)
    ]

    private static let singleStemPrefixRules: [SingleStemPrefixRule] = [
        SingleStemPrefixRule(wrongPrefix: "herkez", correctPrefix: "herkes", asciiOnly: false),
        SingleStemPrefixRule(wrongPrefix: "yanlız", correctPrefix: "yalnız", asciiOnly: false),
        SingleStemPrefixRule(wrongPrefix: "yanliz", correctPrefix: "yalnız", asciiOnly: true),
        SingleStemPrefixRule(wrongPrefix: "yalnış", correctPrefix: "yanlış", asciiOnly: false),
        SingleStemPrefixRule(wrongPrefix: "yalnis", correctPrefix: "yanlış", asciiOnly: true),
        SingleStemPrefixRule(wrongPrefix: "orjinal", correctPrefix: "orijinal", asciiOnly: false),
        SingleStemPrefixRule(wrongPrefix: "döküman", correctPrefix: "doküman", asciiOnly: false),
        SingleStemPrefixRule(wrongPrefix: "süpriz", correctPrefix: "sürpriz", asciiOnly: false),
        SingleStemPrefixRule(wrongPrefix: "supriz", correctPrefix: "sürpriz", asciiOnly: true),
        SingleStemPrefixRule(wrongPrefix: "şarz", correctPrefix: "şarj", asciiOnly: false),
        SingleStemPrefixRule(wrongPrefix: "sarz", correctPrefix: "şarj", asciiOnly: true)
    ]

    /// Applies productive prefix/stem TDK fixes to inflected invalid forms (e.g. `herşeyi -> her şeyi`,
    /// `farkettim -> fark ettim`, `herkeze -> herkese`, `yanlızlık -> yalnızlık`), validating the rewritten
    /// word against Hunspell to guarantee zero false positives.
    public func productivePrefixFix(
        for word: String,
        includeASCIIJointVariants: Bool,
        dictionary: HunspellDictionary
    ) -> (replacement: String, ruleID: String)? {
        let nfc = word.precomposedStringWithCanonicalMapping
        guard nfc.count >= 5, nfc.allSatisfy(\.isLetter) else { return nil }

        let lowered = TurkishLocale.lowercased(nfc)
        let isTitleCase = nfc.first?.isUppercase == true && nfc.dropFirst().allSatisfy(\.isLowercase)
        let isAllLower = nfc == lowered
        guard isTitleCase || isAllLower else { return nil }

        // Fast-path: skip Hunspell lookup entirely unless the word starts with a known wrong prefix.
        let matchingSplit = Self.splitPrefixRules.first { rule in
            (!rule.asciiOnly || includeASCIIJointVariants)
                && lowered.hasPrefix(rule.wrongPrefix)
                && lowered.count > rule.wrongPrefix.count
        }
        let matchingSingle = matchingSplit == nil
            ? Self.singleStemPrefixRules.first { rule in
                (!rule.asciiOnly || includeASCIIJointVariants)
                    && lowered.hasPrefix(rule.wrongPrefix)
                    && lowered.count > rule.wrongPrefix.count
            }
            : nil
        guard matchingSplit != nil || matchingSingle != nil else {
            return nil
        }

        // Never rewrite a word that Hunspell already accepts as valid Turkish.
        guard !CandidateGenerator.isValidTurkishWord(nfc, dictionary: dictionary) else {
            return nil
        }

        for rule in Self.splitPrefixRules {
            if rule.asciiOnly && !includeASCIIJointVariants { continue }
            guard lowered.hasPrefix(rule.wrongPrefix), lowered.count > rule.wrongPrefix.count else { continue }
            let tail = String(lowered.dropFirst(rule.wrongPrefix.count))
            let candidateSecond = rule.secondStem + tail

            if dictionary.contains(candidateSecond, assumeNFC: true) {
                let combined = "\(rule.firstWord) \(candidateSecond)"
                let rendered = isTitleCase ? TurkishLocale.capitalizedFirstCharacter(combined) : combined
                let ruleID = rule.asciiOnly ? "spell.joint.closed_tdk" : "spell.closed_tdk.lexicon"
                return (rendered, ruleID)
            }

            if includeASCIIJointVariants {
                let gen = CandidateGenerator.generate(
                    for: candidateSecond,
                    gpaPredictions: [],
                    dictionary: dictionary
                )
                if !gen.originalIsValid && gen.validAlternatives.count == 1 {
                    let combined = "\(rule.firstWord) \(gen.validAlternatives[0])"
                    let rendered = isTitleCase ? TurkishLocale.capitalizedFirstCharacter(combined) : combined
                    return (rendered, "spell.joint.closed_tdk")
                }
            }
        }

        for rule in Self.singleStemPrefixRules {
            if rule.asciiOnly && !includeASCIIJointVariants { continue }
            guard lowered.hasPrefix(rule.wrongPrefix), lowered.count > rule.wrongPrefix.count else { continue }
            let tail = String(lowered.dropFirst(rule.wrongPrefix.count))
            let candidate = rule.correctPrefix + tail

            if dictionary.contains(candidate, assumeNFC: true) {
                let rendered = isTitleCase ? TurkishLocale.capitalizedFirstCharacter(candidate) : candidate
                let ruleID = rule.asciiOnly ? "spell.joint.closed_tdk" : "spell.closed_tdk.lexicon"
                return (rendered, ruleID)
            }

            if includeASCIIJointVariants {
                let gen = CandidateGenerator.generate(
                    for: candidate,
                    gpaPredictions: [],
                    dictionary: dictionary
                )
                if !gen.originalIsValid && gen.validAlternatives.count == 1 {
                    let rendered = isTitleCase
                        ? TurkishLocale.capitalizedFirstCharacter(gen.validAlternatives[0])
                        : gen.validAlternatives[0]
                    return (rendered, "spell.joint.closed_tdk")
                }
            }
        }

        return nil
    }
}
