// Content of the Ask AI panel: prompt field, preset suggestions, the
// conversation, and a footer with the target model and key hints.

import MarkdownUI
import SwiftUI

enum AskAIStrings {
    static var copyBlock: String {
        String(localized: "askai.copy.block", defaultValue: "Copy",
               comment: "Tooltip on the copy button of a code block or quote in an Ask AI answer")
    }
    static var copyAnswer: String {
        String(localized: "askai.copy.answer", defaultValue: "Copy answer",
               comment: "Tooltip on the button that copies a whole Ask AI answer")
    }
    static var copied: String {
        String(localized: "askai.copied", defaultValue: "Copied to clipboard",
               comment: "Notice after an Ask AI answer was copied")
    }
    static var openSettings: String {
        String(localized: "askai.open_settings", defaultValue: "Open Settings",
               comment: "Button in the Ask AI panel that opens the Ask AI settings")
    }
}

struct AskAIPanelView: View {
    @Bindable var controller: AskAIController
    let chrome: AskAIPanelChrome

    @Environment(\.omlxTheme) private var theme
    @State private var inputHeight: CGFloat = 22
    @State private var transcriptHeight: CGFloat = 0
    @State private var historyHeight: CGFloat = 120
    /// Panel height minus the transcript or history list: input, attachments,
    /// notices, suggestions, and footer. The scrollable body gets what is left.
    @State private var chromeHeight: CGFloat = 100
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    /// Follows streamed text until the user scrolls up, then again once
    /// they scroll back to the bottom.
    @State private var followsBottom = true
    @FocusState private var searchFocused: Bool

    private var conversation: AskAIConversation { controller.conversation }

    var body: some View {
        let suggestions = controller.visibleSuggestions
        VStack(spacing: 0) {
            inputRow(suggestionsVisible: !suggestions.isEmpty)
            if !controller.attachments.isEmpty || !controller.fileAttachments.isEmpty {
                AttachmentStrip(
                    images: controller.attachments,
                    files: controller.fileAttachments,
                    onRemoveImage: { controller.removeAttachment($0) },
                    onRemoveFile: { controller.removeFileAttachment($0) }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            if !suggestions.isEmpty {
                separator
                SuggestionList(presets: suggestions, selected: controller.selectedSuggestion) { index in
                    controller.acceptSuggestion(at: index)
                }
            }
            if let notice = controller.notice {
                separator
                noticeRow(notice)
            }
            if controller.showsHistory {
                separator
                historySection
            } else if !conversation.isEmpty {
                separator
                transcript
            }
            separator
            footer
        }
        .frame(width: controller.panelWidth)
        .appGlass(.regular, in: RoundedRectangle(cornerRadius: AskAIPanelController.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AskAIPanelController.cornerRadius, style: .continuous)
                .strokeBorder(theme.separator.opacity(0.6), lineWidth: 0.5)
        )
        .overlay(alignment: .leading) {
            AskAIPanelResizeHandle(edge: .leading, chrome: chrome).frame(width: 6)
        }
        .overlay(alignment: .trailing) {
            AskAIPanelResizeHandle(edge: .trailing, chrome: chrome).frame(width: 6)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { total in
            chrome.heightChanged(total)
            let bodyHeight: CGFloat = if controller.showsHistory {
                historyFrameHeight
            } else if !conversation.isEmpty {
                transcriptFrameHeight
            } else {
                0
            }
            let rest = total - bodyHeight
            if abs(rest - chromeHeight) > 0.5 { chromeHeight = rest }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var separator: some View {
        Rectangle().fill(theme.separator).frame(height: 0.5)
    }

    // MARK: Input

    private func inputRow(suggestionsVisible: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "text.bubble")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 24, height: 24)
                .overlay { AskAIPanelDragHandle(chrome: chrome) }
                .padding(.top, -1)
            ZStack(alignment: .topLeading) {
                if controller.draft.isEmpty {
                    Text(String(localized: "askai.input.placeholder",
                                defaultValue: "Ask anything, or type / for a preset",
                                comment: "Placeholder in the Ask AI prompt field"))
                        .font(.system(size: 15))
                        .foregroundStyle(theme.textTertiary)
                        .padding(.top, 2)
                        .allowsHitTesting(false)
                }
                AskAIInputView(
                    text: $controller.draft,
                    height: $inputHeight,
                    suggestionsVisible: suggestionsVisible,
                    sendOnEnter: controller.store.prefs.sendOnEnter,
                    focus: controller.inputFocus,
                    onCommand: controller.handle,
                    onPasteImages: controller.attachImages
                )
                .frame(height: inputHeight)
            }
            if !conversation.isStreaming {
                HStack(spacing: 8) {
                    Button {
                        controller.captureScreenshot()
                    } label: {
                        Image(systemName: "camera.viewfinder")
                            .font(.system(size: 15))
                            .foregroundStyle(theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "askai.screenshot.help",
                                 defaultValue: "Capture Screenshot (⇧⌘S)",
                                 comment: "Tooltip on the Ask AI bar button that captures a screenshot"))

                    Button {
                        controller.pickFiles()
                    } label: {
                        Image(systemName: "paperclip")
                            .font(.system(size: 15))
                            .foregroundStyle(theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "askai.attach.help",
                                 defaultValue: "Attach Files…",
                                 comment: "Tooltip on the Ask AI bar button that opens the file attachment picker"))

                    if controller.store.prefs.talk.enabled {
                        Button {
                            controller.switchToVoice()
                        } label: {
                            Image(systemName: "mic")
                                .font(.system(size: 16))
                                .foregroundStyle(theme.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "askai.voice.help", defaultValue: "Talk Instead",
                                     comment: "Tooltip on the Ask AI bar button that switches to the voice card"))
                    }
                }
                .padding(.top, 2)
            }
            if conversation.isStreaming {
                Button {
                    controller.handle(.stop)
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "askai.stop.help", defaultValue: "Stop (⌘.)",
                             comment: "Tooltip on the stop button while an Ask AI answer streams"))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func noticeRow(_ notice: AskAIController.Notice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(theme.warningText)
            Text(notice.text)
                .font(.omlxText(DesignTokens.FontSize.callout))
                .foregroundStyle(theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if notice.offersSettings {
                Button(AskAIStrings.openSettings) { controller.openSettings() }
                    .buttonStyle(.omlx(.normal, size: .small))
            }
            if notice.offersScreenCaptureSettings {
                Button(String(localized: "askai.screen.guide.open_settings",
                              defaultValue: "Open System Settings",
                              comment: "Button that opens the macOS screen recording privacy settings")) {
                    ScreenCaptureAccess.request()
                    ScreenCaptureAccess.openSystemSettings()
                }
                .buttonStyle(.omlx(.normal, size: .small))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: Transcript

    private var transcriptFrameHeight: CGFloat {
        min(transcriptHeight, max(controller.maxPanelHeight - chromeHeight, 80))
    }

    private var transcript: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(conversation.turns) { turn in
                    TurnView(
                        turn: turn,
                        autoCopied: conversation.autoCopiedTurnID == turn.id,
                        onRetry: turn.id == conversation.failedTurn?.id ? { controller.retryFailedTurn() } : nil,
                        onCopyImage: { controller.copyGeneratedImage($0) },
                        onSaveImage: { controller.saveGeneratedImage($0) },
                        onOpenImage: { controller.openGeneratedImage($0) }
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { transcriptHeight = $0 }
        }
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, new in
            // Content or viewport size changed: growth, not a user scroll.
            if new.contentSize != old.contentSize || new.containerSize != old.containerSize {
                if followsBottom { scrollPosition.scrollTo(edge: .bottom) }
                return
            }
            if new.visibleRect.maxY >= new.contentSize.height - 24 {
                followsBottom = true
            } else if new.contentOffset.y < old.contentOffset.y - 0.5 {
                followsBottom = false
            }
        }
        .onChange(of: conversation.turns.count) {
            followsBottom = true
            scrollPosition.scrollTo(edge: .bottom)
        }
        .frame(height: transcriptFrameHeight)
        // Keeps the scroller clear of the edge resize strips.
        .padding(.horizontal, 6)
    }

    // MARK: History

    private var historyFrameHeight: CGFloat {
        min(max(historyHeight, 96), max(controller.maxPanelHeight - chromeHeight, 120))
    }

    private var historySection: some View {
        let items = controller.filteredHistory
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                    TextField(
                        String(localized: "askai.history.search",
                               defaultValue: "Search history…",
                               comment: "Placeholder in the Ask AI history search field"),
                        text: $controller.historyQuery
                    )
                    .textFieldStyle(.plain)
                    .font(.omlxText(DesignTokens.FontSize.callout))
                    .focused($searchFocused)
                    .onAppear { searchFocused = true }
                    if !controller.historyQuery.isEmpty {
                        Button {
                            controller.historyQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(theme.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(theme.separator.opacity(0.25))
                )

                Button {
                    controller.handle(.newConversation)
                    controller.inputFocus.focus()
                } label: {
                    Label(
                        String(localized: "askai.history.new",
                               defaultValue: "New",
                               comment: "Button in Ask AI history to start a new conversation"),
                        systemImage: "square.and.pencil"
                    )
                    .font(.omlxText(DesignTokens.FontSize.subheadline))
                }
                .buttonStyle(.omlx(.normal, size: .small))
                .keyboardShortcut("n")

                if !controller.history.summaries.isEmpty {
                    ClearHistoryButton(onClear: { controller.clearHistory() })
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            separator

            ScrollView {
                if items.isEmpty {
                    Text(controller.history.summaries.isEmpty
                         ? String(localized: "askai.history.empty",
                                  defaultValue: "No saved conversations yet.",
                                  comment: "Empty state in the Ask AI history list")
                         : String(localized: "askai.history.no_matches",
                                  defaultValue: "No matching conversations.",
                                  comment: "Empty state when the Ask AI history search matches nothing"))
                        .font(.omlxText(DesignTokens.FontSize.callout))
                        .foregroundStyle(theme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 24)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height + 44 } action: { historyHeight = $0 }
                } else {
                    LazyVStack(spacing: 2) {
                        ForEach(items) { summary in
                            HistoryRow(
                                summary: summary,
                                isActive: summary.id == controller.currentSessionID,
                                onSelect: {
                                    Task { await controller.openHistorySession(summary.id) }
                                },
                                onDelete: {
                                    controller.deleteHistorySession(summary.id)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height + 44 } action: { historyHeight = $0 }
                }
            }
            .padding(.horizontal, 6)
        }
        .frame(height: historyFrameHeight)
    }

    // MARK: Footer

    private var footer: some View {
        let target = controller.pendingTarget
        return HStack(spacing: 10) {
            if target != nil || !controller.availableModels.isEmpty {
                HStack(spacing: 6) {
                    if let command = target?.command {
                        Text("/\(command)")
                            .font(.omlxMono(DesignTokens.FontSize.subheadline, weight: .medium))
                            .foregroundStyle(theme.accent)
                    }
                    modelPicker(selectedModel: target?.model)
                    if target != nil {
                        thinkingButton
                    }
                }
            }
            Spacer(minLength: 8)
            if controller.showsCopied {
                Label(AskAIStrings.copied, systemImage: "checkmark")
                    .foregroundStyle(theme.successText)
            }
            Text(hintText)
                .foregroundStyle(theme.textTertiary)
                .lineLimit(1)
            Button {
                controller.toggleHistory()
            } label: {
                Image(systemName: "clock.arrow.circlepath")
            }
            .buttonStyle(.plain)
            .keyboardShortcut("y")
            .foregroundStyle(controller.showsHistory ? theme.accent : theme.textTertiary)
            .help(String(localized: "askai.history.help",
                         defaultValue: "History (⌘Y)",
                         comment: "Tooltip on the Ask AI footer button that toggles saved conversation history"))
            Button {
                controller.openSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.textTertiary)
            .help(AskAIStrings.openSettings)
        }
        .font(.omlxText(DesignTokens.FontSize.subheadline))
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private func modelPicker(selectedModel: String?) -> some View {
        let labelText = selectedModel ?? String(
            localized: "askai.model.select_placeholder",
            defaultValue: "Select model…",
            comment: "Placeholder option at the top of the Ask AI model picker"
        )
        let canPick = !controller.availableModels.isEmpty && controller.draftPreset == nil
        if canPick {
            Menu {
                ForEach(controller.availableModels) { model in
                    Toggle(isOn: Binding(
                        get: { model.id == selectedModel },
                        set: { _ in
                            controller.selectSessionModel(model.id)
                            controller.inputFocus.focus()
                        }
                    )) {
                        Text(model.loaded ? "\(model.id) ●" : model.id)
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(labelText)
                        .foregroundStyle(selectedModel == nil ? theme.textTertiary : theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(theme.textTertiary)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(conversation.isStreaming)
            .help(String(localized: "askai.model_picker.help",
                         defaultValue: "Switch model for this conversation",
                         comment: "Tooltip on the inline model picker in the Ask AI footer"))
        } else if let selectedModel {
            Text(selectedModel)
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var thinkingButton: some View {
        let on = controller.effectiveAllowThinking
        let forced = controller.isThinkingForced
        let disabled = conversation.isStreaming || forced || controller.draftPreset != nil
        return Button {
            controller.toggleSessionThinking()
            controller.inputFocus.focus()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "brain")
                    .font(.system(size: 11, weight: .medium))
                if forced {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(on ? theme.accent : theme.textTertiary)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(on ? theme.accentSoft : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(thinkingHelpText(on: on, forced: forced))
    }

    private func thinkingHelpText(on: Bool, forced: Bool) -> String {
        if forced {
            return String(localized: "askai.thinking.toggle.forced",
                          defaultValue: "Thinking is always enabled for this model",
                          comment: "Tooltip on the locked thinking toggle when the model forces thinking")
        }
        return on
            ? String(localized: "askai.thinking.toggle.on",
                     defaultValue: "Thinking on for this conversation. Click to turn off.",
                     comment: "Tooltip on the inline thinking toggle when enabled")
            : String(localized: "askai.thinking.toggle.off",
                     defaultValue: "Thinking off for this conversation. Click to turn on.",
                     comment: "Tooltip on the inline thinking toggle when disabled")
    }

    private var hintText: String {
        if conversation.isStreaming {
            return String(localized: "askai.hint.streaming", defaultValue: "Esc Stop",
                          comment: "Key hint in the Ask AI footer while an answer streams")
        }
        if controller.store.prefs.sendOnEnter {
            if conversation.isEmpty {
                return String(localized: "askai.hint.idle.enter",
                              defaultValue: "↩ Send   ⇧↩ Newline   Esc Close",
                              comment: "Key hints in the Ask AI footer before the first question when Enter sends")
            }
            return String(localized: "askai.hint.conversation.enter",
                          defaultValue: "↩ Follow up   ⇧↩ Newline   ⌘N New   ⇧⌘C Copy",
                          comment: "Key hints in the Ask AI footer after an answer when Enter sends")
        }
        if conversation.isEmpty {
            return String(localized: "askai.hint.idle", defaultValue: "⌘↩ Send   Esc Close",
                          comment: "Key hints in the Ask AI footer before the first question")
        }
        return String(localized: "askai.hint.conversation",
                      defaultValue: "⌘↩ Follow up   ⌘N New   ⇧⌘C Copy",
                      comment: "Key hints in the Ask AI footer after an answer")
    }
}

// MARK: - Attachments

private struct AttachmentStrip: View {
    let images: [AskAIImage]
    let files: [AskAIFile]
    let onRemoveImage: (UUID) -> Void
    let onRemoveFile: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !images.isEmpty {
                HStack(spacing: 8) {
                    ForEach(images) { image in
                        ImageThumbnail(image: image, size: 56)
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    onRemoveImage(image.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 14))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color.black.opacity(0.6))
                                }
                                .buttonStyle(.plain)
                                .padding(3)
                                .help(String(localized: "askai.attachment.remove",
                                             defaultValue: "Remove image",
                                             comment: "Tooltip on the button that removes a pasted image"))
                            }
                    }
                    Spacer(minLength: 0)
                }
            }
            if !files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(files) { file in
                            FileChip(file: file, onRemove: { onRemoveFile(file.id) })
                        }
                    }
                }
            }
        }
    }
}

private struct FileChip: View {
    let file: AskAIFile
    var onRemove: (() -> Void)? = nil

    @Environment(\.omlxTheme) private var theme

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: file.symbolName)
                .font(.system(size: 11))
                .foregroundStyle(theme.textSecondary)
            Text(file.filename)
                .font(.omlxText(DesignTokens.FontSize.subheadline))
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180, alignment: .leading)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "askai.attachment.remove_file",
                             defaultValue: "Remove file",
                             comment: "Tooltip on the button that removes an attached file"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.separator.opacity(0.25))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.separator, lineWidth: 0.5)
        )
    }
}

private struct ImageThumbnail: View {
    let image: AskAIImage
    let size: CGFloat

    @Environment(\.omlxTheme) private var theme

    var body: some View {
        Image(decorative: image.thumbnail, scale: 1)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(theme.separator, lineWidth: 0.5)
            )
    }
}

// MARK: - Suggestions

private struct SuggestionList: View {
    let presets: [AskAIPreset]
    let selected: Int
    let onPick: (Int) -> Void

    @Environment(\.omlxTheme) private var theme

    var body: some View {
        VStack(spacing: 2) {
            ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                HStack(spacing: 10) {
                    Text("/\(preset.command)")
                        .font(.omlxMono(DesignTokens.FontSize.body, weight: .medium))
                        .foregroundStyle(theme.text)
                    Text(preset.model)
                        .font(.omlxText(DesignTokens.FontSize.callout))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(preset.promptPreview)
                        .font(.omlxText(DesignTokens.FontSize.callout))
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(index == selected ? theme.accentSoft : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { onPick(index) }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }
}

// MARK: - Turn

private struct TurnView: View {
    let turn: AskAIConversation.Turn
    let autoCopied: Bool
    let onRetry: (() -> Void)?
    let onCopyImage: (AskAIImage) -> Void
    let onSaveImage: (AskAIImage) -> Void
    let onOpenImage: (AskAIImage) -> Void

    @Environment(\.omlxTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !turn.images.isEmpty {
                HStack(spacing: 6) {
                    ForEach(turn.images) { image in
                        ImageThumbnail(image: image, size: 40)
                    }
                }
            }
            if !turn.files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(turn.files) { file in
                            FileChip(file: file)
                        }
                    }
                }
            }
            if !turn.question.isEmpty {
                Text(turn.question)
                    .font(.omlxText(DesignTokens.FontSize.body))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }

            if !turn.activities.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(turn.activities.enumerated()), id: \.offset) { _, activity in
                        ToolActivityRow(activity: activity)
                    }
                }
            }

            if !turn.reasoning.isEmpty {
                ThinkingView(text: turn.reasoning,
                             isThinking: turn.isStreaming && turn.answer.isEmpty && !toolRunning)
            }

            ForEach(turn.generatedImages) { image in
                GeneratedImageCard(
                    image: image,
                    onCopy: { onCopyImage(image) },
                    onSave: { onSaveImage(image) },
                    onOpen: { onOpenImage(image) }
                )
            }

            if !turn.answer.isEmpty {
                Markdown(turn.answer)
                    .markdownTheme(.askAI)
                    .textSelection(.enabled)
            } else if turn.isStreaming && turn.reasoning.isEmpty && !toolRunning {
                ProgressView()
                    .controlSize(.small)
            }

            if let error = turn.error {
                // Some server errors append the full model list.
                HStack(spacing: 8) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.omlxText(DesignTokens.FontSize.callout))
                        .foregroundStyle(theme.redDot)
                        .lineLimit(3)
                        .help(error)
                    if let onRetry {
                        Spacer(minLength: 0)
                        Button(String(localized: "askai.turn.retry", defaultValue: "Retry",
                                      comment: "Button next to a failed Ask AI answer that sends the question again"),
                               action: onRetry)
                            .buttonStyle(.omlx(.normal, size: .small))
                    }
                }
            }

            if !turn.isStreaming && !turn.reply.isEmpty {
                HStack(spacing: 8) {
                    if turn.wasStopped {
                        Text(String(localized: "askai.turn.stopped", defaultValue: "Stopped",
                                    comment: "Marker under an Ask AI answer that was stopped early"))
                            .foregroundStyle(theme.textTertiary)
                    }
                    if autoCopied {
                        Label(AskAIStrings.copied, systemImage: "checkmark")
                            .foregroundStyle(theme.successText)
                    }
                    Spacer(minLength: 0)
                    if let summary = AskAIUsageFormat.summary(turn.usage) {
                        Text(summary)
                            .foregroundStyle(theme.textTertiary)
                            .monospacedDigit()
                            .help(AskAIUsageFormat.detail(turn.usage) ?? summary)
                    }
                    CopyIconButton(
                        value: turn.reply.trimmingCharacters(in: .whitespacesAndNewlines),
                        helpText: AskAIStrings.copyAnswer
                    )
                }
                .font(.omlxText(DesignTokens.FontSize.subheadline))
            }
        }
    }
}

private extension TurnView {
    var toolRunning: Bool { turn.activities.contains(where: \.isRunning) }
}

enum AskAIUsageFormat {
    static func summary(_ usage: ChatStreamUsage?) -> String? {
        guard let usage else { return nil }
        var parts: [String] = []
        if let tps = usage.generationTokensPerSecond, tps > 0 {
            let speed = String(format: "%.1f", tps)
            parts.append(String(localized: "askai.usage.speed",
                                defaultValue: "\(speed) tok/s",
                                comment: "Generation speed shown under an Ask AI answer"))
        }
        if let tokens = usage.completionTokens, tokens > 0 {
            parts.append(String(localized: "askai.usage.tokens",
                                defaultValue: "\(tokens) tokens",
                                comment: "Generated token count shown under an Ask AI answer"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func detail(_ usage: ChatStreamUsage?) -> String? {
        guard let usage else { return nil }
        var parts: [String] = []
        if let prompt = usage.promptTokens, prompt > 0 {
            parts.append(String(localized: "askai.usage.prompt_tokens",
                                defaultValue: "Prompt: \(prompt) tokens",
                                comment: "Prompt token count in the Ask AI speed tooltip"))
        }
        if let ptps = usage.promptTokensPerSecond, ptps > 0 {
            let speed = String(format: "%.1f", ptps)
            parts.append(String(localized: "askai.usage.prefill_speed",
                                defaultValue: "Prefill: \(speed) tok/s",
                                comment: "Prefill speed in the Ask AI speed tooltip"))
        }
        if let ttft = usage.timeToFirstVisibleToken, ttft > 0 {
            let seconds = String(format: "%.2f", ttft)
            parts.append(String(localized: "askai.usage.ttft",
                                defaultValue: "TTFT: \(seconds)s",
                                comment: "Time to first visible token in the Ask AI speed tooltip"))
        }
        if let total = usage.totalTime, total > 0 {
            let seconds = String(format: "%.2f", total)
            parts.append(String(localized: "askai.usage.total_time",
                                defaultValue: "Total: \(seconds)s",
                                comment: "Total generation time in the Ask AI speed tooltip"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private struct ToolActivityRow: View {
    let activity: AskAIToolActivity

    @Environment(\.omlxTheme) private var theme

    var body: some View {
        HStack(spacing: 6) {
            if activity.isRunning {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: activity.failed ? "exclamationmark.triangle" : icon)
                    .foregroundStyle(activity.failed ? theme.redDot : theme.textTertiary)
            }
            Text(activity.text)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.omlxText(DesignTokens.FontSize.callout))
        .foregroundStyle(theme.textSecondary)
        .help(activity.detail)
    }

    private var icon: String {
        switch activity.kind {
        case .search: "magnifyingglass"
        case .read: "link"
        case .screen: "camera.viewfinder"
        case .image: "wand.and.stars"
        }
    }
}

private struct GeneratedImageCard: View {
    let image: AskAIImage
    let onCopy: () -> Void
    let onSave: () -> Void
    let onOpen: () -> Void

    @State private var nsImage: NSImage?
    @State private var isHovered = false
    @Environment(\.omlxTheme) private var theme

    var body: some View {
        Group {
            if let nsImage {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(decorative: image.thumbnail, scale: 1)
                    .resizable()
                    .scaledToFit()
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.separator, lineWidth: 0.5)
        )
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 4) {
                actionButton(
                    systemName: "doc.on.doc",
                    help: String(localized: "askai.image_gen.copy",
                                 defaultValue: "Copy image",
                                 comment: "Tooltip on the button that copies a generated image"),
                    action: onCopy
                )
                actionButton(
                    systemName: "square.and.arrow.down",
                    help: String(localized: "askai.image_gen.save",
                                 defaultValue: "Save image…",
                                 comment: "Tooltip on the button that saves a generated image to disk"),
                    action: onSave
                )
                actionButton(
                    systemName: "arrow.up.left.and.arrow.down.right",
                    help: String(localized: "askai.image_gen.open",
                                 defaultValue: "Open image",
                                 comment: "Tooltip on the button that opens a generated image in the default app"),
                    action: onOpen
                )
            }
            .padding(6)
            .opacity(isHovered ? 1 : 0.7)
        }
        .onHover { isHovered = $0 }
        .onTapGesture(perform: onOpen)
        .frame(maxWidth: .infinity, maxHeight: 340, alignment: .leading)
        .task(id: image.id) {
            nsImage = NSImage(data: image.jpegData)
        }
    }

    private func actionButton(systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.black.opacity(0.6)))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct ThinkingView: View {
    let text: String
    let isThinking: Bool

    @State private var expanded = false
    @Environment(\.omlxTheme) private var theme

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(text)
                .font(.omlxText(DesignTokens.FontSize.callout))
                .foregroundStyle(theme.textSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        } label: {
            HStack(spacing: 6) {
                Text(isThinking
                     ? String(localized: "askai.thinking.active", defaultValue: "Thinking…",
                              comment: "Label while the model is still reasoning")
                     : String(localized: "askai.thinking.done", defaultValue: "Thought process",
                              comment: "Label of the collapsed reasoning section after the answer"))
                if isThinking {
                    ProgressView().controlSize(.mini)
                }
            }
            .font(.omlxText(DesignTokens.FontSize.callout, weight: .medium))
            .foregroundStyle(theme.textSecondary)
        }
    }
}

/// Confirms inline, because a dialog would take key focus and hide the panel.
private struct ClearHistoryButton: View {
    let onClear: () -> Void

    @State private var isConfirming = false
    @Environment(\.omlxTheme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            if isConfirming {
                Button(String(localized: "askai.history.clear.confirm", defaultValue: "Delete All",
                              comment: "Button that confirms deleting all saved Ask AI conversations"),
                       action: onClear)
                    .foregroundStyle(theme.redDot)
                Button(String(localized: "askai.history.clear.cancel", defaultValue: "Cancel",
                              comment: "Button that keeps the saved Ask AI conversations")) {
                    isConfirming = false
                }
                .foregroundStyle(theme.textTertiary)
            } else {
                Button(String(localized: "askai.history.clear", defaultValue: "Clear",
                              comment: "Button in Ask AI history to delete all saved conversations")) {
                    isConfirming = true
                }
                .foregroundStyle(theme.textTertiary)
            }
        }
        .buttonStyle(.plain)
        .font(.omlxText(DesignTokens.FontSize.subheadline))
    }
}

private struct HistoryRow: View {
    let summary: AskAIHistorySummary
    let isActive: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false
    @Environment(\.omlxTheme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(summary.title)
                        .font(.omlxText(DesignTokens.FontSize.body, weight: .medium))
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(summary.updatedAt, format: .relative(presentation: .named))
                        .font(.omlxText(DesignTokens.FontSize.subheadline))
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    if let command = summary.command {
                        Text("/\(command)")
                            .font(.omlxMono(DesignTokens.FontSize.subheadline, weight: .medium))
                            .foregroundStyle(theme.accent)
                    }
                    Text(summary.model)
                        .font(.omlxText(DesignTokens.FontSize.subheadline))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !summary.snippet.isEmpty, summary.snippet != summary.title {
                        Text("·")
                            .foregroundStyle(theme.textTertiary)
                        Text(summary.snippet)
                            .font(.omlxText(DesignTokens.FontSize.subheadline))
                            .foregroundStyle(theme.textTertiary)
                            .lineLimit(1)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isHovered ? 1 : 0.45)
            .help(String(localized: "askai.history.delete",
                         defaultValue: "Delete conversation",
                         comment: "Tooltip on the delete button of a saved Ask AI conversation"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isActive ? theme.accentSoft : (isHovered ? theme.separator.opacity(0.25) : .clear))
        )
        .onHover { isHovered = $0 }
    }
}
