import Foundation

/// High-precision morphological splitter for fused finite-verb + `de/da` and finite-verb + `ki`
/// conjunctions (e.g. `olsada -> olsa da`, `gelsede -> gelse de`, `dedimki -> dedim ki`, `gördümki -> gördüm ki`).
///
/// Enforces strict zero-ambiguity invariants:
/// 1. Never splits any word accepted by `HunspellDictionary` (`evde`, `masada`, `adımda`, `elimdeki`, `sabahki`).
/// 2. In `.combined` mode, never splits an ASCII word that has a valid unsplit Turkish restoration (`adimda -> adımda`).
/// 3. Only splits when the stem ends in an unambiguous finite-verb conjugation suffix and is valid in Hunspell.
public enum MorphologicalCliticSplitter {
    private static let deDaFiniteVerbEndings: [String] = [
        // Conditional (-sa/-se + person)
        "sanız", "seniz", "salar", "seler",
        "sam", "sem", "san", "sen", "sak", "sek",
        "sa", "se",
        // 1sg past / progressive / future
        "eceğim", "acağım", "yorum",
        "dim", "dım", "dum", "düm",
        "tim", "tım", "tum", "tüm"
    ]

    private static let kiFiniteVerbEndings: [String] = [
        // Progressive / future / evidential / aorist 1sg
        "eceğim", "acağım", "yorum", "yor",
        "mişim", "mışım", "muşum", "müşüm",
        "ırım", "irim", "urum", "ürüm",
        "arım", "erim",
        // Past tense
        "dim", "dım", "dum", "düm",
        "tim", "tım", "tum", "tüm",
        "din", "dın", "dun", "dün",
        "tin", "tın", "tun", "tün",
        "dik", "dık", "duk", "dük",
        "tik", "tık", "tuk", "tük",
        "di", "dı", "du", "dü",
        "ti", "tı", "tu", "tü"
    ]

    private static let excludedKiStems: Set<String> = [
        "şimdi", "simdi", "dün", "dun", "bugün", "bugun", "yarın", "yarin",
        "sabah", "akşam", "aksam", "önce", "once", "sonra", "demin"
    ]

    /// Splits a fused finite-verb + `de`/`da` or `ki` word when morphologically unambiguous, or returns `nil`.
    public static func splitIfApplicable(
        word: String,
        enableJointDeasciify: Bool,
        dictionary: HunspellDictionary,
        englishWordlist: EnglishWordlist
    ) -> (replacement: String, ruleID: String)? {
        let nfc = word.precomposedStringWithCanonicalMapping
        guard nfc.count >= 6, nfc.allSatisfy(\.isLetter) else {
            return nil
        }

        let lowered = TurkishLocale.lowercased(nfc)
        guard lowered.hasSuffix("da") || lowered.hasSuffix("de") || lowered.hasSuffix("ki") else {
            return nil
        }

        let isAllLower = nfc == lowered
        let isTitleCase = nfc.first?.isUppercase == true && nfc.dropFirst().allSatisfy(\.isLowercase)
        guard isAllLower || isTitleCase else {
            return nil
        }

        guard !englishWordlist.contains(lowered) else {
            return nil
        }

        // Gate 1: Never split any valid Turkish dictionary word.
        guard !CandidateGenerator.isValidTurkishWord(nfc, dictionary: dictionary) else {
            return nil
        }

        // Gate 2: In `.combined` mode, never split an ASCII word that has a valid unsplit Turkish restoration.
        if enableJointDeasciify {
            let unsplit = CandidateGenerator.generate(for: nfc, gpaPredictions: [], dictionary: dictionary)
            if unsplit.originalIsValid || !unsplit.validAlternatives.isEmpty {
                return nil
            }
        }

        // 1. Finite-verb + `da` / `de`
        if lowered.hasSuffix("da") || lowered.hasSuffix("de") {
            let suffix = String(lowered.suffix(2))
            let rawStem = String(nfc.dropLast(2))
            if rawStem.count >= 4,
               let resolvedStem = resolveVerbStem(
                   rawStem,
                   enableJointDeasciify: enableJointDeasciify,
                   dictionary: dictionary,
                   englishWordlist: englishWordlist
               ) {
                let stemLower = TurkishLocale.lowercased(resolvedStem)
                if Self.deDaFiniteVerbEndings.contains(where: { stemLower.hasSuffix($0) }),
                   matchesTwoWayHarmony(stemLower: stemLower, suffix: suffix) {
                    return ("\(resolvedStem) \(suffix)", "spell.conjunction.de_da")
                }
            }
        }

        // 2. Finite-verb + `ki`
        if lowered.hasSuffix("ki") {
            let rawStem = String(nfc.dropLast(2))
            if rawStem.count >= 4,
               let resolvedStem = resolveVerbStem(
                   rawStem,
                   enableJointDeasciify: enableJointDeasciify,
                   dictionary: dictionary,
                   englishWordlist: englishWordlist
               ) {
                let stemLower = TurkishLocale.lowercased(resolvedStem)
                if !Self.excludedKiStems.contains(stemLower),
                   Self.kiFiniteVerbEndings.contains(where: { stemLower.hasSuffix($0) }) {
                    return ("\(resolvedStem) ki", "spell.conjunction.ki")
                }
            }
        }

        return nil
    }

    // MARK: - Private Helpers

    private static func resolveVerbStem(
        _ rawStem: String,
        enableJointDeasciify: Bool,
        dictionary: HunspellDictionary,
        englishWordlist: EnglishWordlist
    ) -> String? {
        if CandidateGenerator.isValidTurkishWord(rawStem, dictionary: dictionary) {
            return rawStem
        }

        guard enableJointDeasciify,
              !englishWordlist.contains(TurkishLocale.lowercased(rawStem)) else {
            return nil
        }

        let gen = CandidateGenerator.generate(for: rawStem, gpaPredictions: [], dictionary: dictionary)
        if !gen.originalIsValid && gen.validAlternatives.count == 1 {
            return gen.validAlternatives[0]
        }
        return nil
    }

    private static func matchesTwoWayHarmony(stemLower: String, suffix: String) -> Bool {
        for ch in stemLower.reversed() {
            switch ch {
            case "e", "i", "ö", "ü":
                return suffix == "de"
            case "a", "ı", "o", "u":
                return suffix == "da"
            default:
                continue
            }
        }
        return false
    }
}
