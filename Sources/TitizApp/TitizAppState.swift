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
    /// Corrections longer than this show a progress message; shorter ones would only make it flicker.
    private static let progressDelay = Duration.milliseconds(200)

    let engine: TitizEngine
    let historyStore: HistoryStore

    /// Setting the text directly discards a correction that is still running on the old one.
    var text: String {
        get { content.text }
        set {
            guard newValue != content.text else { return }
            cancelCorrection()
            content.text = newValue
        }
    }
    var selectedMode: CorrectionMode = .character
    var subpanel: PopoverSubpanel = .editor

    var appliedEdits: [Edit] { content.edits }
    var ambiguousSuggestions: [AmbiguousTokenSuggestion] { content.suggestions }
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

    /// A correction running in the background. `content` stays as it is until the result replaces it.
    private struct PendingCorrection {
        /// Runs the user asked for that `content` does not contain yet.
        let newRuns: [EditorContent.Run]
        /// Whether the earlier runs are repeated from the original text as well.
        let replaysEarlierRuns: Bool
        let task: Task<Void, Never>
    }

    private var content = EditorContent()
    private var pending: PendingCorrection?
    private(set) var showsProgress = false
    private var progressTask: Task<Void, Never>?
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
        if showsProgress {
            return "Düzeltiliyor…"
        }
        guard let elapsed = lastElapsedMs else {
            return "Hazır"
        }
        let count = appliedEdits.count
        if count == 0 {
            return "Değişiklik yok · \(elapsed) ms"
        }
        return "\(count) düzeltme · \(elapsed) ms"
    }

    /// Corrects the editor text in the background. Does nothing while a correction is already running.
    func runCorrection() {
        guard pending == nil else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            content = EditorContent(text: text)
            lastElapsedMs = nil
            inspectionTarget = nil
            return
        }

        statusNotice = nil
        start([EditorContent.Run(mode: selectedMode)])
    }

    /// Waits until no correction is running.
    func finishPendingCorrection() async {
        while let task = pending?.task {
            await task.value
        }
    }

    private func start(_ newRuns: [EditorContent.Run], replayingEarlierRuns replays: Bool = false) {
        cancelCorrection()
        let engine = engine
        let base = replays ? EditorContent(text: content.source ?? content.text) : content
        let runs = replays ? content.runs + newRuns : newRuns
        let task = Task { [weak self] in
            let (result, elapsedMs) = await Task.detached(priority: .userInitiated) {
                var result = base
                let elapsedMs = result.perform(runs, engine: engine)
                return (result, elapsedMs)
            }.value
            // Cancelled when the text or the dictionary changed meanwhile; the result is outdated then.
            guard !Task.isCancelled, let self else { return }
            self.cancelCorrection()
            self.content = result
            self.finishEvaluation(elapsedMs: elapsedMs)
        }
        pending = PendingCorrection(newRuns: newRuns, replaysEarlierRuns: replays, task: task)

        progressTask = Task { [weak self] in
            try? await Task.sleep(for: Self.progressDelay)
            guard !Task.isCancelled else { return }
            self?.showsProgress = true
        }
    }

    private func cancelCorrection() {
        pending?.task.cancel()
        pending = nil
        progressTask?.cancel()
        progressTask = nil
        showsProgress = false
    }

    private func finishEvaluation(elapsedMs: Double) {
        let roundedMs = max(1, Int(elapsedMs))
        lastElapsedMs = roundedMs
        inspectionTarget = nil

        // Repeating a run without any change must not replace the original text kept in the history.
        guard let run = content.runs.last, content.runs.count == 1 || !appliedEdits.isEmpty else { return }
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
    /// and reapplies the user's own decisions, so nothing done since the first run is lost. A run that has
    /// not finished yet is included.
    private func reevaluate() {
        let newRuns = pending?.newRuns ?? []
        if content.runs.isEmpty, newRuns.isEmpty {
            runCorrection()
        } else {
            start(newRuns, replayingEarlierRuns: true)
        }
    }

    /// Called when the user edits text directly inside the editor; invalidates stale highlights.
    func handleManualTextChange(_ updated: String) {
        guard updated != text else { return }
        replaceContent(with: EditorContent(text: updated))
        lastElapsedMs = nil
    }

    private func replaceContent(with newContent: EditorContent) {
        cancelCorrection()
        content = newContent
        inspectionTarget = nil
    }

    /// Reverts a single applied edit independently back to its original text.
    func revertEdit(_ edit: Edit) {
        decide { $0.revert(edit) }
    }

    /// Swaps an applied edit to one of its ranked Bucket 2 alternatives (or restores original).
    func applyAlternative(_ candidate: String, for edit: Edit) {
        decide { $0.apply(candidate, for: edit) }
    }

    /// Applies one of the ranked candidates attached to a conservatively preserved Bucket 2 suggestion.
    func applySuggestionCandidate(_ candidate: String, for suggestion: AmbiguousTokenSuggestion) {
        decide { $0.apply(candidate, for: suggestion) }
    }

    private func decide(_ change: (inout EditorContent) -> Bool) {
        var updated = content
        guard change(&updated) else { return }
        let interrupted = pending
        replaceContent(with: updated)
        // A running correction started from the text before this decision, so it starts again.
        if let interrupted {
            start(interrupted.newRuns, replayingEarlierRuns: interrupted.replaysEarlierRuns)
        }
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
            if content.source != nil || pending != nil {
                reevaluate()
            }
        } catch {
            statusNotice = "Kayıt silinemedi"
        }
    }

    /// Copies `content`, or the editor text once a running correction has finished.
    func copyToPasteboard(_ content: String? = nil) {
        if content == nil, pending != nil {
            Task {
                await finishPendingCorrection()
                copyToPasteboard()
            }
            return
        }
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
        replaceContent(
            with: EditorContent(
                text: entry.correctedText,
                source: entry.originalText,
                runs: [EditorContent.Run(mode: entry.mode, input: entry.originalText)]
            )
        )
        selectedMode = entry.mode
        lastElapsedMs = entry.elapsedMilliseconds
        subpanel = .editor
    }

    func clearHistory() {
        try? historyStore.clear()
        historyEntries = historyStore.entries
    }

    func clearEditor() {
        replaceContent(with: EditorContent())
        lastElapsedMs = nil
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
}
