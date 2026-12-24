/// What the passage around a word tells about it: which language is written there, and whether the word is used
/// as a name. A single word such as `Kirk` or `on` does not tell that itself.
struct PassageEvidence {
    /// Words on each side that count as the passage. They may belong to other sentences and lines.
    private static let radius = 40

    private let tokens: [Token]
    /// Position among the words of the text, for every token that is a word.
    private var positions: [Int: Int] = [:]
    private var isCapitalized: [Bool] = []
    private var lines: [Int] = []
    private var lineStarts: [Int] = [0]
    /// Running totals over the words before a position.
    private var turkishBefore = [0]
    private var foreignBefore = [0]
    private var capitalizedBefore = [0]
    /// Words that occur in lowercase, and words that occur capitalized inside a sentence.
    private var lowercaseWords: Set<String> = []
    private var nameWords: Set<String> = []

    init(tokens: [Token], language: (Int) -> SentenceLanguageCounter.Language) {
        self.tokens = tokens
        var startsSentence = true
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .word, .apostropheWord:
                let stem = token.stemText
                let isUpper = stem.first?.isUppercase == true
                positions[index] = isCapitalized.count
                isCapitalized.append(isUpper)
                lines.append(lineStarts.count - 1)
                capitalizedBefore.append(capitalizedBefore.last! + (isUpper ? 1 : 0))
                let language = language(index)
                turkishBefore.append(turkishBefore.last! + (language == .turkish ? 1 : 0))
                foreignBefore.append(foreignBefore.last! + (language == .foreign ? 1 : 0))
                if !isUpper {
                    lowercaseWords.insert(Self.key(stem))
                } else if !startsSentence {
                    nameWords.insert(Self.key(stem))
                }
                startsSentence = false
            case .whitespace:
                if token.text.contains(where: \.isNewline) {
                    lineStarts.append(isCapitalized.count)
                    startsSentence = true
                }
            case .punctuation:
                if token.text.contains(where: ".!?:\"".contains) { startsSentence = true }
            case .protectedSpan:
                startsSentence = false
            }
        }
        lineStarts.append(isCapitalized.count)
    }

    /// In the order of `names`.
    static let names = [
        "passageLanguage", "previousIsCapitalized", "nextIsCapitalized", "capitalizedLine", "usedAsName",
        "hasApostrophe"
    ]

    func values(at index: Int) -> [Double] {
        guard let position = positions[index] else { return Self.names.map { _ in 0 } }
        let line = lines[position]
        let lineRange = lineStarts[line]..<lineStarts[line + 1]
        func isCapitalizedNeighbor(_ neighbor: Int) -> Double {
            lineRange.contains(neighbor) && isCapitalized[neighbor] ? 1 : 0
        }

        let passage = max(0, position - Self.radius)..<min(isCapitalized.count, position + Self.radius + 1)
        let turkish = Double(turkishBefore[passage.upperBound] - turkishBefore[passage.lowerBound])
        let foreign = Double(foreignBefore[passage.upperBound] - foreignBefore[passage.lowerBound])

        // In a heading (`Yeni Sezon Altın Takılar`), capitals do not mark names.
        let others = Double(lineRange.count - 1)
        let capitalized = Double(capitalizedBefore[lineRange.upperBound] - capitalizedBefore[lineRange.lowerBound])
            - (isCapitalized[position] ? 1 : 0)

        let key = Self.key(tokens[index].stemText)
        let usage = isCapitalized[position]
            ? (lowercaseWords.contains(key) ? -1.0 : nameWords.contains(key) ? 1.0 : 0)
            : 0
        var hasApostrophe = 0.0
        if case .apostropheWord = tokens[index].kind { hasApostrophe = 1 }
        return [
            2 * (turkish - foreign) / (turkish + foreign + 3),
            isCapitalizedNeighbor(position - 1),
            isCapitalizedNeighbor(position + 1),
            capitalized / (others + 2),
            usage,
            hasApostrophe
        ]
    }

    private static func key(_ word: String) -> String {
        TurkishLocale.asciiFolded(word).lowercased()
    }
}
