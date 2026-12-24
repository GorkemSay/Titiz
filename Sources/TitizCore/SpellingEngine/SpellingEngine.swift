import Foundation

/// Deterministic, high-precision Turkish spelling and punctuation engine (Phase 5).
public struct SpellingEngine: Sendable {
    private static let abbreviationWords: Set<String> = [
        "dr", "prof", "av", "doç", "uzm", "yrd", "müh", "alb", "org", "gen",
        "vb", "vs", "bkz", "örn", "yy", "sf", "no", "tel", "apt", "mah", "cad", "sok"
    ]

    private static let openingBracketOrQuote: Set<String> = [
        "\"", "'", "“", "‘", "(", "[", "{"
    ]

    private static let sentenceEndingPunctuation: Set<String> = [
        ".", "!", "?", "…"
    ]

    private static let clauseBoundaryPunctuation: Set<String> = [
        ",", ";", ":", "—", "–"
    ]

    private static let clauseBoundaryConjunctions: Set<String> = [
        "ama", "fakat", "ancak", "lakin", "çünkü", "cunku"
    ]

    private static let standaloneQuestionOperators: Set<String> = [
        "mi", "mı", "mu", "mü",
        "miyim", "mıyım", "muyum", "müyüm",
        "misin", "mısın", "musun", "müsün",
        "miyiz", "mıyız", "muyuz", "müyüz",
        "misiniz", "mısınız", "musunuz", "müsünüz",
        "miydi", "mıydı", "muydu", "müydü",
        "miydim", "mıydım", "muydum", "müydüm",
        "miydin", "mıydın", "muydun", "müydün",
        "miydik", "mıydık", "muyduk", "müydük",
        "miydiniz", "mıydınız", "muydunuz", "müydünüz",
        "miydiler", "mıydılar", "muydular", "müydüler",
        "miymiş", "mıymış", "muymuş", "müymüş", "miymis", "muymus",
        "miymişim", "mıymışım", "muymuşum", "müymüşüm",
        "miymişsin", "mıymışsın", "muymuşsun", "müymüşsün",
        "miymişiz", "mıymışız", "muymuşuz", "müymüşüz",
        "miymişsiniz", "mıymışsınız", "muymuşsunuz", "müymüşsünüz",
        "miymişler", "mıymışlar", "muymuşlar", "müymüşler",
        "miyse", "mıysa", "muysa", "müyse",
        "miysem", "mıysam", "muysam", "müysem",
        "miysen", "mıysan", "muysan", "müysen",
        "miysek", "mıysak", "muysak", "müysek",
        "miyseniz", "mıysanız", "muysanız", "müyseniz",
        "midir", "mıdır", "mudur", "müdür",
        "midirler", "mıdırlar", "mudurlar", "müdürler",
        "ne", "nasıl", "nasil", "neden", "niye", "niçin", "nicin",
        "kim", "kimi", "kime", "kimde", "kimden", "kimin",
        "nerede", "nereye", "nereden", "nere",
        "hangi", "hangisi",
        "kaç", "kac", "kaçıncı", "kacinci", "kaça", "kaca"
    ]

    private static let twoWordTDKMerges: [String: (replacement: String, ruleID: String)] = [
        "bir kaç": ("birkaç", "spell.closed_tdk.merge"),
        "bir çok": ("birçok", "spell.closed_tdk.merge"),
        "her hangi": ("herhangi", "spell.closed_tdk.merge"),
        "hiç bir": ("hiçbir", "spell.closed_tdk.merge"),
        "oysa ki": ("oysaki", "spell.conjunction.ki"),
        "madem ki": ("mademki", "spell.conjunction.ki"),
        "meğer ki": ("meğerki", "spell.conjunction.ki")
    ]

    private let dictionary: HunspellDictionary
    private let gpaScorer: GPAScorer
    private let englishWordlist: EnglishWordlist
    private let frequencyTable: TurkishFrequencyTable
    private let ruleCatalog: SpellingRuleCatalog

    public init(
        dictionary: HunspellDictionary,
        gpaScorer: GPAScorer,
        englishWordlist: EnglishWordlist,
        frequencyTable: TurkishFrequencyTable,
        ruleCatalog: SpellingRuleCatalog
    ) {
        self.dictionary = dictionary
        self.gpaScorer = gpaScorer
        self.englishWordlist = englishWordlist
        self.frequencyTable = frequencyTable
        self.ruleCatalog = ruleCatalog
    }

    /// Runs deterministic spelling and punctuation rules over `document`.
    /// When `enableJointDeasciify` is `true` (Combined mode), fused ASCII clitics and compounds
    /// are split and deasciified jointly while avoiding destructive rewrites on uncertain Character edits.
    public func process(
        _ document: AnalyzedDocument,
        enableJointDeasciify: Bool = false,
        priorCharacterEdits: [Int: Edit] = [:]
    ) -> CorrectionResult {
        let tokens = document.tokens
        let normalizedText = document.normalized.text
        let spacingPlan = PunctuationSpacer.planSpacing(
            in: tokens,
            words: .init(isTurkish: looksTurkish, isEnglish: { word in
                // Everyday Turkish words such as `var` and `bu` are in the English list as well.
                englishWordlist.contains(word) && frequencyTable.unigramLog10(word) < -4.0
            })
        )

        var wordReplacements: [Int: (replacement: String, ruleID: String, confidence: Double)] = [:]
        var twoWordMerges: [Int: (replacement: String, ruleID: String)] = [:]
        var consumedByMerge: Set<Int> = []

        // Pre-pass: Detect indisputable two-word TDK merges (`bir kaç -> birkaç`, `her hangi -> herhangi`, etc.).
        if tokens.count >= 3 {
            var idx = 0
            while idx + 2 < tokens.count {
                let t0 = tokens[idx]
                let t1 = tokens[idx + 1]
                let t2 = tokens[idx + 2]

                if t0.kind == .word, !t0.isProtected,
                   t1.kind == .whitespace, !t1.text.contains(where: \.isNewline),
                   t2.kind == .word, !t2.isProtected {
                    let unc0 = priorCharacterEdits[idx]?.bucket == .bucket2 && (priorCharacterEdits[idx]?.confidence ?? 1.0) < 0.90
                    let unc2 = priorCharacterEdits[idx + 2]?.bucket == .bucket2 && (priorCharacterEdits[idx + 2]?.confidence ?? 1.0) < 0.90
                    if !unc0 && !unc2 {
                        let w1Lower = TurkishLocale.lowercased(t0.text)
                        let w2Lower = TurkishLocale.lowercased(t2.text)
                        let w1IsLowerOrTitle = t0.text == w1Lower
                            || (t0.text.first?.isUppercase == true && t0.text.dropFirst().allSatisfy(\.isLowercase))
                        let w2IsAllLower = t2.text == w2Lower
                        if w1IsLowerOrTitle, w2IsAllLower,
                           let mergedEntry = Self.twoWordTDKMerges["\(w1Lower) \(w2Lower)"] {
                            let isTitle = t0.text.first?.isUppercase == true
                            let cased = isTitle ? TurkishLocale.capitalizedFirstCharacter(mergedEntry.replacement) : mergedEntry.replacement
                            let rendered = applySentenceStartIfNeeded(cased, at: idx, in: tokens, spacing: spacingPlan)
                            twoWordMerges[idx] = (rendered, mergedEntry.ruleID)
                            consumedByMerge.insert(idx)
                            consumedByMerge.insert(idx + 1)
                            consumedByMerge.insert(idx + 2)
                            idx += 3
                            continue
                        }
                    }
                }
                idx += 1
            }
        }

        let questionClauses = questionClauses(in: tokens)
        for index in tokens.indices {
            if consumedByMerge.contains(index) { continue }
            let token = tokens[index]
            guard !token.isProtected else { continue }

            // Guard against stacking destructive spelling splits on uncertain Character Bucket 2 edits. A form
            // that nobody writes as one word (`kötümü`) needs no such protection.
            let priorCharEdit = priorCharacterEdits[index]
            let isUncertainPriorEdit = priorCharEdit?.bucket == .bucket2 && (priorCharEdit?.confidence ?? 1.0) < 0.90
                && CandidateGenerator.isValidTurkishWord(token.text, dictionary: dictionary)
                && frequencyTable.unigramLog10(token.text) > -7.5

            switch token.kind {
            case .word:
                if !isUncertainPriorEdit {
                    if let closedFix = ruleCatalog.closedFix(
                        for: token.text,
                        includeASCIIJointVariants: enableJointDeasciify
                    ) {
                        let rendered = applySentenceStartIfNeeded(
                            closedFix.replacement,
                            at: index,
                            in: tokens, spacing: spacingPlan
                        )
                        wordReplacements[index] = (rendered, closedFix.ruleID, 0.99)
                        continue
                    }

                    if let productiveFix = ruleCatalog.productivePrefixFix(
                        for: token.text,
                        includeASCIIJointVariants: enableJointDeasciify,
                        dictionary: dictionary
                    ) {
                        let rendered = applySentenceStartIfNeeded(
                            productiveFix.replacement,
                            at: index,
                            in: tokens, spacing: spacingPlan
                        )
                        wordReplacements[index] = (rendered, productiveFix.ruleID, 0.98)
                        continue
                    }

                    let qContext = questionContext(at: index, in: tokens, clauses: questionClauses)
                    let prevWord = previousWordText(before: index, in: tokens)
                    if let cliticSplit = QuestionCliticSplitter.splitIfApplicable(
                        word: token.text,
                        inSentence: normalizedText,
                        wordRange: token.range,
                        questionContext: qContext,
                        previousWord: prevWord,
                        enableJointDeasciify: enableJointDeasciify,
                        dictionary: dictionary,
                        gpaScorer: gpaScorer,
                        englishWordlist: englishWordlist,
                        frequencyTable: frequencyTable
                    ) {
                        let rendered = applySentenceStartIfNeeded(
                            cliticSplit.replacement,
                            at: index,
                            in: tokens, spacing: spacingPlan
                        )
                        let resolvedRuleID = priorCharEdit != nil ? "spell.joint.question_clitic" : cliticSplit.ruleID
                        wordReplacements[index] = (rendered, resolvedRuleID, 0.96)
                        continue
                    } else if enableJointDeasciify,
                              let priorCharEdit,
                              frequencyTable.unigramLog10(TurkishLocale.lowercased(token.text)) <= -7.5,
                              !QuestionCliticSplitter.isInflectedMWord(
                                  TurkishLocale.lowercased(token.text),
                                  dictionary: dictionary,
                                  frequencyTable: frequencyTable
                              ) {
                        var revertedSentence = normalizedText
                        let prefixLength = normalizedText.distance(from: normalizedText.startIndex, to: token.range.lowerBound)
                        revertedSentence.replaceSubrange(token.range, with: priorCharEdit.original)
                        let revertedStart = revertedSentence.index(revertedSentence.startIndex, offsetBy: prefixLength)
                        let revertedEnd = revertedSentence.index(revertedStart, offsetBy: priorCharEdit.original.count)
                        let revertedRange = revertedStart..<revertedEnd

                        if let rescuedSplit = QuestionCliticSplitter.splitIfApplicable(
                            word: priorCharEdit.original,
                            inSentence: revertedSentence,
                            wordRange: revertedRange,
                            questionContext: qContext,
                            previousWord: prevWord,
                            enableJointDeasciify: true,
                            dictionary: dictionary,
                            gpaScorer: gpaScorer,
                            englishWordlist: englishWordlist,
                            frequencyTable: frequencyTable
                        ) {
                            let rendered = applySentenceStartIfNeeded(
                                rescuedSplit.replacement,
                                at: index,
                                in: tokens, spacing: spacingPlan
                            )
                            wordReplacements[index] = (rendered, "spell.joint.question_clitic", 0.96)
                            continue
                        }
                    }

                    if let morphSplit = MorphologicalCliticSplitter.splitIfApplicable(
                        word: token.text,
                        enableJointDeasciify: enableJointDeasciify,
                        dictionary: dictionary,
                        englishWordlist: englishWordlist
                    ) {
                        let rendered = applySentenceStartIfNeeded(
                            morphSplit.replacement,
                            at: index,
                            in: tokens, spacing: spacingPlan
                        )
                        wordReplacements[index] = (rendered, morphSplit.ruleID, 0.97)
                        continue
                    }
                }

                // Sentence-start capitalization using `tr_TR` locale (respecting abbreviations & protected tokens).
                if isAtSentenceStart(index: index, in: tokens, spacing: spacingPlan),
                   shouldCapitalizeSentenceStartWord(token.text) {
                    let capitalized = TurkishLocale.capitalizedFirstCharacter(token.text)
                    if capitalized != token.text {
                        wordReplacements[index] = (capitalized, "spell.capitalization.sentence_start", 0.98)
                    }
                }

            case let .apostropheWord(wordStem, apostrophe, suffix):
                // ForeignSuffixGuard keeps suffix untouched; sentence-start capitalization applies only to the stem.
                if isAtSentenceStart(index: index, in: tokens, spacing: spacingPlan),
                   shouldCapitalizeSentenceStartWord(wordStem) {
                    let capitalizedStem = TurkishLocale.capitalizedFirstCharacter(wordStem)
                    if capitalizedStem != wordStem {
                        wordReplacements[index] = (
                            capitalizedStem + String(apostrophe) + suffix,
                            "spell.capitalization.sentence_start",
                            0.98
                        )
                    }
                }

            case .punctuation, .whitespace, .protectedSpan:
                break
            }
        }

        // Reassemble final text and compute exact UTF-16 edit ranges against `document.normalized.original`.
        var correctedText = String()
        correctedText.reserveCapacity(normalizedText.utf8.count + 16)
        var correctedUTF16Cursor = 0
        var edits: [Edit] = []

        var index = 0
        while index < tokens.count {
            if let merge = twoWordMerges[index], index + 2 < tokens.count {
                let t0 = tokens[index]
                let t1 = tokens[index + 1]
                let t2 = tokens[index + 2]
                let origSpan = UTF16Range(
                    location: t0.utf16Range.location,
                    length: t0.utf16Range.length + t1.utf16Range.length + t2.utf16Range.length
                )
                let origRange = document.normalized.originalUTF16Range(for: origSpan)
                let correctedRange = UTF16Range(
                    location: correctedUTF16Cursor,
                    length: merge.replacement.utf16.count
                )
                edits.append(
                    Edit(
                        origin: .spelling,
                        ruleID: merge.ruleID,
                        bucket: nil,
                        confidence: 0.99,
                        original: t0.text + t1.text + t2.text,
                        replacement: merge.replacement,
                        alternatives: [],
                        originalRange: origRange,
                        correctedRange: correctedRange
                    )
                )
                correctedText.append(merge.replacement)
                correctedUTF16Cursor += merge.replacement.utf16.count
                index += 3
                continue
            }

            // Merge `dropLeadingWhitespace` on punctuation cleanly with the whitespace + punctuation tokens.
            if index + 1 < tokens.count,
               tokens[index].kind == .whitespace,
               spacingPlan[index + 1]?.dropLeadingWhitespace == true {
                let wsToken = tokens[index]
                let punctToken = tokens[index + 1]
                let trailingSpace = spacingPlan[index + 1]?.insertTrailingSpace == true ? " " : ""

                let origSpan = UTF16Range(
                    location: wsToken.utf16Range.location,
                    length: wsToken.utf16Range.length + punctToken.utf16Range.length
                )
                let origRange = document.normalized.originalUTF16Range(for: origSpan)
                let replacement = punctToken.text + trailingSpace
                let correctedRange = UTF16Range(
                    location: correctedUTF16Cursor,
                    length: replacement.utf16.count
                )

                let originalSlice = wsToken.text + punctToken.text
                let isClosingBracket = punctToken.text == ")" || punctToken.text == "]"
                let ruleID = isClosingBracket ? "spell.punctuation.bracket_spacing" : "spell.punctuation.space_before"
                edits.append(
                    Edit(
                        origin: .spelling,
                        ruleID: ruleID,
                        bucket: nil,
                        confidence: 0.99,
                        original: originalSlice,
                        replacement: replacement,
                        alternatives: [],
                        originalRange: origRange,
                        correctedRange: correctedRange
                    )
                )

                correctedText.append(replacement)
                correctedUTF16Cursor += replacement.utf16.count
                index += 2
                continue
            }

            let token = tokens[index]

            if let spacing = spacingPlan[index],
               spacing.dropTrailingWhitespace,
               index + 1 < tokens.count,
               tokens[index + 1].kind == .whitespace {
                let wsToken = tokens[index + 1]
                let origSpan = UTF16Range(
                    location: token.utf16Range.location,
                    length: token.utf16Range.length + wsToken.utf16Range.length
                )
                let origRange = document.normalized.originalUTF16Range(for: origSpan)
                let replacement = token.text
                let correctedRange = UTF16Range(
                    location: correctedUTF16Cursor,
                    length: replacement.utf16.count
                )

                edits.append(
                    Edit(
                        origin: .spelling,
                        ruleID: "spell.punctuation.bracket_spacing",
                        bucket: nil,
                        confidence: 0.99,
                        original: token.text + wsToken.text,
                        replacement: replacement,
                        alternatives: [],
                        originalRange: origRange,
                        correctedRange: correctedRange
                    )
                )

                correctedText.append(replacement)
                correctedUTF16Cursor += replacement.utf16.count
                index += 2
                continue
            }

            if let spacing = spacingPlan[index], spacing.collapseMultipleSpaces {
                let origRange = document.normalized.originalUTF16Range(for: token.utf16Range)
                let replacement = " "
                let correctedRange = UTF16Range(
                    location: correctedUTF16Cursor,
                    length: replacement.utf16.count
                )

                edits.append(
                    Edit(
                        origin: .spelling,
                        ruleID: "spell.punctuation.multiple_spaces",
                        bucket: nil,
                        confidence: 0.99,
                        original: token.text,
                        replacement: replacement,
                        alternatives: [],
                        originalRange: origRange,
                        correctedRange: correctedRange
                    )
                )

                correctedText.append(replacement)
                correctedUTF16Cursor += replacement.utf16.count
                index += 1
                continue
            }

            if let spacing = spacingPlan[index], spacing.insertTrailingSpace {
                let replacement = token.text + " "
                let origRange = document.normalized.originalUTF16Range(for: token.utf16Range)
                let correctedRange = UTF16Range(
                    location: correctedUTF16Cursor,
                    length: replacement.utf16.count
                )

                edits.append(
                    Edit(
                        origin: .spelling,
                        ruleID: "spell.punctuation.space_after",
                        bucket: nil,
                        confidence: 0.99,
                        original: token.text,
                        replacement: replacement,
                        alternatives: [],
                        originalRange: origRange,
                        correctedRange: correctedRange
                    )
                )

                correctedText.append(replacement)
                correctedUTF16Cursor += replacement.utf16.count
                index += 1
                continue
            }

            if let rewrite = wordReplacements[index] {
                let origRange = document.normalized.originalUTF16Range(for: token.utf16Range)
                let correctedRange = UTF16Range(
                    location: correctedUTF16Cursor,
                    length: rewrite.replacement.utf16.count
                )

                edits.append(
                    Edit(
                        origin: .spelling,
                        ruleID: rewrite.ruleID,
                        bucket: nil,
                        confidence: rewrite.confidence,
                        original: token.text,
                        replacement: rewrite.replacement,
                        alternatives: [],
                        originalRange: origRange,
                        correctedRange: correctedRange
                    )
                )

                correctedText.append(rewrite.replacement)
                correctedUTF16Cursor += rewrite.replacement.utf16.count
                index += 1
                continue
            }

            correctedText.append(token.text)
            correctedUTF16Cursor += token.utf16Range.length
            index += 1
        }

        return CorrectionResult(
            originalText: document.normalized.original,
            correctedText: correctedText,
            mode: enableJointDeasciify ? .combined : .spelling,
            edits: edits,
            ambiguousSuggestions: []
        )
    }

    // MARK: - Sentence Start & Capitalization Helpers

    private func isAtSentenceStart(
        index: Int,
        in tokens: [Token],
        spacing spacingPlan: [Int: PunctuationSpacer.TokenSpacingRewrite]
    ) -> Bool {
        // The first part of a name such as `com.apple.finder` or `std::vector` keeps its case.
        if index + 2 < tokens.count, [".", ":"].contains(tokens[index + 1].text),
           spacingPlan[index + 1]?.insertTrailingSpace != true {
            let next = tokens[index + 2]
            let isGluedWord = next.kind != .whitespace && next.kind != .punctuation
            let isScope = tokens[index + 1].text == ":" && next.text == ":"
            if isGluedWord || isScope { return false }
        }

        var cursor = index - 1
        var newlineCount = 0

        while cursor >= 0 {
            let tok = tokens[cursor]
            switch tok.kind {
            case .whitespace:
                if tok.text.contains(where: \.isNewline) {
                    newlineCount += 1
                    if newlineCount >= 2 {
                        return true
                    }
                }
                cursor -= 1
            case .punctuation:
                if Self.openingBracketOrQuote.contains(tok.text) {
                    // Skip an opening quote/bracket only when directly hugging the candidate word
                    // (do not cross closing quotes such as `"Bitti." ve`).
                    if cursor + 1 < tokens.count, tokens[cursor + 1].kind != .whitespace {
                        cursor -= 1
                        continue
                    }
                    return false
                }
                guard Self.sentenceEndingPunctuation.contains(tok.text) else {
                    return false
                }
                // Punctuation left glued to the word is part of a name (`array.map`).
                if cursor + 1 == index, spacingPlan[cursor]?.insertTrailingSpace != true {
                    return false
                }
                // Ellipsis `...` ends a sentence; abbreviation periods (`Dr.`, `vb.`) and Turkish
                // ordinal number periods (`1. madde`, `19. yüzyıl`, `2. el`) do not.
                if tok.text == "." && isNonSentenceEndingPeriod(at: cursor, in: tokens) {
                    return false
                }
                return true
            case .word, .apostropheWord, .protectedSpan:
                return false
            }
        }
        return true
    }

    /// What follows and precedes each token up to the end of its clause, computed once for the whole text.
    private struct QuestionClauses {
        /// The sentence that continues at the token ends with `?`.
        var endsWithQuestionMark: [Bool]
        /// A question word (`ne`, `kim`) occurs in the clause, reading on from the token in either direction.
        var hasOperatorAfter: [Bool]
        var hasOperatorBefore: [Bool]
    }

    private func questionClauses(in tokens: [Token]) -> QuestionClauses {
        // One extra entry on each side stands for the start and the end of the text.
        var clauses = QuestionClauses(
            endsWithQuestionMark: Array(repeating: false, count: tokens.count + 1),
            hasOperatorAfter: Array(repeating: false, count: tokens.count + 1),
            hasOperatorBefore: Array(repeating: false, count: tokens.count + 1)
        )
        guard tokens.contains(where: { $0.kind == .punctuation && $0.text == "?" }) else { return clauses }

        let operators = tokens.indices.map { questionOperator(at: $0, in: tokens) }
        for index in tokens.indices.reversed() {
            let token = tokens[index]
            if token.kind == .whitespace, token.text.contains(where: \.isNewline) {
                clauses.endsWithQuestionMark[index] = false
            } else if token.kind == .punctuation, Self.sentenceEndingPunctuation.contains(token.text),
                      !(token.text == "." && isNonSentenceEndingPeriod(at: index, in: tokens)) {
                clauses.endsWithQuestionMark[index] = token.text == "?"
            } else {
                clauses.endsWithQuestionMark[index] = clauses.endsWithQuestionMark[index + 1]
            }
            clauses.hasOperatorAfter[index] = operators[index] ?? clauses.hasOperatorAfter[index + 1]
        }
        // Shifted by one: entry `n` describes the tokens before `n`.
        for index in tokens.indices {
            clauses.hasOperatorBefore[index + 1] = operators[index] ?? clauses.hasOperatorBefore[index]
        }
        return clauses
    }

    /// `true` for a question word, `false` for the end of a clause, `nil` for anything else.
    private func questionOperator(at index: Int, in tokens: [Token]) -> Bool? {
        let token = tokens[index]
        switch token.kind {
        case .whitespace:
            return token.text.contains(where: \.isNewline) ? false : nil
        case .punctuation:
            if Self.clauseBoundaryPunctuation.contains(token.text) { return false }
            let endsSentence = Self.sentenceEndingPunctuation.contains(token.text)
                && !(token.text == "." && isNonSentenceEndingPeriod(at: index, in: tokens))
            return endsSentence ? false : nil
        case .word:
            let lower = TurkishLocale.lowercased(token.text)
            if Self.clauseBoundaryConjunctions.contains(lower) { return false }
            return Self.standaloneQuestionOperators.contains(lower) ? true : nil
        case .apostropheWord, .protectedSpan:
            return nil
        }
    }

    private func questionContext(
        at index: Int,
        in tokens: [Token],
        clauses: QuestionClauses
    ) -> QuestionCliticSplitter.QuestionContext {
        let next = tokens[(index + 1)...].first {
            $0.kind != .whitespace || $0.text.contains(where: \.isNewline)
        }
        let isFollowedByQuestionMark = next?.kind == .punctuation && next?.text == "?"
        let endsWithQuestionMark = isFollowedByQuestionMark || clauses.endsWithQuestionMark[index + 1]
        return QuestionCliticSplitter.QuestionContext(
            immediatelyFollowedByQuestionMark: isFollowedByQuestionMark,
            clauseEndsWithQuestionMark: endsWithQuestionMark,
            clauseHasOtherQuestionOperator: endsWithQuestionMark
                && (clauses.hasOperatorBefore[index] || clauses.hasOperatorAfter[index + 1])
        )
    }

    /// A valid Turkish word, a common one typed without its Turkish characters, or a known abbreviation.
    private func looksTurkish(_ word: String) -> Bool {
        if Self.abbreviationWords.contains(TurkishLocale.lowercased(word))
            || CandidateGenerator.isValidTurkishWord(word, dictionary: dictionary) {
            return true
        }
        return CandidateGenerator.generate(for: word, gpaPredictions: [], dictionary: dictionary)
            .validAlternatives
            .contains { frequencyTable.unigramLog10($0) >= -6.5 }
    }

    private func isNonSentenceEndingPeriod(at periodIndex: Int, in tokens: [Token]) -> Bool {
        isAbbreviationPeriod(at: periodIndex, in: tokens) || isOrdinalNumberPeriod(at: periodIndex, in: tokens)
    }

    private func isAbbreviationPeriod(at periodIndex: Int, in tokens: [Token]) -> Bool {
        guard periodIndex >= 1 else { return false }
        let prev = tokens[periodIndex - 1]
        guard prev.kind == .word else { return false }

        // Initialisms such as `T.C.` and `p.m.`
        if prev.text.count == 1, prev.text.first?.isLetter == true,
           periodIndex >= 3, tokens[periodIndex - 2].text == ".", tokens[periodIndex - 3].kind == .word {
            return true
        }

        let lowered = TurkishLocale.lowercased(prev.text)
        return Self.abbreviationWords.contains(lowered)
    }

    private func isOrdinalNumberPeriod(at periodIndex: Int, in tokens: [Token]) -> Bool {
        guard periodIndex >= 1 else { return false }
        let prev = tokens[periodIndex - 1]
        guard prev.kind == .protectedSpan(.numericOrVersion) else { return false }
        return !prev.text.isEmpty && prev.text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private func shouldCapitalizeSentenceStartWord(_ word: String) -> Bool {
        guard let first = word.first, first.isLetter, first.isLowercase else {
            return false
        }
        // Only capitalize words whose tail is lowercase (avoid breaking iPhone/macOS-style identifiers).
        guard word.dropFirst().allSatisfy({ $0.isLowercase || !$0.isLetter }) else {
            return false
        }
        // Capitalize if it is a valid Turkish dictionary form (e.g. `istanbul`, `son`) or not a lowercase English-only word.
        if CandidateGenerator.isValidTurkishWord(word, dictionary: dictionary) {
            return true
        }
        return !englishWordlist.contains(word)
    }

    private func applySentenceStartIfNeeded(
        _ replacement: String,
        at index: Int,
        in tokens: [Token],
        spacing spacingPlan: [Int: PunctuationSpacer.TokenSpacingRewrite]
    ) -> String {
        guard isAtSentenceStart(index: index, in: tokens, spacing: spacingPlan),
              let first = replacement.first,
              first.isLowercase else {
            return replacement
        }
        return TurkishLocale.capitalizedFirstCharacter(replacement)
    }

    private func previousWordText(before index: Int, in tokens: [Token]) -> String? {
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
                return tok.stemText
            case .protectedSpan:
                return nil
            }
        }
        return nil
    }
}
