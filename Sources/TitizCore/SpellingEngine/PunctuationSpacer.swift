import Foundation

/// Fixes unambiguous Turkish punctuation and whitespace mistakes over typed `StructuralLexer` tokens:
/// removes horizontal whitespace directly before `? ! , . ; : ) ]`, removes horizontal whitespace
/// directly inside opening `( [`, inserts a single space after `? ! , . ; :` when glued onto an
/// adjacent word/span, and collapses consecutive intra-line spaces (protecting URLs, filenames,
/// decimals, times, quotes, indentation, and `...`).
public enum PunctuationSpacer {
    public struct TokenSpacingRewrite: Sendable, Equatable {
        public let dropLeadingWhitespace: Bool
        public let insertTrailingSpace: Bool
        public let dropTrailingWhitespace: Bool
        public let collapseMultipleSpaces: Bool

        public init(
            dropLeadingWhitespace: Bool = false,
            insertTrailingSpace: Bool = false,
            dropTrailingWhitespace: Bool = false,
            collapseMultipleSpaces: Bool = false
        ) {
            self.dropLeadingWhitespace = dropLeadingWhitespace
            self.insertTrailingSpace = insertTrailingSpace
            self.dropTrailingWhitespace = dropTrailingWhitespace
            self.collapseMultipleSpaces = collapseMultipleSpaces
        }
    }

    /// Word knowledge used to tell joined sentences (`geldi.Yarın`) from names (`com.apple.finder`, `X.509`).
    public struct WordClassifier {
        let isTurkish: (String) -> Bool
        let isEnglish: (String) -> Bool
    }

    private static let targetPunctuation: Set<String> = ["?", "!", ",", ".", ";", ":"]
    private static let openingBrackets: Set<String> = ["(", "["]
    private static let closingBrackets: Set<String> = [")", "]"]
    private static let closingDelimiters: Set<String> = ["\"", "'", "”", "’", ")", "]", "}"]
    private static let unambiguousOpeningDelimiters: Set<String> = ["(", "[", "{", "“", "‘"]
    private static let bracketInnerOpeningChars: Set<String> = ["(", "[", "{", "\"", "'", "“", "‘"]

    /// Computes spacing actions keyed by token index in `tokens`.
    ///
    /// Names and numbers that contain punctuation are left as typed, as judged with `words`.
    public static func planSpacing(
        in tokens: [Token],
        words: WordClassifier
    ) -> [Int: TokenSpacingRewrite] {
        var plan: [Int: TokenSpacingRewrite] = [:]

        for index in tokens.indices {
            let token = tokens[index]

            if token.kind == .punctuation {
                if targetPunctuation.contains(token.text) {
                    let dropBefore = shouldDropWhitespaceBefore(
                        punctuationAt: index, in: tokens, words: words
                    )
                    let insertAfter = shouldInsertSpaceAfter(
                        punctuationAt: index, in: tokens, words: words
                    )

                    if dropBefore || insertAfter {
                        plan[index] = TokenSpacingRewrite(
                            dropLeadingWhitespace: dropBefore,
                            insertTrailingSpace: insertAfter
                        )
                    }
                } else if openingBrackets.contains(token.text) {
                    if shouldDropWhitespaceAfterOpeningBracket(at: index, in: tokens) {
                        plan[index] = TokenSpacingRewrite(dropTrailingWhitespace: true)
                    }
                } else if closingBrackets.contains(token.text) {
                    if shouldDropWhitespaceBeforeClosingBracket(at: index, in: tokens) {
                        plan[index] = TokenSpacingRewrite(dropLeadingWhitespace: true)
                    }
                }
            }
        }

        // Collapse multiple consecutive ASCII spaces strictly between two non-whitespace tokens on the same line,
        // skipping any whitespace already scheduled to be dropped by an adjacent punctuation/bracket rule.
        for index in tokens.indices {
            let token = tokens[index]
            guard token.kind == .whitespace,
                  token.text.count > 1,
                  token.text.allSatisfy({ $0 == " " }),
                  index > 0,
                  index + 1 < tokens.count,
                  tokens[index - 1].kind != .whitespace,
                  tokens[index + 1].kind != .whitespace,
                  plan[index + 1]?.dropLeadingWhitespace != true,
                  plan[index - 1]?.dropTrailingWhitespace != true else {
                continue
            }

            plan[index] = TokenSpacingRewrite(collapseMultipleSpaces: true)
        }

        return plan
    }

    // MARK: - Private Rules

    private static func shouldDropWhitespaceBefore(
        punctuationAt index: Int,
        in tokens: [Token],
        words: WordClassifier
    ) -> Bool {
        guard index >= 2 else { return false }

        let ws = tokens[index - 1]
        guard ws.kind == .whitespace, !ws.text.contains(where: \.isNewline) else {
            return false
        }

        // Keep `ve .dic` apart: the period belongs to the next word.
        if index + 1 < tokens.count, isContent(tokens[index + 1]),
           isPartOfName(punctuationAt: index, in: tokens, words: words) {
            return false
        }

        let beforeWS = tokens[index - 2]
        switch beforeWS.kind {
        case .word, .apostropheWord, .protectedSpan:
            return true
        case .punctuation:
            return closingDelimiters.contains(beforeWS.text)
        case .whitespace:
            return false
        }
    }

    private static func shouldInsertSpaceAfter(
        punctuationAt index: Int,
        in tokens: [Token],
        words: WordClassifier
    ) -> Bool {
        guard index + 1 < tokens.count else { return false }

        let next = tokens[index + 1]
        switch next.kind {
        case .word, .apostropheWord, .protectedSpan:
            if next.kind == .protectedSpan(.emoticon) { return false }
            return !isPartOfName(punctuationAt: index, in: tokens, words: words)
        case .punctuation:
            // Insert space before unambiguous opening brackets/quotes (`(`, `[`, `{`, `“`, `‘`),
            // while never splitting `...`, `?!`, `."`, or `.)`.
            return unambiguousOpeningDelimiters.contains(next.text)
        case .whitespace:
            return false
        }
    }

    /// Returns `true` when the punctuation glued onto the next token belongs to a name or number rather than
    /// to a sentence: `T.C.`, `X.509`, `802.11n`, `1,5kg`, `com.apple.finder`, `(.dmg)`, `std::vector`.
    private static func isPartOfName(
        punctuationAt index: Int,
        in tokens: [Token],
        words: WordClassifier
    ) -> Bool {
        let mark = tokens[index].text
        guard [".", ",", ";", ":"].contains(mark) else { return false }

        // Nothing to separate from: start of text or an opening bracket.
        guard index > 0, !openingBrackets.contains(tokens[index - 1].text) else { return true }
        let left = tokens[index - 1]
        let right = tokens[index + 1]

        if left.kind == .punctuation {
            return left.text == mark && mark != "."
        }
        if left.kind == .whitespace {
            guard mark == "." else { return false }
            guard index >= 2, isContent(tokens[index - 2]) else { return true }
            return !separatesSentences(tokens[index - 2], right, words: words)
        }
        if mark != ";", left.text.last?.isNumber == true, right.text.first?.isNumber == true {
            return true
        }

        switch mark {
        case ".":
            // One name-like pair marks the whole dotted run as a name.
            var first = index
            while first >= 2, tokens[first - 2].text == ".", isContent(tokens[first - 1]),
                  first >= 3, isContent(tokens[first - 3]) {
                first -= 2
            }
            var dot = first
            while dot + 1 < tokens.count, tokens[dot].text == ".", isContent(tokens[dot + 1]) {
                if !separatesSentences(tokens[dot - 1], tokens[dot + 1], words: words) {
                    return true
                }
                dot += 2
            }
            return false
        case ":":
            guard left.kind == .word, right.kind == .word,
                  left.text.first?.isLowercase == true, right.text.first?.isLowercase == true
            else { return false }
            return !words.isTurkish(left.text) && !words.isTurkish(right.text)
        default:
            return false
        }
    }

    /// Whether a period between `left` and `right`, typed without a space, most likely ends a sentence or an
    /// abbreviation instead of joining the parts of a name.
    private static func separatesSentences(
        _ left: Token,
        _ right: Token,
        words: WordClassifier
    ) -> Bool {
        let leftText = left.stemText
        let rightText = right.stemText
        guard let leftLast = left.text.last, let rightFirst = rightText.first else { return true }

        if leftLast.isNumber && rightFirst.isNumber { return false }
        if case .protectedSpan = left.kind { return true }
        if case .protectedSpan(let kind) = right.kind, kind != .numericOrVersion { return true }
        if leftText.allSatisfy(\.isNumber) { return true }

        if leftText.count == 1 {
            // Initials keep their TDK spacing (`M. Kemal`); `T.C.`, `e.g.`, `H.264` and `F.CFA` stay joined.
            return rightText.count > 1 && rightFirst.isUppercase
                && rightText.dropFirst().allSatisfy(\.isLowercase)
        }
        if words.isEnglish(leftText) && words.isEnglish(rightText) { return false }
        if rightFirst.isNumber || rightText.count == 1 { return words.isTurkish(leftText) }
        if rightFirst.isUppercase { return words.isTurkish(leftText) || words.isTurkish(rightText) }
        return words.isTurkish(leftText) && words.isTurkish(rightText)
    }

    private static func isContent(_ token: Token) -> Bool {
        switch token.kind {
        case .word, .apostropheWord, .protectedSpan: return true
        case .punctuation, .whitespace: return false
        }
    }

    private static func shouldDropWhitespaceAfterOpeningBracket(at index: Int, in tokens: [Token]) -> Bool {
        guard index + 2 < tokens.count else { return false }

        let ws = tokens[index + 1]
        guard ws.kind == .whitespace, !ws.text.contains(where: \.isNewline) else {
            return false
        }

        let afterWS = tokens[index + 2]
        switch afterWS.kind {
        case .word, .apostropheWord, .protectedSpan:
            return true
        case .punctuation:
            return bracketInnerOpeningChars.contains(afterWS.text)
        case .whitespace:
            return false
        }
    }

    private static func shouldDropWhitespaceBeforeClosingBracket(at index: Int, in tokens: [Token]) -> Bool {
        guard index >= 2 else { return false }

        let ws = tokens[index - 1]
        guard ws.kind == .whitespace, !ws.text.contains(where: \.isNewline) else {
            return false
        }

        let beforeWS = tokens[index - 2]
        switch beforeWS.kind {
        case .word, .apostropheWord, .protectedSpan:
            return true
        case .punctuation:
            return closingDelimiters.contains(beforeWS.text) || [".", "!", "?", "…"].contains(beforeWS.text)
        case .whitespace:
            return false
        }
    }
}
