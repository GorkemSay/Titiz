import Foundation
import TitizCore

/// The corrected text, its highlights, and everything needed to compute them again.
///
/// A plain value, so a correction can run on another thread and replace the visible content in one step.
struct EditorContent: Sendable {
    /// A manual decision about one highlight, kept so it survives a re-evaluation.
    struct UserChoice: Sendable {
        let original: String
        let originalLocation: Int
        let replacement: String
    }

    /// One "Düzelt" run and the decisions the user made on its result.
    struct Run: Sendable {
        let mode: CorrectionMode
        var input = ""
        var choices: [UserChoice] = []
    }

    var text = ""
    var edits: [Edit] = []
    var suggestions: [AmbiguousTokenSuggestion] = []
    /// Text as the user typed it, before the first of `runs`. `nil` when the editor holds text that has not
    /// been corrected since it was last typed in, so it must never be replaced by an older source.
    var source: String?
    /// Every run applied to `source` so far. Personal Dictionary changes replay them from the source.
    var runs: [Run] = []

    // MARK: - Corrections

    /// Performs `newRuns` one after another, repeating the user's decisions stored in them, and returns the
    /// milliseconds spent in the engine.
    mutating func perform(_ newRuns: [Run], engine: TitizEngine) -> Double {
        source = source ?? text
        var elapsedMs = 0.0
        for run in newRuns {
            let input = text
            var result: CorrectionResult!
            let duration = ContinuousClock().measure {
                result = engine.correct(input, mode: run.mode)
            }
            elapsedMs += Double(duration.components.seconds) * 1_000.0 + Double(duration.components.attoseconds) / 1e15

            text = result.correctedText
            edits = result.edits
            suggestions = result.ambiguousSuggestions
            runs.append(Run(mode: run.mode, input: input))
            run.choices.forEach { reapply($0) }
        }
        return elapsedMs
    }

    private mutating func reapply(_ choice: UserChoice) {
        func distance(_ range: UTF16Range) -> Int { abs(range.location - choice.originalLocation) }

        let edit = edits
            .filter { $0.original == choice.original }
            .min { distance($0.originalRange) < distance($1.originalRange) }
        let suggestion = suggestions
            .filter { $0.original == choice.original }
            .min { distance($0.originalRange) < distance($1.originalRange) }

        if let edit, suggestion.map({ distance(edit.originalRange) <= distance($0.originalRange) }) ?? true {
            if choice.replacement == edit.original {
                revert(edit)
            } else if choice.replacement != edit.replacement {
                apply(choice.replacement, for: edit)
            }
        } else if let suggestion {
            apply(choice.replacement, for: suggestion)
        }
    }

    // MARK: - User Decisions

    /// Reverts a single applied edit back to its original text. Returns `false` if the edit is outdated.
    @discardableResult
    mutating func revert(_ edit: Edit) -> Bool {
        guard replace(edit.correctedRange, expectedSlice: edit.replacement, with: edit.original) else {
            return false
        }
        record(original: edit.original, at: edit.originalRange, replacement: edit.original)
        let delta = edit.original.utf16.count - edit.replacement.utf16.count
        edits.removeAll { $0.id == edit.id }
        shiftHighlights(afterUTF16Location: edit.correctedRange.upperBound, by: delta)
        return true
    }

    /// Swaps an applied edit to one of its ranked alternatives (or restores the original).
    @discardableResult
    mutating func apply(_ candidate: String, for edit: Edit) -> Bool {
        guard replace(edit.correctedRange, expectedSlice: edit.replacement, with: candidate) else {
            return false
        }
        record(original: edit.original, at: edit.originalRange, replacement: candidate)
        let delta = candidate.utf16.count - edit.replacement.utf16.count
        let oldUpper = edit.correctedRange.upperBound

        let updatedEdit = Edit(
            id: edit.id,
            origin: edit.origin,
            ruleID: edit.ruleID,
            bucket: edit.bucket,
            confidence: edit.confidence,
            original: edit.original,
            replacement: candidate,
            alternatives: ([edit.replacement] + edit.alternatives).filter { $0 != candidate },
            originalRange: edit.originalRange,
            correctedRange: UTF16Range(location: edit.correctedRange.location, length: candidate.utf16.count)
        )
        if let index = edits.firstIndex(where: { $0.id == edit.id }) {
            edits[index] = updatedEdit
        }
        shiftHighlights(afterUTF16Location: oldUpper, by: delta, excludingEditID: edit.id)
        return true
    }

    /// Applies one of the candidates of a suggestion, which becomes an applied edit.
    @discardableResult
    mutating func apply(_ candidate: String, for suggestion: AmbiguousTokenSuggestion) -> Bool {
        guard replace(suggestion.correctedRange, expectedSlice: suggestion.original, with: candidate) else {
            return false
        }
        record(original: suggestion.original, at: suggestion.originalRange, replacement: candidate)
        let delta = candidate.utf16.count - suggestion.original.utf16.count

        suggestions.removeAll {
            $0.original == suggestion.original && $0.correctedRange == suggestion.correctedRange
        }
        shiftHighlights(afterUTF16Location: suggestion.correctedRange.upperBound, by: delta)

        edits.append(
            Edit(
                origin: .character,
                ruleID: "char.bucket2",
                bucket: .bucket2,
                confidence: 0.75,
                original: suggestion.original,
                replacement: candidate,
                alternatives: ([suggestion.original] + suggestion.candidates).filter { $0 != candidate },
                originalRange: suggestion.originalRange,
                correctedRange: UTF16Range(
                    location: suggestion.correctedRange.location,
                    length: candidate.utf16.count
                )
            )
        )
        edits.sort { $0.correctedRange.location < $1.correctedRange.location }
        return true
    }

    private mutating func record(original: String, at originalRange: UTF16Range, replacement: String) {
        guard !runs.isEmpty else { return }
        runs[runs.count - 1].choices.append(
            UserChoice(original: original, originalLocation: originalRange.location, replacement: replacement)
        )
    }

    // MARK: - UTF-16 Range Maintenance

    private mutating func replace(_ range: UTF16Range, expectedSlice: String, with replacement: String) -> Bool {
        let mutable = NSMutableString(string: text)
        guard range.location >= 0, range.upperBound <= mutable.length else {
            return false
        }
        let nsRange = NSRange(location: range.location, length: range.length)
        guard mutable.substring(with: nsRange) == expectedSlice else {
            return false
        }
        mutable.replaceCharacters(in: nsRange, with: replacement)
        text = String(mutable)
        return true
    }

    private mutating func shiftHighlights(
        afterUTF16Location boundary: Int,
        by delta: Int,
        excludingEditID: UUID? = nil
    ) {
        guard delta != 0 else { return }

        func shifted(_ range: UTF16Range) -> UTF16Range {
            UTF16Range(location: max(0, range.location + delta), length: range.length)
        }

        edits = edits.map { item in
            if item.id == excludingEditID || item.correctedRange.location < boundary {
                return item
            }
            return Edit(
                id: item.id,
                origin: item.origin,
                ruleID: item.ruleID,
                bucket: item.bucket,
                confidence: item.confidence,
                original: item.original,
                replacement: item.replacement,
                alternatives: item.alternatives,
                originalRange: item.originalRange,
                correctedRange: shifted(item.correctedRange)
            )
        }

        suggestions = suggestions.map { item in
            if item.correctedRange.location < boundary {
                return item
            }
            return AmbiguousTokenSuggestion(
                original: item.original,
                originalRange: item.originalRange,
                correctedRange: shifted(item.correctedRange),
                candidates: item.candidates
            )
        }
    }
}
