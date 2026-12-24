import Foundation

/// Separates Turkish question clitics (`mi/mı/mu/mü` and conjugated suffixes) from fused invalid words,
/// optionally performing joint stem + clitic diacritic restoration in `.combined` mode.
public enum QuestionCliticSplitter {
    private struct CliticTemplate {
        let suffix: String
        let forms: (i: String, dotlessI: String, u: String, uUmlaut: String)
    }

    private enum VowelHarmonyClass {
        case frontUnrounded // e, i -> i
        case backUnrounded  // a, ı -> ı
        case backRounded    // o, u -> u
        case frontRounded   // ö, ü -> ü
    }

    private static let templates: [CliticTemplate] = {
        let baseSuffixes: [(String, String, String, String)] = [
            ("mi", "mı", "mu", "mü"),
            ("miyim", "mıyım", "muyum", "müyüm"),
            ("misin", "mısın", "musun", "müsün"),
            ("miyiz", "mıyız", "muyuz", "müyüz"),
            ("misiniz", "mısınız", "musunuz", "müsünüz"),
            ("miydi", "mıydı", "muydu", "müydü"),
            ("miydim", "mıydım", "muydum", "müydüm"),
            ("miydin", "mıydın", "muydun", "müydün"),
            ("miydik", "mıydık", "muyduk", "müydük"),
            ("miydiniz", "mıydınız", "muydunuz", "müydünüz"),
            ("miydiler", "mıydılar", "muydular", "müydüler"),
            ("miymiş", "mıymış", "muymuş", "müymüş"),
            ("miymişim", "mıymışım", "muymuşum", "müymüşüm"),
            ("miymişsin", "mıymışsın", "muymuşsun", "müymüşsün"),
            ("miymişiz", "mıymışız", "muymuşuz", "müymüşüz"),
            ("miymişsiniz", "mıymışsınız", "muymuşsunuz", "müymüşsünüz"),
            ("miymişler", "mıymışlar", "muymuşlar", "müymüşler"),
            ("miyse", "mıysa", "muysa", "müyse"),
            ("miysem", "mıysam", "muysam", "müysem"),
            ("miysen", "mıysan", "muysan", "müysen"),
            ("miysek", "mıysak", "muysak", "müysek"),
            ("miyseniz", "mıysanız", "muysanız", "müyseniz"),
            ("midir", "mıdır", "mudur", "müdür"),
            ("midirler", "mıdırlar", "mudurlar", "müdürler"),
        ]

        var all: [CliticTemplate] = []
        for forms in baseSuffixes {
            let entries = [forms.0, forms.1, forms.2, forms.3]
            for s in entries {
                all.append(CliticTemplate(suffix: s, forms: forms))
                let asciiVariant = TurkishLocale.asciiFolded(s)
                if asciiVariant != s {
                    all.append(CliticTemplate(suffix: asciiVariant, forms: forms))
                }
            }
        }
        // Sort longest suffix first so conjugated forms (e.g. `misiniz`) match before bare `mi`.
        return all.sorted { $0.suffix.count > $1.suffix.count }
    }()

    /// Known dictionary words ending in `-mi/-mı/-mu/-mü` that must never be split.
    private static let protectedWholeWords: Set<String> = [
        "ekonomi", "resmi", "samimi", "ilmi", "kimi", "yirmi", "acemi", "daimi",
        "isim", "isimi", "işimi", "yapımı", "bakımı", "alımı", "verimi", "durumu",
        "kurumu", "yorumu", "sunumu", "konumu", "bölümü", "çözümü", "ölümü",
        "bilimi", "üretimi", "tüketimi", "yönetimi", "eğitimi", "iletişimi",
        "denetimi", "iklimi", "mevsimi", "hakimi", "hekimi", "tahmini", "yüzümü"
    ]

    /// Loanword stems whose final orthographic vowel takes front harmony in Turkish pronunciation.
    private static let palatalLoanwordStems: [String: VowelHarmonyClass] = [
        "saat": .frontUnrounded,
        "hayal": .frontUnrounded,
        "kalp": .frontUnrounded,
        "hal": .frontUnrounded,
        "harf": .frontUnrounded,
        "normal": .frontUnrounded,
        "iptal": .frontUnrounded,
        "dijital": .frontUnrounded,
        "ideal": .frontUnrounded,
        "final": .frontUnrounded,
        "global": .frontUnrounded,
        "sosyal": .frontUnrounded,
        "ihtimal": .frontUnrounded,
        "ihlal": .frontUnrounded,
        "misal": .frontUnrounded,
        "festival": .frontUnrounded,
        "terminal": .frontUnrounded,
        "alkol": .frontRounded,
        "kontrol": .frontRounded,
        "sembol": .frontRounded,
        "rol": .frontRounded,
        "gol": .frontRounded,
        "kabul": .frontRounded,
        "meşgul": .frontRounded,
        "protokol": .frontRounded,
        "petrol": .frontRounded,
        "ampul": .frontRounded,
        "makul": .frontRounded,
        "usul": .frontRounded,
        "mahsul": .frontRounded
    ]

    /// Known 1st-person possessive + accusative participle/noun endings that frequently collide with `-mi/-mı` stems.
    private static let participlePossessiveAccusativeSuffixes: [String] = [
        "diğimi", "dığımı", "duğumu", "düğümü",
        "tiğimi", "tığımı", "tuğumu", "tüğümü",
        "eceğimi", "acağımı"
    ]

    /// Sentence-local interrogative context passed by `SpellingEngine`.
    public struct QuestionContext: Sendable {
        public let immediatelyFollowedByQuestionMark: Bool
        public let clauseEndsWithQuestionMark: Bool
        public let clauseHasOtherQuestionOperator: Bool

        public init(
            immediatelyFollowedByQuestionMark: Bool = false,
            clauseEndsWithQuestionMark: Bool = false,
            clauseHasOtherQuestionOperator: Bool = false
        ) {
            self.immediatelyFollowedByQuestionMark = immediatelyFollowedByQuestionMark
            self.clauseEndsWithQuestionMark = clauseEndsWithQuestionMark
            self.clauseHasOtherQuestionOperator = clauseHasOtherQuestionOperator
        }

        public static let none = QuestionContext()
    }

    /// Over-permissive Hunspell verbal truncations (`varm`, `yokm`) that accept invalid fused clitics.
    /// None of these are valid Turkish single words in TDK orthography.
    private static let knownOverpermissiveClitics: Set<String> = [
        "varmı", "varmi", "yokmu"
    ]

    /// Attempts to split a fused word ending in a Turkish question clitic.
    /// Returns `(replacement: "<stem> <clitic>", ruleID: ...)` when safe and high-confidence, or `nil`.
    public static func splitIfApplicable(
        word: String,
        inSentence sentence: String,
        wordRange: Range<String.Index>,
        questionContext: QuestionContext = .none,
        previousWord: String? = nil,
        enableJointDeasciify: Bool,
        dictionary: HunspellDictionary,
        gpaScorer: GPAScorer,
        englishWordlist: EnglishWordlist,
        frequencyTable: TurkishFrequencyTable
    ) -> (replacement: String, ruleID: String, isJoint: Bool)? {
        let nfc = word.precomposedStringWithCanonicalMapping
        guard nfc.count >= 4, nfc.allSatisfy(\.isLetter) else {
            return nil
        }

        // Preserve ALL-CAPS or unexpected mixed internal case (e.g. CamelCase is already Tier 0).
        let lowered = TurkishLocale.lowercased(nfc)
        let isAllLower = nfc == lowered
        let isTitleCase = nfc.first?.isUppercase == true && nfc.dropFirst().allSatisfy(\.isLowercase)
        guard isAllLower || isTitleCase else {
            return nil
        }

        // Fast-path: skip Hunspell/frequency lookups unless the word ends with a question-clitic template.
        guard lowered.contains("m"),
              templates.contains(where: { lowered.hasSuffix($0.suffix) && nfc.count - $0.suffix.count >= 2 }) else {
            return nil
        }

        if englishWordlist.contains(lowered) || protectedWholeWords.contains(lowered) {
            return nil
        }

        if Self.participlePossessiveAccusativeSuffixes.contains(where: { lowered.hasSuffix($0) }) {
            return nil
        }

        if isInflectedMWord(lowered, dictionary: dictionary, frequencyTable: frequencyTable) {
            return nil
        }

        // Never split real Turkish whole words: when Hunspell accepts `nfc`, only split if:
        //  (a) it is a known over-permissive Hunspell verbal truncation (`varmı`, `varmi`, `yokmu`), OR
        //  (b) the stem without final vowel isn't valid and the form is rare (`unigram <= -5.5`), OR
        //  (c) the token is immediately followed by `?` and completely unseen (`unigram <= -7.5`, catching `çıktımı ?`), OR
        //  (d) the local clause ends with `?` with no other question operator, both fused form and `-m` stem
        //      are unseen (`<= -7.5`), AND the split bigram `(stem, clitic)` exists in `tr_freq.bin`.
        var requiresCollocationEvidence = false
        let isHunspellValid = CandidateGenerator.isValidTurkishWord(nfc, dictionary: dictionary)
        if isHunspellValid && !Self.knownOverpermissiveClitics.contains(lowered) {
            let unigram = frequencyTable.unigramLog10(lowered)
            let stemWithoutFinalVowel = String(nfc.dropLast())
            let looksLikePossessiveMStem = CandidateGenerator.isValidTurkishWord(stemWithoutFinalVowel, dictionary: dictionary)
            let possessiveStemUnigram = frequencyTable.unigramLog10(stemWithoutFinalVowel)

            let allowSplitForNonPossessive = !looksLikePossessiveMStem && unigram <= -5.5
            let allowSplitForImmediateQuestionMark = questionContext.immediatelyFollowedByQuestionMark && unigram <= -6.2
            let allowSplitForClauseQuestionGhostStem =
                questionContext.clauseEndsWithQuestionMark &&
                !questionContext.clauseHasOtherQuestionOperator &&
                unigram <= -6.2 &&
                possessiveStemUnigram <= -6.2

            if allowSplitForNonPossessive || allowSplitForImmediateQuestionMark {
                requiresCollocationEvidence = false
            } else if allowSplitForClauseQuestionGhostStem {
                requiresCollocationEvidence = true
            } else {
                return nil
            }
        }

        if enableJointDeasciify && !isHunspellValid {
            // Protect unsplit ASCII Turkish words and possessives (e.g. `uretimi` -> `üretimi`, `cozumu` -> `çözümü`),
            // while letting unseen over-permissive Hunspell fused forms (e.g. `baslamadinmi`, `ediyormusun`) reach splitting.
            let unsplitPredictions = gpaScorer.predictions(for: nfc, inSentence: sentence, wordRange: wordRange)
            let unsplitCandidates = CandidateGenerator.generate(
                for: nfc,
                gpaPredictions: unsplitPredictions,
                dictionary: dictionary
            )
            let hasRealUnsplitAlternative = unsplitCandidates.validAlternatives.contains { alt in
                let loweredAlt = TurkishLocale.lowercased(alt)
                if isInflectedMWord(loweredAlt, dictionary: dictionary, frequencyTable: frequencyTable) {
                    return true
                }
                if frequencyTable.unigramLog10(loweredAlt) > -7.5 {
                    return true
                }
                let stemWithoutFinalVowel = String(loweredAlt.dropLast())
                return !stemWithoutFinalVowel.isEmpty &&
                    CandidateGenerator.isValidTurkishWord(stemWithoutFinalVowel, dictionary: dictionary)
            }
            if unsplitCandidates.originalIsValid || hasRealUnsplitAlternative {
                return nil
            }
        }

        for template in templates {
            guard lowered.hasSuffix(template.suffix) else { continue }
            let suffixCharCount = template.suffix.count
            guard nfc.count - suffixCharCount >= 2 else { continue }

            // Non-joint Spelling mode requires exact valid Turkish clitic orthography (not ASCII-folded fallback).
            let rawSuffix = String(lowered.suffix(suffixCharCount))
            if !enableJointDeasciify &&
                rawSuffix != template.forms.i &&
                rawSuffix != template.forms.dotlessI &&
                rawSuffix != template.forms.u &&
                rawSuffix != template.forms.uUmlaut {
                continue
            }

            let rawStem = String(nfc.dropLast(suffixCharCount))

            if CandidateGenerator.isValidTurkishWord(rawStem, dictionary: dictionary),
               let harmony = harmonyClass(for: rawStem) {
                let expectedClitic = cliticForm(for: template, harmony: harmony)
                let matchesExpectedOrthography = enableJointDeasciify || rawSuffix == expectedClitic
                let hasCollocationSupport = !requiresCollocationEvidence ||
                    frequencyTable.bigramConditionalLog10(previous: rawStem, current: expectedClitic) != nil
                if matchesExpectedOrthography && hasCollocationSupport {
                    let isJoint = rawSuffix != expectedClitic
                    let ruleID = isJoint ? "spell.joint.question_clitic" : "spell.question_particle.separate"
                    return ("\(rawStem) \(expectedClitic)", ruleID, isJoint)
                }
            }

            guard enableJointDeasciify,
                  !englishWordlist.contains(TurkishLocale.lowercased(rawStem)) else {
                continue
            }

            // Joint split-and-deasciify: restore missing diacritics on the split stem and harmonize the clitic.
            let stemEnd = sentence.index(wordRange.lowerBound, offsetBy: rawStem.count)
            let stemRange = wordRange.lowerBound..<stemEnd
            let stemPredictions = gpaScorer.predictions(for: rawStem, inSentence: sentence, wordRange: stemRange)
            let stemResult = CandidateGenerator.generate(
                for: rawStem,
                gpaPredictions: stemPredictions,
                dictionary: dictionary
            )
            guard !stemResult.validAlternatives.isEmpty else { continue }

            let chosenStem: String?
            if stemResult.validAlternatives.count == 1 {
                chosenStem = stemResult.validAlternatives[0]
            } else {
                let scored = stemResult.validAlternatives.map { cand -> (candidate: String, uni: Double, score: Double) in
                    let uni = frequencyTable.unigramLog10(cand)
                    let gpa = gpaScorer.agreementScore(candidate: cand, original: rawStem, predictions: stemPredictions)
                    let prevPMI = previousWord.map { frequencyTable.pmiBoost(previous: $0, current: cand) } ?? 0.0
                    let cliticPMI: Double
                    if let candHarmony = harmonyClass(for: cand) {
                        let candClitic = cliticForm(for: template, harmony: candHarmony)
                        cliticPMI = frequencyTable.pmiBoost(previous: cand, current: candClitic)
                    } else {
                        cliticPMI = 0.0
                    }
                    return (cand, uni, uni + 1.10 * gpa + 1.85 * prevPMI + 0.35 * cliticPMI)
                }.sorted { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.candidate < rhs.candidate
                }

                if scored.count >= 2 && (scored[0].score - scored[1].score) >= 0.45 {
                    chosenStem = scored[0].candidate
                } else if scored.count >= 2,
                          scored[0].uni <= -7.5,
                          scored[1].uni <= -7.5,
                          scored[0].score > scored[1].score,
                          scored[0].candidate == gpaScorer.oneWayPredictedWord(for: rawStem, inSentence: sentence, wordRange: stemRange) {
                    chosenStem = scored[0].candidate
                } else {
                    chosenStem = nil
                }
            }

            guard let restoredStem = chosenStem,
                  let harmony = harmonyClass(for: restoredStem) else {
                continue
            }

            let harmonizedClitic = cliticForm(for: template, harmony: harmony)
            if requiresCollocationEvidence &&
                frequencyTable.bigramConditionalLog10(previous: restoredStem, current: harmonizedClitic) == nil {
                continue
            }
            return ("\(restoredStem) \(harmonizedClitic)", "spell.joint.question_clitic", true)
        }

        return nil
    }

    // MARK: - Whole-Word Evidence

    /// Whether `lowered` is a word whose own last consonant is `m`, optionally followed by a copula:
    /// `ölçümü(dür)`, `yirmi(dir)`, `resmi(ydi)`, `işlemi(yse)`.
    ///
    /// Such words take a plural (`ölçümler`, `yirmiler`). A stem fused with the question particle does not
    /// (`geldimler`, `hastamlar`), even though Hunspell accepts `hastamı` as "my patient".
    static func isInflectedMWord(
        _ lowered: String,
        dictionary: HunspellDictionary,
        frequencyTable: TurkishFrequencyTable
    ) -> Bool {
        // Every template starts with the two-letter particle; the rest is the copula or person ending.
        let minimumBaseUnigramLog10 = -6.5
        return templates.contains { template in
            guard lowered.hasSuffix(template.suffix) else { return false }
            let base = String(lowered.dropLast(template.suffix.count - 2))
            let noun = String(base.dropLast())
            guard noun.count >= 3,
                  !knownOverpermissiveClitics.contains(base),
                  CandidateGenerator.isValidTurkishWord(base, dictionary: dictionary) else {
                return false
            }

            let isFront = "eiöü".contains(base.last(where: { "aeıioöuü".contains($0) }) ?? "a")
            let plural = isFront ? "ler" : "lar"
            let baseUnigram = frequencyTable.unigramLog10(base)
            let isAttested = baseUnigram >= minimumBaseUnigramLog10

            if CandidateGenerator.isValidTurkishWord(noun + plural, dictionary: dictionary),
               isAttested || [noun, noun + plural].contains(where: {
                   frequencyTable.unigramLog10($0) >= minimumBaseUnigramLog10
               }) {
                return true
            }
            guard isAttested else { return false }
            if CandidateGenerator.isValidTurkishWord(base + plural, dictionary: dictionary) {
                return true
            }
            // `ismi`, `hacmi`: the noun drops a vowel (`isim`), which a 1st-person possessive never does.
            return !"aeıioöuü".contains(noun.dropLast().last ?? "a")
        }
    }

    // MARK: - Vowel Harmony Helpers

    /// Spells a separate question particle typed without Turkish characters to match the word before it:
    /// `mi` -> `mı` after `kullanılsın`, `mu` -> `mü` after `gördün`.
    ///
    /// Returns `nil` when `typed` is no such particle, or when the word before it does not settle the spelling:
    /// many loanwords in `-al`, `-ol` and `-ul` take front vowels (`normal mi`), and `müdür` is also a noun.
    static func harmonizedParticle(_ typed: String, after previous: String) -> String? {
        guard let candidates = particlesByTypedForm[typed],
              let harmony = harmonyClass(for: previous)
        else { return nil }
        let word = TurkishLocale.lowercased(previous)
        if harmony == .backUnrounded || harmony == .backRounded, word.hasSuffix("l") { return nil }

        for template in candidates {
            let form = cliticForm(for: template, harmony: harmony)
            if TurkishLocale.asciiFolded(form) == typed {
                return form.hasPrefix("müdür") ? nil : form
            }
        }
        return nil
    }

    /// Question particles by their spelling without Turkish characters.
    private static let particlesByTypedForm: [String: [CliticTemplate]] = {
        var result: [String: [CliticTemplate]] = [:]
        for template in templates {
            result[TurkishLocale.asciiFolded(template.suffix), default: []].append(template)
        }
        return result
    }()

    private static func harmonyClass(for stem: String) -> VowelHarmonyClass? {
        let lower = TurkishLocale.lowercased(stem)
        if let override = palatalLoanwordStems[lower] {
            return override
        }

        for ch in lower.reversed() {
            switch ch {
            case "e", "i":
                return .frontUnrounded
            case "a", "ı":
                return .backUnrounded
            case "o", "u":
                return .backRounded
            case "ö", "ü":
                return .frontRounded
            default:
                continue
            }
        }
        return nil
    }

    private static func cliticForm(for template: CliticTemplate, harmony: VowelHarmonyClass) -> String {
        switch harmony {
        case .frontUnrounded:
            return template.forms.i
        case .backUnrounded:
            return template.forms.dotlessI
        case .backRounded:
            return template.forms.u
        case .frontRounded:
            return template.forms.uUmlaut
        }
    }
}
