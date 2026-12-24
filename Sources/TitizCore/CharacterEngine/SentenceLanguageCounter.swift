/// Counts unambiguous Turkish and foreign words per sentence, so that each question about a sentence does not
/// have to read it again.
struct SentenceLanguageCounter {
    enum Language {
        case turkish, foreign, unclear
    }

    private let tokens: [Token]
    private let classify: (String) -> Language
    /// Sentence number of every token; sentences end at `.!?;:` and at line breaks.
    private let sentenceOfToken: [Int]
    private let tokenRanges: [Range<Int>]
    private var languages: [Int: Language] = [:]
    private var counts: [Int: (turkish: Int, foreign: Int)] = [:]

    init(tokens: [Token], classify: @escaping (String) -> Language) {
        self.tokens = tokens
        self.classify = classify

        var sentences: [Int] = []
        sentences.reserveCapacity(tokens.count)
        var ranges: [Range<Int>] = []
        var start = 0
        for (index, token) in tokens.enumerated() {
            sentences.append(ranges.count)
            if Self.endsSentence(token) {
                ranges.append(start..<index)
                start = index + 1
            }
        }
        ranges.append(start..<max(start, tokens.count))
        self.sentenceOfToken = sentences
        self.tokenRanges = ranges
    }

    /// Words of each language in the sentence around `index`, without the word at `index` itself.
    mutating func counts(around index: Int, updatedStems: [Int: String]) -> (turkish: Int, foreign: Int) {
        let sentence = sentenceOfToken[index]
        if counts[sentence] == nil {
            counts[sentence] = (0, 0)
            for position in tokenRanges[sentence] where Self.isWord(tokens[position]) {
                record(updatedStems[position] ?? tokens[position].stemText, at: position)
            }
        }
        var result = counts[sentence] ?? (0, 0)
        switch languages[index] {
        case .turkish: result.turkish -= 1
        case .foreign: result.foreign -= 1
        case .unclear, nil: break
        }
        return result
    }

    /// Must be called whenever the stem at `index` changes.
    mutating func update(_ stem: String, at index: Int) {
        let sentence = sentenceOfToken[index]
        guard counts[sentence] != nil else { return }
        switch languages[index] {
        case .turkish: counts[sentence]?.turkish -= 1
        case .foreign: counts[sentence]?.foreign -= 1
        case .unclear, nil: break
        }
        record(stem, at: index)
    }

    private mutating func record(_ stem: String, at index: Int) {
        let language = classify(stem)
        languages[index] = language
        switch language {
        case .turkish: counts[sentenceOfToken[index]]?.turkish += 1
        case .foreign: counts[sentenceOfToken[index]]?.foreign += 1
        case .unclear: break
        }
    }

    private static func isWord(_ token: Token) -> Bool {
        switch token.kind {
        case .word, .apostropheWord: return true
        case .whitespace, .punctuation, .protectedSpan: return false
        }
    }

    private static func endsSentence(_ token: Token) -> Bool {
        switch token.kind {
        case .whitespace: return token.text.contains(where: \.isNewline)
        case .punctuation: return ".!?;:".contains(token.text)
        case .word, .apostropheWord, .protectedSpan: return false
        }
    }
}
