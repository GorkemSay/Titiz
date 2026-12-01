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

    private static let targetPunctuation: Set<String> = ["?", "!", ",", ".", ";", ":"]
    private static let openingBrackets: Set<String> = ["(", "["]
    private static let closingBrackets: Set<String> = [")", "]"]
    private static let closingDelimiters: Set<String> = ["\"", "'", "”", "’", ")", "]", "}"]
    private static let unambiguousOpeningDelimiters: Set<String> = ["(", "[", "{", "“", "‘"]
    private static let bracketInnerOpeningChars: Set<String> = ["(", "[", "{", "\"", "'", "“", "‘"]

    /// Computes spacing actions keyed by token index in `tokens`.
    public static func planSpacing(in tokens: [Token]) -> [Int: TokenSpacingRewrite] {
        var plan: [Int: TokenSpacingRewrite] = [:]

        for index in tokens.indices {
            let token = tokens[index]

            if token.kind == .punctuation {
                if targetPunctuation.contains(token.text) {
                    let dropBefore = shouldDropWhitespaceBefore(punctuationAt: index, in: tokens)
                    let insertAfter = shouldInsertSpaceAfter(punctuationAt: index, in: tokens)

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

    private static func shouldDropWhitespaceBefore(punctuationAt index: Int, in tokens: [Token]) -> Bool {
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
            return closingDelimiters.contains(beforeWS.text)
        case .whitespace:
            return false
        }
    }

    private static func shouldInsertSpaceAfter(punctuationAt index: Int, in tokens: [Token]) -> Bool {
        guard index + 1 < tokens.count else { return false }

        let next = tokens[index + 1]
        switch next.kind {
        case .word, .apostropheWord, .protectedSpan:
            // Preserve compact single-letter dot abbreviations such as `e.g.` or `a.m.` if unspaced.
            if tokens[index].text == ".",
               index >= 1,
               tokens[index - 1].kind == .word,
               tokens[index - 1].text.count == 1,
               tokens[index - 1].text.first?.isLowercase == true,
               next.kind == .word,
               next.text.count == 1,
               next.text.first?.isLowercase == true {
                return false
            }
            return true
        case .punctuation:
            // Insert space before unambiguous opening brackets/quotes (`(`, `[`, `{`, `“`, `‘`),
            // while never splitting `...`, `?!`, `."`, or `.)`.
            return unambiguousOpeningDelimiters.contains(next.text)
        case .whitespace:
            return false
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
