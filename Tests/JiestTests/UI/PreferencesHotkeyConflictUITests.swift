import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import Jiest

// MARK: - Deterministic Mock GlobalHotkeyManaging for UI Conflict Tests

@MainActor
private final class MockGlobalHotkeyManager: GlobalHotkeyManaging {
    var registeredMapping: [HotkeyAction: KeyCombo] = [:]
    var registerCallCount: Int = 0
    var openSettingsCallCount: Int = 0

    var systemConflictsByCombo: [KeyCombo: HotkeyConflict] = [:]
    /// Live external-app conflicts probed whenever `registerHotkeys(...)` runs (mirrors Carbon live registration).
    var externalConflictsByCombo: [KeyCombo: HotkeyConflict] = [:]
    /// Cached external-app conflicts returned by `detectConflicts(...)` until the next `registerHotkeys(...)` call
    /// (mirrors `GlobalHotkeyManager.externalConflictsByCombo`).
    private(set) var cachedExternalConflictsByCombo: [KeyCombo: HotkeyConflict] = [:]
    var presets: [MacOSScreenshotPresetStatus] = []

    var shouldAutoUnbindSucceed: Bool = true
    var unbindFailureReason: String = "macOS refused automatic preference update."
    var unbindFailureSteps: [String] = [
        "Open System Settings → Keyboard → Keyboard Shortcuts…",
        "Select Screenshots and uncheck the conflicting shortcut.",
        "Return to Jiest and click Re-check."
    ]
    var restoreShouldSucceed: Bool = true
    private(set) var unboundConflictIDs: [String] = []
    private(set) var restoredSymbolicIDs: [Int] = []

    private var statuses: [HotkeyAction: HotkeyRegistrationStatus] = [:]

    func registerHotkeys(
        _ mapping: [HotkeyAction: KeyCombo],
        handler: @escaping @MainActor (HotkeyAction) -> Void
    ) {
        _ = handler
        registerCallCount += 1
        registeredMapping = mapping
        recomputeStatuses()
    }

    func unregisterAll() {
        registeredMapping.removeAll()
        statuses.removeAll()
    }

    func isRegistered(_ action: HotkeyAction) -> Bool {
        if case .registered = statuses[action] {
            return true
        }
        return false
    }

    func openSystemKeyboardSettings() {
        openSettingsCallCount += 1
    }

    func openSystemKeyboardShortcutsSettings() {
        openSettingsCallCount += 1
    }

    func registrationStatus(for action: HotkeyAction) -> HotkeyRegistrationStatus {
        statuses[action] ?? .unassigned
    }

    func detectConflicts(
        for combo: KeyCombo,
        excluding action: HotkeyAction?,
        currentMapping: [HotkeyAction: KeyCombo]
    ) -> [HotkeyConflict] {
        var conflicts: [HotkeyConflict] = []

        for (otherAction, otherCombo) in currentMapping where otherAction != action && otherCombo == combo {
            conflicts.append(
                HotkeyConflict(
                    id: "internal-\(otherAction.rawValue)-\(combo.keyCode)-\(combo.modifiers.rawValue)",
                    combo: combo,
                    source: .internalAction(otherAction),
                    canAutoUnbind: true,
                    summary: "Conflicts with Jiest \"\(otherAction.displayName)\"",
                    detail: "\(combo.displayString) is already assigned to \(otherAction.displayName).",
                    tutorialSteps: ["Click Unbind & Replace to reassign \(combo.displayString)."]
                )
            )
        }

        if let sysConflict = systemConflictsByCombo[combo] {
            conflicts.append(sysConflict)
        }

        if let cachedExternal = cachedExternalConflictsByCombo[combo] {
            let alreadyExplainedBySystem = conflicts.contains { conflict in
                if case .macOSSystemShortcut = conflict.source {
                    return true
                }
                return false
            }
            if !alreadyExplainedBySystem {
                conflicts.append(cachedExternal)
            }
        }

        return conflicts
    }

    func unbindSystemConflict(_ conflict: HotkeyConflict) async -> HotkeyUnbindResult {
        unboundConflictIDs.append(conflict.id)
        if shouldAutoUnbindSucceed {
            systemConflictsByCombo.removeValue(forKey: conflict.combo)
            if let symID = conflict.symbolicHotKeyID {
                presets = presets.map { item in
                    guard item.id == symID else { return item }
                    return MacOSScreenshotPresetStatus(
                        id: item.id,
                        name: item.name,
                        combo: item.combo,
                        suggestedAction: item.suggestedAction,
                        isSystemEnabled: false,
                        conflict: nil
                    )
                }
            }
            recomputeStatuses()
            return .success(message: "Disabled macOS shortcut \(conflict.combo.displayString).")
        } else {
            return .requiresManualSteps(
                reason: unbindFailureReason,
                tutorialSteps: unbindFailureSteps,
                settingsURL: conflict.systemSettingsURL
            )
        }
    }

    func restoreDisabledSystemShortcut(symbolicHotKeyID: Int) async -> Bool {
        restoredSymbolicIDs.append(symbolicHotKeyID)
        return restoreShouldSucceed
    }

    func probeMacOSScreenshotShortcuts() -> [MacOSScreenshotPresetStatus] {
        presets
    }

    private func recomputeStatuses() {
        statuses.removeAll()
        cachedExternalConflictsByCombo.removeAll()
        for action in HotkeyAction.allCases {
            guard let combo = registeredMapping[action] else {
                statuses[action] = .unassigned
                continue
            }
            if let sysConflict = systemConflictsByCombo[combo] {
                statuses[action] = .conflict(sysConflict)
            } else if let extConflict = externalConflictsByCombo[combo] {
                cachedExternalConflictsByCombo[combo] = extConflict
                statuses[action] = .conflict(extConflict)
            } else if let internalConflict = detectConflicts(
                for: combo,
                excluding: action,
                currentMapping: registeredMapping
            ).first {
                statuses[action] = .conflict(internalConflict)
            } else {
                statuses[action] = .registered
            }
        }
    }
}

// MARK: - Window Bounds & Hotkey Conflict UI Regression Tests

@MainActor
final class PreferencesHotkeyConflictUITests: XCTestCase {
    private var previousLanguage: AppLanguage = .system
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var preferencesStore: PreferencesStore!
    private var baseCoordinator: AppCoordinator!
    private var mockHotkeys: MockGlobalHotkeyManager!
    private var mockedSystemServices: SystemModuleServices!

    override func setUp() async throws {
        previousLanguage = LocalizationManager.shared.preferredLanguage
        suiteName = "com.jiest.tests.ui.hotkeyconflict.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        preferencesStore = PreferencesStore(userDefaults: defaults)
        baseCoordinator = AppBootstrap.makeCoordinator(preferencesStore: preferencesStore)
        baseCoordinator.start(isUnitTestHost: true)

        mockHotkeys = MockGlobalHotkeyManager()
        let baseSys = baseCoordinator.systemServices
        mockedSystemServices = SystemModuleServices(
            hotkeys: mockHotkeys,
            exportClipboard: baseSys.exportClipboard,
            s3Upload: baseSys.s3Upload,
            sessionHistory: baseSys.sessionHistory,
            library: baseSys.library,
            urlRouter: baseSys.urlRouter,
            launchAtLogin: baseSys.launchAtLogin
        )
    }

    override func tearDown() async throws {
        baseCoordinator.systemServices.hotkeys.unregisterAll()
        if let manager = baseCoordinator.uiServices.editorWindows as? EditorWindowManager {
            manager.activeEditorController?.close()
            manager.preferencesController?.close()
            manager.uploadsController?.close()
            manager.permissionController?.close()
        }
        LocalizationManager.shared.apply(language: previousLanguage)
        defaults.removePersistentDomain(forName: suiteName)
        mockedSystemServices = nil
        mockHotkeys = nil
        baseCoordinator = nil
        preferencesStore = nil
        defaults = nil
        suiteName = nil
    }

    private func makeViewModel(initialTab: PreferencesTab = .hotkeys) -> PreferencesViewModel {
        PreferencesViewModel(
            initialTab: initialTab,
            preferencesStore: preferencesStore,
            tools: baseCoordinator.toolsServices,
            system: mockedSystemServices,
            coordinator: baseCoordinator
        )
    }

    private func makeMacOSAreaScreenshotConflict() -> (combo: KeyCombo, conflict: HotkeyConflict, preset: MacOSScreenshotPresetStatus) {
        let combo = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
        let conflict = HotkeyConflict(
            id: "macos-30",
            combo: combo,
            source: .macOSSystemShortcut(
                symbolicHotKeyID: 30,
                name: "Save picture of selected area as a file",
                category: "Screenshots",
                settingsPath: "System Settings → Keyboard → Keyboard Shortcuts → Screenshots"
            ),
            canAutoUnbind: true,
            summary: "Occupied by macOS Screenshots",
            detail: "macOS intercepts ⇧⌘4 before Jiest receives it.",
            tutorialSteps: [
                "Open System Settings → Keyboard → Keyboard Shortcuts…",
                "Select Screenshots and uncheck 'Save picture of selected area as a file'.",
                "Return to Jiest and click Re-check."
            ],
            systemSettingsURL: settingsURL
        )
        let preset = MacOSScreenshotPresetStatus(
            id: 30,
            name: "Save picture of selected area as a file",
            combo: combo,
            suggestedAction: .captureArea,
            isSystemEnabled: true,
            conflict: conflict
        )
        return (combo, conflict, preset)
    }

    // MARK: - 1. Window Content Size & Zero Titlebar Top Clipping Regression Tests

    func testTitledWindowsPreserveExactContentBoundsWithoutTitlebarShrinkage() throws {
        let prefsController = PreferencesWindowController(
            initialTab: .general,
            preferencesStore: preferencesStore,
            tools: baseCoordinator.toolsServices,
            system: mockedSystemServices,
            coordinator: baseCoordinator
        )
        defer { prefsController.close() }

        let prefsWindow = try XCTUnwrap(prefsController.window)
        let prefsContent = try XCTUnwrap(prefsWindow.contentView)
        XCTAssertEqual(prefsContent.bounds.width, PreferencesWindowController.defaultContentSize.width, accuracy: 1.0)
        XCTAssertEqual(prefsContent.bounds.height, PreferencesWindowController.defaultContentSize.height, accuracy: 1.0)
        XCTAssertEqual(prefsWindow.contentLayoutRect.height, PreferencesWindowController.defaultContentSize.height, accuracy: 1.0)
        XCTAssertGreaterThan(prefsWindow.frame.height, prefsContent.bounds.height)
        XCTAssertFalse(prefsWindow.styleMask.contains(.fullSizeContentView))

        let uploadsController = UploadsWindowController(
            system: mockedSystemServices,
            coordinator: baseCoordinator
        )
        defer { uploadsController.close() }

        let uploadsWindow = try XCTUnwrap(uploadsController.window)
        let uploadsContent = try XCTUnwrap(uploadsWindow.contentView)
        XCTAssertEqual(uploadsContent.bounds.width, UploadsWindowController.defaultContentSize.width, accuracy: 1.0)
        XCTAssertEqual(uploadsContent.bounds.height, UploadsWindowController.defaultContentSize.height, accuracy: 1.0)
        XCTAssertGreaterThan(uploadsWindow.frame.height, uploadsContent.bounds.height)

        let permController = PermissionOnboardingWindowController(
            missingScreenRecording: true,
            missingAccessibility: true,
            preferencesStore: preferencesStore,
            coordinator: baseCoordinator
        )
        defer { permController.close() }

        let permWindow = try XCTUnwrap(permController.window)
        let permContent = try XCTUnwrap(permWindow.contentView)
        XCTAssertEqual(permContent.bounds.width, PermissionOnboardingWindowController.defaultContentSize.width, accuracy: 1.0)
        XCTAssertEqual(permContent.bounds.height, PermissionOnboardingWindowController.defaultContentSize.height, accuracy: 1.0)
        XCTAssertGreaterThan(permWindow.frame.height, permContent.bounds.height)
    }

    // MARK: - 2. Internal Jiest Hotkey Conflict & One-Click Replace

    func testInternalConflictDetectedBeforeCommitAndResolvedInOneClick() throws {
        let vm = makeViewModel()
        let combo = KeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: [.command, .option])

        // First assign ⌥⌘O to Instant OCR
        vm.attemptAssignHotkey(combo, for: .instantOCR)
        XCTAssertEqual(vm.preferences.hotkeys[.instantOCR], combo)
        XCTAssertEqual(vm.registrationStatus(for: .instantOCR), .registered)
        XCTAssertNil(vm.primaryConflict(for: .instantOCR))

        // Attempting to assign the same combo to Capture Area surfaces a pending internal conflict without silently clobbering
        vm.attemptAssignHotkey(combo, for: .captureArea)
        XCTAssertEqual(vm.preferences.hotkeys[.instantOCR], combo)
        XCTAssertNil(vm.preferences.hotkeys[.captureArea])
        XCTAssertTrue(vm.isPendingConflict(for: .captureArea))

        let conflict = try XCTUnwrap(vm.primaryConflict(for: .captureArea))
        XCTAssertEqual(conflict.source, .internalAction(.instantOCR))
        XCTAssertTrue(vm.conciseConflictLabel(for: conflict).contains(HotkeyAction.instantOCR.displayName))

        // One-click unbind & replace moves ⌥⌘O cleanly from Instant OCR to Capture Area
        vm.resolveInternalConflictAndAssign(action: .captureArea, conflict: conflict)
        XCTAssertNil(vm.preferences.hotkeys[.instantOCR])
        XCTAssertEqual(vm.preferences.hotkeys[.captureArea], combo)
        XCTAssertFalse(vm.isPendingConflict(for: .captureArea))
        XCTAssertNil(vm.primaryConflict(for: .captureArea))
        XCTAssertEqual(vm.registrationStatus(for: .captureArea), .registered)
        XCTAssertEqual(vm.unbindBanner?.isError, false)
    }

    // MARK: - 3. macOS System Shortcut Conflict, One-Click Unbind & Undo Restore

    func testMacOSSystemShortcutConflictAutoUnbindSucceedsAndSupportsRestore() async throws {
        let (combo, conflict, preset) = makeMacOSAreaScreenshotConflict()
        mockHotkeys.systemConflictsByCombo[combo] = conflict
        mockHotkeys.presets = [preset]
        mockHotkeys.shouldAutoUnbindSucceed = true

        let vm = makeViewModel()
        XCTAssertEqual(vm.macOSScreenshotPresets.count, 1)
        XCTAssertTrue(vm.macOSScreenshotPresets[0].isSystemEnabled)

        // Picking ⇧⌘4 for Capture Area exposes the macOS system conflict immediately
        vm.attemptAssignHotkey(combo, for: .captureArea)
        let surfaced = try XCTUnwrap(vm.primaryConflict(for: .captureArea))
        XCTAssertEqual(surfaced.symbolicHotKeyID, 30)
        XCTAssertTrue(surfaced.canAutoUnbind)
        XCTAssertNil(vm.preferences.hotkeys[.captureArea])

        // One-click system unbind disables symbolic hotkey 30, binds ⇧⌘4, registers cleanly, and offers Restore undo
        let result = await vm.unbindSystemConflictAndAssign(conflict: surfaced, for: .captureArea)
        guard case .success = result else {
            return XCTFail("Expected .success unbind result, got \(result)")
        }
        XCTAssertEqual(mockHotkeys.unboundConflictIDs, ["macos-30"])
        XCTAssertEqual(vm.preferences.hotkeys[.captureArea], combo)
        XCTAssertEqual(vm.registrationStatus(for: .captureArea), .registered)
        XCTAssertNil(vm.primaryConflict(for: .captureArea))
        XCTAssertEqual(vm.unbindBanner?.isError, false)
        XCTAssertEqual(vm.unbindBanner?.restorableSymbolicHotKeyID, 30)
        XCTAssertEqual(vm.macOSScreenshotPresets.first?.isSystemEnabled, false)

        // Clicking "恢复系统原热键" restores symbolic hotkey 30 cleanly
        let restored = await vm.restoreSystemShortcut(symbolicHotKeyID: 30, name: preset.name)
        XCTAssertTrue(restored)
        XCTAssertEqual(mockHotkeys.restoredSymbolicIDs, [30])
        XCTAssertEqual(vm.unbindBanner?.isError, false)
        XCTAssertNil(vm.unbindBanner?.restorableSymbolicHotKeyID)
    }

    // MARK: - 4. macOS System Unbind Fallback -> Opens Step-by-Step Tutorial Sheet

    func testMacOSSystemUnbindManualFallbackOpensTutorialSheetAndSettings() async throws {
        let (combo, conflict, preset) = makeMacOSAreaScreenshotConflict()
        mockHotkeys.systemConflictsByCombo[combo] = conflict
        mockHotkeys.presets = [preset]
        mockHotkeys.shouldAutoUnbindSucceed = false

        let vm = makeViewModel()
        vm.suppressSystemURLOpenInTests = false

        await vm.takeOverMacOSScreenshotPreset(preset)

        XCTAssertNil(vm.preferences.hotkeys[.captureArea])
        let guide = try XCTUnwrap(vm.activeConflictGuide)
        XCTAssertEqual(guide.targetAction, .captureArea)
        XCTAssertEqual(guide.conflict, conflict)
        XCTAssertEqual(guide.manualFallbackReason, mockHotkeys.unbindFailureReason)
        XCTAssertEqual(guide.effectiveTutorialSteps, mockHotkeys.unbindFailureSteps)
        XCTAssertEqual(vm.unbindBanner?.isError, true)

        vm.openSystemKeyboardShortcutsSettings(url: nil)
        XCTAssertEqual(mockHotkeys.openSettingsCallCount, 1)
    }

    // MARK: - 5. External App Conflict -> Tutorial Guide & Re-check Recovery Flow

    func testExternalAppConflictSurfacesGuideAndRecoversOnRecheck() throws {
        let combo = KeyCombo(keyCode: UInt32(kVK_ANSI_6), modifiers: [.command, .shift])
        let extConflict = HotkeyConflict(
            id: "external-cleanshot",
            combo: combo,
            source: .externalApp(suspectedAppName: "CleanShot X", osStatus: -9878),
            canAutoUnbind: false,
            summary: "Occupied by CleanShot X",
            detail: "Another app (CleanShot X) already holds ⇧⌘6.",
            tutorialSteps: [
                "Open CleanShot X preferences and clear or change ⇧⌘6.",
                "Return to Jiest and click Re-check."
            ]
        )
        mockHotkeys.externalConflictsByCombo[combo] = extConflict

        let vm = makeViewModel()

        // Assigning combo triggers Carbon registration -> external conflict surfaces immediately
        vm.attemptAssignHotkey(combo, for: .captureScrollingDown)
        XCTAssertEqual(vm.preferences.hotkeys[.captureScrollingDown], combo)
        let surfaced = try XCTUnwrap(vm.primaryConflict(for: .captureScrollingDown))
        XCTAssertEqual(surfaced.source, .externalApp(suspectedAppName: "CleanShot X", osStatus: -9878))
        XCTAssertFalse(surfaced.canAutoUnbind)
        XCTAssertTrue(vm.conciseConflictLabel(for: surfaced).contains("CleanShot X"))

        // Open step-by-step tutorial guide
        vm.openConflictGuide(for: .captureScrollingDown, conflict: surfaced)
        XCTAssertEqual(vm.activeConflictGuide?.targetAction, .captureScrollingDown)
        XCTAssertEqual(vm.activeConflictGuide?.effectiveTutorialSteps.count, 2)

        // Re-checking while CleanShot X still holds the shortcut probes Carbon again, reports false & keeps guide open
        let registersBeforeFailRecheck = mockHotkeys.registerCallCount
        XCTAssertFalse(vm.recheckConflictAndRetry(for: .captureScrollingDown, targetCombo: combo))
        XCTAssertGreaterThan(mockHotkeys.registerCallCount, registersBeforeFailRecheck)
        XCTAssertNotNil(vm.activeConflictGuide?.manualFallbackReason)
        XCTAssertEqual(vm.unbindBanner?.isError, true)

        // Simulate user releasing the shortcut in CleanShot X (cached external conflict is STILL present in detectConflicts
        // until registerHotkeys runs again, mirroring real GlobalHotkeyManager!) -> re-check MUST NOT deadlock!
        mockHotkeys.externalConflictsByCombo.removeValue(forKey: combo)
        XCTAssertFalse(
            mockHotkeys.detectConflicts(
                for: combo,
                excluding: .captureScrollingDown,
                currentMapping: vm.preferences.hotkeys
            ).isEmpty
        )
        let registersBeforeSuccessRecheck = mockHotkeys.registerCallCount
        XCTAssertTrue(vm.recheckConflictAndRetry(for: .captureScrollingDown, targetCombo: combo))
        XCTAssertGreaterThan(mockHotkeys.registerCallCount, registersBeforeSuccessRecheck)
        XCTAssertNil(vm.activeConflictGuide)
        XCTAssertNil(vm.primaryConflict(for: .captureScrollingDown))
        XCTAssertEqual(vm.registrationStatus(for: .captureScrollingDown), .registered)
        XCTAssertEqual(vm.unbindBanner?.isError, false)
    }

    // MARK: - 6. Hotkey Conflict Labels & Banners Localize Dynamically Across All 3 Languages

    func testHotkeyConflictMessagesLocalizeAcrossEnglishSimplifiedAndTraditionalChinese() throws {
        let vm = makeViewModel()
        let combo = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])

        let internalConflict = HotkeyConflict(
            id: "internal-test",
            combo: combo,
            source: .internalAction(.instantOCR),
            canAutoUnbind: true,
            summary: "internal",
            detail: "internal",
            tutorialSteps: []
        )
        let macOSConflict = HotkeyConflict(
            id: "macos-test",
            combo: combo,
            source: .macOSSystemShortcut(
                symbolicHotKeyID: 30,
                name: "Area Screenshot",
                category: "Screenshots",
                settingsPath: "System Settings"
            ),
            canAutoUnbind: true,
            summary: "macos",
            detail: "macos",
            tutorialSteps: []
        )
        let externalConflict = HotkeyConflict(
            id: "ext-test",
            combo: combo,
            source: .externalApp(suspectedAppName: "Raycast", osStatus: -9878),
            canAutoUnbind: false,
            summary: "ext",
            detail: "ext",
            tutorialSteps: []
        )

        vm.setAppLanguage(.english)
        XCTAssertEqual(vm.conciseConflictLabel(for: internalConflict), "Conflicts with \"Instant Text/QR Recognition\"")
        XCTAssertEqual(vm.conciseConflictLabel(for: macOSConflict), "Used by macOS \"Area Screenshot\"")
        XCTAssertEqual(vm.conciseConflictLabel(for: externalConflict), "Likely used by \"Raycast\"")

        vm.setAppLanguage(.simplifiedChinese)
        XCTAssertEqual(vm.conciseConflictLabel(for: internalConflict), "与「即时文字/二维码识别」冲突")
        XCTAssertEqual(vm.conciseConflictLabel(for: macOSConflict), "已被 macOS「Area Screenshot」占用")
        XCTAssertEqual(vm.conciseConflictLabel(for: externalConflict), "可能已被「Raycast」占用")

        vm.setAppLanguage(.traditionalChinese)
        XCTAssertEqual(vm.conciseConflictLabel(for: internalConflict), "與「即時文字/QR 碼辨識」衝突")
        XCTAssertEqual(vm.conciseConflictLabel(for: macOSConflict), "已被 macOS「Area Screenshot」佔用")
        XCTAssertEqual(vm.conciseConflictLabel(for: externalConflict), "可能已被「Raycast」佔用")
    }
}
