// Owns the Ask AI feature at runtime: preferences, the global hotkey, the
// floating panel, and the current conversation. AppServices holds one
// instance; AppDelegate calls `start` outside unit tests.

import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class AskAIController {
    struct Notice: Equatable {
        let text: String
        var offersSettings = false
        var offersScreenCaptureSettings = false
    }

    struct ModelOption: Equatable, Identifiable, Sendable {
        let id: String
        let modelType: String?
        let isChatModel: Bool
        let loaded: Bool
        let thinkingDefault: Bool?
        let thinkingForced: Bool?

        init(id: String, modelType: String? = nil, isChatModel: Bool = true, loaded: Bool = false,
             thinkingDefault: Bool? = nil, thinkingForced: Bool? = nil) {
            self.id = id
            self.modelType = modelType
            self.isChatModel = isChatModel
            self.loaded = loaded
            self.thinkingDefault = thinkingDefault
            self.thinkingForced = thinkingForced
        }

        init(_ dto: ModelDTO) {
            self.id = dto.id
            self.modelType = dto.modelType
            self.isChatModel = dto.isChatModel
            self.loaded = dto.loaded
            self.thinkingDefault = dto.thinkingDefault
            self.thinkingForced = dto.thinkingForced
        }
    }

    let store: AskAIStore
    let history: AskAIHistoryStore
    let conversation = AskAIConversation()
    /// Voice mode shares this store and hears about its preference changes.
    let talk: TalkAIController

    var draft = "" {
        didSet {
            guard draft != oldValue else { return }
            suggestionsDismissed = false
            selectedSuggestion = 0
        }
    }
    var selectedSuggestion = 0
    var showsHistory = false {
        didSet {
            if !showsHistory { historyQuery = "" }
        }
    }
    var historyQuery = ""
    private(set) var currentSessionID: UUID?
    private(set) var attachments: [AskAIImage] = []
    private(set) var fileAttachments: [AskAIFile] = []
    private(set) var notice: Notice?
    private(set) var hotKeyError: String?
    private(set) var showsCopied = false
    private(set) var availableModels: [ModelOption] = []
    /// Per-conversation overrides; cleared when a new conversation starts.
    private(set) var sessionModel: String?
    private(set) var sessionAllowThinking: Bool?
    /// Panel size limits for the current screen and position, set by the
    /// panel controller.
    private(set) var panelWidth = CGFloat(AskAIPrefs.defaultPanelWidth)
    private(set) var maxPanelHeight: CGFloat = 600

    @ObservationIgnored let inputFocus = AskAIInputFocus()
    @ObservationIgnored private let hotKey = GlobalHotKey()
    @ObservationIgnored private var panel: AskAIPanelController?
    @ObservationIgnored private weak var services: AppServices?
    @ObservationIgnored private var openSettingsAction: (() -> Void)?
    @ObservationIgnored private var hotKeySuspended = false
    @ObservationIgnored private var copiedToken = 0
    /// Every model on the server by id, including those the picker leaves out.
    @ObservationIgnored private var modelInfo: [String: ModelOption] = [:]
    @ObservationIgnored private var modelInfoSource: AskAIEndpoint?
    @ObservationIgnored private var isSubmitting = false
    @ObservationIgnored private var lastClosedAt = Date.distantPast
    /// The app in front when the panel opened, for the `{app}` placeholder.
    @ObservationIgnored private var sourceApp: String?
    /// The app a file dialog took focus from, until the panel hides.
    @ObservationIgnored private var appBehindDialog: NSRunningApplication?
    /// Pastes whose images are still being checked or encoded.
    @ObservationIgnored private var loadingAttachments = 0
    @ObservationIgnored private var submitAfterAttachments = false
    @ObservationIgnored private var isPresentingExternalUI = false
    @ObservationIgnored private var currentSessionCreatedAt: Date?
    /// The saved session being read; cleared when the conversation changes first.
    @ObservationIgnored private var loadingSessionID: UUID?
    private var suggestionsDismissed = false

    init(store: AskAIStore = AskAIStore(), history: AskAIHistoryStore = AskAIHistoryStore()) {
        self.store = store
        self.history = history
        talk = TalkAIController(store: store)
        talk.willOpen = { [weak self] in self?.panel?.hide(animated: true) }
        talk.openText = { [weak self] in self?.showPanel(animated: true) }
        conversation.onTurnFinished = { [weak self] in self?.saveCurrentConversation() }
    }

    func start(services: AppServices, openSettings: @escaping () -> Void) {
        self.services = services
        self.openSettingsAction = openSettings
        store.onChange = { [weak self] old, new in
            guard let self else { return }
            if old.enabled != new.enabled || old.hotKey != new.hotKey {
                self.applyHotKey()
            }
            if !new.enabled {
                self.hidePanel()
            }
            if old.talk != new.talk {
                self.talk.prefsChanged(old: old.talk, new: new.talk)
            }
        }
        applyHotKey()
        talk.start(services: services, openSettings: openSettings)
    }

    func shutdown() {
        conversation.stop()
        talk.shutdown()
        store.flush()
        hotKey.invalidate()
    }

    /// The recorder releases the hotkey while it listens, so pressing the
    /// current combo reaches the recorder instead of opening the panel.
    func setHotKeySuspended(_ suspended: Bool) {
        hotKeySuspended = suspended
        applyHotKey()
        talk.setHotKeySuspended(suspended)
    }

    private func applyHotKey() {
        guard services != nil, store.prefs.enabled, !hotKeySuspended else {
            hotKey.unregister()
            if !store.prefs.enabled { hotKeyError = nil }
            return
        }
        let combo = store.prefs.hotKey
        let status = hotKey.register(combo) { [weak self] in
            self?.togglePanel()
        }
        hotKeyError = status == noErr ? nil : String(
            localized: "askai.hotkey.error.in_use",
            defaultValue: "\(combo.displayString) is already used by macOS or another app. Choose a different shortcut.",
            comment: "Shown when the Ask AI hotkey cannot be registered; the argument is the shortcut"
        )
    }

    // MARK: - Panel

    var isPanelVisible: Bool { panel?.isVisible == true }

    func togglePanel() {
        // The text hotkey over the voice card switches to the bar.
        if talk.isActive {
            talk.switchToText()
            return
        }
        if isPanelVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    func switchToVoice() {
        talk.open()
    }

    func showPanel(animated: Bool = false) {
        guard store.prefs.enabled else { return }
        // Idle time counts from the last send, answer, or close.
        let lastUse = max(conversation.lastActivity, lastClosedAt)
        if !conversation.isStreaming,
           Date().timeIntervalSince(lastUse) > store.prefs.newConversationAfter {
            resetConversation()
            showsHistory = false
        }
        notice = nil
        // The panel never activates oMLX, so the user's app is still in front.
        sourceApp = NSWorkspace.shared.frontmostApplication?.localizedName
        let panel = self.panel ?? AskAIPanelController(controller: self)
        self.panel = panel
        panel.show(animated: animated)
        inputFocus.focus()
        dropModelTypesIfServerChanged()
        Task { await refreshModelTypes() }
    }

    func hidePanel() {
        let previousApp = appBehindDialog
        panel?.hide()
        guard let previousApp else { return }
        NSApp.yieldActivation(to: previousApp)
        previousApp.activate()
    }

    /// Called by the panel controller on every hide, whatever the cause.
    func panelDidHide() {
        guard !isPresentingExternalUI else { return }
        showsHistory = false
        appBehindDialog = nil
        lastClosedAt = Date()
    }

    func updatePanelLayout(width: CGFloat, maxHeight: CGFloat) {
        panelWidth = width
        maxPanelHeight = maxHeight
    }

    func savePanelPosition(_ topLeft: NSPoint?) {
        store.prefs.panelPosition = topLeft.map { AskAIPanelPosition(x: $0.x, y: $0.y) }
    }

    func savePanelWidth(_ width: CGFloat) {
        store.prefs.panelWidth = width
    }

    func openSettings() {
        appBehindDialog = nil
        hidePanel()
        openSettingsAction?()
    }

    // MARK: - Input

    var visibleSuggestions: [AskAIPreset] {
        guard !suggestionsDismissed else { return [] }
        return Array(AskAIInput.suggestions(for: draft, presets: store.prefs.presets).prefix(6))
    }

    var draftPreset: AskAIPreset? {
        if case .preset(let preset, _) = AskAIInput.parse(draft, presets: store.prefs.presets) {
            return preset
        }
        return nil
    }

    /// Preset command and model the next send would use, for the footer.
    var pendingTarget: (command: String?, model: String)? {
        switch AskAIInput.parse(draft, presets: store.prefs.presets) {
        case .preset(let preset, _):
            return (preset.command, preset.model)
        case .unknownCommand:
            return nil
        case .plain:
            if let profile = conversation.profile {
                return (conversation.command, sessionModel ?? profile.model)
            }
            let model = sessionModel ?? store.prefs.defaultModel
            return model.isEmpty ? nil : (nil, model)
        }
    }

    var isThinkingForced: Bool {
        guard let model = pendingTarget?.model else { return false }
        return modelInfo[model]?.thinkingForced == true
    }

    var effectiveAllowThinking: Bool {
        if isThinkingForced { return true }
        if let preset = draftPreset { return preset.allowThinking }
        if let sessionAllowThinking { return sessionAllowThinking }
        if let profile = conversation.profile {
            return currentBaseProfile(command: conversation.command, fallback: profile).allowThinking
        }
        return store.prefs.defaultAllowThinking
    }

    func selectSessionModel(_ model: String) {
        guard !conversation.isStreaming, draftPreset == nil, !model.isEmpty else { return }
        sessionModel = model
        if !attachments.isEmpty, let info = modelInfo[model] {
            notice = info.modelType == "vlm" ? nil : Self.noImagesNotice(for: model)
        }
    }

    func toggleSessionThinking() {
        guard !conversation.isStreaming, draftPreset == nil, !isThinkingForced else { return }
        sessionAllowThinking = !effectiveAllowThinking
    }

    func setAvailableModels(_ models: [ModelOption]) {
        availableModels = models.filter(\.isChatModel)
        modelInfo = Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func resetConversation() {
        conversation.reset()
        sessionModel = nil
        sessionAllowThinking = nil
        currentSessionID = nil
        currentSessionCreatedAt = nil
        loadingSessionID = nil
    }

    // MARK: - History

    var filteredHistory: [AskAIHistorySummary] {
        let query = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return history.summaries }
        return history.summaries.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.snippet.localizedCaseInsensitiveContains(query)
                || $0.model.localizedCaseInsensitiveContains(query)
                || ($0.command?.localizedCaseInsensitiveContains(query) == true)
        }
    }

    func toggleHistory() {
        showsHistory.toggle()
        if !showsHistory {
            inputFocus.focus()
        }
    }

    func saveCurrentConversation() {
        guard store.prefs.saveHistory, !conversation.turns.isEmpty,
              let profile = conversation.profile else { return }
        let id = currentSessionID ?? UUID()
        let createdAt = currentSessionCreatedAt ?? Date()
        currentSessionID = id
        currentSessionCreatedAt = createdAt
        do {
            try history.save(
                id: id,
                createdAt: createdAt,
                model: profile.model,
                command: conversation.command,
                allowThinking: profile.allowThinking,
                systemPrompt: profile.systemPrompt,
                turns: conversation.turns
            )
        } catch {
            notice = Notice(text: error.localizedDescription)
        }
    }

    func openHistorySession(_ id: UUID) async {
        loadingSessionID = id
        guard id != currentSessionID else {
            showsHistory = false
            inputFocus.focus()
            return
        }
        guard !conversation.isStreaming else { return }
        let loaded: AskAIHistoryStore.LoadedSession
        do {
            loaded = try await history.loadSession(id: id)
        } catch {
            notice = Notice(text: error.localizedDescription)
            return
        }
        guard loadingSessionID == id else { return }
        let session = loaded.session
        let basePreset = session.command.flatMap { cmd in
            store.prefs.presets.first { $0.command == cmd }
        }
        let profile = AskAIProfile(
            model: session.model,
            systemPrompt: session.systemPrompt,
            allowThinking: session.allowThinking,
            autoCopy: basePreset?.autoCopy ?? store.prefs.defaultAutoCopy,
            tools: basePreset?.tools ?? store.prefs.defaultTools
        )
        let turns = session.turns.map { saved in
            AskAIConversation.Turn(
                id: saved.id,
                question: saved.question,
                images: loaded.imagesByTurn[saved.id] ?? [],
                files: loaded.filesByTurn[saved.id] ?? [],
                generatedImages: loaded.generatedImagesByTurn[saved.id] ?? [],
                answer: saved.answer,
                reasoning: saved.reasoning,
                error: saved.error,
                isStreaming: false,
                wasStopped: saved.wasStopped,
                activities: saved.activities ?? [],
                exchanges: saved.exchanges ?? [],
                replyStart: saved.replyStart,
                usage: saved.usage
            )
        }
        conversation.restore(profile: profile, command: session.command, turns: turns)
        sessionModel = session.model
        sessionAllowThinking = session.allowThinking
        currentSessionID = session.id
        currentSessionCreatedAt = session.createdAt
        showsHistory = false
        notice = nil
        inputFocus.focus()
    }

    func deleteHistorySession(_ id: UUID) {
        do {
            try history.delete(id: id)
        } catch {
            notice = Notice(text: error.localizedDescription)
            return
        }
        if currentSessionID == id {
            resetConversation()
        }
    }

    func clearHistory() {
        do {
            try history.clearAll()
        } catch {
            notice = Notice(text: error.localizedDescription)
            return
        }
        resetConversation()
    }

    func handle(_ command: AskAIInputCommand) {
        switch command {
        case .submit: submit()
        case .stop: conversation.stop()
        case .newConversation:
            notice = nil
            conversation.stop()
            resetConversation()
            showsHistory = false
        case .copyLastAnswer: copyLastAnswer()
        case .captureScreenshot: captureScreenshot()
        case .escape: escape()
        case .suggestionUp: moveSuggestion(by: -1)
        case .suggestionDown: moveSuggestion(by: 1)
        case .acceptSuggestion: acceptSuggestion()
        }
    }

    /// What a submit resolved to before any async check.
    struct PendingSend: Equatable {
        let profile: AskAIProfile
        let command: String?
        let text: String
        let startsConversation: Bool
        let explicitEnableThinking: Bool
        var isRetry = false
    }

    func submit() {
        guard !conversation.isStreaming, !isSubmitting else { return }
        if loadingAttachments > 0 {
            // Send once the pasted images are ready.
            submitAfterAttachments = true
            return
        }
        notice = nil
        dropModelTypesIfServerChanged()
        let images = attachments
        let files = fileAttachments
        guard let pending = resolveSend(hasImages: !images.isEmpty || !files.isEmpty) else { return }
        send(pending, images: images, files: files)
    }

    /// Sends the question of a failed answer again with its attachments and
    /// the current model and settings.
    func retryFailedTurn() {
        guard !conversation.isStreaming, !isSubmitting, let turn = conversation.failedTurn else { return }
        notice = nil
        dropModelTypesIfServerChanged()
        guard var pending = resolvePlainSend(turn.question) else { return }
        pending.isRetry = true
        send(pending, images: turn.images, files: turn.files)
    }

    private func send(_ pending: PendingSend, images: [AskAIImage], files: [AskAIFile]) {
        let submittedDraft = draft
        let documentCount = files.count { !$0.isText }
            + (pending.startsConversation ? 0 : conversation.resentDocumentCount)
        guard documentCount <= AskAIFile.maxCount else {
            notice = Self.tooManyDocumentsNotice
            return
        }
        let model = pending.profile.model
        // Screen capture is offered only to models known to read images.
        let needsModelType = pending.profile.tools.enabled && pending.profile.tools.screenCapture
            && modelInfo[model] == nil
        guard !images.isEmpty || needsModelType else {
            start(pending, images: [], files: files, submittedDraft: submittedDraft)
            return
        }
        isSubmitting = true
        Task {
            defer { isSubmitting = false }
            // The server drops image parts for text-only models without an
            // error, so refuse before sending, like the web chat does.
            if !images.isEmpty, let refusal = await imageRefusal(model: model) {
                notice = refusal
                return
            }
            if modelInfo[model] == nil {
                await refreshModelTypes()
            }
            start(pending, images: images, files: files, submittedDraft: submittedDraft)
        }
    }

    func resolveSend(hasImages: Bool) -> PendingSend? {
        switch AskAIInput.parse(draft, presets: store.prefs.presets) {
        case .unknownCommand(let command):
            notice = Self.unknownPresetNotice(command)
            return nil
        case .preset(let preset, let body):
            guard !body.isEmpty || hasImages else {
                notice = Notice(text: String(
                    localized: "askai.notice.empty_body",
                    defaultValue: "Type the text to send after /\(preset.command).",
                    comment: "Shown when a slash command has no text after it"
                ))
                return nil
            }
            guard !preset.model.isEmpty else {
                notice = Self.missingModelNotice
                return nil
            }
            var profile = preset.profile
            let info = modelInfo[profile.model]
            let forced = info?.thinkingForced == true
            if forced { profile.allowThinking = true }
            let explicitThinking = profile.allowThinking && !forced && info?.thinkingDefault == false
            return PendingSend(profile: profile, command: preset.command,
                               text: body, startsConversation: true,
                               explicitEnableThinking: explicitThinking)
        case .plain(let text):
            guard !text.isEmpty || hasImages else { return nil }
            return resolvePlainSend(text)
        }
    }

    private func resolvePlainSend(_ text: String) -> PendingSend? {
        let base = if let profile = conversation.profile {
            currentBaseProfile(command: conversation.command, fallback: profile)
        } else {
            store.prefs.defaultProfile
        }
        let (profile, explicitThinking) = applySessionOverrides(to: base)
        guard !profile.model.isEmpty else {
            notice = Self.noDefaultModelNotice
            return nil
        }
        return PendingSend(profile: profile, command: conversation.command, text: text,
                           startsConversation: conversation.profile == nil,
                           explicitEnableThinking: explicitThinking)
    }

    /// Latest settings for the conversation's preset, or the default profile
    /// for a plain conversation, so a toggle such as Auto Copy changed
    /// mid-conversation applies to the next follow-up.
    private func currentBaseProfile(command: String?, fallback: AskAIProfile) -> AskAIProfile {
        let latest = if let command {
            store.prefs.presets.first { $0.command == command }?.profile
        } else {
            store.prefs.defaultProfile
        }
        guard let latest, !latest.model.isEmpty else { return fallback }
        return latest
    }

    private func applySessionOverrides(to base: AskAIProfile) -> (AskAIProfile, Bool) {
        var profile = base
        if let sessionModel { profile.model = sessionModel }
        let info = modelInfo[profile.model]
        let forced = info?.thinkingForced == true
        if forced {
            profile.allowThinking = true
        } else if let sessionAllowThinking {
            profile.allowThinking = sessionAllowThinking
        }
        let explicitThinking = profile.allowThinking && !forced
            && (sessionAllowThinking == true || info?.thinkingDefault == false)
        return (profile, explicitThinking)
    }

    /// Nil when "another server" is chosen but its address is empty or invalid.
    func currentEndpoint() -> AskAIEndpoint? {
        guard let config = services?.config else { return nil }
        return store.prefs.currentEndpoint(local: config)
    }

    func listModels(on endpoint: AskAIEndpoint) async throws -> [ModelDTO] {
        if endpoint.isRemote { return try await endpoint.remoteModels() }
        guard let client = services?.client else { throw OMLXClientError.invalidURL }
        return try await client.listModels().models
    }

    private func dropModelTypesIfServerChanged() {
        let current = currentEndpoint()
        guard current != modelInfoSource else { return }
        modelInfo = [:]
        availableModels = []
        modelInfoSource = current
    }

    private func start(_ pending: PendingSend, images: [AskAIImage], files: [AskAIFile],
                       submittedDraft: String) {
        guard let endpoint = currentEndpoint(),
              let url = endpoint.httpURL(path: "/v1/chat/completions")
        else {
            if store.prefs.serverMode == .remote { notice = Self.noServerAddressNotice }
            return
        }
        showsHistory = false
        loadingSessionID = nil
        if pending.startsConversation {
            currentSessionID = nil
            currentSessionCreatedAt = nil
            if pending.command != nil {
                sessionModel = nil
                sessionAllowThinking = nil
            }
            conversation.begin(profile: pending.profile, command: pending.command,
                               context: PromptContext(app: sourceApp))
        } else {
            conversation.updateProfile(pending.profile, context: PromptContext(app: sourceApp))
        }
        let tools = AskAITool.tools(for: pending.profile.tools,
                                    vision: modelInfo[pending.profile.model]?.modelType == "vlm")
        let runner = tools.isEmpty ? nil : AskAIToolRunner(endpoint: endpoint,
                                                           imageGenConfig: store.prefs.imageGenConfig)
        if pending.isRetry { conversation.dropFailedTurn() }
        // A reset during the image check leaves nothing to follow up on.
        // Keep the input so the user can send again.
        guard conversation.send(pending.text, images: images, files: files,
                                explicitEnableThinking: pending.explicitEnableThinking,
                                gpuPowerLimitW: store.prefs.requestGPUPowerLimit,
                                tools: tools,
                                using: ChatCompletionClient(url: url, apiKey: endpoint.apiKey),
                                runner: runner)
        else { return }
        if !pending.isRetry, draft == submittedDraft { draft = "" }
        attachments.removeAll { images.contains($0) }
        fileAttachments.removeAll { files.contains($0) }
    }

    /// Nil for a vision model, otherwise the notice that explains why images
    /// cannot go to `model`.
    private func imageRefusal(model: String) async -> Notice? {
        if modelInfo[model] == nil {
            await refreshModelTypes()
        }
        guard let info = modelInfo[model] else {
            return Notice(text: String(
                localized: "askai.notice.model_type_unknown",
                defaultValue: "Couldn't check whether \(model) reads images. Make sure the server is running.",
                comment: "Shown when the model list cannot be loaded to check image support"
            ))
        }
        return info.modelType == "vlm" ? nil : Self.noImagesNotice(for: model)
    }

    private func refreshModelTypes() async {
        dropModelTypesIfServerChanged()
        guard let endpoint = currentEndpoint(),
              let models = try? await listModels(on: endpoint) else { return }
        modelInfoSource = endpoint
        setAvailableModels(models.map(ModelOption.init))
    }

    private static func noImagesNotice(for model: String) -> Notice {
        Notice(text: String(
            localized: "askai.notice.model_no_images",
            defaultValue: "\(model) can't read images. Use a vision (VLM) model for questions with images.",
            comment: "Shown when an image is pasted or sent but the target model is not a vision model"
        ), offersSettings: true)
    }

    private static func unreadableFileNotice(_ filename: String) -> Notice {
        Notice(text: String(
            localized: "askai.notice.file_unreadable",
            defaultValue: "Couldn't read \(filename).",
            comment: "Shown when an attached file cannot be read or decoded"
        ))
    }

    private static func unknownPresetNotice(_ command: String) -> Notice {
        Notice(
            text: String(localized: "askai.notice.unknown_preset",
                         defaultValue: "No preset named /\(command). Add it in Ask AI settings.",
                         comment: "Shown when the typed slash command matches no preset"),
            offersSettings: true
        )
    }

    private static var noServerAddressNotice: Notice {
        Notice(
            text: String(localized: "askai.notice.no_server_address",
                         defaultValue: "Enter the other server's address in Ask AI settings.",
                         comment: "Shown when Ask AI is set to use another server but its address is empty or not valid"),
            offersSettings: true
        )
    }

    private static var noDefaultModelNotice: Notice {
        Notice(
            text: String(localized: "askai.notice.no_default_model",
                         defaultValue: "Choose a default model in Ask AI settings.",
                         comment: "Shown when a plain question is sent with no default model"),
            offersSettings: true
        )
    }

    private static var missingModelNotice: Notice {
        Notice(text: AskAIPresetValidation.missingModel.message, offersSettings: true)
    }

    private static var tooManyImagesNotice: Notice {
        Notice(text: String(
            localized: "askai.notice.too_many_images",
            defaultValue: "You can attach up to \(AskAIImage.maxCount) images.",
            comment: "Shown when more images are pasted than the Ask AI limit"
        ))
    }

    private static var tooManyFilesNotice: Notice {
        Notice(text: String(
            localized: "askai.notice.too_many_files",
            defaultValue: "You can attach up to \(AskAIFile.maxCount) files.",
            comment: "Shown when more files are attached than the Ask AI limit"
        ))
    }

    private static var tooManyDocumentsNotice: Notice {
        Notice(text: String(
            localized: "askai.notice.too_many_documents",
            defaultValue: "A conversation can hold up to \(AskAIFile.maxCount) PDF, Word, or PowerPoint files. Press ⌘N to start a new one.",
            comment: "Shown when a send would put more documents in an Ask AI conversation than the server accepts"
        ))
    }

    private static var screenCapturePermissionNotice: Notice {
        Notice(
            text: String(
                localized: "askai.notice.screen_permission",
                defaultValue: "Allow Screen Recording for oMLX in System Settings to capture screenshots.",
                comment: "Shown when a screenshot is taken without Screen Recording permission"
            ),
            offersScreenCaptureSettings: true
        )
    }

    // MARK: - Attachments

    func pickFiles() {
        guard !conversation.isStreaming, !isPresentingExternalUI else { return }
        Task { await runFilePicker() }
    }

    private func runFilePicker() async {
        guard !conversation.isStreaming else { return }
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = true
        openPanel.allowedContentTypes = AskAIFile.openPanelContentTypes
        openPanel.prompt = String(
            localized: "askai.attach.open_button",
            defaultValue: "Attach",
            comment: "Confirm button in the Ask AI file attachment dialog"
        )
        guard await runFileDialog(openPanel) else { return }
        await attachURLs(openPanel.urls)
    }

    /// Shows an open or save dialog over the panel, then brings the panel
    /// back. Returns whether the user confirmed.
    private func runFileDialog(_ dialog: NSSavePanel) async -> Bool {
        guard !isPresentingExternalUI else { return false }
        isPresentingExternalUI = true
        defer { isPresentingExternalUI = false }

        let wasVisible = isPanelVisible
        dialog.level = .floating
        if let front = NSWorkspace.shared.frontmostApplication, front != .current { appBehindDialog = front }
        NSApp.activate(ignoringOtherApps: true)
        let response = await dialog.begin()
        if wasVisible {
            panel?.show(animated: false)
            inputFocus.focus()
        }
        return response == .OK
    }

    func attachURLs(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        notice = nil
        var imageURLs: [URL] = []
        var otherURLs: [URL] = []
        for url in urls {
            if AskAIFile.isImageURL(url) {
                imageURLs.append(url)
            } else {
                otherURLs.append(url)
            }
        }
        loadingAttachments += 1
        defer { finishAttachmentLoad() }

        for url in otherURLs {
            guard fileAttachments.count < AskAIFile.maxCount else {
                rejectAttachment(Self.tooManyFilesNotice)
                break
            }
            switch await AskAIFile.load(from: url) {
            case .loaded(let file):
                fileAttachments.append(file)
            case let .tooLarge(filename, limitMB):
                rejectAttachment(Notice(text: String(
                    localized: "askai.notice.file_too_large",
                    defaultValue: "\(filename) exceeds the \(limitMB) MB limit.",
                    comment: "Shown when an attached file exceeds the Ask AI size limit"
                )))
            case .unsupported(let filename):
                rejectAttachment(Notice(text: String(
                    localized: "askai.notice.file_unsupported",
                    defaultValue: "\(filename) isn't a supported attachment type.",
                    comment: "Shown when an attached file has an unsupported format"
                )))
            case .unreadable(let filename):
                rejectAttachment(Self.unreadableFileNotice(filename))
            }
        }

        guard !imageURLs.isEmpty else { return }
        guard let model = imageTargetModel() else { return }
        if let refusal = await imageRefusal(model: model) {
            rejectAttachment(refusal)
            return
        }
        for url in imageURLs {
            guard let image = await AskAIImage.make(from: .file(url)) else {
                rejectAttachment(Self.unreadableFileNotice(url.lastPathComponent))
                continue
            }
            guard appendAttachment(image) else { break }
        }
    }

    func captureScreenshot() {
        Task { await runScreenshotCapture() }
    }

    func runScreenshotCapture(
        selectionCapture: () async throws -> AskAIImage? = { try await ScreenCapture.captureSelection() },
        fullScreenCapture: () async throws -> AskAIImage = { try await ScreenCapture.capture() },
        screenAccessGranted: () -> Bool = { ScreenCaptureAccess.isGranted }
    ) async {
        guard !conversation.isStreaming, !isPresentingExternalUI else { return }
        notice = nil
        guard attachments.count < AskAIImage.maxCount else {
            notice = Self.tooManyImagesNotice
            return
        }
        guard let model = imageTargetModel() else { return }
        isPresentingExternalUI = true
        defer { isPresentingExternalUI = false }
        if let refusal = await imageRefusal(model: model) {
            notice = refusal
            return
        }
        guard screenAccessGranted() else {
            notice = Self.screenCapturePermissionNotice
            return
        }
        switch store.prefs.screenshotMode {
        case .selection:
            let wasVisible = isPanelVisible
            if wasVisible { panel?.hide() }
            let captured: Result<AskAIImage?, Error>
            do {
                captured = .success(try await selectionCapture())
            } catch {
                captured = .failure(error)
            }
            if wasVisible {
                panel?.show(animated: false)
                inputFocus.focus()
            }
            switch captured {
            case .success(let image?):
                appendAttachment(image)
            case .success(nil):
                break
            case .failure(let error):
                notice = Notice(text: error.localizedDescription)
            }
        case .fullScreen:
            do {
                appendAttachment(try await fullScreenCapture())
            } catch {
                notice = Notice(text: error.localizedDescription)
            }
        }
    }

    /// Handles a paste or drop carrying images or supported files. Returns false
    /// to let the text view paste normally.
    func attachImages(from pasteboard: NSPasteboard) -> Bool {
        let urls = AskAIFile.fileURLs(on: pasteboard)
        if !urls.images.isEmpty || !urls.files.isEmpty {
            let combined = urls.images + urls.files
            Task { await attachURLs(combined) }
            return true
        }
        let sources = AskAIImage.sources(on: pasteboard)
        guard !sources.isEmpty else { return false }
        notice = nil
        guard let model = imageTargetModel() else { return true }
        loadingAttachments += 1
        Task {
            defer { finishAttachmentLoad() }
            if let refusal = await imageRefusal(model: model) {
                rejectAttachment(refusal)
                return
            }
            for source in sources {
                guard let image = await AskAIImage.make(from: source) else { continue }
                guard appendAttachment(image) else { break }
            }
        }
        return true
    }

    /// Also drops a queued send, which would go out without the attachment.
    private func rejectAttachment(_ reason: Notice) {
        notice = reason
        submitAfterAttachments = false
    }

    @discardableResult
    private func appendAttachment(_ image: AskAIImage) -> Bool {
        guard attachments.count < AskAIImage.maxCount else {
            rejectAttachment(Self.tooManyImagesNotice)
            return false
        }
        attachments.append(image)
        return true
    }

    func removeFileAttachment(_ id: UUID) {
        fileAttachments.removeAll { $0.id == id }
    }

    /// Model the next send would go to. Nil after setting the notice that
    /// says why there is none.
    private func imageTargetModel() -> String? {
        switch AskAIInput.parse(draft, presets: store.prefs.presets) {
        case .unknownCommand(let command):
            notice = Self.unknownPresetNotice(command)
            return nil
        case .preset(let preset, _):
            guard !preset.model.isEmpty else {
                notice = Self.missingModelNotice
                return nil
            }
            return preset.model
        case .plain:
            let model = sessionModel ?? conversation.profile?.model ?? store.prefs.defaultModel
            guard !model.isEmpty else {
                notice = Self.noDefaultModelNotice
                return nil
            }
            return model
        }
    }

    private func finishAttachmentLoad() {
        loadingAttachments -= 1
        guard loadingAttachments == 0, submitAfterAttachments else { return }
        submitAfterAttachments = false
        submit()
    }

    func removeAttachment(_ id: UUID) {
        attachments.removeAll { $0.id == id }
    }

    private func escape() {
        if !visibleSuggestions.isEmpty {
            suggestionsDismissed = true
        } else if showsHistory {
            showsHistory = false
            inputFocus.focus()
        } else if conversation.isStreaming {
            conversation.stop()
        } else {
            hidePanel()
        }
    }

    private func moveSuggestion(by delta: Int) {
        let count = visibleSuggestions.count
        guard count > 0 else { return }
        selectedSuggestion = (selectedSuggestion + delta + count) % count
    }

    func acceptSuggestion(at index: Int? = nil) {
        let list = visibleSuggestions
        guard !list.isEmpty else { return }
        let preset = list[min(index ?? selectedSuggestion, list.count - 1)]
        draft = "/\(preset.command) "
        inputFocus.focus()
    }

    func copyGeneratedImage(_ image: AskAIImage) {
        guard let nsImage = NSImage(data: image.jpegData) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([nsImage])
        flashCopied()
    }

    func openGeneratedImage(_ image: AskAIImage) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("omlx-generated-\(image.id.uuidString).jpg")
        do {
            try image.jpegData.write(to: url, options: [.atomic])
        } catch {
            notice = Notice(text: error.localizedDescription)
            return
        }
        NSWorkspace.shared.open(url)
    }

    func saveGeneratedImage(_ image: AskAIImage) {
        guard !isPresentingExternalUI else { return }
        Task { await runSaveGeneratedImage(image) }
    }

    private func runSaveGeneratedImage(_ image: AskAIImage) async {
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.jpeg]
        savePanel.nameFieldStringValue = "askai-image.jpg"
        guard await runFileDialog(savePanel), let url = savePanel.url else { return }
        do {
            try image.jpegData.write(to: url, options: [.atomic])
        } catch {
            notice = Notice(text: error.localizedDescription)
        }
    }

    private func copyLastAnswer() {
        guard let answer = conversation.lastAnswer?.trimmingCharacters(in: .whitespacesAndNewlines),
              !answer.isEmpty else { return }
        AskAIClipboard.copy(answer)
        flashCopied()
    }

    private func flashCopied() {
        copiedToken += 1
        let token = copiedToken
        showsCopied = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.copiedToken == token else { return }
            self.showsCopied = false
        }
    }
}
