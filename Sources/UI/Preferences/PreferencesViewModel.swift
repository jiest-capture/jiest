import AppKit
import Carbon.HIToolbox
import Combine
import Foundation
import SwiftUI

// MARK: - Hotkey Conflict Guide & Banner Models

/// Presentation context for the step-by-step hotkey conflict & unbind tutorial sheet.
struct HotkeyConflictGuideContext: Identifiable, Equatable {
    let id: String
    let targetAction: HotkeyAction
    let conflict: HotkeyConflict
    let manualFallbackReason: String?
    let overrideTutorialSteps: [String]?
    let overrideSettingsURL: URL?

    var effectiveTutorialSteps: [String] {
        if let overrideTutorialSteps, !overrideTutorialSteps.isEmpty {
            return overrideTutorialSteps
        }
        return conflict.tutorialSteps
    }

    var effectiveSettingsURL: URL? {
        overrideSettingsURL ?? conflict.systemSettingsURL
    }
}

/// Top status banner displayed in the Hotkeys tab after unbinding, replacing, restoring, or rechecking shortcuts.
struct HotkeyUnbindBanner: Equatable {
    let message: String
    let isError: Bool
    let restorableSymbolicHotKeyID: Int?
    let restorableShortcutName: String?
}

/// Quick shortcut preset item for the system-intercepted combo picker popover.
struct ShortcutPresetOption: Identifiable, Equatable {
    let id: String
    let label: String
    let subtitle: String
    let combo: KeyCombo
}

/// Single selectable key entry for the manual modifier + key combo builder.
struct ShortcutKeyOption: Identifiable, Hashable {
    let keyCode: UInt32
    let label: String
    var id: UInt32 { keyCode }
}

/// 6-group sidebar navigation model for Preferences.
enum PreferencesSidebarGroup: String, CaseIterable, Identifiable, Hashable {
    case general
    case captureAndRecording
    case saveAndNaming
    case cloudUpload
    case hotkeys
    case automationAndAdvanced

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .general: return L10n.tr("preferences.sidebar.general")
        case .captureAndRecording: return L10n.tr("preferences.sidebar.capture_recording")
        case .saveAndNaming: return L10n.tr("preferences.sidebar.save_naming")
        case .cloudUpload: return L10n.tr("preferences.sidebar.cloud_upload")
        case .hotkeys: return L10n.tr("preferences.sidebar.hotkeys")
        case .automationAndAdvanced: return L10n.tr("preferences.sidebar.automation_advanced")
        }
    }

    var systemImageName: String {
        switch self {
        case .general: return "gearshape"
        case .captureAndRecording: return "camera.viewfinder"
        case .saveAndNaming: return "square.and.arrow.down"
        case .cloudUpload: return "icloud.and.arrow.up"
        case .hotkeys: return "keyboard"
        case .automationAndAdvanced: return "slider.horizontal.3"
        }
    }

    var parentTab: PreferencesTab {
        switch self {
        case .general, .captureAndRecording: return .general
        case .saveAndNaming, .cloudUpload: return .saveAndExport
        case .hotkeys: return .hotkeys
        case .automationAndAdvanced: return .advanced
        }
    }

    static func from(tab: PreferencesTab) -> PreferencesSidebarGroup {
        switch tab {
        case .general, .editor: return .general
        case .capture, .recording: return .captureAndRecording
        case .saveAndExport: return .saveAndNaming
        case .hotkeys: return .hotkeys
        case .privacy, .advanced: return .automationAndAdvanced
        }
    }
}

// MARK: - Preferences ViewModel

@MainActor
final class PreferencesViewModel: ObservableObject {
    @Published var selectedTab: PreferencesTab {
        didSet {
            if oldValue == .privacy && selectedTab != .privacy {
                lockPrivacyVault()
            }
            if !isApplyingSearchFocus {
                focusedPreferenceID = nil
                focusedSectionID = nil
            }
            guard !isSyncingNavigation else { return }
            isSyncingNavigation = true
            let mapped = PreferencesSidebarGroup.from(tab: selectedTab)
            if selectedGroup != mapped {
                selectedGroup = mapped
            }
            if selectedGroup != .hotkeys {
                endRecordingHotkey()
            }
            isSyncingNavigation = false
        }
    }
    @Published var selectedGroup: PreferencesSidebarGroup {
        didSet {
            guard !isSyncingNavigation else { return }
            isSyncingNavigation = true
            let mapped = selectedGroup.parentTab
            if selectedTab != mapped {
                selectedTab = mapped
            }
            if selectedGroup != .hotkeys {
                endRecordingHotkey()
            }
            isSyncingNavigation = false
        }
    }
    @Published var focusedPreferenceID: String? = nil
    @Published var focusedSectionID: String? = nil
    @Published var preferenceFocusGeneration: Int = 0
    @Published var preferences: AppPreferences
    @Published var appearanceMode: BSAppearanceMode

    // Save & Export — Keychain secret + S3 Test Connection state
    @Published var s3SecretAccessKey: String = ""
    @Published var githubToken: String = ""
    @Published var isTestingS3: Bool = false
    @Published var s3StatusMessage: String?
    @Published var s3StatusIsError: Bool = false

    // Sidebar search filter, Launch-at-Login error & OCR index rebuild
    @Published var searchQuery: String = ""
    @Published var launchAtLoginError: String?
    @Published var isRebuildingOCRIndex: Bool = false
    @Published var ocrRebuildProgressText: String?
    @Published var libraryIndexStats: LibraryIndexStats = LibraryIndexStats()
    @Published var automationRules: [CaptureAutomationRule] = []
    @Published var editingAutomationRule: CaptureAutomationRule? = nil
    @Published var editingCustomRedactionRule: CustomRedactionRule?
    @Published var privacyVaultEditorState: RedactionVaultEditorState = .empty
    @Published var privacyVaultRuntimeState: RedactionVaultRuntimeState = .empty
    @Published var isPrivacyVaultBusy: Bool = false
    @Published var privacyVaultErrorMessage: String? = nil
    @Published var ruleEditorErrorMessage: String? = nil
    @Published var isConfirmingVaultReset: Bool = false

    // Hotkeys — Live conflict diagnostics, one-click unbind & tutorial sheet state
    @Published var registrationStatuses: [HotkeyAction: HotkeyRegistrationStatus] = [:]
    @Published var rowConflicts: [HotkeyAction: [HotkeyConflict]] = [:]
    @Published var pendingConflicts: [HotkeyAction: HotkeyConflict] = [:]
    @Published var macOSScreenshotPresets: [MacOSScreenshotPresetStatus] = []
    @Published var activeConflictGuide: HotkeyConflictGuideContext?
    @Published var unbindBanner: HotkeyUnbindBanner?
    @Published var isPerformingUnbind: Bool = false
    @Published var activeRecordingAction: HotkeyAction? = nil
    private var isSyncingNavigation: Bool = false
    private var isApplyingSearchFocus: Bool = false

    /// Prevents opening macOS System Settings during unit tests unless explicitly enabled for mock testing.
    var suppressSystemURLOpenInTests: Bool = UIRuntimeEnvironment.isUnitTestHost

    // Inline confirmation for Reset All Preferences (non-blocking & test-safe)
    @Published var isConfirmingReset: Bool = false

    private let supportedOCRLanguageCodes: [String]
    let filenameEngine = FilenameTemplateEngine()

    var supportedOCRLanguages: [(code: String, label: String)] {
        let activeLocale = LocalizationManager.shared.locale
        var list: [(code: String, label: String)] = [
            (code: "auto", label: L10n.tr("preferences.general.ocr_language_auto"))
        ]
        for code in supportedOCRLanguageCodes {
            let display = activeLocale.localizedString(forIdentifier: code) ?? code
            list.append((code: code, label: "\(display) (\(code))"))
        }
        return list
    }

    static var templateTokens: [(token: String, label: String)] {
        [
            ("%Y", L10n.tr("preferences.save.token.year")),
            ("%m", L10n.tr("preferences.save.token.month")),
            ("%d", L10n.tr("preferences.save.token.day")),
            ("%H", L10n.tr("preferences.save.token.hour")),
            ("%M", L10n.tr("preferences.save.token.min")),
            ("%S", L10n.tr("preferences.save.token.sec")),
            ("%Q", L10n.tr("preferences.save.token.quarter")),
            ("%n", L10n.tr("preferences.save.token.app")),
            ("%t", L10n.tr("preferences.save.token.unix")),
            ("%w", L10n.tr("preferences.save.token.width")),
            ("%h", L10n.tr("preferences.save.token.height"))
        ]
    }

    static var deeplinkExamples: [(title: String, url: String)] {
        [
            (L10n.tr("preferences.advanced.deeplink.area"), "jiest://grab/area"),
            (L10n.tr("preferences.advanced.deeplink.fullscreen_save_pin"), "jiest://grab/fullscreen?then=save,pin"),
            (L10n.tr("preferences.advanced.deeplink.delayed_5s"), "jiest://grab/delayed=5"),
            (L10n.tr("preferences.advanced.deeplink.scrolling_up"), "jiest://grab/scrolling/reverse"),
            (L10n.tr("preferences.advanced.deeplink.instant_ocr"), "jiest://ocr"),
            (L10n.tr("preferences.advanced.deeplink.load_clipboard"), "jiest://load/clipboard"),
            (L10n.tr("preferences.advanced.deeplink.uploads"), "jiest://uploads")
        ]
    }

    let preferencesStore: PreferencesStore
    let tools: ToolsModuleServices
    let system: SystemModuleServices
    weak var coordinator: (any AppCoordinating)?

    private var cancellables: Set<AnyCancellable> = []

    init(
        initialTab: PreferencesTab = .general,
        preferencesStore: PreferencesStore,
        tools: ToolsModuleServices,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?
    ) {
        self.selectedTab = initialTab
        self.selectedGroup = PreferencesSidebarGroup.from(tab: initialTab)
        self.preferencesStore = preferencesStore
        self.tools = tools
        self.system = system
        self.coordinator = coordinator
        self.preferences = preferencesStore.preferences
        self.appearanceMode = BSAppearanceMode.loadCurrent()
        self.automationRules = system.automationRuleEngine.rules
        self.privacyVaultEditorState = system.redactionRulesVault.editorState
        self.privacyVaultRuntimeState = system.redactionRulesVault.runtimeState
        self.isPrivacyVaultBusy = system.redactionRulesVault.isBusy

        let rawCodes = tools.ocr.supportedLanguages()
        self.supportedOCRLanguageCodes = rawCodes.isEmpty
            ? ["en-US", "zh-Hans", "zh-Hant", "ja-JP", "ko-KR", "fr-FR", "de-DE", "es-ES"]
            : rawCodes

        system.redactionRulesVault.$editorState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                self?.privacyVaultEditorState = state
            }
            .store(in: &cancellables)

        system.redactionRulesVault.$runtimeState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                self?.privacyVaultRuntimeState = state
            }
            .store(in: &cancellables)

        system.redactionRulesVault.$isBusy
            .receive(on: RunLoop.main)
            .sink { [weak self] busy in
                self?.isPrivacyVaultBusy = busy
            }
            .store(in: &cancellables)

        preferencesStore.$preferences
            .receive(on: RunLoop.main)
            .sink { [weak self] updated in
                guard let self, self.preferences != updated else { return }
                self.preferences = updated
                self.refreshHotkeyDiagnostics()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .jiestLanguageDidChange)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.refreshHotkeyDiagnostics()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.refreshHotkeyDiagnostics()
                    }
                }
            }
            .store(in: &cancellables)

        refreshHotkeyDiagnostics()
    }

    func mutate(_ block: (inout AppPreferences) -> Void) {
        preferencesStore.update(block)
        preferences = preferencesStore.preferences
    }

    // MARK: - Tab 1: General

    func setAppLanguage(_ language: AppLanguage) {
        mutate { $0.appLanguage = language }
        LocalizationManager.shared.apply(language: language)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            try system.launchAtLogin.setEnabled(enabled)
            mutate { $0.launchAtLogin = enabled }
        } catch {
            // Roll back preference state so UI toggle reflects actual system status
            mutate { $0.launchAtLogin = !enabled }
            launchAtLoginError = L10n.tr("preferences.general.launch_at_login_failed", error.localizedDescription)
            BSLog.ui.warning("Launch at login toggle reported error: \(error.localizedDescription, privacy: .public)")
        }
    }

    func saveGitHubToken() {
        let token = githubToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let router = system.cloudUploadRouter
        Task { @MainActor [weak self] in
            do {
                try await router.saveRepoCredential(token)
                self?.s3StatusMessage = token.isEmpty
                    ? L10n.tr("preferences.save.github_token_cleared")
                    : L10n.tr("preferences.save.github_token_saved")
                self?.s3StatusIsError = false
            } catch {
                self?.s3StatusMessage = L10n.tr("preferences.save.github_token_failed", error.localizedDescription)
                self?.s3StatusIsError = true
            }
        }
    }

    func loadGitHubTokenFromKeychain() {
        let router = system.cloudUploadRouter
        Task { @MainActor [weak self] in
            if let token = await router.loadRepoCredential(), !token.isEmpty {
                self?.githubToken = token
            }
        }
    }

    var excludedBundleIDsText: String {
        get { preferences.excludedIndexBundleIDs.joined(separator: ", ") }
        set {
            let parsed = newValue
                .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" })
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            mutate { $0.excludedIndexBundleIDs = parsed }
        }
    }

    func refreshIndexStats() {
        let library = system.library
        Task { @MainActor [weak self] in
            let stats = await library.indexStats()
            self?.libraryIndexStats = stats
        }
    }

    func rebuildOCRIndex(incremental: Bool = true) {
        guard !isRebuildingOCRIndex else { return }
        isRebuildingOCRIndex = true
        ocrRebuildProgressText = L10n.tr("preferences.index.scanning")
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.coordinator?.rebuildLibraryOCRIndex(incremental: incremental) { [weak self] done, total in
                self?.ocrRebuildProgressText = L10n.tr("preferences.index.progress", done, total)
            }
            self.isRebuildingOCRIndex = false
            self.ocrRebuildProgressText = L10n.tr("preferences.index.completed")
            self.refreshIndexStats()
        }
    }

    func cancelOCRRebuild() {
        let library = system.library
        Task { @MainActor [weak self] in
            await library.cancelBackgroundIndexing()
            self?.isRebuildingOCRIndex = false
            self?.ocrRebuildProgressText = L10n.tr("preferences.index.cancelled")
            self?.refreshIndexStats()
        }
    }

    func clearLibraryIndex() {
        let library = system.library
        Task { @MainActor [weak self] in
            await library.clearIndex()
            self?.isRebuildingOCRIndex = false
            self?.ocrRebuildProgressText = L10n.tr("preferences.index.cleared")
            self?.refreshIndexStats()
        }
    }

    func restoreDefaultHotkeys() {
        pendingConflicts.removeAll()
        unbindBanner = nil
        let defaults = AppPreferences().hotkeys
        mutate { $0.hotkeys = defaults }
        reRegisterHotkeys()
    }

    func reloadAutomationRules() {
        system.automationRuleEngine.loadRules()
        automationRules = system.automationRuleEngine.rules
    }

    func addDefaultAutomationRule() {
        let rule = CaptureAutomationRule(
            name: L10n.tr("preferences.automation.default_rule_name"),
            isEnabled: true,
            condition: CaptureRuleCondition(sourceAppNameContains: "Safari"),
            actions: [.autoRedact, .copyToClipboard]
        )
        var updated = automationRules
        updated.append(rule)
        system.automationRuleEngine.saveRules(updated)
        automationRules = updated
    }

    func toggleAutomationRule(id: UUID) {
        var updated = automationRules
        guard let idx = updated.firstIndex(where: { $0.id == id }) else { return }
        updated[idx].isEnabled.toggle()
        system.automationRuleEngine.saveRules(updated)
        automationRules = updated
    }

    func deleteAutomationRule(id: UUID) {
        var updated = automationRules
        updated.removeAll { $0.id == id }
        system.automationRuleEngine.saveRules(updated)
        automationRules = updated
    }

    func startCreatingAutomationRule() {
        editingAutomationRule = CaptureAutomationRule(
            name: "",
            isEnabled: true,
            condition: CaptureRuleCondition(),
            actions: [.copyToClipboard],
            stopProcessingSubsequentRules: false
        )
    }

    func startEditingAutomationRule(_ rule: CaptureAutomationRule) {
        editingAutomationRule = rule
    }

    func saveAutomationRule(_ rule: CaptureAutomationRule) {
        var updated = automationRules
        if let idx = updated.firstIndex(where: { $0.id == rule.id }) {
            updated[idx] = rule
        } else {
            updated.append(rule)
        }
        system.automationRuleEngine.saveRules(updated)
        automationRules = updated
        editingAutomationRule = nil
    }

    func cancelEditingAutomationRule() {
        editingAutomationRule = nil
    }

    // MARK: - Privacy and redaction (Encrypted Vault + Keychain + Touch ID)

    static let maxCustomRedactionRules = 50
    static let maxCustomSensitiveKeywords = 200
    static let maxCustomKeywordLength = 64

    var canEditPrivacyVault: Bool {
        switch privacyVaultEditorState {
        case .unlocked, .empty:
            return true
        case .locked, .authenticating, .error:
            return false
        }
    }

    var unlockedCustomRedactionRules: [CustomRedactionRule] {
        if case .unlocked(let payload, _) = privacyVaultEditorState {
            return payload.customRedactionRules
        }
        return []
    }

    var unlockedCustomSensitiveKeywords: [String] {
        if case .unlocked(let payload, _) = privacyVaultEditorState {
            return payload.customSensitiveKeywords
        }
        return []
    }

    var activeVaultBackend: KeychainKeyBackend? {
        if case .unlocked(_, let backend) = privacyVaultEditorState {
            return backend
        }
        if case .loaded(let backend) = privacyVaultRuntimeState {
            return backend
        }
        return system.redactionRulesVault.currentBackendOnDisk
    }

    @discardableResult
    func unlockPrivacyVaultForViewing() async -> Bool {
        privacyVaultErrorMessage = nil
        ruleEditorErrorMessage = nil
        isConfirmingVaultReset = false
        let result = await system.redactionRulesVault.unlockForViewing(preferencesStore: preferencesStore)
        syncPrivacyVaultStateFromStore()
        switch result {
        case .success:
            return true
        case .failure(let error):
            privacyVaultErrorMessage = error.localizedDescription
            return false
        }
    }

    func lockPrivacyVault() {
        editingCustomRedactionRule = nil
        ruleEditorErrorMessage = nil
        privacyVaultErrorMessage = nil
        isConfirmingVaultReset = false
        system.redactionRulesVault.lockEditor(preferencesStore: preferencesStore)
        syncPrivacyVaultStateFromStore()
    }

    func startCreatingCustomRedactionRule() {
        guard canEditPrivacyVault else { return }
        ruleEditorErrorMessage = nil
        editingCustomRedactionRule = CustomRedactionRule(name: "", pattern: "")
    }

    func startEditingCustomRedactionRule(_ rule: CustomRedactionRule) {
        guard canEditPrivacyVault else { return }
        ruleEditorErrorMessage = nil
        editingCustomRedactionRule = rule
    }

    @discardableResult
    func saveCustomRedactionRule(_ rule: CustomRedactionRule) async -> Bool {
        guard canEditPrivacyVault else { return false }
        guard rule.patternValidationError == nil else { return false }
        ruleEditorErrorMessage = nil
        privacyVaultErrorMessage = nil

        var payload = currentEditableVaultPayload()
        var trimmed = rule
        trimmed.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        trimmed.pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = payload.customRedactionRules.firstIndex(where: { $0.id == rule.id }) {
            payload.customRedactionRules[index] = trimmed
        } else {
            guard payload.customRedactionRules.count < Self.maxCustomRedactionRules else { return false }
            payload.customRedactionRules.append(trimmed)
        }

        let result = await system.redactionRulesVault.saveEditedPayload(payload, preferencesStore: preferencesStore)
        syncPrivacyVaultStateFromStore()
        switch result {
        case .success:
            editingCustomRedactionRule = nil
            return true
        case .failure(let error):
            ruleEditorErrorMessage = error.localizedDescription
            return false
        }
    }

    func cancelEditingCustomRedactionRule() {
        editingCustomRedactionRule = nil
        ruleEditorErrorMessage = nil
    }

    @discardableResult
    func toggleCustomRedactionRule(id: UUID) async -> Bool {
        guard case .unlocked(var payload, _) = system.redactionRulesVault.editorState else { return false }
        guard let index = payload.customRedactionRules.firstIndex(where: { $0.id == id }) else { return false }
        privacyVaultErrorMessage = nil
        payload.customRedactionRules[index].isEnabled.toggle()
        let result = await system.redactionRulesVault.saveEditedPayload(payload, preferencesStore: preferencesStore)
        syncPrivacyVaultStateFromStore()
        if case .failure(let error) = result {
            privacyVaultErrorMessage = error.localizedDescription
            return false
        }
        return true
    }

    @discardableResult
    func deleteCustomRedactionRule(id: UUID) async -> Bool {
        guard case .unlocked(var payload, _) = system.redactionRulesVault.editorState else { return false }
        privacyVaultErrorMessage = nil
        payload.customRedactionRules.removeAll { $0.id == id }
        let result = await system.redactionRulesVault.saveEditedPayload(payload, preferencesStore: preferencesStore)
        syncPrivacyVaultStateFromStore()
        if case .failure(let error) = result {
            privacyVaultErrorMessage = error.localizedDescription
            return false
        }
        return true
    }

    func applyCustomSensitiveKeywords(_ raw: String) async -> (applied: Int, removed: Int)? {
        guard canEditPrivacyVault else { return nil }
        privacyVaultErrorMessage = nil
        var normalized: [String] = []
        var seen = Set<String>()
        var removed = 0
        for line in raw.split(whereSeparator: \.isNewline) {
            let word = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty else { continue }
            guard normalized.count < Self.maxCustomSensitiveKeywords,
                  word.count <= Self.maxCustomKeywordLength,
                  seen.insert(word.lowercased()).inserted else {
                removed += 1
                continue
            }
            normalized.append(word)
        }

        var payload = currentEditableVaultPayload()
        payload.customSensitiveKeywords = normalized
        let result = await system.redactionRulesVault.saveEditedPayload(payload, preferencesStore: preferencesStore)
        syncPrivacyVaultStateFromStore()
        switch result {
        case .success:
            return (normalized.count, removed)
        case .failure(let error):
            privacyVaultErrorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func clearCustomSensitiveKeywords() async -> Bool {
        guard canEditPrivacyVault else { return false }
        privacyVaultErrorMessage = nil
        var payload = currentEditableVaultPayload()
        payload.customSensitiveKeywords = []
        let result = await system.redactionRulesVault.saveEditedPayload(payload, preferencesStore: preferencesStore)
        syncPrivacyVaultStateFromStore()
        if case .failure(let error) = result {
            privacyVaultErrorMessage = error.localizedDescription
            return false
        }
        return true
    }

    @discardableResult
    func resetUnreadablePrivacyVault() async -> Bool {
        privacyVaultErrorMessage = nil
        let result = await system.redactionRulesVault.resetUnreadableVault(preferencesStore: preferencesStore)
        isConfirmingVaultReset = false
        syncPrivacyVaultStateFromStore()
        if case .failure(let error) = result {
            privacyVaultErrorMessage = error.localizedDescription
            return false
        }
        return true
    }

    private func currentEditableVaultPayload() -> RedactionRulesPayload {
        if case .unlocked(let payload, _) = system.redactionRulesVault.editorState {
            return payload
        }
        return .empty
    }

    private func syncPrivacyVaultStateFromStore() {
        privacyVaultEditorState = system.redactionRulesVault.editorState
        privacyVaultRuntimeState = system.redactionRulesVault.runtimeState
        isPrivacyVaultBusy = system.redactionRulesVault.isBusy
    }

    // MARK: - Global preference search

    var searchItems: [PreferencesSearchItem] {
        PreferencesSearchCatalog.items()
    }

    func matchingSearchItems(for query: String) -> [PreferencesSearchItem] {
        PreferencesSearchCatalog.matches(in: searchItems, query: query)
    }

    func focusSearchItem(_ item: PreferencesSearchItem) {
        isApplyingSearchFocus = true
        selectedTab = item.tab
        focusedSectionID = item.sectionID
        focusedPreferenceID = item.id
        preferenceFocusGeneration &+= 1
        searchQuery = ""
        isApplyingSearchFocus = false
    }

    // MARK: - Single-Instance Hotkey Recording Mutex

    func beginRecordingHotkey(for action: HotkeyAction) {
        if activeRecordingAction == nil {
            system.hotkeys.unregisterAll()
        }
        activeRecordingAction = action
    }

    func endRecordingHotkey(for action: HotkeyAction? = nil) {
        if let action, activeRecordingAction != action {
            return
        }
        guard activeRecordingAction != nil else { return }
        activeRecordingAction = nil
        reRegisterHotkeys()
    }

    func isRecordingBinding(for action: HotkeyAction) -> Binding<Bool> {
        Binding(
            get: { [weak self] in self?.activeRecordingAction == action },
            set: { [weak self] isRecording in
                guard let self else { return }
                if isRecording {
                    self.beginRecordingHotkey(for: action)
                } else {
                    self.endRecordingHotkey(for: action)
                }
            }
        )
    }

    func setAfterCaptureFlag(_ flag: PostCaptureActions, enabled: Bool) {
        mutate { prefs in
            if enabled {
                prefs.afterCaptureActions.insert(flag)
            } else {
                prefs.afterCaptureActions.remove(flag)
            }
        }
    }

    func setAppearance(_ mode: BSAppearanceMode) {
        appearanceMode = mode
        if !UIRuntimeEnvironment.isUnitTestHost {
            mode.apply()
        }
    }

    // MARK: - Tab 2: Save & Export

    var filenameLivePreview: String {
        let sampleMeta = CaptureMetadata(
            capturedAt: Date(),
            mode: .area,
            sourceAppName: "Safari",
            backingScaleFactor: 2.0
        )
        let ctx = FilenameTemplateEngine.Context(
            date: Date(),
            metadata: sampleMeta,
            pixelSize: CGSize(width: 2560, height: 1440)
        )
        let base = filenameEngine.renderBaseName(template: preferences.filenameTemplate, context: ctx)
        return "\(base).\(preferences.saveFormat.fileExtension)"
    }

    func appendFilenameToken(_ token: String) {
        mutate { $0.filenameTemplate += token }
    }

    func resetFilenameTemplate() {
        mutate { $0.filenameTemplate = FilenameTemplateEngine.defaultTemplate }
    }

    func chooseSaveFolder() {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: (preferences.saveFolderPath as NSString).expandingTildeInPath)
        if panel.runModal() == .OK, let url = panel.url {
            mutate { $0.saveFolderPath = url.path }
        }
    }

    func revealSaveFolder() {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        let url = URL(fileURLWithPath: (preferences.saveFolderPath as NSString).expandingTildeInPath)
        system.exportClipboard.revealInFinder(url)
    }

    func loadS3SecretFromKeychain() {
        let s3 = system.s3Upload
        Task { @MainActor [weak self] in
            if let secret = try? await s3.loadSecretAccessKey() {
                self?.s3SecretAccessKey = secret
            }
        }
    }

    func saveS3SecretToKeychain() {
        let secret = s3SecretAccessKey
        let s3 = system.s3Upload
        Task { @MainActor [weak self] in
            do {
                try await s3.saveSecretAccessKey(secret)
                self?.s3StatusMessage = L10n.tr("preferences.save.s3_secret_saved")
                self?.s3StatusIsError = false
            } catch {
                self?.s3StatusMessage = L10n.tr("preferences.save.s3_keychain_failed", error.localizedDescription)
                self?.s3StatusIsError = true
            }
        }
    }

    func testS3Connection() {
        let config = preferences.s3UploadConfig
        let secret = s3SecretAccessKey
        let s3 = system.s3Upload
        isTestingS3 = true
        s3StatusMessage = L10n.tr("preferences.save.s3_testing")
        s3StatusIsError = false

        Task { @MainActor [weak self] in
            do {
                if !secret.isEmpty {
                    try await s3.saveSecretAccessKey(secret)
                }
                try await s3.testConnection(config: config)
                self?.isTestingS3 = false
                self?.s3StatusMessage = L10n.tr("preferences.save.s3_connected")
                self?.s3StatusIsError = false
            } catch {
                self?.isTestingS3 = false
                self?.s3StatusMessage = error.localizedDescription
                self?.s3StatusIsError = true
            }
        }
    }

    // MARK: - Tab 3: Hotkeys

    static var quickShortcutPresets: [ShortcutPresetOption] {
        [
            ShortcutPresetOption(
                id: "sys-fullscreen",
                label: "⇧⌘3",
                subtitle: L10n.tr("preferences.hotkeys.preset.sys_fullscreen"),
                combo: KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift])
            ),
            ShortcutPresetOption(
                id: "sys-area",
                label: "⇧⌘4",
                subtitle: L10n.tr("preferences.hotkeys.preset.sys_area"),
                combo: KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
            ),
            ShortcutPresetOption(
                id: "sys-panel",
                label: "⇧⌘5",
                subtitle: L10n.tr("preferences.hotkeys.preset.sys_panel"),
                combo: KeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: [.command, .shift])
            ),
            ShortcutPresetOption(
                id: "sys-area-clip",
                label: "⌃⇧⌘4",
                subtitle: L10n.tr("preferences.hotkeys.preset.sys_area_clip"),
                combo: KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.control, .shift, .command])
            ),
            ShortcutPresetOption(
                id: "sys-full-clip",
                label: "⌃⇧⌘3",
                subtitle: L10n.tr("preferences.hotkeys.preset.sys_full_clip"),
                combo: KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.control, .shift, .command])
            ),
            ShortcutPresetOption(
                id: "alt-area",
                label: "⌥⌘4",
                subtitle: L10n.tr("preferences.hotkeys.preset.recommended"),
                combo: KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.option, .command])
            ),
            ShortcutPresetOption(
                id: "alt-full",
                label: "⌥⌘3",
                subtitle: L10n.tr("preferences.hotkeys.preset.recommended"),
                combo: KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.option, .command])
            ),
            ShortcutPresetOption(
                id: "alt-ocr",
                label: "⌥⌘O",
                subtitle: L10n.tr("preferences.hotkeys.preset.recommended_ocr"),
                combo: KeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: [.option, .command])
            )
        ]
    }

    static var manualKeyOptions: [ShortcutKeyOption] {
        [
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_1), label: "1"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_2), label: "2"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_3), label: "3"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_4), label: "4"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_5), label: "5"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_6), label: "6"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_7), label: "7"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_8), label: "8"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_9), label: "9"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_0), label: "0"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_A), label: "A"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_B), label: "B"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_C), label: "C"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_D), label: "D"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_E), label: "E"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_F), label: "F"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_G), label: "G"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_H), label: "H"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_I), label: "I"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_J), label: "J"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_K), label: "K"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_L), label: "L"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_M), label: "M"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_N), label: "N"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_O), label: "O"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_P), label: "P"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_Q), label: "Q"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_R), label: "R"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_S), label: "S"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_T), label: "T"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_U), label: "U"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_V), label: "V"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_W), label: "W"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_X), label: "X"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_Y), label: "Y"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_Z), label: "Z"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F1), label: "F1"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F2), label: "F2"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F3), label: "F3"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F4), label: "F4"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F5), label: "F5"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F6), label: "F6"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F7), label: "F7"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F8), label: "F8"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F9), label: "F9"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F10), label: "F10"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F11), label: "F11"),
            ShortcutKeyOption(keyCode: UInt32(kVK_F12), label: "F12"),
            ShortcutKeyOption(keyCode: UInt32(kVK_Space), label: L10n.tr("common.space_key")),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_Minus), label: "-"),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_Equal), label: "="),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_LeftBracket), label: "["),
            ShortcutKeyOption(keyCode: UInt32(kVK_ANSI_RightBracket), label: "]")
        ]
    }

    var hotkeyConflicts: [HotkeyAction: [HotkeyAction]] {
        ShortcutFormatting.conflictingActions(in: preferences.hotkeys)
    }

    func conflictDescription(for action: HotkeyAction) -> String? {
        guard let others = hotkeyConflicts[action], !others.isEmpty else { return nil }
        let names = others.map(\.displayName).joined(separator: ", ")
        return L10n.tr("preferences.hotkeys.conflicts_with", names)
    }

    func refreshHotkeyDiagnostics() {
        macOSScreenshotPresets = system.hotkeys.probeMacOSScreenshotShortcuts()

        var nextStatuses: [HotkeyAction: HotkeyRegistrationStatus] = [:]
        var nextConflicts: [HotkeyAction: [HotkeyConflict]] = [:]
        var updatedPending = pendingConflicts

        for action in HotkeyAction.allCases {
            let status = system.hotkeys.registrationStatus(for: action)
            nextStatuses[action] = status

            var collected: [HotkeyConflict] = []
            if case let .conflict(regConflict) = status {
                collected.append(regConflict)
            }

            if let assignedCombo = preferences.hotkeys[action] {
                let detected = system.hotkeys.detectConflicts(
                    for: assignedCombo,
                    excluding: action,
                    currentMapping: preferences.hotkeys
                )
                for item in detected where !collected.contains(where: { $0.source == item.source && $0.combo == item.combo }) {
                    collected.append(item)
                }
            }

            if let pending = updatedPending[action] {
                let livePending = system.hotkeys.detectConflicts(
                    for: pending.combo,
                    excluding: action,
                    currentMapping: preferences.hotkeys
                )
                if let latest = livePending.first {
                    updatedPending[action] = latest
                } else {
                    updatedPending.removeValue(forKey: action)
                }
            }

            if !collected.isEmpty {
                nextConflicts[action] = collected
            }
        }

        registrationStatuses = nextStatuses
        rowConflicts = nextConflicts
        pendingConflicts = updatedPending
    }

    func reRegisterHotkeys() {
        system.hotkeys.registerHotkeys(preferences.hotkeys) { [weak coordinator] action in
            coordinator?.triggerHotkey(action)
        }
        refreshHotkeyDiagnostics()
    }

    func primaryConflict(for action: HotkeyAction) -> HotkeyConflict? {
        if let pending = pendingConflicts[action] {
            return pending
        }
        return rowConflicts[action]?.first
    }

    func isPendingConflict(for action: HotkeyAction) -> Bool {
        pendingConflicts[action] != nil
    }

    func registrationStatus(for action: HotkeyAction) -> HotkeyRegistrationStatus {
        registrationStatuses[action] ?? .unassigned
    }

    func registrationFailureMessage(for action: HotkeyAction) -> String? {
        if case let .failed(_, message) = registrationStatuses[action] {
            return message
        }
        return nil
    }

    func conciseConflictLabel(for conflict: HotkeyConflict) -> String {
        switch conflict.source {
        case let .internalAction(other):
            return L10n.tr("preferences.hotkeys.concise.internal", other.displayName)
        case let .macOSSystemShortcut(_, name, _, _):
            return L10n.tr("preferences.hotkeys.concise.macos", name)
        case let .externalApp(suspectedAppName, _):
            if let suspectedAppName, !suspectedAppName.isEmpty {
                return L10n.tr("preferences.hotkeys.concise.external_named", suspectedAppName)
            }
            return L10n.tr("preferences.hotkeys.concise.external_unknown")
        }
    }

    /// Interactive assignment entry point used by the shortcut recorder and manual combo picker.
    /// Runs `detectConflicts` before committing so occupied combos surface actionable resolution immediately.
    func attemptAssignHotkey(_ combo: KeyCombo?, for action: HotkeyAction) {
        unbindBanner = nil
        guard let combo else {
            pendingConflicts.removeValue(forKey: action)
            setHotkey(nil, for: action)
            return
        }

        let detected = system.hotkeys.detectConflicts(
            for: combo,
            excluding: action,
            currentMapping: preferences.hotkeys
        )
        if let firstConflict = detected.first {
            pendingConflicts[action] = firstConflict
            refreshHotkeyDiagnostics()
            return
        }

        pendingConflicts.removeValue(forKey: action)
        setHotkey(combo, for: action)
    }

    func cancelPendingConflict(for action: HotkeyAction) {
        pendingConflicts.removeValue(forKey: action)
        refreshHotkeyDiagnostics()
    }

    func setHotkey(_ combo: KeyCombo?, for action: HotkeyAction) {
        pendingConflicts.removeValue(forKey: action)
        mutate { prefs in
            if let combo {
                prefs.hotkeys[action] = combo
            } else {
                prefs.hotkeys.removeValue(forKey: action)
            }
        }
        reRegisterHotkeys()
    }

    /// One-click resolution for an internal Jiest conflict: unbinds the conflicting action and binds `action`.
    func resolveInternalConflictAndAssign(action: HotkeyAction, conflict: HotkeyConflict) {
        guard case let .internalAction(conflictingAction) = conflict.source else { return }

        mutate { prefs in
            prefs.hotkeys.removeValue(forKey: conflictingAction)
            prefs.hotkeys[action] = conflict.combo
        }
        pendingConflicts.removeValue(forKey: action)
        pendingConflicts.removeValue(forKey: conflictingAction)
        reRegisterHotkeys()

        if activeConflictGuide?.targetAction == action {
            activeConflictGuide = nil
        }

        unbindBanner = HotkeyUnbindBanner(
            message: L10n.tr(
                "preferences.hotkeys.banner.internal_replaced",
                conflict.combo.displayString,
                conflictingAction.displayName,
                action.displayName
            ),
            isError: false,
            restorableSymbolicHotKeyID: nil,
            restorableShortcutName: nil
        )
    }

    /// Attempts one-click automatic unbinding of a conflicting macOS system shortcut and assigns `combo` to `action`.
    /// Falls back to opening the interactive tutorial sheet whenever `.requiresManualSteps` is returned.
    @discardableResult
    func unbindSystemConflictAndAssign(
        conflict: HotkeyConflict,
        for action: HotkeyAction
    ) async -> HotkeyUnbindResult {
        isPerformingUnbind = true
        defer { isPerformingUnbind = false }

        let result = await system.hotkeys.unbindSystemConflict(conflict)
        switch result {
        case let .success(message):
            mutate { prefs in
                prefs.hotkeys[action] = conflict.combo
            }
            pendingConflicts.removeValue(forKey: action)
            reRegisterHotkeys()

            if activeConflictGuide?.targetAction == action {
                activeConflictGuide = nil
            }

            let shortcutName: String?
            if case let .macOSSystemShortcut(_, name, _, _) = conflict.source {
                shortcutName = name
            } else {
                shortcutName = nil
            }

            let summaryText = message.isEmpty
                ? L10n.tr("preferences.hotkeys.banner.system_unbound_default", conflict.combo.displayString, action.displayName)
                : L10n.tr("preferences.hotkeys.banner.system_unbound_with_msg", message, action.displayName)

            unbindBanner = HotkeyUnbindBanner(
                message: summaryText,
                isError: false,
                restorableSymbolicHotKeyID: conflict.symbolicHotKeyID,
                restorableShortcutName: shortcutName
            )

        case let .requiresManualSteps(reason, tutorialSteps, settingsURL):
            activeConflictGuide = HotkeyConflictGuideContext(
                id: "\(action.rawValue)-\(conflict.id)-manual",
                targetAction: action,
                conflict: conflict,
                manualFallbackReason: reason,
                overrideTutorialSteps: tutorialSteps,
                overrideSettingsURL: settingsURL
            )
            unbindBanner = HotkeyUnbindBanner(
                message: reason,
                isError: true,
                restorableSymbolicHotKeyID: nil,
                restorableShortcutName: nil
            )
            refreshHotkeyDiagnostics()
        }

        return result
    }

    /// One-click takeover for a probed macOS screenshot preset (`⇧⌘3` / `⇧⌘4` / `⇧⌘5` / `⌃⇧⌘3` / `⌃⇧⌘4`).
    func takeOverMacOSScreenshotPreset(_ preset: MacOSScreenshotPresetStatus) async {
        if preset.isSystemEnabled, let conflict = preset.conflict {
            await unbindSystemConflictAndAssign(conflict: conflict, for: preset.suggestedAction)
            return
        }

        let detected = system.hotkeys.detectConflicts(
            for: preset.combo,
            excluding: preset.suggestedAction,
            currentMapping: preferences.hotkeys
        )
        if let first = detected.first {
            if case .internalAction = first.source {
                resolveInternalConflictAndAssign(action: preset.suggestedAction, conflict: first)
            } else if case .macOSSystemShortcut = first.source {
                await unbindSystemConflictAndAssign(conflict: first, for: preset.suggestedAction)
            } else {
                pendingConflicts[preset.suggestedAction] = first
                openConflictGuide(for: preset.suggestedAction, conflict: first)
            }
            return
        }

        setHotkey(preset.combo, for: preset.suggestedAction)
        unbindBanner = HotkeyUnbindBanner(
            message: L10n.tr("preferences.hotkeys.banner.bound_action", preset.combo.displayString, preset.suggestedAction.displayName),
            isError: false,
            restorableSymbolicHotKeyID: nil,
            restorableShortcutName: nil
        )
    }

    /// Restores a previously disabled macOS system shortcut (`enabled = true`) via `GlobalHotkeyManaging`.
    @discardableResult
    func restoreSystemShortcut(symbolicHotKeyID: Int, name: String?) async -> Bool {
        isPerformingUnbind = true
        defer { isPerformingUnbind = false }

        let restored = await system.hotkeys.restoreDisabledSystemShortcut(symbolicHotKeyID: symbolicHotKeyID)
        reRegisterHotkeys()

        if restored {
            let message: String
            if let name, !name.isEmpty {
                message = L10n.tr("preferences.hotkeys.banner.restored_named", name)
            } else {
                message = L10n.tr("preferences.hotkeys.banner.restored_id", symbolicHotKeyID)
            }
            unbindBanner = HotkeyUnbindBanner(
                message: message,
                isError: false,
                restorableSymbolicHotKeyID: nil,
                restorableShortcutName: nil
            )
        } else {
            unbindBanner = HotkeyUnbindBanner(
                message: L10n.tr("preferences.hotkeys.banner.restore_failed"),
                isError: true,
                restorableSymbolicHotKeyID: nil,
                restorableShortcutName: nil
            )
        }
        return restored
    }

    func openConflictGuide(for action: HotkeyAction, conflict: HotkeyConflict) {
        activeConflictGuide = HotkeyConflictGuideContext(
            id: "\(action.rawValue)-\(conflict.id)",
            targetAction: action,
            conflict: conflict,
            manualFallbackReason: nil,
            overrideTutorialSteps: nil,
            overrideSettingsURL: nil
        )
    }

    func dismissConflictGuide() {
        activeConflictGuide = nil
    }

    /// Re-checks conflict status after the user manually unbound a system or third-party shortcut,
    /// and commits/registers `targetCombo` if it is now free.
    @discardableResult
    func recheckConflictAndRetry(for action: HotkeyAction, targetCombo: KeyCombo? = nil) -> Bool {
        guard let combo = targetCombo ?? pendingConflicts[action]?.combo ?? preferences.hotkeys[action] else {
            reRegisterHotkeys()
            return true
        }

        let preConflicts = system.hotkeys.detectConflicts(
            for: combo,
            excluding: action,
            currentMapping: preferences.hotkeys
        )
        // Only short-circuit before live Carbon re-registration for internal or live macOS symbolic conflicts.
        // External app conflicts returned by `detectConflicts` come from the previous registration cache and
        // MUST fall through to `reRegisterHotkeys()` so Carbon re-probes the shortcut live!
        let blockingPreConflicts = preConflicts.filter { conflict in
            if case .externalApp = conflict.source {
                return false
            }
            return true
        }
        if let remaining = blockingPreConflicts.first {
            if preferences.hotkeys[action] != combo {
                pendingConflicts[action] = remaining
            }
            refreshHotkeyDiagnostics()
            if activeConflictGuide?.targetAction == action {
                activeConflictGuide = HotkeyConflictGuideContext(
                    id: "\(action.rawValue)-\(remaining.id)-recheck",
                    targetAction: action,
                    conflict: remaining,
                    manualFallbackReason: L10n.tr(
                        "preferences.hotkeys.banner.recheck_still_conflicting_detail",
                        conciseConflictLabel(for: remaining)
                    ),
                    overrideTutorialSteps: remaining.tutorialSteps,
                    overrideSettingsURL: remaining.systemSettingsURL
                )
            }
            unbindBanner = HotkeyUnbindBanner(
                message: L10n.tr(
                    "preferences.hotkeys.banner.recheck_still_conflicting",
                    combo.displayString,
                    conciseConflictLabel(for: remaining)
                ),
                isError: true,
                restorableSymbolicHotKeyID: nil,
                restorableShortcutName: nil
            )
            return false
        }

        if preferences.hotkeys[action] != combo {
            mutate { $0.hotkeys[action] = combo }
        }
        reRegisterHotkeys()

        switch registrationStatuses[action] {
        case let .conflict(stillConflicting):
            if activeConflictGuide?.targetAction == action {
                activeConflictGuide = HotkeyConflictGuideContext(
                    id: "\(action.rawValue)-\(stillConflicting.id)-recheck",
                    targetAction: action,
                    conflict: stillConflicting,
                    manualFallbackReason: L10n.tr(
                        "preferences.hotkeys.banner.recheck_still_occupied_detail",
                        conciseConflictLabel(for: stillConflicting)
                    ),
                    overrideTutorialSteps: stillConflicting.tutorialSteps,
                    overrideSettingsURL: stillConflicting.systemSettingsURL
                )
            }
            unbindBanner = HotkeyUnbindBanner(
                message: L10n.tr(
                    "preferences.hotkeys.banner.recheck_still_occupied",
                    combo.displayString,
                    conciseConflictLabel(for: stillConflicting)
                ),
                isError: true,
                restorableSymbolicHotKeyID: nil,
                restorableShortcutName: nil
            )
            return false

        case let .failed(_, message):
            unbindBanner = HotkeyUnbindBanner(
                message: message,
                isError: true,
                restorableSymbolicHotKeyID: nil,
                restorableShortcutName: nil
            )
            return false

        case .registered, .unassigned, .none:
            pendingConflicts.removeValue(forKey: action)
            if activeConflictGuide?.targetAction == action {
                activeConflictGuide = nil
            }
            unbindBanner = HotkeyUnbindBanner(
                message: L10n.tr("preferences.hotkeys.banner.recheck_success", combo.displayString, action.displayName),
                isError: false,
                restorableSymbolicHotKeyID: nil,
                restorableShortcutName: nil
            )
            return true
        }
    }

    func resetAllHotkeys() {
        pendingConflicts.removeAll()
        unbindBanner = nil
        mutate { $0.hotkeys = [:] }
        reRegisterHotkeys()
    }

    func openSystemKeyboardSettings() {
        guard !suppressSystemURLOpenInTests else { return }
        system.hotkeys.openSystemKeyboardShortcutsSettings()
    }

    func openSystemKeyboardShortcutsSettings(url: URL? = nil) {
        guard !suppressSystemURLOpenInTests else { return }
        if let url, NSWorkspace.shared.open(url) {
            return
        }
        system.hotkeys.openSystemKeyboardShortcutsSettings()
    }

    // MARK: - Tab 4: Advanced

    enum WindowBackgroundKind: String, CaseIterable, Identifiable {
        case wallpaper
        case transparent
        case solidColor
        case trimShadow

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .wallpaper: return L10n.tr("window_bg.wallpaper")
            case .transparent: return L10n.tr("window_bg.transparent")
            case .solidColor: return L10n.tr("window_bg.solid_color")
            case .trimShadow: return L10n.tr("window_bg.trim_shadow")
            }
        }

        var symbolName: String {
            switch self {
            case .wallpaper: return "photo"
            case .transparent: return "checkerboard.rectangle"
            case .solidColor: return "square.fill"
            case .trimShadow: return "crop"
            }
        }
    }

    var selectedWindowBackgroundKind: WindowBackgroundKind {
        switch preferences.windowBackgroundStyle {
        case .wallpaper: return .wallpaper
        case .transparent: return .transparent
        case .solidColor: return .solidColor
        case .trimShadow: return .trimShadow
        }
    }

    func selectWindowBackgroundKind(_ kind: WindowBackgroundKind) {
        mutate { prefs in
            switch kind {
            case .wallpaper: prefs.windowBackgroundStyle = .wallpaper
            case .transparent: prefs.windowBackgroundStyle = .transparent
            case .solidColor: prefs.windowBackgroundStyle = .solidColor(hex: prefs.windowSolidBackgroundHex)
            case .trimShadow: prefs.windowBackgroundStyle = .trimShadow
            }
        }
    }

    func updateWindowSolidHex(_ hex: String) {
        mutate { prefs in
            prefs.windowSolidBackgroundHex = hex
            if case .solidColor = prefs.windowBackgroundStyle {
                prefs.windowBackgroundStyle = .solidColor(hex: hex)
            }
        }
    }

    func copyDeeplinkExample(_ urlString: String) {
        system.exportClipboard.copyTextToClipboard(urlString)
        coordinator?.uiServices.editorWindows.showHUDNotification(
            title: L10n.tr("hud.copied_url"),
            subtitle: urlString,
            systemImage: "link",
            actionTitle: nil,
            onAction: nil
        )
    }

    func resetAllPreferences() {
        preferencesStore.resetToDefaults()
        preferences = preferencesStore.preferences
        LocalizationManager.shared.apply(language: preferences.appLanguage)
        isConfirmingReset = false
        coordinator?.uiServices.editorWindows.showHUDNotification(
            title: L10n.tr("hud.preferences_reset"),
            subtitle: L10n.tr("hud.preferences_reset_subtitle"),
            systemImage: "arrow.counterclockwise",
            actionTitle: nil,
            onAction: nil
        )
    }
}
