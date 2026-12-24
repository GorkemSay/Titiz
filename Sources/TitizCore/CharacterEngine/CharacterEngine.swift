import Foundation

/// Tunable, principled scoring parameters for the Phase 3 3-Bucket Character Engine.
public struct CharacterEngineConfiguration: Sendable, Equatable {
    public let bigramWeight: Double
    public let gpaWeight: Double
    /// Minimum score margin required to replace a valid Turkish original with another Turkish candidate.
    public let originalValidOverrideThreshold: Double
    /// The same margin when the valid original is far rarer than the candidate (`bos` next to `boş`).
    public let rareOriginalOverrideThreshold: Double
    /// Minimum score separation above the runner-up Turkish candidate when overriding a valid original.
    public let runnerUpMargin: Double
    /// Minimum score separation required when an ASCII original collides with the English wordlist.
    public let englishCollisionMargin: Double
    /// Minimum unigram log10 probability for a replacement overriding an English wordlist collision.
    public let englishCollisionMinUnigramLog10: Double

    public static let `default` = CharacterEngineConfiguration(
        bigramWeight: 2.45,
        gpaWeight: 1.10,
        originalValidOverrideThreshold: 2.00,
        rareOriginalOverrideThreshold: 1.00,
        runnerUpMargin: 0.45,
        englishCollisionMargin: 1.00,
        englishCollisionMinUnigramLog10: -6.0
    )

    public init(
        bigramWeight: Double,
        gpaWeight: Double,
        originalValidOverrideThreshold: Double,
        rareOriginalOverrideThreshold: Double,
        runnerUpMargin: Double,
        englishCollisionMargin: Double,
        englishCollisionMinUnigramLog10: Double
    ) {
        self.bigramWeight = bigramWeight
        self.gpaWeight = gpaWeight
        self.originalValidOverrideThreshold = originalValidOverrideThreshold
        self.rareOriginalOverrideThreshold = rareOriginalOverrideThreshold
        self.runnerUpMargin = runnerUpMargin
        self.englishCollisionMargin = englishCollisionMargin
        self.englishCollisionMinUnigramLog10 = englishCollisionMinUnigramLog10
    }
}

/// Pure Swift 3-bucket Turkish diacritic restoration engine.
///
/// Guarantees strict one-way ASCII-to-diacritic restoration: already-present Turkish diacritics
/// (`ç, ğ, ı, İ, ö, ş, ü`) and protected spans are never altered.
public struct CharacterEngine: Sendable {
    private let dictionary: HunspellDictionary
    private let gpaScorer: GPAScorer
    private let englishWordlist: EnglishWordlist
    private let frequencyTable: TurkishFrequencyTable
    private let asciiFoldedTurkishEntities: Set<String>
    private let config: CharacterEngineConfiguration

    public init(
        dictionary: HunspellDictionary,
        gpaScorer: GPAScorer,
        englishWordlist: EnglishWordlist,
        frequencyTable: TurkishFrequencyTable,
        asciiFoldedTurkishEntities: Set<String> = [],
        config: CharacterEngineConfiguration = .default
    ) {
        self.dictionary = dictionary
        self.gpaScorer = gpaScorer
        self.englishWordlist = englishWordlist
        self.frequencyTable = frequencyTable
        self.asciiFoldedTurkishEntities = asciiFoldedTurkishEntities
        self.config = config
    }

    private struct PendingBucket2Item {
        let tokenIndex: Int
        let stem: String
        let result: CandidateGenerationResult
        let predictions: [GPACharPrediction]
    }

    private struct AppliedEditDraft {
        let origin: EditOrigin
        let ruleID: String
        let bucket: CharacterBucket
        let confidence: Double
        let originalStem: String
        let replacementStem: String
        let alternatives: [String]
    }

    /// Runs two-pass Bucket 0 / 1 / 2 character restoration on `document`.
    public func process(_ document: AnalyzedDocument) -> CorrectionResult {
        let tokens = document.tokens
        let normalizedText = document.normalized.text

        var updatedStems: [Int: String] = [:]
        var appliedDrafts: [Int: AppliedEditDraft] = [:]
        var pendingBucket2: [PendingBucket2Item] = []
        var pendingSuggestions: [Int: [String]] = [:]
        var intraDocCache: [String: CandidateGenerationResult] = [:]

        let restorableProtected = ProtectedTurkishText(
            dictionary: dictionary,
            englishWordlist: englishWordlist,
            frequencyTable: frequencyTable
        ).restorableIndices(in: tokens)

        // Pass 1: Evaluate all eligible unprotected tokens; apply Bucket 1 immediately so Pass 2
        // sees restored neighboring Turkish words for bigram disambiguation.
        for index in tokens.indices {
            let token = tokens[index]
            guard !token.isProtected || restorableProtected.contains(index) else { continue }

            let stem: String
            switch token.kind {
            case .word:
                stem = token.text
            case let .apostropheWord(wordStem, _, _):
                stem = wordStem
            case .punctuation, .whitespace, .protectedSpan:
                continue
            }

            var computedPredictions: [GPACharPrediction]?
            func loadPredictions() -> [GPACharPrediction] {
                if let existing = computedPredictions {
                    return existing
                }
                let stemEnd = normalizedText.index(token.range.lowerBound, offsetBy: stem.count)
                let stemRange = token.range.lowerBound..<stemEnd
                let preds = gpaScorer.predictions(for: stem, inSentence: normalizedText, wordRange: stemRange)
                computedPredictions = preds
                return preds
            }

            let genResult: CandidateGenerationResult
            if let cached = intraDocCache[stem] {
                genResult = cached
            } else {
                let stemChars = Array(stem)
                guard stemChars.count >= 2 else { continue }
                let mutableCount = CandidateGenerator.mutablePositions(in: stemChars).count
                guard mutableCount > 0 else { continue }

                // Only compute GPA predictions eagerly when `mutableCount > 7` (needed for bounded beam search).
                let gpaForGen = mutableCount > 7 ? loadPredictions() : []
                let computed = CandidateGenerator.generate(
                    for: stem,
                    gpaPredictions: gpaForGen,
                    dictionary: dictionary
                )
                if computed.mutableCount <= 7 {
                    intraDocCache[stem] = computed
                }
                genResult = computed
            }

            // The frequency table knows words that Hunspell lacks, mostly names (`Tuğçe`, `Nişantaşı`). They
            // are also preferred over dictionary words too obscure to be meant (`Iğdır` over `İğdir`).
            if !genResult.originalIsValid,
               genResult.validAlternatives.allSatisfy({ frequencyTable.unigramLog10($0) < -6.0 }),
               let attested = attestedRestoration(of: stem),
               !genResult.validAlternatives.contains(attested) {
                updatedStems[index] = attested
                appliedDrafts[index] = AppliedEditDraft(
                    origin: .character,
                    ruleID: "char.bucket1",
                    bucket: .bucket1,
                    confidence: 0.90,
                    originalStem: stem,
                    replacementStem: attested,
                    alternatives: genResult.validAlternatives
                )
                continue
            }

            // Bucket 0: 0 valid Turkish alternatives -> leave untouched.
            guard !genResult.validAlternatives.isEmpty else {
                continue
            }

            let isTurkishEntity = isASCIIFoldedTurkishEntity(stem)

            // A word that is attested exactly as typed is most likely a foreign name (`Icardi`, `Sato`):
            // offer the Turkish form as a suggestion instead of applying it.
            if !genResult.originalIsValid, !isTurkishEntity,
               isAttestedAsTyped(stem, alternatives: genResult.validAlternatives) {
                pendingSuggestions[index] = genResult.validAlternatives.filter { isPlausible($0, insteadOf: stem) }
                continue
            }

            let collidesWithEnglish = !isTurkishEntity && (
                englishWordlist.contains(stem)
                || englishWordlist.containsForeignStemWithTurkishSuffix(stem)
            )

            // Bucket 1: original invalid, exactly 1 valid Turkish candidate, and not an English collision.
            if !genResult.originalIsValid && genResult.validAlternatives.count == 1 && !collidesWithEnglish {
                let replacement = genResult.validAlternatives[0]
                updatedStems[index] = replacement
                appliedDrafts[index] = AppliedEditDraft(
                    origin: .character,
                    ruleID: "char.bucket1",
                    bucket: .bucket1,
                    confidence: 1.0,
                    originalStem: stem,
                    replacementStem: replacement,
                    alternatives: []
                )
            } else {
                pendingBucket2.append(
                    PendingBucket2Item(
                        tokenIndex: index,
                        stem: stem,
                        result: genResult,
                        predictions: loadPredictions()
                    )
                )
            }
        }

        // Pass 2: Disambiguate Bucket 2 candidates using Pass-1-restored neighbors + frequency + GPA.
        // For contiguous Bucket 2 chains (e.g. `uc gun -> üç gün`, `on uc -> on üç`, `ic isleri -> iç işleri`),
        // run a lightweight Viterbi DP pass to provide provisional bidirectional bigram context while still
        // enforcing the exact same conservative per-token confidence gates.
        let provisionalChainStems = solveAdjacentBucket2Chains(
            pendingBucket2: pendingBucket2,
            tokens: tokens,
            updatedStems: updatedStems
        )

        for item in pendingBucket2 {
            let tokenIdx = item.tokenIndex
            let scoringStems = provisionalChainStems.merging(updatedStems) { _, committed in committed }
            let prevWord = neighborStem(before: tokenIdx, in: tokens, updatedStems: scoringStems)
            let nextWord = neighborStem(after: tokenIdx, in: tokens, updatedStems: scoringStems)

            let candidateList = [item.stem] + item.result.validAlternatives
            let scoredCandidates: [(candidate: String, score: Double)] = candidateList.map { cand in
                let uni = frequencyTable.unigramLog10(cand)
                let biPrev = prevWord.map { frequencyTable.pmiBoost(previous: $0, current: cand) } ?? 0.0
                let biNext = nextWord.map { frequencyTable.pmiBoost(previous: cand, current: $0) } ?? 0.0
                let gpaAgree = gpaScorer.agreementScore(
                    candidate: cand,
                    original: item.stem,
                    predictions: item.predictions
                )
                let total = uni + config.bigramWeight * (biPrev + biNext) + config.gpaWeight * gpaAgree
                return (cand, total)
            }

            let origScore = scoredCandidates[0].score
            let rankedAlternatives = scoredCandidates.dropFirst().sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.candidate < rhs.candidate
            }

            guard var bestAlt = rankedAlternatives.first else { continue }
            let secondScore = rankedAlternatives.count > 1 ? rankedAlternatives[1].score : -Double.greatestFiniteMagnitude

            let isEnglishWord = !isASCIIFoldedTurkishEntity(item.stem) && (
                englishWordlist.contains(item.stem)
                || englishWordlist.containsForeignStemWithTurkishSuffix(item.stem)
            )
            let isTurkishInflection = isEnglishWord
                && isInflectedTurkishStem(bestAlt.candidate, typedAs: item.stem)
            var shouldApply = false
            var computedConfidence = 0.0

            if isEnglishWord {
                let prevLangWord = nearestLanguageNeighbor(before: tokenIdx, in: tokens, updatedStems: updatedStems)
                let nextLangWord = nearestLanguageNeighbor(after: tokenIdx, in: tokens, updatedStems: updatedStems)
                let prevIsForeign = isForeignContextWord(prevLangWord)
                let nextIsForeign = isForeignContextWord(nextLangWord)
                let prevIsTurkish = isTurkishContextWord(prevLangWord)
                let nextIsTurkish = isTurkishContextWord(nextLangWord)
                let sentLang = sentenceLanguageContext(around: tokenIdx, in: tokens, updatedStems: updatedStems)

                let isEmbeddedInForeignContext =
                    (prevIsForeign && !nextIsTurkish)
                    || (nextIsForeign && !prevIsTurkish)
                    || (sentLang.foreignCount > sentLang.turkishCount)

                if isTurkishInflection {
                    // `kartiniz`, `suresi`: Turkish words that merely look like an English word with a suffix.
                    let marginOverRunnerUp = bestAlt.score - secondScore
                    let marginOverOrig = bestAlt.score - origScore
                    if !isEmbeddedInForeignContext,
                       marginOverRunnerUp >= config.runnerUpMargin,
                       !item.result.originalIsValid || marginOverOrig >= config.englishCollisionMargin {
                        shouldApply = true
                        computedConfidence = sigmoidConfidence(min(marginOverRunnerUp, max(marginOverOrig, 0.0)) + 0.6)
                    }
                } else if !item.result.originalIsValid {
                    let hasTurkishContext =
                        prevIsTurkish || nextIsTurkish || (sentLang.turkishCount >= 1 && sentLang.foreignCount == 0)
                    let bestUni = frequencyTable.unigramLog10(bestAlt.candidate)

                    if !isEmbeddedInForeignContext && hasTurkishContext {
                        let marginOverRunnerUp = bestAlt.score - secondScore
                        let marginOverOrig = bestAlt.score - origScore
                        if marginOverOrig >= config.englishCollisionMargin,
                           marginOverRunnerUp >= config.runnerUpMargin,
                           bestUni >= config.englishCollisionMinUnigramLog10 {
                            shouldApply = true
                            computedConfidence = sigmoidConfidence(marginOverOrig - config.englishCollisionMargin + 1.0)
                        }
                    }
                } else {
                    let marginOverOrig = bestAlt.score - origScore
                    let marginOverRunnerUp = bestAlt.score - secondScore
                    if !isEmbeddedInForeignContext,
                       marginOverOrig >= config.originalValidOverrideThreshold,
                       frequencyTable.unigramLog10(bestAlt.candidate) >= config.englishCollisionMinUnigramLog10,
                       marginOverRunnerUp >= config.runnerUpMargin {
                        shouldApply = true
                        computedConfidence = sigmoidConfidence(marginOverOrig - config.originalValidOverrideThreshold + 0.8)
                    }
                }
            } else if item.result.originalIsValid {
                let marginOverOrig = bestAlt.score - origScore
                let marginOverRunnerUp = bestAlt.score - secondScore
                // An `I` typed in capitals says nothing about the dot, so the typed form deserves less trust.
                let isWeakOriginal = (CandidateGenerator.isAllCaps(item.stem)
                    && zip(item.stem, bestAlt.candidate).contains { $0 == "I" && $1 == "İ" })
                    || isRareComparedWith(bestAlt.candidate, typed: item.stem)
                let threshold = isWeakOriginal
                    ? config.rareOriginalOverrideThreshold
                    : config.originalValidOverrideThreshold
                if marginOverOrig >= threshold,
                   marginOverRunnerUp >= config.runnerUpMargin {
                    shouldApply = true
                    computedConfidence = sigmoidConfidence(marginOverOrig - threshold + 0.8)
                }
            } else {
                // Original invalid, 2+ valid Turkish candidates, not in English wordlist
                let marginOverRunnerUp = bestAlt.score - secondScore
                if let attested = bestByAttestedPrefix(rankedAlternatives.map(\.candidate)),
                   let match = rankedAlternatives.first(where: { $0.candidate == attested }) {
                    bestAlt = match
                    shouldApply = true
                    computedConfidence = 0.80
                } else if marginOverRunnerUp >= config.runnerUpMargin {
                    shouldApply = true
                    computedConfidence = sigmoidConfidence(marginOverRunnerUp + 0.6)
                }
            }

            if shouldApply {
                updatedStems[tokenIdx] = bestAlt.candidate
                let alts = rankedAlternatives.map(\.candidate).filter { $0 != bestAlt.candidate } + [item.stem]
                appliedDrafts[tokenIdx] = AppliedEditDraft(
                    origin: .character,
                    ruleID: "char.bucket2",
                    bucket: .bucket2,
                    confidence: computedConfidence,
                    originalStem: item.stem,
                    replacementStem: bestAlt.candidate,
                    alternatives: alts
                )
            } else {
                // The surrounding words may favor a spelling that is rare on its own.
                pendingSuggestions[tokenIdx] = rankedAlternatives
                    .filter { $0.score >= origScore || isPlausible($0.candidate, insteadOf: item.stem) }
                    .map(\.candidate)
            }
        }

        // Reassemble correctedText and build exact UTF-16 ranges for edits and ambiguous suggestions.
        var correctedText = String()
        correctedText.reserveCapacity(normalizedText.utf8.count + 16)
        var correctedUTF16Cursor = 0

        var edits: [Edit] = []
        var ambiguousSuggestions: [AmbiguousTokenSuggestion] = []

        for index in tokens.indices {
            let token = tokens[index]
            let stemUTF16Length: Int
            let renderedText: String
            var restoredApostropheSuffix: String?

            switch token.kind {
            case .word:
                stemUTF16Length = token.utf16Range.length
                renderedText = updatedStems[index] ?? token.text
            case let .apostropheWord(wordStem, apostrophe, suffix):
                stemUTF16Length = wordStem.utf16.count
                let finalStem = updatedStems[index] ?? wordStem
                let restoredSuffix = TurkishApostropheSuffixRestorer.restoreSuffixIfApplicable(
                    for: token,
                    finalStem: finalStem,
                    isTurkishCapitals: restorableProtected.contains(index),
                    englishWordlist: englishWordlist,
                    dictionary: dictionary
                )
                restoredApostropheSuffix = restoredSuffix
                let finalSuffix = restoredSuffix ?? suffix
                renderedText = finalStem + String(apostrophe) + finalSuffix
            case .punctuation, .whitespace, .protectedSpan:
                stemUTF16Length = token.utf16Range.length
                renderedText = token.text
            }

            let normStemRange = UTF16Range(location: token.utf16Range.location, length: stemUTF16Length)
            let origStemRange = document.normalized.originalUTF16Range(for: normStemRange)

            if let restoredSuffix = restoredApostropheSuffix,
               case let .apostropheWord(_, apostrophe, _) = token.kind {
                let origTokenRange = document.normalized.originalUTF16Range(for: token.utf16Range)
                let origTokenText: String
                if document.normalized.wasAlreadyNFC {
                    origTokenText = token.text
                } else {
                    let origNS = document.normalized.original as NSString
                    let safeLen = min(origTokenRange.length, max(0, origNS.length - origTokenRange.location))
                    origTokenText = origNS.substring(with: NSRange(location: origTokenRange.location, length: safeLen))
                }
                let correctedTokenRange = UTF16Range(
                    location: correctedUTF16Cursor,
                    length: renderedText.utf16.count
                )
                if let draft = appliedDrafts[index] {
                    edits.append(
                        Edit(
                            origin: draft.origin,
                            ruleID: draft.ruleID,
                            bucket: draft.bucket,
                            confidence: draft.confidence,
                            original: origTokenText,
                            replacement: renderedText,
                            alternatives: draft.alternatives.map { $0 + String(apostrophe) + restoredSuffix },
                            originalRange: origTokenRange,
                            correctedRange: correctedTokenRange
                        )
                    )
                } else {
                    edits.append(
                        Edit(
                            origin: .character,
                            ruleID: "char.bucket1",
                            bucket: .bucket1,
                            confidence: 1.0,
                            original: origTokenText,
                            replacement: renderedText,
                            alternatives: [],
                            originalRange: origTokenRange,
                            correctedRange: correctedTokenRange
                        )
                    )
                }
            } else if let draft = appliedDrafts[index] {
                let correctedStemRange = UTF16Range(
                    location: correctedUTF16Cursor,
                    length: draft.replacementStem.utf16.count
                )
                edits.append(
                    Edit(
                        origin: draft.origin,
                        ruleID: draft.ruleID,
                        bucket: draft.bucket,
                        confidence: draft.confidence,
                        original: draft.originalStem,
                        replacement: draft.replacementStem,
                        alternatives: draft.alternatives,
                        originalRange: origStemRange,
                        correctedRange: correctedStemRange
                    )
                )
            } else if let candidates = pendingSuggestions[index], !candidates.isEmpty {
                let correctedSuggestionRange = UTF16Range(
                    location: correctedUTF16Cursor,
                    length: token.stemText.utf16.count
                )
                ambiguousSuggestions.append(
                    AmbiguousTokenSuggestion(
                        original: token.stemText,
                        originalRange: origStemRange,
                        correctedRange: correctedSuggestionRange,
                        candidates: candidates
                    )
                )
            }

            correctedText.append(renderedText)
            correctedUTF16Cursor += renderedText.utf16.count
        }

        return CorrectionResult(
            originalText: document.normalized.original,
            correctedText: correctedText,
            mode: .character,
            edits: edits,
            ambiguousSuggestions: ambiguousSuggestions
        )
    }

    /// Finds a spelling that Hunspell does not know when the frequency table has one clear Turkish spelling:
    /// reasonably common, and at least 10 times as common as both the typed form and any other spelling.
    private func attestedRestoration(of stem: String) -> String? {
        let minimumUnigramLog10 = -6.5
        let requiredLead = 1.0

        guard !englishWordlist.contains(stem),
              !englishWordlist.containsForeignStemWithTurkishSuffix(stem)
        else { return nil }

        var best: (candidate: String, score: Double)?
        var runnerUp = frequencyTable.unigramLog10(stem)
        for variant in CandidateGenerator.uncheckedVariants(of: stem) {
            let score = frequencyTable.unigramLog10(variant)
            if let current = best, score <= current.score {
                runnerUp = max(runnerUp, score)
            } else {
                if let current = best { runnerUp = max(runnerUp, current.score) }
                best = (variant, score)
            }
        }
        guard let best, best.score >= minimumUnigramLog10, best.score - runnerUp >= requiredLead else { return nil }
        // In capitals, a dotted `İ` alone is no evidence for Turkish: `SIEMENS` is attested as `siemens`.
        if CandidateGenerator.isAllCaps(stem),
           TurkishLocale.lowercased(best.candidate).allSatisfy(\.isASCII) { return nil }
        return best.candidate
    }

    private func isASCIIFoldedTurkishEntity(_ stem: String) -> Bool {
        asciiFoldedTurkishEntities.contains(stem)
            || (CandidateGenerator.isAllCaps(stem) && asciiFoldedTurkishEntities.contains(stem.capitalized))
    }

    /// Returns `true` when a valid word is so rare next to its Turkish alternative that it was hardly meant
    /// (`bos`, a printing mark, next to `boş`). Capitalized words may be names and need more evidence.
    private func isRareComparedWith(_ candidate: String, typed: String) -> Bool {
        let maximumTypedUnigramLog10 = -5.5
        let requiredLead = typed.first?.isUppercase == true ? 2.0 : 1.5
        let typedScore = frequencyTable.unigramLog10(typed)
        return typedScore <= maximumTypedUnigramLog10
            && frequencyTable.unigramLog10(candidate) - typedScore >= requiredLead
    }

    /// Returns `true` when a word that looks like an English stem with a Turkish suffix is really an inflected
    /// Turkish word: the same split also yields a Turkish stem (`kart|ınız`, `süre|si`, `gün|lerde`).
    ///
    /// Mixed words fail this check, because their only Turkish reading splits elsewhere (`cost|u` but
    /// `coş|tu`) or needs an obscure stem (`log|larini` but `loğ|larını`).
    private func isInflectedTurkishStem(_ candidate: String, typedAs typed: String) -> Bool {
        let minimumChangedStemUnigramLog10 = -5.5
        let commonWordUnigramLog10 = -5.3
        let candidateScore = frequencyTable.unigramLog10(candidate)
        let isAttested = candidateScore > TurkishFrequencyTable.unseenUnigramLog10

        return englishWordlist.foreignStemLengths(in: typed).contains { length in
            let stem = TurkishLocale.lowercased(String(candidate.prefix(length)))
            guard dictionary.contains(stem) else { return false }

            if stem == typed.prefix(length).lowercased() {
                // Capitalized words may be foreign names (`Urbani`), so they need evidence of their own.
                let suffix = typed.dropFirst(length).lowercased()
                return isAttested || typed.first?.isLowercase == true
                    || suffix.hasPrefix("lar") || suffix.hasPrefix("ler")
            }
            return candidateScore >= commonWordUnigramLog10
                || (isAttested && frequencyTable.unigramLog10(stem) >= minimumChangedStemUnigramLog10)
        }
    }

    /// Returns `true` when `candidate` is common enough next to the typed word to be worth suggesting:
    /// `işim` for `isim`, but not `bü` for `bu`.
    private func isPlausible(_ candidate: String, insteadOf typed: String) -> Bool {
        let maximumLag = 1.5
        let typedScore = frequencyTable.unigramLog10(typed)
        let candidateScore = frequencyTable.unigramLog10(candidate)
        if candidateScore <= TurkishFrequencyTable.unseenUnigramLog10 {
            return typedScore <= TurkishFrequencyTable.unseenUnigramLog10
        }
        return typedScore - candidateScore <= maximumLag
    }

    /// Returns `true` when the frequency table supports the typed spelling over every Turkish alternative.
    ///
    /// Turkish words typed without diacritics are rare in the corpus compared with their correct form, so
    /// near-equal frequency marks a foreign word. Capitalized words need less evidence.
    private func isAttestedAsTyped(
        _ stem: String,
        alternatives: [String]
    ) -> Bool {
        let typed = frequencyTable.unigramLog10(stem)
        guard typed > TurkishFrequencyTable.unseenUnigramLog10 else { return false }

        let requiredLead = stem.first?.isUppercase == true ? -0.5 : 1.0
        return alternatives.allSatisfy { typed - frequencyTable.unigramLog10($0) >= requiredLead }
    }

    /// Picks between long inflected forms that are all missing from the frequency table by comparing their
    /// longest attested beginnings (`sıkıştırıyor` over `sikiştiriyor` for `sikistiriyorum`).
    ///
    /// Returns `nil` when any candidate is attested itself or the evidence does not clearly favor one.
    private func bestByAttestedPrefix(_ candidates: [String]) -> String? {
        let minimumPrefixLength = 5
        let requiredMargin = 1.0
        let floor = TurkishFrequencyTable.unseenUnigramLog10

        guard candidates.count > 1,
              let length = candidates.first?.count,
              length > minimumPrefixLength,
              candidates.allSatisfy({ frequencyTable.unigramLog10($0) <= floor })
        else { return nil }

        for prefixLength in stride(from: length - 1, through: minimumPrefixLength, by: -1) {
            let ranked = candidates
                .map { (candidate: $0, score: frequencyTable.unigramLog10(String($0.prefix(prefixLength)))) }
                .sorted { $0.score > $1.score }
            guard ranked[0].score > floor else { continue }
            return ranked[0].score - ranked[1].score >= requiredMargin ? ranked[0].candidate : nil
        }
        return nil
    }

    // MARK: - Private Context Helpers

    /// Runs exact Viterbi DP over contiguous chains of 2+ adjacent `PendingBucket2Item`s so
    /// neighboring ambiguous tokens (e.g. `uc gun`, `on uc`, `ic isleri`) inform each other's
    /// bigram `pmiBoost` scores symmetrically before the conservative decision gate runs.
    private func solveAdjacentBucket2Chains(
        pendingBucket2: [PendingBucket2Item],
        tokens: [Token],
        updatedStems: [Int: String]
    ) -> [Int: String] {
        guard pendingBucket2.count >= 2 else { return [:] }

        var provisional: [Int: String] = [:]
        var chainStart = 0

        while chainStart < pendingBucket2.count {
            var chainEnd = chainStart
            while chainEnd + 1 < pendingBucket2.count,
                  neighborTokenIndex(after: pendingBucket2[chainEnd].tokenIndex, in: tokens)
                      == pendingBucket2[chainEnd + 1].tokenIndex {
                chainEnd += 1
            }

            if chainEnd > chainStart {
                let chain = Array(pendingBucket2[chainStart...chainEnd])
                let leftFixed = neighborStem(before: chain[0].tokenIndex, in: tokens, updatedStems: updatedStems)
                let rightFixed = neighborStem(after: chain[chain.count - 1].tokenIndex, in: tokens, updatedStems: updatedStems)

                let candidateSets: [[String]] = chain.map { [$0.stem] + $0.result.validAlternatives }
                let unaryScores: [[Double]] = chain.enumerated().map { pos, item in
                    candidateSets[pos].map { cand in
                        let uni = frequencyTable.unigramLog10(cand)
                        let gpaAgree = gpaScorer.agreementScore(
                            candidate: cand,
                            original: item.stem,
                            predictions: item.predictions
                        )
                        var score = uni + config.gpaWeight * gpaAgree
                        if pos == 0, let leftFixed {
                            score += config.bigramWeight * frequencyTable.pmiBoost(previous: leftFixed, current: cand)
                        }
                        if pos == chain.count - 1, let rightFixed {
                            score += config.bigramWeight * frequencyTable.pmiBoost(previous: cand, current: rightFixed)
                        }
                        return score
                    }
                }

                var dp = unaryScores[0]
                var backpointers: [[Int]] = Array(repeating: [], count: chain.count)

                for pos in 1..<chain.count {
                    let prevCands = candidateSets[pos - 1]
                    let currCands = candidateSets[pos]
                    var nextDP = Array(repeating: -Double.greatestFiniteMagnitude, count: currCands.count)
                    var bp = Array(repeating: 0, count: currCands.count)

                    for currIdx in currCands.indices {
                        let currCand = currCands[currIdx]
                        for prevIdx in prevCands.indices {
                            let trans = config.bigramWeight * frequencyTable.pmiBoost(
                                previous: prevCands[prevIdx],
                                current: currCand
                            )
                            let candidateTotal = dp[prevIdx] + trans + unaryScores[pos][currIdx]
                            if candidateTotal > nextDP[currIdx] {
                                nextDP[currIdx] = candidateTotal
                                bp[currIdx] = prevIdx
                            }
                        }
                    }

                    dp = nextDP
                    backpointers[pos] = bp
                }

                var bestLastIdx = 0
                for idx in 1..<dp.count where dp[idx] > dp[bestLastIdx] {
                    bestLastIdx = idx
                }

                var chosen = Array(repeating: 0, count: chain.count)
                chosen[chain.count - 1] = bestLastIdx
                for pos in stride(from: chain.count - 1, through: 1, by: -1) {
                    chosen[pos - 1] = backpointers[pos][chosen[pos]]
                }

                for pos in chain.indices {
                    provisional[chain[pos].tokenIndex] = candidateSets[pos][chosen[pos]]
                }
            }

            chainStart = chainEnd + 1
        }

        return provisional
    }

    private func neighborTokenIndex(after index: Int, in tokens: [Token]) -> Int? {
        var cursor = index + 1
        while cursor < tokens.count {
            let tok = tokens[cursor]
            switch tok.kind {
            case .whitespace:
                if tok.text.contains(where: \.isNewline) { return nil }
                cursor += 1
            case .punctuation:
                if ".!?;:\"".contains(tok.text) { return nil }
                cursor += 1
            case .word, .apostropheWord:
                return cursor
            case .protectedSpan:
                return nil
            }
        }
        return nil
    }

    private func neighborStem(
        before index: Int,
        in tokens: [Token],
        updatedStems: [Int: String]
    ) -> String? {
        var cursor = index - 1
        while cursor >= 0 {
            let tok = tokens[cursor]
            switch tok.kind {
            case .whitespace:
                if tok.text.contains(where: \.isNewline) { return nil }
                cursor -= 1
            case .punctuation:
                if ".!?;:\"".contains(tok.text) { return nil }
                cursor -= 1
            case .word, .apostropheWord:
                return updatedStems[cursor] ?? tok.stemText
            case .protectedSpan:
                return nil
            }
        }
        return nil
    }

    private func neighborStem(
        after index: Int,
        in tokens: [Token],
        updatedStems: [Int: String]
    ) -> String? {
        var cursor = index + 1
        while cursor < tokens.count {
            let tok = tokens[cursor]
            switch tok.kind {
            case .whitespace:
                if tok.text.contains(where: \.isNewline) { return nil }
                cursor += 1
            case .punctuation:
                if ".!?;:\"".contains(tok.text) { return nil }
                cursor += 1
            case .word, .apostropheWord:
                return updatedStems[cursor] ?? tok.stemText
            case .protectedSpan:
                return nil
            }
        }
        return nil
    }

    private func isForeignContextWord(_ word: String?) -> Bool {
        guard let word else { return false }
        return englishWordlist.contains(word) && !CandidateGenerator.isValidTurkishWord(word, dictionary: dictionary)
    }

    private func isTurkishContextWord(_ word: String?) -> Bool {
        guard let word else { return false }
        if TurkishLocale.containsTurkishDiacritic(word) {
            return CandidateGenerator.isValidTurkishWord(word, dictionary: dictionary)
        }
        return CandidateGenerator.isValidTurkishWord(word, dictionary: dictionary) && !englishWordlist.contains(word)
    }

    /// Finds the nearest word stem before `index` within the same sentence, skipping numeric spans
    /// (e.g. `Son 3 gun kaldi` -> sees `Son` across `3`) for language-context classification.
    private func nearestLanguageNeighbor(
        before index: Int,
        in tokens: [Token],
        updatedStems: [Int: String]
    ) -> String? {
        var cursor = index - 1
        while cursor >= 0 {
            let tok = tokens[cursor]
            switch tok.kind {
            case .whitespace:
                if tok.text.contains(where: \.isNewline) { return nil }
                cursor -= 1
            case .punctuation:
                if ".!?;:\"".contains(tok.text) { return nil }
                cursor -= 1
            case .protectedSpan(.numericOrVersion):
                cursor -= 1
            case .word, .apostropheWord:
                return updatedStems[cursor] ?? tok.stemText
            case .protectedSpan:
                return nil
            }
        }
        return nil
    }

    /// Finds the nearest word stem after `index` within the same sentence, skipping numeric spans.
    private func nearestLanguageNeighbor(
        after index: Int,
        in tokens: [Token],
        updatedStems: [Int: String]
    ) -> String? {
        var cursor = index + 1
        while cursor < tokens.count {
            let tok = tokens[cursor]
            switch tok.kind {
            case .whitespace:
                if tok.text.contains(where: \.isNewline) { return nil }
                cursor += 1
            case .punctuation:
                if ".!?;:\"".contains(tok.text) { return nil }
                cursor += 1
            case .protectedSpan(.numericOrVersion):
                cursor += 1
            case .word, .apostropheWord:
                return updatedStems[cursor] ?? tok.stemText
            case .protectedSpan:
                return nil
            }
        }
        return nil
    }

    /// Counts unambiguous Turkish vs foreign words in the same sentence around `index` (excluding `index`).
    private func sentenceLanguageContext(
        around index: Int,
        in tokens: [Token],
        updatedStems: [Int: String]
    ) -> (turkishCount: Int, foreignCount: Int) {
        var turkishCount = 0
        var foreignCount = 0

        func scan(step: Int) {
            var cursor = index + step
            while cursor >= 0 && cursor < tokens.count {
                let tok = tokens[cursor]
                switch tok.kind {
                case .whitespace:
                    if tok.text.contains(where: \.isNewline) { return }
                case .punctuation:
                    if ".!?;:".contains(tok.text) { return }
                case .word, .apostropheWord:
                    let stem = updatedStems[cursor] ?? tok.stemText
                    if isTurkishContextWord(stem) {
                        turkishCount += 1
                    } else if isForeignContextWord(stem) {
                        foreignCount += 1
                    }
                case .protectedSpan:
                    break
                }
                cursor += step
            }
        }

        scan(step: -1)
        scan(step: 1)
        return (turkishCount, foreignCount)
    }

    private func sigmoidConfidence(_ margin: Double) -> Double {
        let value = 1.0 / (1.0 + exp(-margin))
        return min(max(value, 0.5), 0.99)
    }
}
