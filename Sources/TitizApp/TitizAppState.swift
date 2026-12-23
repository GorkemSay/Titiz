import AppKit
import Foundation
import Observation
import TitizCore

/// Active inspection target when the user clicks an inline highlight in the editor.
enum InspectionTarget: Equatable {
    case edit(Edit, anchorRect: CGRect)
    case suggestion(AmbiguousTokenSuggestion, anchorRect: CGRect)
}

/// Primary sub-screen rendered inside the menu bar popover.
enum PopoverSubpanel: Equatable {
    case editor
    case history
    case settings
}

/// A stored file that could not be loaded normally, phrased for the user.
struct StorageWarning: Equatable, Identifiable {
    let name: String
    let message: String
    let backup: URL?

    var id: String { name }

    init?(name: String, issue: StorageIssue?) {
        guard let issue else { return nil }
        self.name = name
        switch issue {
        case let .recovered(backup, count):
            self.backup = backup
            let recovered = count == 0 ? "Hiçbir kayıt kurtarılamadı" : "\(count) kayıt kurtarıldı"
            message = "\(name) dosyası bozulmuş. \(recovered); eski dosyanın yedeği saklandı."
        case .inaccessible:
            backup = nil
            message = "\(name) dosyası okunamıyor. Dosyaya dokunulmadı; yeni kayıtlar saklanamaz."
        }
    }
}

@MainActor
@Observable
final class TitizAppState {
    private static let clock = ContinuousClock()

    let engine: TitizEngine
    let historyStore: HistoryStore

    var text: String = ""
    var selectedMode: CorrectionMode = .character
    var subpanel: PopoverSubpanel = .editor

    var appliedEdits: [Edit] = []
    var ambiguousSuggestions: [AmbiguousTokenSuggestion] = []
    var lastElapsedMs: Int?
    var didJustCopy: Bool = false

    var selectedUTF16Range: NSRange = NSRange(location: 0, length: 0)
    var inspectionTarget: InspectionTarget?

    var personalEntries: [PersonalDictionaryEntry] = []
    var historyEntries: [HistoryEntry] = []
    var statusNotice: String?
    /// Problems found with the stored files at launch, shown until the user dismisses them.
    var storageWarnings: [StorageWarning] = []
    var updateState: AppUpdateState = .idle

    /// A manual decision about one highlight, kept so it survives a re-evaluation.
    private struct UserChoice {
        let original: String
        let originalLocation: Int
        let replacement: String
    }

    /// One "Düzelt" run and the decisions the user made on its result.
    private struct CorrectionRun {
        let mode: CorrectionMode
        let input: String
        var choices: [UserChoice] = []
    }

    /// Text as the user typed it, before the first of `runs`. `nil` when the editor holds text that has not
    /// been corrected since it was last typed in, so it must never be replaced by an older source.
    private var sourceText: String?
    /// Every run applied to `sourceText` so far. Personal Dictionary changes replay them from the source.
    private var runs: [CorrectionRun] = []
    private var copyFeedbackTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?

    init(
        engine: TitizEngine = TitizEngine(personalDictionaryStore: PersonalDictionaryStore.open()),
        historyStore: HistoryStore = HistoryStore.open()
    ) {
        self.engine = engine
        self.historyStore = historyStore
        self.personalEntries = engine.personalDictionaryStore.entries
        self.historyEntries = historyStore.entries
        self.storageWarnings = [
            StorageWarning(name: "Kişisel Sözlük", issue: engine.personalDictionaryStore.storageIssue),
            StorageWarning(name: "Geçmiş", issue: historyStore.storageIssue)
        ].compactMap { $0 }
    }

    func dismissStorageWarning(_ warning: StorageWarning) {
        storageWarnings.removeAll { $0 == warning }
    }

    func showBackup(of warning: StorageWarning) {
        guard let backup = warning.backup else { return }
        NSWorkspace.shared.activateFileViewerSelecting([backup])
    }

    /// Trimmed phrase currently highlighted by the user in the editor (if valid for "Bu adı hep koru").
    var selectedPhraseCandidate: String? {
        guard selectedUTF16Range.length > 0 else { return nil }
        let nsString = text as NSString
        guard selectedUTF16Range.location >= 0,
              selectedUTF16Range.location + selectedUTF16Range.length <= nsString.length else {
            return nil
        }
        let raw = nsString.substring(with: selectedUTF16Range)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline), trimmed.count <= 80 else {
            return nil
        }
        return trimmed
    }

    var formattedStatusSummary: String {
        guard let elapsed = lastElapsedMs else {
            return "Hazır"
        }
        let count = appliedEdits.count
        if count == 0 {
            return "Değişiklik yok · \(elapsed) ms"
        }
        return "\(count) düzeltme · \(elapsed) ms"
    }

    /// Runs deterministic proofreading across the active editor text.
    func runCorrection() {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appliedEdits = []
            ambiguousSuggestions = []
            lastElapsedMs = nil
            inspectionTarget = nil
            forgetSource()
            return
        }

        statusNotice = nil
        if sourceText == nil {
            sourceText = text
        }
        finishEvaluation(elapsedMs: performRun(mode: selectedMode))
    }

    /// Corrects the current text once and appends the run, returning the elapsed milliseconds.
    private func performRun(mode: CorrectionMode) -> Double {
        let input = text
        var result: CorrectionResult!
        let duration = Self.clock.measure {
            result = engine.correct(input, mode: mode)
        }
        text = result.correctedText
        appliedEdits = result.edits
        ambiguousSuggestions = result.ambiguousSuggestions
        runs.append(CorrectionRun(mode: mode, input: input))
        return Double(duration.components.seconds) * 1_000.0 + Double(duration.components.attoseconds) / 1e15
    }

    private func finishEvaluation(elapsedMs: Double) {
        let roundedMs = max(1, Int(elapsedMs))
        lastElapsedMs = roundedMs
        inspectionTarget = nil

        // Repeating a run without any change must not replace the original text kept in the history.
        guard let run = runs.last, runs.count == 1 || !appliedEdits.isEmpty else { return }
        _ = try? historyStore.record(
            originalText: run.input,
            correctedText: text,
            mode: run.mode,
            editCount: appliedEdits.count,
            elapsedMilliseconds: roundedMs
        )
        historyEntries = historyStore.entries
    }

    /// Re-evaluates the text after a Personal Dictionary change: replays every run from the original text
    /// and reapplies the user's own decisions, so nothing done since the first run is lost.
    private func reevaluate() {
        guard let source = sourceText else {
            runCorrection()
            return
        }

        let previousRuns = runs
        runs = []
        text = source
        var elapsedMs = 0.0
        for run in previousRuns {
            elapsedMs += performRun(mode: run.mode)
            for choice in run.choices {
                reapply(choice)
            }
        }
        finishEvaluation(elapsedMs: elapsedMs)
    }

    private func reapply(_ choice: UserChoice) {
        func distance(_ range: UTF16Range) -> Int { abs(range.location - choice.originalLocation) }

        let edit = appliedEdits
            .filter { $0.original == choice.original }
            .min { distance($0.originalRange) < distance($1.originalRange) }
        let suggestion = ambiguousSuggestions
            .filter { $0.original == choice.original }
            .min { distance($0.originalRange) < distance($1.originalRange) }

        if let edit, suggestion.map({ distance(edit.originalRange) <= distance($0.originalRange) }) ?? true {
            if choice.replacement == edit.original {
                revertEdit(edit)
            } else if choice.replacement != edit.replacement {
                applyAlternative(choice.replacement, for: edit)
            }
        } else if let suggestion {
            applySuggestionCandidate(choice.replacement, for: suggestion)
        }
    }

    private func recordChoice(original: String, at originalRange: UTF16Range, replacement: String) {
        guard !runs.isEmpty else { return }
        runs[runs.count - 1].choices.append(
            UserChoice(original: original, originalLocation: originalRange.location, replacement: replacement)
        )
    }

    /// Called when the user edits text directly inside the editor; invalidates stale highlights.
    func handleManualTextChange(_ updated: String) {
        guard updated != text else { return }
        text = updated
        appliedEdits = []
        ambiguousSuggestions = []
        inspectionTarget = nil
        lastElapsedMs = nil
        forgetSource()
    }

    private func forgetSource() {
        sourceText = nil
        runs = []
    }

    /// Reverts a single applied edit independently back to its original text.
    func revertEdit(_ edit: Edit) {
        guard replaceUTF16Range(edit.correctedRange, expectedSlice: edit.replacement, with: edit.original) else {
            return
        }
        recordChoice(original: edit.original, at: edit.originalRange, replacement: edit.original)
        let delta = edit.original.utf16.count - edit.replacement.utf16.count
        appliedEdits.removeAll { $0.id == edit.id }
        shiftHighlights(afterUTF16Location: edit.correctedRange.upperBound, by: delta)
        inspectionTarget = nil
    }

    /// Swaps an applied edit to one of its ranked Bucket 2 alternatives (or restores original).
    func applyAlternative(_ candidate: String, for edit: Edit) {
        guard replaceUTF16Range(edit.correctedRange, expectedSlice: edit.replacement, with: candidate) else {
            return
        }
        recordChoice(original: edit.original, at: edit.originalRange, replacement: candidate)
        let delta = candidate.utf16.count - edit.replacement.utf16.count
        let oldUpper = edit.correctedRange.upperBound

        let updatedAlternatives = ([edit.replacement] + edit.alternatives).filter { $0 != candidate }
        let updatedEdit = Edit(
            id: edit.id,
            origin: edit.origin,
            ruleID: edit.ruleID,
            bucket: edit.bucket,
            confidence: edit.confidence,
            original: edit.original,
            replacement: candidate,
            alternatives: updatedAlternatives,
            originalRange: edit.originalRange,
            correctedRange: UTF16Range(location: edit.correctedRange.location, length: candidate.utf16.count)
        )

        if let idx = appliedEdits.firstIndex(where: { $0.id == edit.id }) {
            appliedEdits[idx] = updatedEdit
        }
        shiftHighlights(afterUTF16Location: oldUpper, by: delta, excludingEditID: edit.id)
        inspectionTarget = nil
    }

    /// Applies one of the ranked candidates attached to a conservatively preserved Bucket 2 suggestion.
    func applySuggestionCandidate(_ candidate: String, for suggestion: AmbiguousTokenSuggestion) {
        guard replaceUTF16Range(suggestion.correctedRange, expectedSlice: suggestion.original, with: candidate) else {
            return
        }
        recordChoice(original: suggestion.original, at: suggestion.originalRange, replacement: candidate)
        let delta = candidate.utf16.count - suggestion.original.utf16.count
        let oldUpper = suggestion.correctedRange.upperBound

        ambiguousSuggestions.removeAll {
            $0.original == suggestion.original && $0.correctedRange == suggestion.correctedRange
        }
        shiftHighlights(afterUTF16Location: oldUpper, by: delta)

        let remainingAlternatives = ([suggestion.original] + suggestion.candidates).filter { $0 != candidate }
        let promotedEdit = Edit(
            origin: .character,
            ruleID: "char.bucket2",
            bucket: .bucket2,
            confidence: 0.75,
            original: suggestion.original,
            replacement: candidate,
            alternatives: remainingAlternatives,
            originalRange: suggestion.originalRange,
            correctedRange: UTF16Range(location: suggestion.correctedRange.location, length: candidate.utf16.count)
        )
        appliedEdits.append(promotedEdit)
        appliedEdits.sort { $0.correctedRange.location < $1.correctedRange.location }
        inspectionTarget = nil
    }

    /// Saves `term` into Tier 1 Personal Dictionary (`personal_dictionary.json`) and
    /// immediately re-evaluates the current text so protection applies at once.
    func protectTermAndReevaluate(_ term: String, isCaseSensitive: Bool = true) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        do {
            try engine.personalDictionaryStore.add(term: trimmed, isCaseSensitive: isCaseSensitive)
            personalEntries = engine.personalDictionaryStore.entries
            inspectionTarget = nil

            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                reevaluate()
            }
            statusNotice = "“\(trimmed)” Kişisel Sözlük'e eklendi"
        } catch {
            statusNotice = "Kişisel Sözlük kaydedilemedi"
        }
    }

    func removePersonalEntry(_ entry: PersonalDictionaryEntry) {
        do {
            try engine.personalDictionaryStore.remove(id: entry.id)
            personalEntries = engine.personalDictionaryStore.entries
            if sourceText != nil {
                reevaluate()
            }
        } catch {
            statusNotice = "Kayıt silinemedi"
        }
    }

    func copyToPasteboard(_ content: String? = nil) {
        let value = content ?? text
        guard !value.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)

        if content == nil {
            didJustCopy = true
            copyFeedbackTask?.cancel()
            copyFeedbackTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                if !Task.isCancelled {
                    self?.didJustCopy = false
                }
            }
        }
    }

    func loadFromHistory(_ entry: HistoryEntry) {
        text = entry.correctedText
        sourceText = entry.originalText
        runs = [CorrectionRun(mode: entry.mode, input: entry.originalText)]
        selectedMode = entry.mode
        appliedEdits = []
        ambiguousSuggestions = []
        lastElapsedMs = entry.elapsedMilliseconds
        inspectionTarget = nil
        subpanel = .editor
    }

    func clearHistory() {
        try? historyStore.clear()
        historyEntries = historyStore.entries
    }

    func clearEditor() {
        text = ""
        forgetSource()
        appliedEdits = []
        ambiguousSuggestions = []
        lastElapsedMs = nil
        inspectionTarget = nil
        selectedUTF16Range = NSRange(location: 0, length: 0)
    }

    /// Initiates a manual GitHub Releases check strictly on explicit user tap.
    func checkForUpdates() {
        switch updateState {
        case .checking, .downloading, .installing:
            return
        case .idle, .upToDate, .available, .failed:
            break
        }

        updateTask?.cancel()
        updateState = .checking

        updateTask = Task { [weak self] in
            do {
                let available = try await AppUpdater.fetchLatestUpdate()
                guard !Task.isCancelled, let self else { return }
                if let available {
                    self.updateState = .available(available)
                } else {
                    self.updateState = .upToDate(currentVersion: AppUpdater.currentVersionString)
                }
            } catch is CancellationError {
                return
            } catch let error as AppUpdateError {
                guard !Task.isCancelled, let self else { return }
                self.updateState = .failed(error.errorDescription ?? "Güncelleme denetlenemedi.")
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.updateState = .failed("Güncelleme denetlenemedi: \(error.localizedDescription)")
            }
        }
    }

    /// Downloads, verifies, and installs `update`, or falls back to opening its GitHub Release page
    /// when running inside a read-only mount or development SwiftPM build.
    func installAvailableUpdate(_ update: AvailableUpdate) {
        guard update.zipAssetURL != nil, AppUpdater.canSelfInstallFromCurrentBundle() else {
            NSWorkspace.shared.open(update.releasePageURL)
            updateState = .failed(
                update.zipAssetURL == nil
                    ? "Bu sürüm için otomatik kurulum paketi yok; sürüm sayfası tarayıcıda açıldı."
                    : "Otomatik kurulum yalnızca yazılabilir bir Titiz.app paketinden çalışır; sürüm sayfası tarayıcıda açıldı."
            )
            return
        }

        updateTask?.cancel()
        let versionLabel = update.version.description
        updateState = .downloading(version: versionLabel, progress: 0.0)

        updateTask = Task { [weak self] in
            do {
                let staged = try await AppUpdater.downloadAndStageUpdate(update) { [weak self] progress in
                    guard let self, case .downloading = self.updateState else { return }
                    self.updateState = .downloading(version: versionLabel, progress: progress)
                }
                guard !Task.isCancelled, let self else { return }
                self.updateState = .installing(version: versionLabel)
                try AppUpdater.replaceCurrentBundleAndRelaunch(
                    stagedAppURL: staged.stagedAppURL,
                    stagingDir: staged.stagingDir
                )
            } catch is CancellationError {
                return
            } catch let error as AppUpdateError {
                guard !Task.isCancelled, let self else { return }
                self.updateState = .failed(error.errorDescription ?? "Güncelleme kurulamadı.")
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.updateState = .failed("Güncelleme kurulamadı: \(error.localizedDescription)")
            }
        }
    }

    /// Resets non-active update states back to `.idle` when leaving Settings so returning
    /// re-enables the interactive "Güncellemeleri Denetle" button immediately.
    func resetUpdateCheckIfIdle() {
        switch updateState {
        case .downloading, .installing:
            return
        case .idle, .checking, .upToDate, .available, .failed:
            updateTask?.cancel()
            updateTask = nil
            updateState = .idle
        }
    }

    func ruleMetadata(for ruleID: String) -> SpellingRuleMetadata? {
        if let direct = engine.resources.ruleCatalog.metadata(for: ruleID) {
            return direct
        }
        // Combined edits may join two rule IDs (`char.bucket1+spell.joint.question_clitic`);
        // prefer the higher-level spelling/joint explanation when available.
        let parts = ruleID.split(separator: "+").map(String.init)
        if let primary = parts.last, let meta = engine.resources.ruleCatalog.metadata(for: primary) {
            return meta
        }
        if let fallback = parts.first {
            return engine.resources.ruleCatalog.metadata(for: fallback)
        }
        return nil
    }

    // MARK: - Private UTF-16 Range Maintenance

    private func replaceUTF16Range(_ range: UTF16Range, expectedSlice: String, with replacement: String) -> Bool {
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

    private func shiftHighlights(
        afterUTF16Location boundary: Int,
        by delta: Int,
        excludingEditID: UUID? = nil
    ) {
        guard delta != 0 else { return }

        appliedEdits = appliedEdits.map { item in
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
                correctedRange: UTF16Range(
                    location: max(0, item.correctedRange.location + delta),
                    length: item.correctedRange.length
                )
            )
        }

        ambiguousSuggestions = ambiguousSuggestions.map { item in
            if item.correctedRange.location < boundary {
                return item
            }
            return AmbiguousTokenSuggestion(
                original: item.original,
                originalRange: item.originalRange,
                correctedRange: UTF16Range(
                    location: max(0, item.correctedRange.location + delta),
                    length: item.correctedRange.length
                ),
                candidates: item.candidates
            )
        }
    }
}
