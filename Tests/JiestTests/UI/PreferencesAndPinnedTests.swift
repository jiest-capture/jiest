import AppKit
import Carbon.HIToolbox
import CoreGraphics
import SwiftUI
import XCTest
@testable import Jiest

@MainActor
final class PreferencesAndPinnedTests: XCTestCase {
    private var previousLanguage: AppLanguage = .system
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var preferencesStore: PreferencesStore!
    private var coordinator: AppCoordinator!

    override func setUp() async throws {
        previousLanguage = LocalizationManager.shared.preferredLanguage
        suiteName = "com.jiest.tests.ui.prefspin.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        preferencesStore = PreferencesStore(userDefaults: defaults)
        coordinator = AppBootstrap.makeCoordinator(preferencesStore: preferencesStore)
        coordinator.start(isUnitTestHost: true)
    }

    override func tearDown() async throws {
        coordinator.systemServices.hotkeys.unregisterAll()
        coordinator.uiServices.pinnedWindows.closeAllPinnedWindows()
        if let manager = coordinator.uiServices.editorWindows as? EditorWindowManager {
            manager.preferencesController?.close()
            manager.uploadsController?.close()
            manager.permissionController?.close()
        }
        LocalizationManager.shared.apply(language: previousLanguage)
        defaults.removePersistentDomain(forName: suiteName)
        coordinator = nil
        preferencesStore = nil
        defaults = nil
        suiteName = nil
    }

    private func makeTestImage(width: Int = 240, height: Int = 160) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(BSColor.annotationOrange.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    // MARK: - Shortcut Recorder Validation, Formatting & Conflict Detection

    func testShortcutFormattingValidationAndConflictDetection() {
        // Bare letter without modifiers is rejected for global hotkeys
        let bareA = KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: [])
        XCTAssertFalse(ShortcutFormatting.isValidGlobalShortcut(bareA))

        // Modifier-only key code is rejected
        let onlyCmd = KeyCombo(keyCode: UInt32(kVK_Command), modifiers: [.command])
        XCTAssertFalse(ShortcutFormatting.isValidGlobalShortcut(onlyCmd))

        // Bare Escape without modifiers is rejected
        let bareEsc = KeyCombo(keyCode: UInt32(kVK_Escape), modifiers: [])
        XCTAssertFalse(ShortcutFormatting.isValidGlobalShortcut(bareEsc))

        // Standalone Function key is accepted
        let f6 = KeyCombo(keyCode: UInt32(kVK_F6), modifiers: [])
        XCTAssertTrue(ShortcutFormatting.isValidGlobalShortcut(f6))
        XCTAssertEqual(f6.displayString, "F6")

        // Standard modifier + key combo is accepted & maps to NSMenuItem equivalents
        let cmdShift4 = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        XCTAssertTrue(ShortcutFormatting.isValidGlobalShortcut(cmdShift4))
        XCTAssertEqual(cmdShift4.displayString, "⇧⌘4")
        let menuEq = ShortcutFormatting.menuKeyEquivalent(for: cmdShift4)
        XCTAssertEqual(menuEq.keyEquivalent, "4")
        XCTAssertEqual(menuEq.modifiers, [.command, .shift])

        // Conflict detection identifies overlapping assignments
        let mapping: [HotkeyAction: KeyCombo] = [
            .captureArea: cmdShift4,
            .captureFullscreen: cmdShift4,
            .instantOCR: f6
        ]
        let conflicts = ShortcutFormatting.conflictingActions(in: mapping)
        XCTAssertEqual(conflicts[.captureArea], [.captureFullscreen])
        XCTAssertEqual(conflicts[.captureFullscreen], [.captureArea])
        XCTAssertNil(conflicts[.instantOCR])
    }

    // MARK: - Preferences Round-Trip Persistence

    func testPreferencesViewModelRoundTripsAcrossAllFourTabs() throws {
        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        manager.openPreferences(initialTab: .general)
        let prefsController = try XCTUnwrap(manager.preferencesController)
        let vm = prefsController.viewModel
        XCTAssertEqual(vm.selectedTab, .general)

        // Tab 1: General
        XCTAssertTrue(vm.preferences.afterCaptureActions.contains(.copy))
        vm.setAppLanguage(.traditionalChinese)
        vm.mutate {
            $0.areaCaptureMode = .legacy
            $0.includeCursor = true
            $0.areaPostAction = .thumbnail
            $0.thumbnailClosingMode = .manually
            $0.escHideCopyImage = true
            $0.escHideSaveImage = true
            $0.measurementUnit = .points
            $0.defaultColorFormat = .hsl
            $0.snapToObjects = false
            $0.primaryOCRLanguage = "ja-JP"
            $0.ocrRemoveLineBreaks = true
        }
        vm.setAfterCaptureFlag(.copy, enabled: false)
        vm.setAfterCaptureFlag(.save, enabled: true)

        // Tab 2: Save & Export
        vm.selectedTab = .saveAndExport
        vm.mutate {
            $0.saveFolderPath = "/tmp/jiest-test-saves"
            $0.saveFormat = .webp
            $0.lossyQuality = 0.90
            $0.downscaleRetinaTo1x = true
            $0.s3UploadConfig.isEnabled = true
            $0.s3UploadConfig.endpointURL = "https://s3.example.com"
            $0.s3UploadConfig.bucket = "shots"
            $0.s3UploadConfig.accessKeyID = "AKIAEXAMPLE"
        }
        vm.appendFilenameToken("-%Q-%n")
        XCTAssertTrue(vm.filenameLivePreview.hasSuffix(".webp"))
        XCTAssertTrue(vm.filenameLivePreview.contains("Safari"))

        // Tab 3: Hotkeys (captureAnyWindow merged into captureArea -> 18 actions)
        XCTAssertEqual(HotkeyAction.allCases.count, 18)
        vm.selectedTab = .hotkeys
        let combo1 = KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift])
        let combo2 = KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift])
        vm.setHotkey(combo1, for: .captureFullscreen)
        vm.setHotkey(combo2, for: .captureArea)
        XCTAssertNotNil(vm.conflictDescription(for: .captureFullscreen))
        XCTAssertNotNil(vm.conflictDescription(for: .captureArea))
        vm.setHotkey(nil, for: .captureArea)
        XCTAssertNil(vm.conflictDescription(for: .captureFullscreen))
        XCTAssertFalse(HotkeyAction.allCases.contains { coordinator.systemServices.hotkeys.isRegistered($0) })

        // Tab 4: Advanced
        vm.selectedTab = .advanced
        vm.mutate {
            $0.scrollingSpeedLevel = 3
            $0.scrollingMaxHeight = 35_000
            $0.manualScrollingMode = true
            $0.enableDeeplinks = true
        }
        vm.selectWindowBackgroundKind(.solidColor)
        vm.updateWindowSolidHex("#112233")
        XCTAssertEqual(vm.selectedWindowBackgroundKind, .solidColor)

        // Reload fresh PreferencesStore from the same UserDefaults suite to verify full persistence!
        let reloaded = PreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.preferences.appLanguage, .traditionalChinese)
        XCTAssertEqual(reloaded.preferences.areaCaptureMode, .legacy)
        XCTAssertTrue(reloaded.preferences.includeCursor)
        XCTAssertFalse(reloaded.preferences.afterCaptureActions.contains(.copy))
        XCTAssertTrue(reloaded.preferences.afterCaptureActions.contains(.save))
        XCTAssertEqual(reloaded.preferences.areaPostAction, .thumbnail)
        XCTAssertEqual(reloaded.preferences.thumbnailClosingMode, .manually)
        XCTAssertTrue(reloaded.preferences.escHideCopyImage)
        XCTAssertEqual(reloaded.preferences.primaryOCRLanguage, "ja-JP")
        XCTAssertTrue(reloaded.preferences.ocrRemoveLineBreaks)
        XCTAssertEqual(reloaded.preferences.saveFolderPath, "/tmp/jiest-test-saves")
        XCTAssertEqual(reloaded.preferences.saveFormat, .webp)
        XCTAssertEqual(reloaded.preferences.lossyQuality, 0.90, accuracy: 0.001)
        XCTAssertTrue(reloaded.preferences.downscaleRetinaTo1x)
        XCTAssertTrue(reloaded.preferences.s3UploadConfig.isConfigured)
        XCTAssertEqual(reloaded.preferences.hotkeys[.captureFullscreen], combo1)
        XCTAssertNil(reloaded.preferences.hotkeys[.captureArea])
        XCTAssertEqual(reloaded.preferences.scrollingSpeedLevel, 3)
        XCTAssertEqual(reloaded.preferences.scrollingMaxHeight, 35_000)
        XCTAssertTrue(reloaded.preferences.manualScrollingMode)
        XCTAssertEqual(reloaded.preferences.windowSolidBackgroundHex, "#112233")
        XCTAssertEqual(reloaded.preferences.effectiveWindowBackgroundStyle, .solidColor(hex: "#112233"))
        XCTAssertTrue(reloaded.preferences.enableDeeplinks)

        // Reset All Preferences restores defaults (including auto-copy ON)
        vm.resetAllPreferences()
        XCTAssertEqual(preferencesStore.preferences, AppPreferences())
        XCTAssertTrue(preferencesStore.preferences.afterCaptureActions.contains(.copy))
    }

    private func makePrivacyViewModel() -> PreferencesViewModel {
        PreferencesViewModel(
            initialTab: .privacy, preferencesStore: preferencesStore, tools: coordinator.toolsServices,
            system: coordinator.systemServices, coordinator: coordinator
        )
    }

    func testPresidioTogglePersistsIndependentlyOfAutomaticRedactionAndCategories() {
        let vm = makePrivacyViewModel()
        var expected = AutoRedactionConfig(enabledKinds: [.email, .httpSessionHeaders], concealMode: .blur)
        vm.mutate { $0.autoRedactionConfig = expected }
        XCTAssertFalse(vm.preferences.autoRedactionConfig.useRustPresidioKernel)

        vm.mutate { $0.autoRedactionConfig.useRustPresidioKernel = true }
        expected.useRustPresidioKernel = true
        XCTAssertEqual(PreferencesStore(userDefaults: defaults).preferences.autoRedactionConfig, expected)

        vm.mutate {
            $0.autoRedactionConfig.autoRedactOnCapture = true
            $0.autoRedactionConfig.enabledKinds.remove(.email)
        }
        XCTAssertTrue(vm.preferences.autoRedactionConfig.useRustPresidioKernel)
        vm.mutate { $0.autoRedactionConfig.useRustPresidioKernel = false }
        expected = AutoRedactionConfig(autoRedactOnCapture: true, enabledKinds: [.httpSessionHeaders], concealMode: .blur)
        XCTAssertEqual(PreferencesStore(userDefaults: defaults).preferences.autoRedactionConfig, expected)
    }

    func testChineseAIMigratesWithoutChangingExistingRuleSelection() throws {
        let old = Data(#"{"kindSchema":3,"enabledKinds":["phone"],"useRustPresidioKernel":true}"#.utf8)
        var config = try JSONDecoder().decode(AutoRedactionConfig.self, from: old)
        XCTAssertEqual(config, AutoRedactionConfig(useRustPresidioKernel: true, enabledKinds: [.phone]))
        XCTAssertFalse(config.useChineseAI)
        XCTAssertEqual(config.chineseAIMask, 0)
        config.useChineseAI = true
        XCTAssertEqual(config.chineseAIMask, 7)
    }

    func testChineseAIPersistsAllMasksIndependentlyOfRulesAndMasterSwitch() {
        let vm = makePrivacyViewModel()
        for mask in UInt8(0)...7 {
            var config = AutoRedactionConfig(
                useRustPresidioKernel: mask.isMultiple(of: 2),
                useChineseAI: true,
                chineseAIPerson: mask & 1 != 0,
                chineseAIOrganization: mask & 2 != 0,
                chineseAIAddress: mask & 4 != 0,
                enabledKinds: []
            )
            vm.mutate { $0.autoRedactionConfig = config }
            XCTAssertEqual(vm.preferences.autoRedactionConfig.chineseAIMask, mask)
            XCTAssertEqual(PreferencesStore(userDefaults: defaults).preferences.autoRedactionConfig, config)
            vm.mutate { $0.autoRedactionConfig.useChineseAI = false }
            config.useChineseAI = false
            let reloaded = PreferencesStore(userDefaults: defaults).preferences.autoRedactionConfig
            XCTAssertEqual(reloaded.chineseAIMask, 0)
            XCTAssertEqual(reloaded, config)
            vm.mutate { $0.autoRedactionConfig.useChineseAI = true }
            XCTAssertEqual(vm.preferences.autoRedactionConfig.chineseAIMask, mask)
        }
    }

    func testChineseAIHasLocalizedControlsAndUniqueSearchTargets() throws {
        let vm = makePrivacyViewModel()
        for language in ResolvedAppLanguage.allCases {
            let bundle = try XCTUnwrap(LocalizationManager.shared.exactBundle(for: language))
            for key in ["redact.group.chinese_ai", "redact.kind.chinese_person", "redact.kind.chinese_organization",
                        "redact.kind.address", "preferences.redaction.chinese_ai_hint"] {
                XCTAssertNotEqual(bundle.localizedString(forKey: key, value: nil, table: nil), key)
            }
        }
        for (query, target) in [
            ("HanLP", "chinese_ai"), ("中文 姓名", "chinesePerson"),
            ("中文 機構", "chineseOrganization"), ("Chinese AI address", "chineseAddress")
        ] {
            let item = try XCTUnwrap(vm.matchingSearchItems(for: query).first)
            XCTAssertEqual(item.id, "privacy.redaction.\(target)")
            XCTAssertEqual(item.tab, .privacy)
            XCTAssertEqual(item.sectionID, "privacy.redaction")
        }
    }

    func testCustomRedactionRuleDraftValidationEncryptedPersistenceAndAutoRelock() async throws {
        let vm = makePrivacyViewModel()
        vm.startCreatingCustomRedactionRule()
        var rule = try XCTUnwrap(vm.editingCustomRedactionRule)
        XCTAssertEqual(rule.name, "")
        XCTAssertEqual(rule.pattern, "")
        XCTAssertTrue(rule.isEnabled)
        XCTAssertTrue(rule.isCaseInsensitive)
        rule.name = "Order"
        rule.pattern = #"Order-\d+"#
        let saved = await vm.saveCustomRedactionRule(rule)
        XCTAssertTrue(saved)
        XCTAssertNil(vm.editingCustomRedactionRule)
        XCTAssertEqual(vm.unlockedCustomRedactionRules, [rule])

        vm.startEditingCustomRedactionRule(rule)
        XCTAssertEqual(vm.editingCustomRedactionRule, rule)
        let before = vm.unlockedCustomRedactionRules
        var invalid = rule
        invalid.pattern = "("
        let invalidSyntax = await vm.saveCustomRedactionRule(invalid)
        XCTAssertFalse(invalidSyntax)
        invalid.pattern = ".*"
        let invalidEmptyMatch = await vm.saveCustomRedactionRule(invalid)
        XCTAssertFalse(invalidEmptyMatch)
        invalid = rule
        invalid.name = "  "
        let invalidName = await vm.saveCustomRedactionRule(invalid)
        XCTAssertFalse(invalidName)
        XCTAssertEqual(vm.unlockedCustomRedactionRules, before)
        XCTAssertNotNil(vm.editingCustomRedactionRule)
        vm.cancelEditingCustomRedactionRule()
        XCTAssertNil(vm.editingCustomRedactionRule)

        vm.startEditingCustomRedactionRule(rule)
        rule.pattern = #"Order-\d{5}"#
        rule.isCaseInsensitive = false
        let updated = await vm.saveCustomRedactionRule(rule)
        XCTAssertTrue(updated)
        XCTAssertEqual(vm.unlockedCustomRedactionRules, [rule])

        let toggled = await vm.toggleCustomRedactionRule(id: rule.id)
        XCTAssertTrue(toggled)
        rule.isEnabled = false
        XCTAssertEqual(vm.unlockedCustomRedactionRules, [rule])
        XCTAssertEqual(try coordinator.systemServices.redactionRulesVault.requireRuntimePayload().customRedactionRules, [rule])

        // Switching away from Privacy tab immediately re-locks editor view while runtime rules stay active.
        vm.selectedTab = .general
        XCTAssertEqual(vm.privacyVaultEditorState, .locked)
        XCTAssertTrue(vm.unlockedCustomRedactionRules.isEmpty)
        XCTAssertEqual(try coordinator.systemServices.redactionRulesVault.requireRuntimePayload().customRedactionRules, [rule])

        // Switching back stays locked until user unlocks with Touch ID.
        vm.selectedTab = .privacy
        XCTAssertEqual(vm.privacyVaultEditorState, .locked)
        let unlocked = await vm.unlockPrivacyVaultForViewing()
        XCTAssertTrue(unlocked)
        XCTAssertEqual(vm.unlockedCustomRedactionRules, [rule])

        let deleted = await vm.deleteCustomRedactionRule(id: rule.id)
        XCTAssertTrue(deleted)
        XCTAssertEqual(vm.privacyVaultEditorState, .empty)
        XCTAssertTrue(try coordinator.systemServices.redactionRulesVault.requireRuntimePayload().customRedactionRules.isEmpty)
    }

    func testCustomRedactionRuleLimitAllowsReplacingAnExistingRule() async throws {
        let vm = makePrivacyViewModel()
        let seedRules = (0..<49).map { CustomRedactionRule(name: "Rule \($0)", pattern: "A") }
        let seedResult = await coordinator.systemServices.redactionRulesVault.saveEditedPayload(
            RedactionRulesPayload(customRedactionRules: seedRules),
            preferencesStore: preferencesStore
        )
        if case .failure(let error) = seedResult {
            XCTFail("Expected seed save success, got \(error)")
        }

        var last = CustomRedactionRule(name: "Last", pattern: "B")
        let savedLast = await vm.saveCustomRedactionRule(last)
        XCTAssertTrue(savedLast)
        let savedExtra = await vm.saveCustomRedactionRule(.init(name: "Extra", pattern: "C"))
        XCTAssertFalse(savedExtra)
        last.pattern = "D"
        let replacedLast = await vm.saveCustomRedactionRule(last)
        XCTAssertTrue(replacedLast)
        XCTAssertEqual(vm.unlockedCustomRedactionRules.count, 50)
        XCTAssertEqual(vm.unlockedCustomRedactionRules.last, last)
    }

    func testCustomSensitiveKeywordsNormalizeLimitAndClear() async throws {
        let vm = makePrivacyViewModel()
        let boundary = String(repeating: "字", count: 64)
        let rawResult = await vm.applyCustomSensitiveKeywords("  Foo \r\n\n  \nAcme, Inc.\nfoo\n\(boundary)字\n\(boundary)\t\nFOO")
        let result = try XCTUnwrap(rawResult)
        XCTAssertEqual(result.applied, 3)
        XCTAssertEqual(result.removed, 3)
        XCTAssertEqual(vm.unlockedCustomSensitiveKeywords, ["Foo", "Acme, Inc.", boundary])

        let words = (0..<202).map { "word-\($0)" }
        let rawLimited = await vm.applyCustomSensitiveKeywords(words.joined(separator: "\n"))
        let limited = try XCTUnwrap(rawLimited)
        XCTAssertEqual(limited.applied, 200)
        XCTAssertEqual(limited.removed, 2)
        XCTAssertEqual(
            try coordinator.systemServices.redactionRulesVault.requireRuntimePayload().customSensitiveKeywords,
            Array(words.prefix(200))
        )
        let cleared = await vm.clearCustomSensitiveKeywords()
        XCTAssertTrue(cleared)
        XCTAssertTrue(try coordinator.systemServices.redactionRulesVault.requireRuntimePayload().customSensitiveKeywords.isEmpty)
    }

    func testCancelledAuthInPrivacyPreferencesPreservesDraftAndExposesError() async throws {
        let keyStore = InMemoryRedactionKeyStore()
        let vaultURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("jiest-prefs-cancel-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("redaction-rules.vault")
        defer { try? FileManager.default.removeItem(at: vaultURL.deletingLastPathComponent()) }

        let vault = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)
        let customSystem = SystemModuleServices(
            hotkeys: coordinator.systemServices.hotkeys,
            exportClipboard: coordinator.systemServices.exportClipboard,
            s3Upload: coordinator.systemServices.s3Upload,
            sessionHistory: coordinator.systemServices.sessionHistory,
            library: coordinator.systemServices.library,
            urlRouter: coordinator.systemServices.urlRouter,
            launchAtLogin: coordinator.systemServices.launchAtLogin,
            cloudUploadRouter: coordinator.systemServices.cloudUploadRouter,
            automationRuleEngine: coordinator.systemServices.automationRuleEngine,
            localIPC: coordinator.systemServices.localIPC,
            redactionRulesVault: vault
        )
        let vm = PreferencesViewModel(
            initialTab: .privacy,
            preferencesStore: preferencesStore,
            tools: coordinator.toolsServices,
            system: customSystem,
            coordinator: coordinator
        )

        vm.startCreatingCustomRedactionRule()
        var rule = try XCTUnwrap(vm.editingCustomRedactionRule)
        rule.name = "Token"
        rule.pattern = #"TOK-\d+"#

        await keyStore.setNextError(.authenticationCancelled)
        let savedWhenCancelled = await vm.saveCustomRedactionRule(rule)
        XCTAssertFalse(savedWhenCancelled)
        XCTAssertNotNil(vm.editingCustomRedactionRule, "Sheet must stay open when Touch ID is cancelled")
        XCTAssertEqual(vm.ruleEditorErrorMessage, RedactionVaultError.authenticationCancelled.localizedDescription)
        XCTAssertTrue(vm.unlockedCustomRedactionRules.isEmpty)

        // Retry saving succeeds.
        let savedOnRetry = await vm.saveCustomRedactionRule(rule)
        XCTAssertTrue(savedOnRetry)
        XCTAssertNil(vm.editingCustomRedactionRule)
        XCTAssertNil(vm.ruleEditorErrorMessage)
        XCTAssertEqual(vm.unlockedCustomRedactionRules, [rule])

        // Cancelling keyword apply returns nil and sets error message without clobbering existing rules.
        await keyStore.setNextError(.authenticationCancelled)
        let cancelledKeywords = await vm.applyCustomSensitiveKeywords("SecretA\nSecretB")
        XCTAssertNil(cancelledKeywords)
        XCTAssertEqual(vm.privacyVaultErrorMessage, RedactionVaultError.authenticationCancelled.localizedDescription)
        XCTAssertEqual(vm.unlockedCustomRedactionRules, [rule])
        XCTAssertTrue(vm.unlockedCustomSensitiveKeywords.isEmpty)
    }

    // MARK: - Pinned Window Manager Lifecycle

    func testPinnedWindowManagerLifecycleZoomOpacityAndClose() throws {
        let pinManager = try XCTUnwrap(coordinator.uiServices.pinnedWindows as? PinnedWindowManager)
        let img = makeTestImage(width: 240, height: 160)

        let id1 = pinManager.pinImage(img, scaleFactor: 2.0, initialFrame: nil, title: "Pin 1")
        let id2 = pinManager.pinImage(img, scaleFactor: 2.0, initialFrame: nil, title: "Pin 2")
        XCTAssertEqual(pinManager.pinnedWindowIDs, [id1, id2])

        let ctrl1 = try XCTUnwrap(pinManager.windowController(for: id1))
        XCTAssertEqual(ctrl1.window?.level, .floating)
        XCTAssertTrue(ctrl1.window?.collectionBehavior.contains(.canJoinAllSpaces) ?? false)

        // Zoom presets: 50%, 100%, 200% + clamping
        XCTAssertEqual(try XCTUnwrap(pinManager.zoomScale(for: id1)), 1.0, accuracy: 0.001)

        pinManager.setZoomScale(0.5, for: id1)
        XCTAssertEqual(try XCTUnwrap(pinManager.zoomScale(for: id1)), 0.5, accuracy: 0.001)
        XCTAssertEqual(ctrl1.viewModel.formattedZoomPercentage, "50%")

        pinManager.setZoomScale(1.0, for: id1)
        XCTAssertEqual(try XCTUnwrap(pinManager.zoomScale(for: id1)), 1.0, accuracy: 0.001)
        XCTAssertEqual(ctrl1.viewModel.formattedZoomPercentage, "100%")

        pinManager.setZoomScale(2.0, for: id1)
        XCTAssertEqual(try XCTUnwrap(pinManager.zoomScale(for: id1)), 2.0, accuracy: 0.001)
        XCTAssertEqual(ctrl1.viewModel.formattedZoomPercentage, "200%")

        pinManager.setZoomScale(10.0, for: id1)
        XCTAssertEqual(try XCTUnwrap(pinManager.zoomScale(for: id1)), PinnedFloatingWindowController.maxZoomScale, accuracy: 0.001)

        pinManager.setZoomScale(0.01, for: id1)
        XCTAssertEqual(try XCTUnwrap(pinManager.zoomScale(for: id1)), PinnedFloatingWindowController.minZoomScale, accuracy: 0.001)

        // Semi-transparent opacity toggle
        XCTAssertEqual(pinManager.isSemiTransparent(for: id1), false)
        XCTAssertEqual(ctrl1.window?.alphaValue ?? 0, 1.0, accuracy: 0.01)

        pinManager.toggleSemiTransparent(for: id1)
        XCTAssertEqual(pinManager.isSemiTransparent(for: id1), true)
        XCTAssertEqual(ctrl1.window?.alphaValue ?? 0, 0.5, accuracy: 0.01)

        pinManager.toggleSemiTransparent(for: id1)
        XCTAssertEqual(pinManager.isSemiTransparent(for: id1), false)
        XCTAssertEqual(ctrl1.window?.alphaValue ?? 0, 1.0, accuracy: 0.01)

        // Visibility toggle
        XCTAssertTrue(pinManager.arePinnedWindowsVisible)
        pinManager.togglePinnedWindowsVisibility()
        XCTAssertFalse(pinManager.arePinnedWindowsVisible)
        pinManager.togglePinnedWindowsVisibility()
        XCTAssertTrue(pinManager.arePinnedWindowsVisible)

        // Close single window
        pinManager.closePinnedWindow(id: id1)
        XCTAssertEqual(pinManager.pinnedWindowIDs, [id2])
        XCTAssertNil(pinManager.windowController(for: id1))

        // Close all windows
        pinManager.closeAllPinnedWindows()
        XCTAssertTrue(pinManager.pinnedWindowIDs.isEmpty)
        XCTAssertNil(pinManager.windowController(for: id2))
    }

    // MARK: - Live Language Switching Across Preferences, Windows, Menus, Pinned & Theme

    func testPreferencesLanguageSwitchingUpdatesAllWindowsMenusAndLocalizedStringsLive() throws {
        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        manager.openPreferences(initialTab: .general)
        let prefsController = try XCTUnwrap(manager.preferencesController)
        let vm = prefsController.viewModel

        let uploadsController = UploadsWindowController(
            system: coordinator.systemServices,
            coordinator: coordinator
        )
        defer { uploadsController.close() }

        let permissionController = PermissionOnboardingWindowController(
            missingScreenRecording: true,
            missingAccessibility: true,
            preferencesStore: preferencesStore,
            coordinator: coordinator
        )
        defer { permissionController.close() }

        let menuManager = try XCTUnwrap(coordinator.uiServices.menuBar as? MenuBarManager)
        menuManager.install(coordinator: coordinator)

        let pinManager = try XCTUnwrap(coordinator.uiServices.pinnedWindows as? PinnedWindowManager)
        let pinID = pinManager.pinImage(makeTestImage(), scaleFactor: 2.0, initialFrame: nil, title: nil)
        let pinController = try XCTUnwrap(pinManager.windowController(for: pinID))

        // 1. Switch to English live
        vm.setAppLanguage(.english)
        XCTAssertEqual(preferencesStore.preferences.appLanguage, .english)
        XCTAssertEqual(LocalizationManager.shared.preferredLanguage, .english)
        XCTAssertEqual(LocalizationManager.shared.resolvedLanguage, .english)
        XCTAssertEqual(prefsController.window?.title, "Jiest Preferences")
        XCTAssertEqual(uploadsController.window?.title, "Cloud Uploads")
        XCTAssertEqual(permissionController.window?.title, "Jiest Permissions")
        XCTAssertEqual(pinController.window?.title, "Pinned Window")
        XCTAssertTrue(menuManager.currentMenu.items.map(\.title).contains("Capture Area / Window"))
        XCTAssertTrue(menuManager.currentMenu.items.map(\.title).contains("Preferences…"))
        XCTAssertTrue(pinController.buildContextMenu().items.map(\.title).contains("Semi-transparent"))
        XCTAssertEqual(BSAppearanceMode.system.displayName, "System")
        XCTAssertEqual(BSTheme.backdropGradientPresets.first?.name, "Sunset")
        XCTAssertEqual(PreferencesViewModel.WindowBackgroundKind.solidColor.displayName, "Solid Color")
        XCTAssertEqual(PreferencesViewModel.templateTokens.first?.label, "Year")
        XCTAssertEqual(PreferencesViewModel.deeplinkExamples.first?.title, "Area Capture")
        XCTAssertEqual(PreferencesViewModel.quickShortcutPresets.first?.subtitle, "macOS Fullscreen")
        XCTAssertEqual(AppLanguage.system.pickerDisplayName(preferredLanguages: ["en-US"]), "Follow System (English)")

        // 2. Switch to Simplified Chinese live (without recreating any controller!)
        vm.setAppLanguage(.simplifiedChinese)
        XCTAssertEqual(preferencesStore.preferences.appLanguage, .simplifiedChinese)
        XCTAssertEqual(LocalizationManager.shared.preferredLanguage, .simplifiedChinese)
        XCTAssertEqual(LocalizationManager.shared.resolvedLanguage, .simplifiedChinese)
        XCTAssertEqual(prefsController.window?.title, "Jiest 偏好设置")
        XCTAssertEqual(uploadsController.window?.title, "云上传记录")
        XCTAssertEqual(permissionController.window?.title, "Jiest 权限设置")
        XCTAssertEqual(pinController.window?.title, "置顶贴图")
        XCTAssertTrue(menuManager.currentMenu.items.map(\.title).contains("区域 / 窗口截图"))
        XCTAssertTrue(menuManager.currentMenu.items.map(\.title).contains("偏好设置…"))
        XCTAssertTrue(pinController.buildContextMenu().items.map(\.title).contains("半透明"))
        XCTAssertEqual(BSAppearanceMode.system.displayName, "跟随系统")
        XCTAssertEqual(BSTheme.backdropGradientPresets.first?.name, "日落")
        XCTAssertEqual(PreferencesViewModel.WindowBackgroundKind.solidColor.displayName, "纯色")
        XCTAssertEqual(PreferencesViewModel.templateTokens.first?.label, "年")
        XCTAssertEqual(PreferencesViewModel.deeplinkExamples.first?.title, "区域截图")
        XCTAssertEqual(PreferencesViewModel.quickShortcutPresets.first?.subtitle, "macOS 全屏截图")
        XCTAssertEqual(AppLanguage.system.pickerDisplayName(preferredLanguages: ["zh-Hans-CN"]), "跟随系统（简体中文）")

        // 3. Switch to Traditional Chinese live
        vm.setAppLanguage(.traditionalChinese)
        XCTAssertEqual(preferencesStore.preferences.appLanguage, .traditionalChinese)
        XCTAssertEqual(LocalizationManager.shared.preferredLanguage, .traditionalChinese)
        XCTAssertEqual(LocalizationManager.shared.resolvedLanguage, .traditionalChinese)
        XCTAssertEqual(prefsController.window?.title, "Jiest 偏好設定")
        XCTAssertEqual(uploadsController.window?.title, "雲端上傳紀錄")
        XCTAssertEqual(permissionController.window?.title, "Jiest 權限設定")
        XCTAssertEqual(pinController.window?.title, "釘選視窗")
        XCTAssertTrue(menuManager.currentMenu.items.map(\.title).contains("區域 / 視窗截圖"))
        XCTAssertTrue(menuManager.currentMenu.items.map(\.title).contains("偏好設定…"))
        XCTAssertTrue(pinController.buildContextMenu().items.map(\.title).contains("半透明"))
        XCTAssertEqual(BSAppearanceMode.system.displayName, "跟隨系統")
        XCTAssertEqual(BSTheme.backdropGradientPresets.first?.name, "日落")
        XCTAssertEqual(PreferencesViewModel.WindowBackgroundKind.solidColor.displayName, "純色")
        XCTAssertEqual(PreferencesViewModel.templateTokens.first?.label, "年")
        XCTAssertEqual(PreferencesViewModel.deeplinkExamples.first?.title, "區域截圖")
        XCTAssertEqual(PreferencesViewModel.quickShortcutPresets.first?.subtitle, "macOS 全螢幕截圖")
        XCTAssertEqual(AppLanguage.system.pickerDisplayName(preferredLanguages: ["zh-Hant-TW"]), "跟隨系統（繁體中文）")

        // 4. Switch back to Follow System live
        vm.setAppLanguage(.system)
        let expectedSystemResolved = AppLanguage.resolve(preference: .system)
        XCTAssertEqual(preferencesStore.preferences.appLanguage, .system)
        XCTAssertEqual(LocalizationManager.shared.preferredLanguage, .system)
        XCTAssertEqual(LocalizationManager.shared.resolvedLanguage, expectedSystemResolved)
        XCTAssertEqual(prefsController.window?.title, L10n.tr("preferences.window_title", language: expectedSystemResolved))
        XCTAssertEqual(uploadsController.window?.title, L10n.tr("uploads.window_title", language: expectedSystemResolved))
        XCTAssertEqual(permissionController.window?.title, L10n.tr("permissions.window_title", language: expectedSystemResolved))
        XCTAssertEqual(pinController.window?.title, L10n.tr("pinned.menu.title", language: expectedSystemResolved))
    }

    // MARK: - Preferences Tab Full-Tile Hit-Testing Regression

    func testPreferencesTabEmptyCornerHitTestAndClickSwitchesTabs() throws {
        let controller = PreferencesWindowController(
            initialTab: .general,
            preferencesStore: preferencesStore,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            coordinator: coordinator
        )
        defer {
            controller.window?.orderOut(nil)
            controller.close()
        }

        let window = try XCTUnwrap(controller.window)
        let contentView = try XCTUnwrap(window.contentView)

        // SwiftUI dispatches synthetic clicks only when the host is ordered.
        UIRuntimeEnvironment.isolateTestWindow(window)
        window.orderBack(nil)
        window.layoutIfNeeded()
        contentView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        // Sidebar order runs from top to bottom in the hosting view.
        let focusRingViews = contentView.subviews.filter { String(describing: type(of: $0)).contains("FocusRingView") }
        let keyProxies = contentView.subviews.filter { String(describing: type(of: $0)).contains("KeyViewProxy") }
        let tabViews = (keyProxies.isEmpty ? focusRingViews : keyProxies).sorted {
            contentView.isFlipped ? $0.frame.minY < $1.frame.minY : $0.frame.minY > $1.frame.minY
        }
        XCTAssertEqual(
            tabViews.count,
            PreferencesTab.allCases.count,
            "Expected one sidebar button per tab; subviews=\(contentView.subviews.map { "\(type(of: $0)):\($0.frame)" })"
        )

        var tabFramesInWindow: [PreferencesTab: CGRect] = [:]
        for (tab, proxyView) in zip(PreferencesTab.allCases, tabViews) {
            let rectInWindow = proxyView.convert(proxyView.bounds, to: nil)
            XCTAssertGreaterThanOrEqual(rectInWindow.width, 104, "Tab \(tab.rawValue) width should be at least 104pt (got \(rectInWindow))")
            XCTAssertGreaterThanOrEqual(rectInWindow.height, 30, "Tab \(tab.rawValue) height should be at least 30pt (got \(rectInWindow))")
            tabFramesInWindow[tab] = rectInWindow
        }

        // Click empty corners and edge padding outside the icon and text.
        let targetSequence: [(tab: PreferencesTab, pointInRect: (CGRect) -> CGPoint)] = [
            (.saveAndExport, { CGPoint(x: $0.minX + 6, y: $0.minY + 6) }),
            (.hotkeys, { CGPoint(x: $0.maxX - 6, y: $0.minY + 6) }),
            (.privacy, { CGPoint(x: $0.maxX - 6, y: $0.maxY - 6) }),
            (.advanced, { CGPoint(x: $0.minX + 6, y: $0.maxY - 6) }),
            (.general, { CGPoint(x: $0.maxX - 6, y: $0.maxY - 6) }),
            (.saveAndExport, { CGPoint(x: $0.minX + 8, y: $0.midY) }),
            (.advanced, { CGPoint(x: $0.maxX - 8, y: $0.midY) })
        ]

        for step in targetSequence {
            XCTAssertNotEqual(controller.viewModel.selectedTab, step.tab, "Tab \(step.tab.rawValue) should start unselected")
            let rectInWindow = try XCTUnwrap(tabFramesInWindow[step.tab])
            let windowPoint = step.pointInRect(rectInWindow)
            let hitPoint = contentView.superview.map { $0.convert(windowPoint, from: nil) } ?? windowPoint
            let hitView = contentView.hitTest(hitPoint)

            XCTAssertNotNil(hitView, "Empty corner of unselected tab \(step.tab.rawValue) must be hit-testable")
            XCTAssertFalse(
                hitView is NSVisualEffectView,
                "Empty corner of unselected tab \(step.tab.rawValue) must not pass through to background NSVisualEffectView (got \(String(describing: hitView)))"
            )

            // Dispatch actual AppKit leftMouseDown + leftMouseUp at the empty corner point
            let now = ProcessInfo.processInfo.systemUptime
            let down = try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: .leftMouseDown,
                    location: windowPoint,
                    modifierFlags: [],
                    timestamp: now,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 100,
                    clickCount: 1,
                    pressure: 1.0
                )
            )
            let up = try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: .leftMouseUp,
                    location: windowPoint,
                    modifierFlags: [],
                    timestamp: now + 0.01,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 101,
                    clickCount: 1,
                    pressure: 0.0
                )
            )
            window.sendEvent(down)
            window.sendEvent(up)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            XCTAssertEqual(
                controller.viewModel.selectedTab,
                step.tab,
                "Clicking empty corner of unselected tab \(step.tab.rawValue) at \(windowPoint) (frame=\(rectInWindow), hitView=\(String(describing: hitView))) must switch selectedTab"
            )
        }
    }

    func testBSToolbarIconButtonEmptyCornerClickTriggersAction() throws {
        var clickCount = 0
        let rootView = Button {
            clickCount += 1
        } label: {
            Image(systemName: "pin")
                .font(.system(size: 11))
                .frame(width: 80, height: 40)
        }
        .buttonStyle(BSToolbarIconButtonStyle(isSelected: false, compact: true))
        .padding(10)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 120, height: 70),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 120, height: 70))
        UIRuntimeEnvironment.isolateTestWindow(window)
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.close()
        }

        let contentView = try XCTUnwrap(window.contentView)
        window.layoutIfNeeded()
        contentView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        // Button occupies centered ~90x48 box inside 120x70 content view -> click empty top-left corner inside the button
        let buttonProxies = contentView.subviews.filter { String(describing: type(of: $0)).contains("KeyViewProxy") }
        let buttonRectInWindow: CGRect
        if let proxy = buttonProxies.first {
            buttonRectInWindow = proxy.convert(proxy.bounds, to: nil)
        } else {
            buttonRectInWindow = CGRect(x: 15, y: 11, width: 90, height: 48)
        }
        let emptyCorner = CGPoint(x: buttonRectInWindow.minX + 5, y: buttonRectInWindow.minY + 5)

        let now = ProcessInfo.processInfo.systemUptime
        let down = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: emptyCorner,
                modifierFlags: [],
                timestamp: now,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 200,
                clickCount: 1,
                pressure: 1.0
            )
        )
        let up = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: emptyCorner,
                modifierFlags: [],
                timestamp: now + 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 201,
                clickCount: 1,
                pressure: 0.0
            )
        )
        window.sendEvent(down)
        window.sendEvent(up)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(clickCount, 1, "Clicking empty corner of unselected BSToolbarIconButtonStyle must fire its action")
    }

    func testAreaPostActionThreeOptionsSegmentedControlLocalizationAndPersistence() throws {
        XCTAssertEqual(AreaPostAction.allCases, [.editor, .thumbnail, .none])

        LocalizationManager.shared.apply(language: .simplifiedChinese)
        XCTAssertEqual(AreaPostAction.allCases.map(\.displayName), ["编辑器", "缩略图预览", "不显示"])
        XCTAssertEqual(L10n.tr("preferences.general.after_area_crop_show"), "区域截图后显示")

        LocalizationManager.shared.apply(language: .traditionalChinese)
        XCTAssertEqual(AreaPostAction.allCases.map(\.displayName), ["編輯器", "縮圖預覽", "不顯示"])

        LocalizationManager.shared.apply(language: .english)
        XCTAssertEqual(AreaPostAction.allCases.map(\.displayName), ["Editor", "Thumbnail", "None"])

        // Verify General Preferences Tab renders a 3-segment NSSegmentedControl for AreaPostAction
        LocalizationManager.shared.apply(language: .simplifiedChinese)
        preferencesStore.update { $0.appLanguage = .simplifiedChinese }
        let controller = PreferencesWindowController(
            initialTab: .general,
            preferencesStore: preferencesStore,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            coordinator: coordinator
        )
        defer {
            controller.window?.orderOut(nil)
            controller.close()
        }

        let window = try XCTUnwrap(controller.window)
        let contentView = try XCTUnwrap(window.contentView)
        UIRuntimeEnvironment.isolateTestWindow(window)
        window.layoutIfNeeded()
        contentView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        func collectSegmentedControls(in root: NSView) -> [NSSegmentedControl] {
            var found: [NSSegmentedControl] = []
            if let seg = root as? NSSegmentedControl {
                found.append(seg)
            }
            for sub in root.subviews {
                found.append(contentsOf: collectSegmentedControls(in: sub))
            }
            return found
        }

        let segmentedControls = collectSegmentedControls(in: contentView)
        let areaPostControl = segmentedControls.first { control in
            control.segmentCount == 3
                && control.label(forSegment: 0) == "编辑器"
                && control.label(forSegment: 1) == "缩略图预览"
                && control.label(forSegment: 2) == "不显示"
        }
        let verifiedControl = try XCTUnwrap(areaPostControl, "Expected 3-segment control [编辑器/缩略图预览/不显示] in General Preferences")
        XCTAssertGreaterThanOrEqual(verifiedControl.frame.width, 240)

        // Persist `.none` through PreferencesViewModel and reload from UserDefaults
        controller.viewModel.mutate { $0.areaPostAction = AreaPostAction.none }
        let reloaded = PreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.preferences.areaPostAction, AreaPostAction.none)
    }

    func testPreferencesFilenameTemplateFieldResignsFocusOnEmptySpaceClick() throws {
        let controller = PreferencesWindowController(
            initialTab: .saveAndExport,
            preferencesStore: preferencesStore,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            coordinator: coordinator
        )
        defer {
            controller.window?.orderOut(nil)
            controller.close()
        }

        let window = try XCTUnwrap(controller.window as? PreferencesWindow)
        let contentView = try XCTUnwrap(window.contentView)
        UIRuntimeEnvironment.isolateTestWindow(window)
        window.layoutIfNeeded()
        contentView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        func collectEditableTextFields(in root: NSView) -> [NSTextField] {
            var found: [NSTextField] = []
            if let field = root as? NSTextField, field.isEditable {
                found.append(field)
            }
            for sub in root.subviews {
                found.append(contentsOf: collectEditableTextFields(in: sub))
            }
            return found
        }

        let editableFields = collectEditableTextFields(in: contentView)
        let templateField = try XCTUnwrap(
            editableFields.first { $0.stringValue == controller.viewModel.preferences.filenameTemplate },
            "Expected editable filenameTemplate NSTextField in Save & Export tab"
        )

        // Focus the filename template text field
        XCTAssertTrue(window.makeFirstResponder(templateField))
        XCTAssertTrue(
            window.firstResponder is NSTextView || window.firstResponder === templateField,
            "Filename template field should become active firstResponder"
        )

        // Clicking inside the text field should keep focus
        let fieldRectInWindow = templateField.convert(templateField.bounds, to: nil)
        let insidePoint = CGPoint(x: fieldRectInWindow.midX, y: fieldRectInWindow.midY)
        let now = ProcessInfo.processInfo.systemUptime
        let insideDown = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: insidePoint,
                modifierFlags: [],
                timestamp: now,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 300,
                clickCount: 1,
                pressure: 1.0
            )
        )
        window.sendEvent(insideDown)
        XCTAssertTrue(
            window.firstResponder is NSTextView || window.firstResponder === templateField,
            "Clicking inside filename template field must preserve text focus"
        )

        // Clicking empty space in the window (bottom-left sidebar empty area) must resign focus
        let emptyPoint = CGPoint(x: 24, y: 24)
        let outsideDown = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: emptyPoint,
                modifierFlags: [],
                timestamp: now + 0.05,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 301,
                clickCount: 1,
                pressure: 0.0
            )
        )
        window.sendEvent(outsideDown)

        XCTAssertFalse(
            window.firstResponder is NSTextView,
            "Clicking empty space in PreferencesWindow must resign field editor focus"
        )
        XCTAssertTrue(
            window.firstResponder !== templateField,
            "Clicking empty space in PreferencesWindow must resign text field focus"
        )
    }

    func testGlobalPreferenceSearchListsMatchesAndFocusesTheSelectedItem() throws {
        LocalizationManager.shared.apply(language: .simplifiedChinese)
        let viewModel = PreferencesViewModel(
            initialTab: .hotkeys,
            preferencesStore: preferencesStore,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            coordinator: coordinator
        )

        XCTAssertTrue(viewModel.matchingSearchItems(for: "   ").isEmpty)
        XCTAssertTrue(viewModel.matchingSearchItems(for: "zzzz-not-a-setting").isEmpty)

        let loginMatches = viewModel.matchingSearchItems(for: "开机")
        let login = try XCTUnwrap(loginMatches.first { $0.id == "general.launch_at_login" })
        viewModel.focusSearchItem(login)
        XCTAssertEqual(viewModel.selectedTab, .general)
        XCTAssertEqual(viewModel.focusedPreferenceID, "general.launch_at_login")
        XCTAssertEqual(viewModel.focusedSectionID, "general.startup")
        XCTAssertEqual(viewModel.searchQuery, "")
        XCTAssertEqual(viewModel.preferenceFocusGeneration, 1)

        let frameRate = viewModel.matchingSearchItems(for: "帧率")
        XCTAssertEqual(frameRate.first?.id, "recording.fps")
        viewModel.focusSearchItem(try XCTUnwrap(frameRate.first))
        XCTAssertEqual(viewModel.selectedTab, .recording)
        XCTAssertEqual(viewModel.focusedPreferenceID, "recording.fps")

        let bucket = viewModel.matchingSearchItems(for: "s3 bucket")
        XCTAssertTrue(bucket.contains { $0.id == "cloud.s3.bucket" })

        let stopRecording = viewModel.matchingSearchItems(for: "停止录屏")
        XCTAssertTrue(stopRecording.contains { $0.id == "hotkey.stopRecording" })

        let presidio = try XCTUnwrap(viewModel.matchingSearchItems(for: "Rust Presidio").first)
        viewModel.focusSearchItem(presidio)
        XCTAssertEqual(viewModel.selectedTab, .privacy)
        XCTAssertEqual(viewModel.focusedSectionID, "privacy.redaction")
        XCTAssertEqual(viewModel.focusedPreferenceID, "privacy.redaction.use_rust_presidio")

        let keywordMatches = viewModel.matchingSearchItems(for: "敏感词")
        let keywords = try XCTUnwrap(keywordMatches.first { $0.id == "privacy.keywords.editor" })
        XCTAssertEqual(keywords.tab, .privacy)
        viewModel.focusSearchItem(keywords)
        XCTAssertEqual(viewModel.selectedTab, .privacy)
        XCTAssertEqual(viewModel.focusedSectionID, "privacy.keywords")
        XCTAssertEqual(viewModel.focusedPreferenceID, keywords.id)
        XCTAssertTrue(viewModel.matchingSearchItems(for: "正则").contains { $0.id == "privacy.rules.add" })
        XCTAssertTrue(viewModel.matchingSearchItems(for: "打码").contains { $0.id == "privacy.redaction.auto_on_capture" })

        viewModel.selectedTab = .advanced
        XCTAssertNil(viewModel.focusedPreferenceID)

        let ids = viewModel.searchItems.map(\.id)
        XCTAssertFalse(ids.contains { $0.hasPrefix("advanced.redaction.") })
        let privacyIDs = viewModel.searchItems.filter { $0.tab == .privacy }.map(\.id)
        let expected = [
            "privacy.redaction.auto_on_capture", "privacy.redaction.use_rust_presidio",
            "privacy.redaction.chinese_ai", "privacy.redaction.mode", "privacy.rules.add",
            "privacy.rules.list", "privacy.keywords.editor", "privacy.keywords.apply"
        ] + SensitiveEntityKind.allCases.map { "privacy.redaction.\($0.rawValue)" }
        XCTAssertEqual(Set(privacyIDs), Set(expected))
        XCTAssertEqual(Set(ids).count, ids.count, "Search anchors must be unique")
    }
}
