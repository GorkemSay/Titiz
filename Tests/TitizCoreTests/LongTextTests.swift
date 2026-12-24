import Testing
@testable import TitizCore

@Suite("Long Texts")
struct LongTextTests {
    @Test("Edit offsets match a plain scan over all edits")
    func editOffsetsMatchScan() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var ranges: [UTF16Range] = []
            var changes: [Int] = []
            var cursor = 0
            for _ in 0..<Int.random(in: 0...8, using: &generator) {
                let location = cursor + Int.random(in: 0...3, using: &generator)
                let range = UTF16Range(location: location, length: Int.random(in: 1...4, using: &generator))
                ranges.append(range)
                changes.append(Int.random(in: -2...2, using: &generator))
                cursor = range.upperBound
            }
            let offsets = EditOffsets(ranges: ranges, lengthChanges: changes)

            for position in 0...(cursor + 2) {
                let expected = zip(ranges, changes).filter { $0.0.upperBound <= position }.map(\.1).reduce(0, +)
                #expect(offsets.lengthChange(before: position) == expected)

                let probe = UTF16Range(location: position, length: 2)
                let overlap = ranges.firstIndex {
                    $0.location < probe.upperBound && probe.location < $0.upperBound
                }
                #expect(offsets.firstIndex(overlapping: probe) == overlap)
            }
        }
    }

    @Test("Sentence languages are counted without the word itself and follow changes")
    func sentenceLanguageCounts() {
        let tokens = TitizEngine().analyze("a b x. a x").tokens
        var counter = SentenceLanguageCounter(tokens: tokens) { stem in
            switch stem {
            case "a": return .turkish
            case "x": return .foreign
            default: return .unclear
            }
        }
        #expect(counter.counts(around: 0, updatedStems: [:]) == (0, 1))
        #expect(counter.counts(around: 2, updatedStems: [:]) == (1, 1))
        counter.update("a", at: 2)
        #expect(counter.counts(around: 0, updatedStems: [2: "a"]) == (1, 1))
        #expect(counter.counts(around: 2, updatedStems: [2: "a"]) == (1, 1))
        // The second sentence is counted on its own and uses stems changed before it was first read.
        let last = tokens.count - 1
        #expect(counter.counts(around: last - 2, updatedStems: [last: "a"]) == (1, 0))
    }

    @Test("A long text gets the same corrections as its lines", arguments: CorrectionMode.allCases)
    func longTextMatchesLines(mode: CorrectionMode) {
        let engine = TitizEngine()
        let line = "Dun aksam geldimi bilmiyorum ,yarin kim gelecek?"
        let count = 200
        let single = engine.correct(line, mode: mode)
        let result = engine.correct(Array(repeating: line, count: count).joined(separator: "\n"), mode: mode)

        #expect(result.correctedText == Array(repeating: single.correctedText, count: count).joined(separator: "\n"))
        #expect(result.edits.count == single.edits.count * count)
        let output = Array(result.correctedText.utf16)
        for edit in result.edits {
            let slice = output[edit.correctedRange.location..<edit.correctedRange.upperBound]
            #expect(String(decoding: slice, as: UTF16.self) == edit.replacement)
        }
    }
}
