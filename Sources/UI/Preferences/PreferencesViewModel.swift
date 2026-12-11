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

// MARK: - 4-Tab Preferences ViewModel (`SPEC §13`)

@MainActor
final class PreferencesViewModel: ObservableObject {
    @Published var selectedTab: PreferencesTab
    @Published var preferences: AppPreferences
    @Published var appearanceMode: BSAppearanceMode

    // Save & Export — Keychain secret + S3 Test Connection state
    @Published var s3SecretAccessKey: String = ""
    @Published var isTestingS3: Bool = false
    @Published var s3StatusMessage: String?
    @Published var s3StatusIsError: Bool = false

    // Hotkeys — Live conflict diagnostics, one-click unbind & tutorial sheet state
    @Published var registrationStatuses: [HotkeyAction: HotkeyRegistrationStatus] = [:]
    @Published var rowConflicts: [HotkeyAction: [HotkeyConflict]] = [:]
    @Published var pendingConflicts: [HotkeyAction: HotkeyConflict] = [:]
    @Published var macOSScreenshotPresets: [MacOSScreenshotPresetStatus] = []
    @Published var activeConflictGuide: HotkeyConflictGuideContext?
    @Published var unbindBanner: HotkeyUnbindBanner?
    @Published var isPerformingUnbind: Bool = false

    /// Prevents opening macOS System Settings during unit tests unless explicitly enabled for mock testing.
    var suppressSystemURLOpenInTests: Bool = UIRuntimeEnvironment.isUnitTestHost

    // Inline confirmation for Reset All Preferences (non-blocking & test-safe)
    @Published var isConfirmingReset: Bool = false

    private let supportedOCRLanguageCodes: [String]
    let filenameEngine = FilenameTemplateEngine()

    var supportedOCRLanguages: [(code: String, label: String)] {
        let activeLocale = LocalizationManager.shared.locale
        return supportedOCRLanguageCodes.map { code in
            let display = activeLocale.localizedString(forIdentifier: code) ?? code
            return (code: code, label: "\(display) (\(code))")
        }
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
        self.preferencesStore = preferencesStore
        self.tools = tools
        self.system = system
        self.coordinator = coordinator
        self.preferences = preferencesStore.preferences
        self.appearanceMode = BSAppearanceMode.loadCurrent()

        let rawCodes = tools.ocr.supportedLanguages()
        self.supportedOCRLanguageCodes = rawCodes.isEmpty
            ? ["en-US", "zh-Hans", "zh-Hant", "ja-JP", "ko-KR", "fr-FR", "de-DE", "es-ES"]
            : rawCodes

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
        do {
            try system.launchAtLogin.setEnabled(enabled)
            mutate { $0.launchAtLogin = enabled }
        } catch {
            mutate { $0.launchAtLogin = enabled }
            BSLog.ui.warning("Launch at login toggle reported error: \(error.localizedDescription, privacy: .public)")
        }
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
