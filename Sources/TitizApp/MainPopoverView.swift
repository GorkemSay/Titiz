import AppKit
import SwiftUI
import TitizCore

/// Primary 520 px wide menu bar popover container hosting header controls, editor canvas,
/// selection "Bu adı hep koru" pill, edit-detail popover, footer, history, and settings.
struct MainPopoverView: View {
    @Bindable var state: TitizAppState
    let onRegisterTextView: (TitizNSTextView) -> Void

    private var isInspectingBinding: Binding<Bool> {
        Binding(
            get: { state.inspectionTarget != nil },
            set: { if !$0 { state.inspectionTarget = nil } }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch state.subpanel {
            case .editor:
                editorScreen
            case .history:
                HistoryView(state: state)
            case .settings:
                SettingsView(state: state)
            }
        }
        .padding(16)
        .frame(width: 520)
    }

    @ViewBuilder
    private var editorScreen: some View {
        headerBar

        ZStack(alignment: .topLeading) {
            TitizTextEditor(
                text: $state.text,
                appliedEdits: state.appliedEdits,
                ambiguousSuggestions: state.ambiguousSuggestions,
                onTextEdited: { state.handleManualTextChange($0) },
                onSelectionChanged: { state.selectedUTF16Range = $0 },
                onInspect: { state.inspectionTarget = $0 },
                onProtectSelection: { state.protectTermAndReevaluate($0) },
                onRunCorrection: { state.runCorrection() },
                onCopyAll: { state.copyToPasteboard() },
                onRegisterTextView: onRegisterTextView
            )
            .padding(.trailing, 22)
            .frame(height: 220)

            if state.text.isEmpty {
                Text("Türkçe metninizi buraya yapıştırın (⌘V)...")
                    .font(.system(size: 14))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 15)
                    .padding(.top, 11)
                    .allowsHitTesting(false)
            }

            if let target = state.inspectionTarget {
                let anchor = anchorRect(for: target)
                Color.clear
                    .frame(width: max(1, anchor.width), height: max(1, anchor.height))
                    .offset(x: anchor.origin.x, y: anchor.origin.y)
                    .allowsHitTesting(false)
                    .popover(isPresented: isInspectingBinding, arrowEdge: .bottom) {
                        EditDetailPopoverView(
                            target: target,
                            ruleCatalog: state.engine.resources.ruleCatalog,
                            onApplyEditAlternative: { state.applyAlternative($0, for: $1) },
                            onRevertEdit: { state.revertEdit($0) },
                            onApplySuggestionCandidate: { state.applySuggestionCandidate($0, for: $1) },
                            onProtectTerm: { state.protectTermAndReevaluate($0) }
                        )
                    }
            }
        }
        .overlay(alignment: .topTrailing) {
            if !state.text.isEmpty {
                Button {
                    state.clearEditor()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .padding(8)
                .help("Metni Temizle")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let selection = state.selectedPhraseCandidate {
                Button {
                    state.protectTermAndReevaluate(selection)
                } label: {
                    Label("Bu adı hep koru: “\(truncated(selection))”", systemImage: "shield.lefthalf.filled")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .buttonStyle(TitizGlassPillButtonStyle())
                .padding(8)
            }
        }
        .titizSurfaceCard(cornerRadius: 12)

        ForEach(state.storageWarnings) { warning in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 6)

                if warning.backup != nil {
                    Button("Yedeği Göster") {
                        state.showBackup(of: warning)
                    }
                }
                Button("Kapat") {
                    state.dismissStorageWarning(warning)
                }
            }
            .controlSize(.small)
            .padding(10)
            .titizSurfaceCard(cornerRadius: 10)
        }

        if let notice = state.statusNotice {
            Text(notice)
                .font(.caption)
                .foregroundStyle(.secondary)
                .transition(.opacity)
        }

        footerBar
    }

    @ViewBuilder
    private var headerBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                TitizLogoBadge(size: 24)

                Text("Titiz")
                    .font(.system(.headline, weight: .semibold))
            }

            Spacer(minLength: 8)

            modePicker

            HStack(spacing: 10) {
                Button {
                    state.historyEntries = state.historyStore.entries
                    state.subpanel = .history
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(TitizGlassPillButtonStyle())
                .help("Son 5 Düzeltme")

                Button {
                    state.personalEntries = state.engine.personalDictionaryStore.entries
                    state.subpanel = .settings
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(TitizGlassPillButtonStyle())
                .help("Ayarlar ve Kişisel Sözlük")
            }
        }
    }

    @ViewBuilder
    private var modePicker: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                modeChip(.character, title: "Karakter")
                modeChip(.spelling, title: "Yazım")
            }
            .padding(3)
            .background(
                TitizCapsuleBackground(
                    fill: TitizBrandColors.burgundyTint,
                    stroke: TitizBrandColors.burgundyHighlight.opacity(0.45),
                    lineWidth: 0.75
                )
            )
            .titizGlassPill(interactive: true)

            Button {
                state.selectedMode = .combined
            } label: {
                let isSelected = state.selectedMode == .combined
                Text("Çift Mod")
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .white : .primary.opacity(0.9))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        TitizCapsuleBackground(
                            fill: isSelected ? TitizBrandColors.burgundy : TitizBrandColors.burgundyTint,
                            stroke: TitizBrandColors.burgundyHighlight.opacity(isSelected ? 0.9 : 0.45),
                            lineWidth: 0.85
                        )
                    )
            }
            .buttonStyle(.plain)
            .titizGlassPill(interactive: true)
            .help("Karakter ve Yazım düzeltmelerini birlikte uygula")
        }
    }

    @ViewBuilder
    private func modeChip(_ mode: CorrectionMode, title: String) -> some View {
        let isSelected = state.selectedMode == mode
        Button {
            state.selectedMode = mode
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .white : .primary.opacity(0.88))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    TitizCapsuleBackground(
                        fill: isSelected ? TitizBrandColors.burgundy : .clear,
                        stroke: isSelected ? TitizBrandColors.burgundyHighlight.opacity(0.85) : .clear,
                        lineWidth: isSelected ? 0.75 : 0
                    )
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var footerBar: some View {
        TitizGlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Button {
                        NSApplication.shared.terminate(nil)
                    } label: {
                        Label("Çıkış", systemImage: "power")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Titiz'den Çık")

                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.quaternary)

                    Text(state.formattedStatusSummary)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    state.copyToPasteboard()
                } label: {
                    Label(state.didJustCopy ? "Kopyalandı" : "Kopyala",
                          systemImage: state.didJustCopy ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .opacity(state.text.isEmpty ? 0.45 : 1.0)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(TitizGlassPillButtonStyle())
                .disabled(state.text.isEmpty)
                .keyboardShortcut("c", modifiers: [.command, .shift])

                Button {
                    state.runCorrection()
                } label: {
                    Text("Düzelt")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                }
                .buttonStyle(TitizPrimaryButtonStyle())
                .disabled(state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
                .help(primaryButtonHelp)
            }
        }
    }

    private var primaryButtonHelp: String {
        switch state.selectedMode {
        case .combined: return "Düzelt (⌘↩)"
        case .character: return "Karakterleri Düzelt (⌘↩)"
        case .spelling: return "Yazımı Düzelt (⌘↩)"
        }
    }

    private func anchorRect(for target: InspectionTarget) -> CGRect {
        let raw: CGRect
        switch target {
        case let .edit(_, anchorRect):
            raw = anchorRect
        case let .suggestion(_, anchorRect):
            raw = anchorRect
        }
        let clampedX = min(max(8, raw.origin.x), 430)
        let clampedY = min(max(8, raw.origin.y), 200)
        return CGRect(x: clampedX, y: clampedY, width: max(12, raw.width), height: max(16, raw.height))
    }

    private func truncated(_ text: String) -> String {
        if text.count <= 22 { return text }
        return String(text.prefix(20)) + "…"
    }
}
