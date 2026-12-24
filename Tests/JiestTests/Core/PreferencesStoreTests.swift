import XCTest
@testable import Jiest

@MainActor
final class PreferencesStoreTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "com.jiest.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testSpecDefaultValuesAcrossAllFourPreferencesTabs() {
        let prefs = AppPreferences()

        // Tab 1: General
        XCTAssertEqual(prefs.appLanguage, .system)
        XCTAssertFalse(prefs.launchAtLogin)
        XCTAssertEqual(prefs.afterCaptureActions, [.show, .copy])
        XCTAssertTrue(prefs.afterCaptureActions.contains(.copy))
        XCTAssertEqual(prefs.areaPostAction, .editor)
        XCTAssertEqual(prefs.thumbnailClosingMode, .automatically)
        XCTAssertEqual(prefs.areaCaptureMode, .advanced)
        XCTAssertEqual(prefs.windowBackgroundStyle, .transparent)
        XCTAssertEqual(prefs.windowSolidBackgroundHex, "#C4C6C8")
        XCTAssertEqual(prefs.scrollingMaxHeight, 20_000)
        XCTAssertEqual(prefs.scrollingSpeedLevel, 2)
        XCTAssertFalse(prefs.manualScrollingMode)
        XCTAssertEqual(prefs.defaultDelaySeconds, 3)

        // Tab 2: Save & Export
        XCTAssertEqual(prefs.saveFormat, .autoPngJpeg)
        XCTAssertEqual(prefs.lossyQuality, 0.85, accuracy: 0.0001)
        XCTAssertFalse(prefs.downscaleRetinaTo1x)
        XCTAssertEqual(prefs.filenameTemplate, "JIEST-%Y%m%d-%H%M%S")

        // Tab 3: Hotkeys (18 actions defined after merging captureAnyWindow into captureArea, unassigned by default)
        XCTAssertEqual(HotkeyAction.allCases.count, 18)
        XCTAssertTrue(prefs.hotkeys.isEmpty)

        // Tab 4: Advanced
        XCTAssertEqual(prefs.primaryOCRLanguage, "auto")
        XCTAssertFalse(prefs.ocrRemoveLineBreaks)
        XCTAssertFalse(prefs.hideMenuBarIcon)
        XCTAssertFalse(prefs.dontShowSplash)
        XCTAssertFalse(prefs.mainWindowAlwaysOnTop)
        XCTAssertFalse(prefs.reverseMouseWheelZoom)
        XCTAssertFalse(prefs.reverseScrollingCaptureDirection)
        XCTAssertFalse(prefs.largerDefaultWindow)
        XCTAssertFalse(prefs.escHideCopyImage)
        XCTAssertFalse(prefs.escHideSaveImage)
        XCTAssertEqual(prefs.confirmationStyle, .customNotification)
        XCTAssertFalse(prefs.enableDeeplinks)
        XCTAssertEqual(prefs.defaultColorFormat, .hex)
        XCTAssertEqual(prefs.defaultContrastStandard, .wcag21)

        // Backdrop slider defaults (SPEC §6.2)
        let backdrop = prefs.defaultBackdrop
        XCTAssertEqual(backdrop.padding, 12.0)
        XCTAssertEqual(backdrop.shadow, 20.0)
        XCTAssertEqual(backdrop.inset, 12.0)
        XCTAssertEqual(backdrop.outerRadius, 12.0)
        XCTAssertEqual(backdrop.innerRadius, 20.0)
        XCTAssertEqual(backdrop.imageBlur, 0.0)
        XCTAssertEqual(backdrop.aspectRatio, .reset)
    }

    func testPersistenceRoundTripAndReset() {
        let store1 = PreferencesStore(userDefaults: defaults, storageKey: "prefs")
        store1.update { prefs in
            prefs.appLanguage = .simplifiedChinese
            prefs.saveFormat = .webp
            prefs.lossyQuality = 0.72
            prefs.downscaleRetinaTo1x = true
            prefs.filenameTemplate = "BS-%Y-%Q-%n"
            prefs.ocrRemoveLineBreaks = true
            prefs.enableDeeplinks = true
            prefs.defaultColorFormat = .oklch
            prefs.defaultContrastStandard = .apca
        }

        let store2 = PreferencesStore(userDefaults: defaults, storageKey: "prefs")
        XCTAssertEqual(store2.preferences.appLanguage, .simplifiedChinese)
        XCTAssertEqual(store2.preferences.saveFormat, .webp)
        XCTAssertEqual(store2.preferences.lossyQuality, 0.72, accuracy: 0.0001)
        XCTAssertTrue(store2.preferences.downscaleRetinaTo1x)
        XCTAssertEqual(store2.preferences.filenameTemplate, "BS-%Y-%Q-%n")
        XCTAssertTrue(store2.preferences.ocrRemoveLineBreaks)
        XCTAssertTrue(store2.preferences.enableDeeplinks)
        XCTAssertEqual(store2.preferences.defaultColorFormat, .oklch)
        XCTAssertEqual(store2.preferences.defaultContrastStandard, .apca)

        store2.resetToDefaults()
        XCTAssertEqual(store2.preferences, AppPreferences())
        XCTAssertTrue(store2.preferences.afterCaptureActions.contains(.copy))
    }

    func testPreferencesNeverPersistOrExportCustomRedactionRulesInPlaintext() throws {
        let store = PreferencesStore(userDefaults: defaults)
        XCTAssertNil(store.pendingLegacyRedactionPayload)

        store.update { $0.defaultDelaySeconds = 8 }
        let persistedData = try XCTUnwrap(defaults.data(forKey: PreferencesStore.defaultStorageKey))
        let persistedJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: persistedData) as? [String: Any])
        XCTAssertNil(persistedJSON["customRedactionRules"])
        XCTAssertNil(persistedJSON["customSensitiveKeywords"])

        let backup = try PreferencesPortability.exportData(from: store.preferences)
        let backupText = String(decoding: backup, as: UTF8.self)
        XCTAssertFalse(backupText.contains("customRedactionRules"))
        XCTAssertFalse(backupText.contains("customSensitiveKeywords"))
    }

    func testLegacyPreferencesWithPlaintextRedactionRulesExposePendingMigrationAndImportIgnoresPlaintext() throws {
        let rule = CustomRedactionRule(name: "Ticket", pattern: #"ABC-\d+"#, isCaseInsensitive: false)
        let baseData = try JSONEncoder().encode(AppPreferences(defaultDelaySeconds: 6))
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: baseData) as? [String: Any])
        json["customRedactionRules"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([rule]))
        let legacyData = try JSONSerialization.data(withJSONObject: json)

        // Decoding AppPreferences directly ignores retired plaintext keys without failing.
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: legacyData)
        XCTAssertEqual(decoded.defaultDelaySeconds, 6)

        // PreferencesStore captures legacy rules for encrypted migration until explicitly cleared.
        defaults.set(legacyData, forKey: PreferencesStore.defaultStorageKey)
        let store = PreferencesStore(userDefaults: defaults)
        XCTAssertEqual(store.pendingLegacyRedactionPayload, RedactionRulesPayload(customRedactionRules: [rule]))

        store.clearLegacyPlaintextRedactionPayload()
        XCTAssertNil(store.pendingLegacyRedactionPayload)
        let scrubbedData = try XCTUnwrap(defaults.data(forKey: PreferencesStore.defaultStorageKey))
        let scrubbedJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: scrubbedData) as? [String: Any])
        XCTAssertNil(scrubbedJSON["customRedactionRules"])
        XCTAssertNil(scrubbedJSON["customSensitiveKeywords"])

        // Importing a legacy backup JSON containing plaintext custom rules never re-introduces plaintext keys.
        let legacyDoc: [String: Any] = [
            "formatVersion": 1,
            "exportedAt": "2026-01-01T00:00:00Z",
            "preferences": json
        ]
        let legacyBackupData = try JSONSerialization.data(withJSONObject: legacyDoc)
        let imported = try PreferencesPortability.importPreferences(from: legacyBackupData, mergingInto: AppPreferences())
        XCTAssertEqual(imported.defaultDelaySeconds, 6)
    }

    func testAutoCopyAfterCaptureLegacyMigrationAndExplicitDisablePersistence() throws {
        // 1. Fresh default enables auto-copy after capture
        let fresh = AppPreferences()
        XCTAssertEqual(fresh.afterCaptureActions, [.show, .copy])
        XCTAssertTrue(fresh.afterCaptureActions.contains(.copy))

        // 2. Explicit AppPreferences(afterCaptureActions: [.show]) encodes autoCopyDefaultApplied = true
        //    and round-trips without re-inserting .copy
        let explicitDisabled = AppPreferences(afterCaptureActions: [.show])
        let explicitData = try JSONEncoder().encode(explicitDisabled)
        let explicitJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: explicitData) as? [String: Any])
        XCTAssertEqual(explicitJSON["autoCopyDefaultApplied"] as? Bool, true)

        let decodedExplicit = try JSONDecoder().decode(AppPreferences.self, from: explicitData)
        XCTAssertEqual(decodedExplicit.afterCaptureActions, [.show])
        XCTAssertFalse(decodedExplicit.afterCaptureActions.contains(.copy))
        XCTAssertEqual(decodedExplicit, explicitDisabled)

        // 3. Legacy persisted JSON missing `autoCopyDefaultApplied` and having `[.show]` upgrades once to include `.copy`
        var legacyJSON = explicitJSON
        legacyJSON.removeValue(forKey: "autoCopyDefaultApplied")
        let legacyShowOnlyData = try JSONSerialization.data(withJSONObject: legacyJSON)

        let upgradedDirect = try JSONDecoder().decode(AppPreferences.self, from: legacyShowOnlyData)
        XCTAssertEqual(upgradedDirect.afterCaptureActions, [.show, .copy])
        XCTAssertTrue(upgradedDirect.afterCaptureActions.contains(.copy))

        // Also preserve existing flags (e.g. `.show` + `.save`) during legacy upgrade
        let legacyShowAndSavePrefs = AppPreferences(afterCaptureActions: [.show, .save])
        let showAndSaveData = try JSONEncoder().encode(legacyShowAndSavePrefs)
        var legacyShowAndSaveJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: showAndSaveData) as? [String: Any])
        legacyShowAndSaveJSON.removeValue(forKey: "autoCopyDefaultApplied")
        let legacyShowAndSaveRaw = try JSONSerialization.data(withJSONObject: legacyShowAndSaveJSON)
        let upgradedShowAndSave = try JSONDecoder().decode(AppPreferences.self, from: legacyShowAndSaveRaw)
        XCTAssertEqual(upgradedShowAndSave.afterCaptureActions, [.show, .copy, .save])

        // 4. End-to-end PreferencesStore upgrade -> user unchecks auto-copy -> reload stays false -> reset restores true
        let legacyKey = "prefs.autocopy.legacy"
        defaults.set(legacyShowOnlyData, forKey: legacyKey)

        let upgradedStore = PreferencesStore(userDefaults: defaults, storageKey: legacyKey)
        XCTAssertTrue(upgradedStore.preferences.afterCaptureActions.contains(.copy))
        XCTAssertTrue(upgradedStore.preferences.afterCaptureActions.contains(.show))

        // User explicitly turns auto-copy OFF
        upgradedStore.update { $0.afterCaptureActions.remove(.copy) }
        XCTAssertFalse(upgradedStore.preferences.afterCaptureActions.contains(.copy))

        // Reloading from UserDefaults must persist `.copy == false` cleanly forever
        let reloadedDisabledStore = PreferencesStore(userDefaults: defaults, storageKey: legacyKey)
        XCTAssertEqual(reloadedDisabledStore.preferences.afterCaptureActions, [.show])
        XCTAssertFalse(reloadedDisabledStore.preferences.afterCaptureActions.contains(.copy))

        // Resetting to defaults re-enables auto-copy
        reloadedDisabledStore.resetToDefaults()
        XCTAssertEqual(reloadedDisabledStore.preferences.afterCaptureActions, [.show, .copy])
        XCTAssertTrue(reloadedDisabledStore.preferences.afterCaptureActions.contains(.copy))
    }

    func testFilenameTemplateLegacyMigrationAndExplicitOverridePersistence() throws {
        let fresh = AppPreferences()
        XCTAssertEqual(fresh.filenameTemplate, "JIEST-%Y%m%d-%H%M%S")

        // Legacy persisted JSON with old default SCR-%Y%m%d-%H%M%S upgrades once to JIEST-%Y%m%d-%H%M%S
        let encodedFresh = try JSONEncoder().encode(fresh)
        var legacyDefaultJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: encodedFresh) as? [String: Any])
        legacyDefaultJSON.removeValue(forKey: "jiestFilenameTemplateDefaultApplied")
        legacyDefaultJSON["filenameTemplate"] = "SCR-%Y%m%d-%H%M%S"
        let legacyDefaultData = try JSONSerialization.data(withJSONObject: legacyDefaultJSON)

        let legacyKey = "prefs.filename.legacy"
        defaults.set(legacyDefaultData, forKey: legacyKey)
        let upgradedStore = PreferencesStore(userDefaults: defaults, storageKey: legacyKey)
        XCTAssertEqual(upgradedStore.preferences.filenameTemplate, "JIEST-%Y%m%d-%H%M%S")

        // Legacy persisted JSON with a custom user template is preserved untouched
        var legacyCustomJSON = legacyDefaultJSON
        legacyCustomJSON["filenameTemplate"] = "Custom-%Y-%m-%d"
        let legacyCustomData = try JSONSerialization.data(withJSONObject: legacyCustomJSON)
        let decodedCustom = try JSONDecoder().decode(AppPreferences.self, from: legacyCustomData)
        XCTAssertEqual(decodedCustom.filenameTemplate, "Custom-%Y-%m-%d")

        // If user later explicitly sets SCR-%Y%m%d-%H%M%S, it persists across reloads
        upgradedStore.update { $0.filenameTemplate = "SCR-%Y%m%d-%H%M%S" }
        let reloadedExplicitStore = PreferencesStore(userDefaults: defaults, storageKey: legacyKey)
        XCTAssertEqual(reloadedExplicitStore.preferences.filenameTemplate, "SCR-%Y%m%d-%H%M%S")

        reloadedExplicitStore.resetToDefaults()
        XCTAssertEqual(reloadedExplicitStore.preferences.filenameTemplate, "JIEST-%Y%m%d-%H%M%S")
    }
}
