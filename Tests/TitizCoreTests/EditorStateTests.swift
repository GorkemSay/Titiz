import Foundation
import Testing
@testable import TitizApp
@testable import TitizCore

/// Uses in-memory stores only, so the user's own dictionary and history are never touched.
@MainActor
@Suite("Editor State")
struct EditorStateTests {
    private func makeState(_ text: String, mode: CorrectionMode = .character) async -> TitizAppState {
        let state = TitizAppState(engine: TitizEngine(), historyStore: HistoryStore())
        state.selectedMode = mode
        state.text = text
        state.runCorrection()
        await state.finishPendingCorrection()
        return state
    }

    private func edit(_ original: String, in state: TitizAppState) throws -> Edit {
        try #require(state.appliedEdits.first { $0.original == original })
    }

    @Test("Text typed after a run without highlights survives protecting a word")
    func typedTextSurvivesProtect() async {
        let state = await makeState("Merhaba dostlar.")
        #expect(state.appliedEdits.isEmpty && state.ambiguousSuggestions.isEmpty)

        let typed = "Merhaba dostlar. Zapkod harika. Ve buraya uzun bir paragraf ekledim."
        state.handleManualTextChange(typed)
        state.protectTermAndReevaluate("Zapkod")
        await state.finishPendingCorrection()
        #expect(state.text == typed)
    }

    @Test("Text typed after a run survives removing a dictionary entry")
    func typedTextSurvivesRemoval() async throws {
        let state = await makeState("Merhaba dostlar.")
        state.protectTermAndReevaluate("Zapkod")
        await state.finishPendingCorrection()
        state.handleManualTextChange("Merhaba dostlar. Yeni cümle.")
        state.removePersonalEntry(try #require(state.personalEntries.first))
        await state.finishPendingCorrection()
        #expect(state.text == "Merhaba dostlar. Yeni cümle.")
    }

    @Test("Protecting a word after a second run still restores the typed form")
    func protectAfterSecondRun() async {
        let state = await makeState("Zapkoc kullaniyoruz, cok guzel.")
        let changed = await makeState("Darci kullaniyoruz.")
        #expect(changed.text == "Darcı kullanıyoruz.")
        changed.runCorrection()
        await changed.finishPendingCorrection()
        changed.protectTermAndReevaluate("Darci")
        await changed.finishPendingCorrection()
        #expect(changed.text == "Darci kullanıyoruz.")
        #expect(changed.statusNotice?.contains("Darci") == true)

        state.runCorrection()
        await state.finishPendingCorrection()
        state.protectTermAndReevaluate("Zapkoc")
        await state.finishPendingCorrection()
        #expect(state.text == "Zapkoc kullanıyoruz, çok güzel.")
    }

    @Test("Removing a dictionary entry applies the correction again")
    func removalReevaluates() async throws {
        let state = await makeState("Darci kullaniyoruz.")
        state.protectTermAndReevaluate("Darci")
        await state.finishPendingCorrection()
        #expect(state.text == "Darci kullanıyoruz.")
        state.removePersonalEntry(try #require(state.personalEntries.first))
        await state.finishPendingCorrection()
        #expect(state.text == "Darcı kullanıyoruz.")
    }

    @Test("Protecting a word keeps earlier reverts, alternatives and accepted suggestions")
    func protectKeepsUserChoices() async throws {
        let state = await makeState("Darci dun aksam geldi, sonra Sato da aradi.")
        #expect(state.text == "Darcı dün akşam geldi, sonra Sato da aradı.")

        state.revertEdit(try edit("aksam", in: state))
        let suggestion = try #require(state.ambiguousSuggestions.first { $0.original == "Sato" })
        state.applySuggestionCandidate("Şato", for: suggestion)
        state.applyAlternative("dun", for: try edit("dun", in: state))
        #expect(state.text == "Darcı dun aksam geldi, sonra Şato da aradı.")

        state.protectTermAndReevaluate("Darci")
        await state.finishPendingCorrection()
        #expect(state.text == "Darci dun aksam geldi, sonra Şato da aradı.")

        // Choices survive repeated re-evaluation as well.
        state.protectTermAndReevaluate("Zapkod")
        await state.finishPendingCorrection()
        #expect(state.text == "Darci dun aksam geldi, sonra Şato da aradı.")
    }

    @Test("A revert applies to the same occurrence after re-evaluation")
    func revertKeepsOccurrence() async throws {
        let state = await makeState("Darci aksam geldi, aksam gitti.")
        let second = try #require(state.appliedEdits.last { $0.original == "aksam" })
        state.revertEdit(second)
        #expect(state.text == "Darcı akşam geldi, aksam gitti.")
        state.protectTermAndReevaluate("Darci")
        await state.finishPendingCorrection()
        #expect(state.text == "Darci akşam geldi, aksam gitti.")
    }

    @Test("Protecting a word after running two modes keeps the result of both")
    func protectAfterTwoModes() async {
        let state = await makeState("Darci aksam geldimi")
        state.selectedMode = .spelling
        state.runCorrection()
        await state.finishPendingCorrection()
        let combined = state.text
        #expect(combined.contains("akşam geldi mi"))

        state.protectTermAndReevaluate("Darci")
        await state.finishPendingCorrection()
        #expect(state.text == combined.replacingOccurrences(of: "Darcı", with: "Darci"))
    }

    @Test("A repeated run keeps the original text in the history")
    func repeatedRunKeepsHistory() async throws {
        let state = await makeState("Dun aksam geldi.")
        state.runCorrection()
        await state.finishPendingCorrection()
        #expect(state.historyEntries.count == 1)
        #expect(state.historyEntries.first?.originalText == "Dun aksam geldi.")

        // Reloading an entry and protecting a word re-evaluates from its original text.
        let entry = try #require(state.historyEntries.first)
        state.clearEditor()
        state.loadFromHistory(entry)
        state.protectTermAndReevaluate("aksam")
        await state.finishPendingCorrection()
        #expect(state.text == "Dün aksam geldi.")
    }

    @Test("Clearing the editor forgets the previous text")
    func clearForgetsSource() async {
        let state = await makeState("Dun aksam geldi.")
        state.clearEditor()
        state.protectTermAndReevaluate("aksam")
        await state.finishPendingCorrection()
        #expect(state.text.isEmpty)
    }

    // MARK: - Corrections in the background

    private func startedState(_ text: String) -> TitizAppState {
        let state = TitizAppState(engine: TitizEngine(), historyStore: HistoryStore())
        state.text = text
        state.runCorrection()
        return state
    }

    @Test("A correction does not block the editor")
    func correctionRunsInBackground() async {
        let state = startedState("Dun aksam geldi.")
        #expect(state.text == "Dun aksam geldi." && state.appliedEdits.isEmpty)
        await state.finishPendingCorrection()
        #expect(state.text == "Dün akşam geldi.")
    }

    /// Long enough for an outdated correction to finish.
    private func waitForOutdatedResult() async throws {
        try await Task.sleep(for: .milliseconds(300))
    }

    @Test("Text changed during a correction is never overwritten")
    func outdatedResultIsDiscarded() async throws {
        let typed = startedState("Dun aksam geldi.")
        typed.handleManualTextChange("Dun aksam geldi. Yeni")
        let cleared = startedState("Dun aksam geldi.")
        cleared.clearEditor()
        let loaded = startedState("Dun aksam geldi.")
        let entry = HistoryEntry(
            originalText: "cok guzel", correctedText: "çok güzel", mode: .character, editCount: 2, elapsedMilliseconds: 1
        )
        loaded.loadFromHistory(entry)
        try await waitForOutdatedResult()

        #expect(typed.text == "Dun aksam geldi. Yeni")
        #expect(cleared.text.isEmpty)
        #expect(loaded.text == "çok güzel")
        for state in [typed, cleared, loaded] {
            #expect(state.historyEntries.isEmpty && !state.showsProgress)
        }
    }

    @Test("Protecting a word during a correction applies to its result")
    func protectDuringCorrection() async {
        let state = startedState("Darci aksam geldi.")
        state.protectTermAndReevaluate("Darci")
        await state.finishPendingCorrection()
        #expect(state.text == "Darci akşam geldi.")
        #expect(state.historyEntries.count == 1)
    }

    @Test("A revert during a re-evaluation keeps both decisions")
    func revertDuringReevaluation() async throws {
        let state = await makeState("Darci dun aksam geldi.")
        state.protectTermAndReevaluate("Darci")
        state.revertEdit(try edit("aksam", in: state))
        await state.finishPendingCorrection()
        #expect(state.text == "Darci dün aksam geldi.")
    }

    @Test("A revert during a second run is kept as well")
    func revertDuringSecondRun() async throws {
        let state = await makeState("Dun aksam geldimi")
        state.selectedMode = .spelling
        state.runCorrection()
        state.revertEdit(try edit("Dun", in: state))
        await state.finishPendingCorrection()
        #expect(state.text.hasPrefix("Dun akşam geldi mi"))
    }
}
