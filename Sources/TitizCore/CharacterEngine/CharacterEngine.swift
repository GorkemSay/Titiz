import Foundation

/// Tunable, principled scoring parameters for the Phase 3 3-Bucket Character Engine.
public struct CharacterEngineConfiguration: Sendable, Equatable {
    public let bigramWeight: Double
    public let gpaWeight: Double
    /// Whether clear evidence may change words that Tier 0 and Tier 2B protect: capitals (`FETO`), possible names
    /// (`Islam'a`) and suffixes of foreign words (`Apple'in`). Off, because SPEC.md forbids it. The decision model
    /// must be trained again after a change.
    public let weighsProtectedWords: Bool

    public static let `default` = CharacterEngineConfiguration(bigramWeight: 2.45, gpaWeight: 1.10)

    public init(bigramWeight: Double, gpaWeight: Double, weighsProtectedWords: Bool = false) {
        self.bigramWeight = bigramWeight
        self.gpaWeight = gpaWeight
        self.weighsProtectedWords = weighsProtectedWords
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
    private let contextModel: ContextModel
    private let letterModel: LetterModel
    private let decisionModel: DecisionModel
    private let config: CharacterEngineConfiguration

    public init(
        dictionary: HunspellDictionary,
        gpaScorer: GPAScorer,
        englishWordlist: EnglishWordlist,
        frequencyTable: TurkishFrequencyTable,
        contextModel: ContextModel,
        letterModel: LetterModel,
        decisionModel: DecisionModel,
        asciiFoldedTurkishEntities: Set<String> = [],
        config: CharacterEngineConfiguration = .default
    ) {
        self.dictionary = dictionary
        self.gpaScorer = gpaScorer
        self.englishWordlist = englishWordlist
        self.frequencyTable = frequencyTable
        self.asciiFoldedTurkishEntities = asciiFoldedTurkishEntities
        self.contextModel = contextModel
        self.letterModel = letterModel
        self.decisionModel = decisionModel
        self.config = config
    }

    private static let minimumFrequencyOverEnglish = -6.0

    private struct PendingBucket2Item {
        let tokenIndex: Int
        let stem: String
        let result: CandidateGenerationResult
        let predictions: [GPACharPrediction]
        let source: CandidateSource
        /// Kept from other stages by its shape or as a possible name; never suggested to the user.
        var isProtected = false
    }

    /// Why the Turkish spellings of a word are considered.
    private enum CandidateSource {
        case dictionary
        /// In the dictionary, but the typed form is common too (`Icardi`).
        case attestedAsTyped
        /// Missing from the dictionary, but found in real text (`sensörü`).
        case seenInText
        /// Two known words in one (`eş|zamanlanan`), or a known stem with regular suffixes (`naira|sı`).
        case builtFromKnownParts
        /// Known in no way; only the letter patterns speak for it (`Uluırmak`).
        case guessedFromLetters
    }

    private struct UnlistedCandidates {
        let spellings: [String]
        let source: CandidateSource
    }

    private struct ScoredCandidate {
        let candidate: String
        let score: Double
        /// Support by the neighboring words and by the letter patterns; all are part of `score`.
        let previous: Double
        let next: Double
        let pattern: Double
        /// Fit with the wider context, or `nil` for a spelling that the context model never saw.
        let context: Double?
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
        process(document, onDecision: nil)
    }

    /// Reports every decision of the model to `onDecision`.
    func process(_ document: AnalyzedDocument, onDecision: ((DecisionReport) -> Void)?) -> CorrectionResult {
        let tokens = document.tokens
        let normalizedText = document.normalized.text

        var updatedStems: [Int: String] = [:]
        var appliedDrafts: [Int: AppliedEditDraft] = [:]
        var pendingBucket2: [PendingBucket2Item] = []
        var pendingSuggestions: [Int: [String]] = [:]
        var intraDocCache: [String: CandidateGenerationResult] = [:]
        var unlistedCache: [String: UnlistedCandidates] = [:]

        let protectedText = ProtectedTurkishText(
            dictionary: dictionary,
            englishWordlist: englishWordlist,
            frequencyTable: frequencyTable
        )
        let restorableProtected = protectedText.restorableIndices(in: tokens)

        // Pass 1: Evaluate all eligible unprotected tokens; apply Bucket 1 immediately so Pass 2
        // sees restored neighboring Turkish words for bigram disambiguation.
        for index in tokens.indices {
            let token = tokens[index]
            let isWeighedOnly = token.isProtected && !restorableProtected.contains(index)
            guard !isWeighedOnly || (config.weighsProtectedWords && protectedText.isWorthWeighing(token))
            else { continue }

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

            if isWeighedOnly {
                let spellings = moreCommonSpellings(of: stem)
                guard !spellings.isEmpty else { continue }
                pendingBucket2.append(
                    PendingBucket2Item(
                        tokenIndex: index,
                        stem: stem,
                        result: CandidateGenerationResult(
                            original: stem,
                            originalIsValid: CandidateGenerator.isValidTurkishWord(stem, dictionary: dictionary),
                            validAlternatives: spellings,
                            mutableCount: 0
                        ),
                        predictions: loadPredictions(),
                        source: .seenInText,
                        isProtected: true
                    )
                )
                continue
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

            // Words that the dictionary lacks may still have a Turkish spelling worth weighing.
            if genResult.validAlternatives.isEmpty {
                let unlisted: UnlistedCandidates
                if let cached = unlistedCache[stem] {
                    unlisted = cached
                } else {
                    unlisted = genResult.originalIsValid
                        ? UnlistedCandidates(spellings: moreCommonSpellings(of: stem), source: .seenInText)
                        : unlistedCandidates(of: stem)
                    unlistedCache[stem] = unlisted
                }
                // Bucket 0: no Turkish spelling at all -> leave untouched.
                guard !unlisted.spellings.isEmpty else { continue }
                pendingBucket2.append(
                    PendingBucket2Item(
                        tokenIndex: index,
                        stem: stem,
                        result: CandidateGenerationResult(
                            original: stem,
                            originalIsValid: genResult.originalIsValid,
                            validAlternatives: unlisted.spellings,
                            mutableCount: genResult.mutableCount
                        ),
                        predictions: loadPredictions(),
                        source: unlisted.source
                    )
                )
                continue
            }

            let isTurkishEntity = isASCIIFoldedTurkishEntity(stem)

            // A word that is attested exactly as typed is most likely a foreign name (`Icardi`, `Sato`).
            let isAttested = !genResult.originalIsValid && !isTurkishEntity
                && isAttestedAsTyped(stem, alternatives: genResult.validAlternatives)

            let collidesWithEnglish = !isTurkishEntity && (
                englishWordlist.contains(stem)
                || englishWordlist.containsForeignStemWithTurkishSuffix(stem)
            )

            // Bucket 1: original invalid, exactly 1 valid Turkish candidate, and not an English collision.
            if !genResult.originalIsValid && genResult.validAlternatives.count == 1
                && !collidesWithEnglish && !isAttested {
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
                        predictions: loadPredictions(),
                        source: isAttested ? .attestedAsTyped : .dictionary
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

        let typingHabits = pendingBucket2.isEmpty ? [] : typingHabits(of: tokens, restored: appliedDrafts)
        // Committed stems replace provisional ones as the loop goes along.
        var scoringStems = provisionalChainStems.merging(updatedStems) { _, committed in committed }
        let languages = ContextLanguages { [self] in contextLanguage(of: $0) }
        var sentenceLanguages = SentenceLanguageCounter(tokens: tokens) { languages.language(of: $0) }
        let contextSentences = pendingBucket2.isEmpty ? [:] : contextSentences(
            of: tokens,
            pending: pendingBucket2,
            updatedStems: updatedStems
        )
        let passage = PassageEvidence(tokens: pendingBucket2.isEmpty ? [] : tokens) {
            languages.language(of: updatedStems[$0] ?? tokens[$0].stemText)
        }
        for item in pendingBucket2 {
            let tokenIdx = item.tokenIndex
            let prevWord = neighborStem(before: tokenIdx, in: tokens, updatedStems: scoringStems)
            let nextWord = neighborStem(after: tokenIdx, in: tokens, updatedStems: scoringStems)

            let candidateList = [item.stem] + item.result.validAlternatives
            let contextScores = contextSentences[tokenIdx].map {
                contextModel.scores(of: candidateList, at: $0.position, in: $0.sentence.words)
            }
            let scoredCandidates: [ScoredCandidate] = candidateList.enumerated().map { position, cand in
                let uni = frequencyTable.unigramLog10(cand)
                let biPrev = prevWord.map { frequencyTable.pmiBoost(previous: $0, current: cand) } ?? 0.0
                let biNext = nextWord.map { frequencyTable.pmiBoost(previous: cand, current: $0) } ?? 0.0
                let gpaAgree = gpaScorer.agreementScore(
                    candidate: cand,
                    original: item.stem,
                    predictions: item.predictions
                )
                let total = uni + config.bigramWeight * (biPrev + biNext) + config.gpaWeight * gpaAgree
                return ScoredCandidate(
                    candidate: cand, score: total, previous: biPrev, next: biNext, pattern: gpaAgree,
                    context: uni > TurkishFrequencyTable.unseenUnigramLog10 ? contextScores?[position] : nil
                )
            }

            let origScore = scoredCandidates[0].score
            let rankedAlternatives = scoredCandidates.dropFirst().sorted { lhs, rhs in
                if lhs.context != rhs.context { return lhs.context ?? -.infinity > rhs.context ?? -.infinity }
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
            var hasAttestedPrefix = false
            if !item.result.originalIsValid, !isEnglishWord,
               let attested = bestByAttestedPrefix(rankedAlternatives.map(\.candidate)),
               let match = rankedAlternatives.first(where: { $0.candidate == attested }) {
                bestAlt = match
                hasAttestedPrefix = true
            }

            let shouldApply: Bool
            let computedConfidence: Double
            let particle = languages.language(of: prevWord) == .turkish
                ? prevWord.flatMap { QuestionCliticSplitter.harmonizedParticle(item.stem, after: $0) }
                : nil
            if let particle {
                // `mi`, `misin`... follow the vowels of the word before them, whatever the frequencies say.
                if let match = rankedAlternatives.first(where: { $0.candidate == particle }) { bestAlt = match }
                shouldApply = particle != item.stem
                computedConfidence = 0.95
            } else {
                let previous = nearestLanguageNeighbor(before: tokenIdx, in: tokens, updatedStems: updatedStems)
                let next = nearestLanguageNeighbor(after: tokenIdx, in: tokens, updatedStems: updatedStems)
                let previousLanguage = languages.language(of: previous)
                let nextLanguage = languages.language(of: next)
                let sentence = sentenceLanguages.counts(around: tokenIdx, updatedStems: updatedStems)
                let typed = scoredCandidates[0]
                let isEnglishStem = isEnglishWord && !englishWordlist.contains(item.stem)
                let bestLetters = letterModel.score(of: bestAlt.candidate)
                let evidence = DecisionEvidence(values: [
                    clamped(bestAlt.score - typed.score, to: 6) / 2,
                    clamped(bestAlt.score - (hasAttestedPrefix ? bestAlt.score : secondScore), to: 6) / 2,
                    (frequencyTable.unigramLog10(bestAlt.candidate) + 5) / 1.5,
                    (frequencyTable.unigramLog10(item.stem) + 5) / 1.5,
                    bestAlt.previous - typed.previous,
                    bestAlt.next - typed.next,
                    (bestAlt.pattern - typed.pattern) * 3,
                    item.result.originalIsValid ? 1 : 0,
                    isEnglishWord && !isEnglishStem ? 1 : 0,
                    isEnglishStem ? 1 : 0,
                    isTurkishInflection ? 1 : 0,
                    isASCIIFoldedTurkishEntity(item.stem) ? 1 : 0,
                    item.stem.first?.isUppercase == true ? 1 : 0,
                    CandidateGenerator.isAllCaps(item.stem) ? 1 : 0,
                    prevWord == nil ? 1 : 0,
                    Double(min(item.stem.count, 12)) / 6,
                    item.stem.count <= 2 ? 1 : 0,
                    hasAttestedPrefix ? 1 : 0,
                    previousLanguage == .foreign ? 1 : 0,
                    nextLanguage == .foreign ? 1 : 0,
                    previousLanguage == .turkish ? 1 : 0,
                    nextLanguage == .turkish ? 1 : 0,
                    Double(min(sentence.turkish, 6)) / 3,
                    Double(min(sentence.foreign, 6)) / 3,
                    typingHabits[tokenIdx],
                    item.source == .attestedAsTyped ? 1 : 0,
                    item.source == .seenInText ? 1 : 0,
                    item.source == .builtFromKnownParts ? 1 : 0,
                    clamped(beginningLead(of: bestAlt.candidate, over: item.stem), to: 3),
                    contextLead(of: bestAlt, over: [typed]),
                    contextLead(of: bestAlt, over: rankedAlternatives.filter { $0.candidate != bestAlt.candidate }),
                    tokens[tokenIdx].protection?.tier == .tier2BCollidingEntity ? 1 : 0,
                    item.source == .guessedFromLetters ? 1 : 0,
                    clamped(bestLetters - letterModel.score(of: item.stem), to: 9) / 3,
                    max(bestLetters, -6) / 2
                ] + passage.values(at: tokenIdx))
                let probability = decisionModel.probability(evidence)
                // An English word among mostly foreign words stays, whatever the model says.
                let isInForeignText = isEnglishWord && (
                    sentence.foreign > sentence.turkish
                        || (previousLanguage == .foreign && nextLanguage != .turkish)
                        || (nextLanguage == .foreign && previousLanguage != .turkish)
                )
                let isUnseenInText = [item.stem, bestAlt.candidate].allSatisfy {
                    frequencyTable.unigramLog10($0) <= TurkishFrequencyTable.unseenUnigramLog10
                }
                let mayBeName = item.source == .attestedAsTyped
                    || (item.stem.first?.isUppercase == true && (prevWord != nil || isUnseenInText)
                        && !CandidateGenerator.isAllCaps(item.stem))
                let threshold = mayBeName || typingHabits[tokenIdx] > 0
                    ? decisionModel.carefulThreshold
                    : decisionModel.threshold
                // An English word does not give way to a Turkish word that is hardly used (`Asana`, `Aşana`).
                let isObscure = isEnglishWord && !isEnglishStem
                    && frequencyTable.unigramLog10(bestAlt.candidate) < Self.minimumFrequencyOverEnglish
                // Nor does it change without a Turkish word around it (`Turn on gun`).
                let lacksTurkishContext = isEnglishWord && !isEnglishStem && sentence.turkish == 0
                    && previousLanguage != .turkish && nextLanguage != .turkish
                // Nothing is ambiguous when the typed form is invalid and has one Turkish reading (`Fontlari`).
                let isOnlyReading = isTurkishInflection
                    && !item.result.originalIsValid && rankedAlternatives.count == 1
                shouldApply = !isInForeignText && !isObscure && !lacksTurkishContext
                    && (isEnglishWord || !isCommonWordThatMayFit(
                        typed,
                        insteadOf: bestAlt,
                        sentenceLength: contextSentences[tokenIdx]?.sentence.words.count ?? 0
                    ))
                    && (isOnlyReading || probability >= threshold)
                computedConfidence = min(max(probability, 0.5), 0.99)
                onDecision?(DecisionReport(
                    location: tokens[tokenIdx].utf16Range.location,
                    typed: item.stem,
                    best: bestAlt.candidate,
                    applied: shouldApply,
                    evidence: evidence.values
                ))
            }

            if shouldApply {
                updatedStems[tokenIdx] = bestAlt.candidate
                scoringStems[tokenIdx] = bestAlt.candidate
                sentenceLanguages.update(bestAlt.candidate, at: tokenIdx)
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
            } else if !item.isProtected, item.source != .guessedFromLetters {
                // The surrounding words may favor a spelling that is rare on its own.
                pendingSuggestions[tokenIdx] = rankedAlternatives
                    .filter {
                        (item.source != .attestedAsTyped && $0.score >= origScore)
                            || isPlausible($0.candidate, insteadOf: item.stem)
                    }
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
                ) ?? learnedSuffix(for: token, after: finalStem)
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

    /// The usual spelling of a suffix after a name that no list has (`Rihanna'nın`, `Sartre'ın`), or `nil` when it is as
    /// typed or the odds are not clear.
    private func learnedSuffix(for token: Token, after stem: String) -> String? {
        let requiredLead = 2.0
        guard case let .apostropheWord(_, _, suffix) = token.kind, suffix.allSatisfy({ $0.isASCII && $0.isLowercase }),
              stem.contains(where: \.isLetter)
        else { return nil }
        let isForeign = token.protection != nil || englishWordlist.contains(stem)
        guard !isForeign || config.weighsProtectedWords else { return nil }
        switch token.protection?.tier {
        case .tier1PersonalDictionary, .tier3MultiWordEntity: return nil
        case .tier0Structural where token.protection?.structuralKind == .numericOrVersion: return nil
        default: break
        }

        func isSeen(_ word: String) -> Bool {
            frequencyTable.unigramLog10(word) > TurkishFrequencyTable.unseenUnigramLog10
        }
        let spellings = ([suffix] + CandidateGenerator.uncheckedVariants(of: suffix)).filter(isSeen)
        guard spellings.count >= 2 else { return nil }
        let scores = contextModel.suffixScores(of: spellings, after: stem, isKnown: isSeen(stem))
        let ranked = zip(spellings, scores).sorted { $0.1 > $1.1 }
        guard ranked[0].0 != suffix, ranked[0].1 - ranked[1].1 >= requiredLead else { return nil }
        return ranked[0].0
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

    /// Turkish spellings of a word when the dictionary knows neither the word nor any spelling of it.
    private func unlistedCandidates(of stem: String) -> UnlistedCandidates {
        let minimumUnigramLog10 = -7.5
        let maximumBuiltVariants = 6
        let variants = CandidateGenerator.uncheckedVariants(of: stem)

        let seen = variants.filter { frequencyTable.unigramLog10($0) >= minimumUnigramLog10 }
        if !seen.isEmpty {
            let best = highest(seen, count: 4) { frequencyTable.unigramLog10($0) }
            return UnlistedCandidates(spellings: best, source: .seenInText)
        }

        // Checking parts is costly, so only the likeliest spellings are tried.
        guard stem.count >= 4, !variants.isEmpty, !CandidateGenerator.isAllCaps(stem),
              !englishWordlist.contains(stem), !englishWordlist.containsForeignStemWithTurkishSuffix(stem)
        else { return UnlistedCandidates(spellings: [], source: .builtFromKnownParts) }
        let likely = letterModel.likelySpellings(of: stem, count: maximumBuiltVariants).filter { $0 != stem }
        let built = likely.filter(isBuiltFromKnownParts)
        return built.isEmpty
            ? UnlistedCandidates(spellings: Array(likely.prefix(1)), source: .guessedFromLetters)
            : UnlistedCandidates(spellings: built, source: .builtFromKnownParts)
    }

    /// Spellings that real text uses more often than the typed one (`Mevlüt` for `Mevlut`).
    private func moreCommonSpellings(of stem: String) -> [String] {
        let typed = frequencyTable.unigramLog10(stem)
        let common = CandidateGenerator.uncheckedVariants(of: stem).filter { frequencyTable.unigramLog10($0) > typed }
        return highest(common, count: 4) { frequencyTable.unigramLog10($0) }
    }

    private func highest(_ words: [String], count: Int, by score: (String) -> Double) -> [String] {
        let scored: [(word: String, score: Double)] = words.map { ($0, score($0)) }
        let ranked = scored.sorted { lhs, rhs in
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.word < rhs.word
        }
        return ranked.prefix(count).map { $0.word }
    }

    /// Whether `word` reads as two common words in one or as a stem from real text with regular suffixes.
    private func isBuiltFromKnownParts(_ word: String) -> Bool {
        let minimumFirstWordUnigramLog10 = -4.8
        let minimumStemUnigramLog10 = -6.5
        let letters = Array(TurkishLocale.lowercased(word))

        guard letters.count >= 6 else { return false }
        for length in 2...(letters.count - 2) {
            let head = String(letters[..<length])
            let tail = String(letters[length...])
            let headScore = frequencyTable.unigramLog10(head)
            if length >= 4, headScore >= minimumStemUnigramLog10,
               TurkishApostropheSuffixRestorer.isRegularSuffix(tail, after: head) { return true }
            if length <= 5, tail.count >= 5, headScore >= minimumFirstWordUnigramLog10,
               dictionary.contains(head, assumeNFC: true), dictionary.contains(tail, assumeNFC: true) { return true }
        }
        return false
    }

    private func isASCIIFoldedTurkishEntity(_ stem: String) -> Bool {
        asciiFoldedTurkishEntities.contains(stem)
            || (CandidateGenerator.isAllCaps(stem) && asciiFoldedTurkishEntities.contains(stem.capitalized))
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

    /// For two spellings that are both missing from the frequency table: how much more common the beginning of
    /// `candidate` is, at the longest length known for either (`kuruluş|unuz` against `kurulus|unuz`).
    private func beginningLead(of candidate: String, over typed: String) -> Double {
        let minimumLength = 3
        let floor = TurkishFrequencyTable.unseenUnigramLog10
        guard frequencyTable.unigramLog10(candidate) <= floor, frequencyTable.unigramLog10(typed) <= floor else {
            return 0
        }
        for length in stride(from: candidate.count - 1, through: minimumLength, by: -1) {
            let beginnings = (String(candidate.prefix(length)), String(typed.prefix(length)))
            guard beginnings.0 != beginnings.1 else { return 0 }
            let lead = frequencyTable.unigramLog10(beginnings.0) - frequencyTable.unigramLog10(beginnings.1)
            if lead != 0 { return lead }
        }
        return 0
    }

    // MARK: - Private Context Helpers

    /// The words of one sentence; a class, so that its words can share it.
    private final class ContextSentence {
        var words: [ContextModel.Word] = []
    }

    /// Splits the text into sentences for the context model, the same way as `scripts/train-context-model.cpp`.
    private func contextSentences(
        of tokens: [Token],
        pending: [PendingBucket2Item],
        updatedStems: [Int: String]
    ) -> [Int: (sentence: ContextSentence, position: Int)] {
        // An undecided word is known when any of its spellings is.
        let alternatives = Dictionary(uniqueKeysWithValues: pending.map { ($0.tokenIndex, $0.result.validAlternatives) })
        func word(at index: Int, _ text: String) -> ContextModel.Word {
            let spellings = [updatedStems[index] ?? text] + (alternatives[index] ?? [])
            return ContextModel.Word(text, isKnown: spellings.contains {
                frequencyTable.unigramLog10($0) > TurkishFrequencyTable.unseenUnigramLog10
            })
        }

        var result: [Int: (sentence: ContextSentence, position: Int)] = [:]
        var sentence = ContextSentence()
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .word, .apostropheWord:
                result[index] = (sentence, sentence.words.count)
                sentence.words.append(word(at: index, token.stemText))
            case .protectedSpan(.numericOrVersion):
                sentence.words.append(.number)
            case .protectedSpan(.allCapsAcronym), .protectedSpan(.camelOrMixedIdentifier):
                result[index] = (sentence, sentence.words.count)
                sentence.words.append(word(at: index, token.text))
            case .whitespace:
                if token.text.contains(where: \.isNewline) { sentence = ContextSentence() }
            case .punctuation:
                if token.text.contains(where: ".!?;:\"".contains) { sentence = ContextSentence() }
            case .protectedSpan:
                sentence = ContextSentence()
            }
        }
        return result
    }

    /// Whether the typed word is so common in Turkish that the context and the direct neighbors have to speak
    /// against it more clearly (`oldu` and `öldü`). The most common words need odds of about 20 to 1.
    private func isCommonWordThatMayFit(
        _ typed: ScoredCandidate,
        insteadOf best: ScoredCandidate,
        sentenceLength: Int
    ) -> Bool {
        guard let typedFit = typed.context, let bestFit = best.context else { return false }
        let requiredLead = 3 * min(max(frequencyTable.unigramLog10(typed.candidate) + 4.5, 0), 1)
        // In a sentence of two words, the only neighbor is all the context there is and must not count twice.
        let neighborLead = sentenceLength > 2
            ? (best.previous + best.next - typed.previous - typed.next) * log(10)
            : 0
        return requiredLead > 0 && bestFit - typedFit + neighborLead < requiredLead
    }

    /// How much better `best` fits the wider context than the best of `others`, as log odds. A spelling that the
    /// context model never saw is judged by its frequency instead.
    private func contextLead(of best: ScoredCandidate, over others: [ScoredCandidate]) -> Double {
        guard !others.isEmpty else { return 0 }
        let lead = others.map { other in
            if let own = best.context, let rival = other.context { return own - rival }
            return (frequencyTable.unigramLog10(best.candidate) - frequencyTable.unigramLog10(other.candidate)) * log(10)
        }.min() ?? 0
        return clamped(lead, to: 9) / 3
    }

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

    /// Remembers the language of every word of one text, because each is asked for many times.
    private final class ContextLanguages {
        private let classify: (String) -> SentenceLanguageCounter.Language
        private var known: [String: SentenceLanguageCounter.Language] = [:]

        init(classify: @escaping (String) -> SentenceLanguageCounter.Language) {
            self.classify = classify
        }

        func language(of word: String?) -> SentenceLanguageCounter.Language {
            guard let word else { return .unclear }
            if let language = known[word] { return language }
            let language = classify(word)
            known[word] = language
            return language
        }
    }

    private func contextLanguage(of word: String) -> SentenceLanguageCounter.Language {
        let isTurkish = CandidateGenerator.isValidTurkishWord(word, dictionary: dictionary)
        if TurkishLocale.containsTurkishDiacritic(word) { return isTurkish ? .turkish : .unclear }
        if englishWordlist.contains(word) { return isTurkish ? .unclear : .foreign }
        return isTurkish ? .turkish : .unclear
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

    /// Tells for every token whether its line was typed with Turkish characters (toward 1) or without (toward -1).
    ///
    /// Compares the words typed with such characters with those that certainly lack them. Someone who writes
    /// `yaslı metin satırları` most likely meant `yaslı`, not `yaşlı`.
    private func typingHabits(of tokens: [Token], restored: [Int: AppliedEditDraft]) -> [Double] {
        var habits = Array(repeating: 0.0, count: tokens.count)
        var lineStart = 0
        var with = 0.0
        var without = 0.0

        func finishLine(at end: Int) {
            let habit = (with - without) / (with + without + 1)
            for index in lineStart..<end { habits[index] = habit }
            lineStart = end
            with = 0
            without = 0
        }

        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .word, .apostropheWord:
                if restored[index] != nil {
                    without += 1
                } else if TurkishLocale.containsTurkishDiacritic(token.text) {
                    with += 1
                }
            case .whitespace:
                if token.text.contains(where: \.isNewline) { finishLine(at: index) }
            case .punctuation, .protectedSpan:
                break
            }
        }
        finishLine(at: tokens.count)
        return habits
    }

    private func clamped(_ value: Double, to limit: Double) -> Double {
        min(max(value, -limit), limit)
    }
}
