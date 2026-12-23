import Foundation
import Testing
@testable import TitizApp
@testable import TitizCore

/// Uses in-memory stores only, so the user's own dictionary and history are never touched.
@MainActor
@Suite("Editor State")
struct EditorStateTests {
    private func makeState(_ text: String, mode: CorrectionMode = .character) -> TitizAppState {
        let state = TitizAppState(engine: TitizEngine(), historyStore: HistoryStore())
        state.selectedMode = mode
        state.text = text
        state.runCorrection()
        return state
    }

    private func edit(_ original: String, in state: TitizAppState) throws -> Edit {
        try #require(state.appliedEdits.first { $0.original == original })
    }

    @Test("Text typed after a run without highlights survives protecting a word")
    func typedTextSurvivesProtect() {
        let state = makeState("Merhaba dostlar.")
        #expect(state.appliedEdits.isEmpty && state.ambiguousSuggestions.isEmpty)

        let typed = "Merhaba dostlar. Zapkod harika. Ve buraya uzun bir paragraf ekledim."
        state.handleManualTextChange(typed)
        state.protectTermAndReevaluate("Zapkod")
        #expect(state.text == typed)
    }

    @Test("Text typed after a run survives removing a dictionary entry")
    func typedTextSurvivesRemoval() throws {
        let state = makeState("Merhaba dostlar.")
        state.protectTermAndReevaluate("Zapkod")
        state.handleManualTextChange("Merhaba dostlar. Yeni cümle.")
        state.removePersonalEntry(try #require(state.personalEntries.first))
        #expect(state.text == "Merhaba dostlar. Yeni cümle.")
    }

    @Test("Protecting a word after a second run still restores the typed form")
    func protectAfterSecondRun() {
        let state = makeState("Zapkoc kullaniyoruz, cok guzel.")
        let changed = makeState("Darci kullaniyoruz.")
        #expect(changed.text == "Darcı kullanıyoruz.")
        changed.runCorrection()
        changed.protectTermAndReevaluate("Darci")
        #expect(changed.text == "Darci kullanıyoruz.")
        #expect(changed.statusNotice?.contains("Darci") == true)

        state.runCorrection()
        state.protectTermAndReevaluate("Zapkoc")
        #expect(state.text == "Zapkoc kullanıyoruz, çok güzel.")
    }

    @Test("Removing a dictionary entry applies the correction again")
    func removalReevaluates() throws {
        let state = makeState("Darci kullaniyoruz.")
        state.protectTermAndReevaluate("Darci")
        #expect(state.text == "Darci kullanıyoruz.")
        state.removePersonalEntry(try #require(state.personalEntries.first))
        #expect(state.text == "Darcı kullanıyoruz.")
    }

    @Test("Protecting a word keeps earlier reverts, alternatives and accepted suggestions")
    func protectKeepsUserChoices() throws {
        let state = makeState("Darci dun aksam geldi, sonra Sato da aradi.")
        #expect(state.text == "Darcı dün akşam geldi, sonra Sato da aradı.")

        state.revertEdit(try edit("aksam", in: state))
        let suggestion = try #require(state.ambiguousSuggestions.first { $0.original == "Sato" })
        state.applySuggestionCandidate("Şato", for: suggestion)
        state.applyAlternative("dun", for: try edit("dun", in: state))
        #expect(state.text == "Darcı dun aksam geldi, sonra Şato da aradı.")

        state.protectTermAndReevaluate("Darci")
        #expect(state.text == "Darci dun aksam geldi, sonra Şato da aradı.")

        // Choices survive repeated re-evaluation as well.
        state.protectTermAndReevaluate("Zapkod")
        #expect(state.text == "Darci dun aksam geldi, sonra Şato da aradı.")
    }

    @Test("A revert applies to the same occurrence after re-evaluation")
    func revertKeepsOccurrence() throws {
        let state = makeState("Darci aksam geldi, aksam gitti.")
        let second = try #require(state.appliedEdits.last { $0.original == "aksam" })
        state.revertEdit(second)
        #expect(state.text == "Darcı akşam geldi, aksam gitti.")
        state.protectTermAndReevaluate("Darci")
        #expect(state.text == "Darci akşam geldi, aksam gitti.")
    }

    @Test("Protecting a word after running two modes keeps the result of both")
    func protectAfterTwoModes() {
        let state = makeState("Darci aksam geldimi")
        state.selectedMode = .spelling
        state.runCorrection()
        let combined = state.text
        #expect(combined.contains("akşam geldi mi"))

        state.protectTermAndReevaluate("Darci")
        #expect(state.text == combined.replacingOccurrences(of: "Darcı", with: "Darci"))
    }

    @Test("A repeated run keeps the original text in the history")
    func repeatedRunKeepsHistory() throws {
        let state = makeState("Dun aksam geldi.")
        state.runCorrection()
        #expect(state.historyEntries.count == 1)
        #expect(state.historyEntries.first?.originalText == "Dun aksam geldi.")

        // Reloading an entry and protecting a word re-evaluates from its original text.
        let entry = try #require(state.historyEntries.first)
        state.clearEditor()
        state.loadFromHistory(entry)
        state.protectTermAndReevaluate("aksam")
        #expect(state.text == "Dün aksam geldi.")
    }

    @Test("Clearing the editor forgets the previous text")
    func clearForgetsSource() {
        let state = makeState("Dun aksam geldi.")
        state.clearEditor()
        state.protectTermAndReevaluate("aksam")
        #expect(state.text.isEmpty)
    }
}
