import Combine
import Foundation
import XCTest
@testable import Jiest

@MainActor
final class LocalizationTests: XCTestCase {
    private var previousLanguage: AppLanguage = .system
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        previousLanguage = LocalizationManager.shared.preferredLanguage
        suiteName = "com.jiest.tests.l10n.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        LocalizationManager.shared.apply(language: previousLanguage)
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    // MARK: - 1. System Language Resolution & Fallback

    func testSystemLanguageResolutionMatchingAndFallback() {
        // Simplified Chinese tags
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-Hans-CN"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-Hans"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-CN"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-SG"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh_CN"]), .simplifiedChinese)
        // Explicit Hans script overrides HK region
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-Hans-HK"]), .simplifiedChinese)

        // Traditional Chinese tags
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-Hant-TW"]), .traditionalChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-Hant-HK"]), .traditionalChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-Hant-MO"]), .traditionalChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-Hant"]), .traditionalChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-TW"]), .traditionalChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-HK"]), .traditionalChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-MO"]), .traditionalChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh_TW"]), .traditionalChinese)
        // Explicit Hant script overrides CN region
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["zh-Hant-CN"]), .traditionalChinese)

        // English tags
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["en-US"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["en-GB"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["en"]), .english)

        // Unsupported / empty languages must default to English
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["ja-JP"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["de-DE"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["ja-JP", "fr-FR"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: []), .english)
        XCTAssertEqual(AppLanguage.resolve(preference: .system, preferredLanguages: ["   "]), .english)

        // Ordered fallback scanning across mixed OS preference lists
        XCTAssertEqual(
            AppLanguage.resolve(preference: .system, preferredLanguages: ["ja-JP", "zh-Hant-HK", "en-US"]),
            .traditionalChinese
        )
        XCTAssertEqual(
            AppLanguage.resolve(preference: .system, preferredLanguages: ["de-DE", "zh-Hans-CN", "zh-Hant-TW"]),
            .simplifiedChinese
        )
        XCTAssertEqual(
            AppLanguage.resolve(preference: .system, preferredLanguages: ["fr-FR", "en-AU", "zh-CN"]),
            .english
        )

        // Explicit user overrides always take precedence over OS preferredLanguages
        XCTAssertEqual(AppLanguage.resolve(preference: .english, preferredLanguages: ["zh-Hans-CN"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preference: .simplifiedChinese, preferredLanguages: ["en-US"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preference: .traditionalChinese, preferredLanguages: ["zh-CN"]), .traditionalChinese)
    }

    func testResolvedAppLanguageMetadata() {
        XCTAssertEqual(ResolvedAppLanguage.english.lprojCode, "en")
        XCTAssertEqual(ResolvedAppLanguage.english.nativeName, "English")
        XCTAssertEqual(ResolvedAppLanguage.english.locale.identifier, "en")

        XCTAssertEqual(ResolvedAppLanguage.simplifiedChinese.lprojCode, "zh-Hans")
        XCTAssertEqual(ResolvedAppLanguage.simplifiedChinese.nativeName, "简体中文")
        XCTAssertEqual(ResolvedAppLanguage.simplifiedChinese.locale.identifier, "zh-Hans")

        XCTAssertEqual(ResolvedAppLanguage.traditionalChinese.lprojCode, "zh-Hant")
        XCTAssertEqual(ResolvedAppLanguage.traditionalChinese.nativeName, "繁體中文")
        XCTAssertEqual(ResolvedAppLanguage.traditionalChinese.locale.identifier, "zh-Hant")
    }

    // MARK: - 2. Live Switching & Notifications

    func testLiveLanguageSwitchingFiresObservableObjectAndNotification() {
        let manager = LocalizationManager.shared
        manager.apply(language: .english)

        var objectWillChangeCount = 0
        var receivedLanguagePayloads: [(language: String?, resolved: String?)] = []
        var cancellables: Set<AnyCancellable> = []

        manager.objectWillChange
            .sink { objectWillChangeCount += 1 }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .jiestLanguageDidChange, object: manager)
            .sink { notification in
                receivedLanguagePayloads.append((
                    language: notification.userInfo?["language"] as? String,
                    resolved: notification.userInfo?["resolvedLanguage"] as? String
                ))
            }
            .store(in: &cancellables)

        let initialRevision = manager.revision

        // Re-applying identical language is a no-op
        manager.apply(language: .english)
        XCTAssertEqual(manager.revision, initialRevision)
        XCTAssertEqual(objectWillChangeCount, 0)
        XCTAssertEqual(receivedLanguagePayloads.count, 0)

        // English -> Simplified Chinese
        manager.apply(language: .simplifiedChinese)
        XCTAssertEqual(manager.preferredLanguage, .simplifiedChinese)
        XCTAssertEqual(manager.resolvedLanguage, .simplifiedChinese)
        XCTAssertEqual(manager.revision, initialRevision + 1)
        XCTAssertEqual(objectWillChangeCount, 1)
        XCTAssertEqual(receivedLanguagePayloads.count, 1)
        XCTAssertEqual(receivedLanguagePayloads.last?.language, "zh-Hans")
        XCTAssertEqual(receivedLanguagePayloads.last?.resolved, "zh-Hans")
        XCTAssertEqual(PreferencesTab.general.displayName, "通用")
        XCTAssertEqual(ToolType.conceal.displayName, "模糊 / 擦除")

        // Simplified Chinese -> Traditional Chinese
        manager.apply(language: .traditionalChinese)
        XCTAssertEqual(manager.preferredLanguage, .traditionalChinese)
        XCTAssertEqual(manager.resolvedLanguage, .traditionalChinese)
        XCTAssertEqual(manager.revision, initialRevision + 2)
        XCTAssertEqual(objectWillChangeCount, 2)
        XCTAssertEqual(receivedLanguagePayloads.count, 2)
        XCTAssertEqual(receivedLanguagePayloads.last?.resolved, "zh-Hant")
        XCTAssertEqual(PreferencesTab.hotkeys.displayName, "快速鍵")
        XCTAssertEqual(ToolType.conceal.displayName, "模糊 / 擦除")

        // Traditional Chinese -> System (simulated unsupported Japanese OS -> falls back to English)
        manager.apply(language: .system, preferredLanguages: ["ja-JP"])
        XCTAssertEqual(manager.preferredLanguage, .system)
        XCTAssertEqual(manager.resolvedLanguage, .english)
        XCTAssertEqual(manager.revision, initialRevision + 3)
        XCTAssertEqual(objectWillChangeCount, 3)
        XCTAssertEqual(receivedLanguagePayloads.count, 3)
        XCTAssertEqual(PreferencesTab.general.displayName, "General")
        XCTAssertEqual(ToolType.conceal.displayName, "Blur / Erase")

        // Refresh system language dynamically when OS language changes to zh-Hant-TW
        manager.refreshSystemLanguage(preferredLanguages: ["zh-Hant-TW"])
        XCTAssertEqual(manager.preferredLanguage, .system)
        XCTAssertEqual(manager.resolvedLanguage, .traditionalChinese)
        XCTAssertEqual(manager.revision, initialRevision + 4)
        XCTAssertEqual(PreferencesTab.saveAndExport.displayName, "儲存與匯出")
    }

    // MARK: - 3. Preferences Persistence & Backward-Compatible Decoding

    func testPreferencesStorePersistsAppLanguageAndDecodesLegacyJSONWithoutAppLanguage() throws {
        // Round-trip via PreferencesStore
        let store1 = PreferencesStore(userDefaults: defaults, storageKey: "prefs.l10n")
        XCTAssertEqual(store1.preferences.appLanguage, .system)

        store1.update { $0.appLanguage = .traditionalChinese }
        let store2 = PreferencesStore(userDefaults: defaults, storageKey: "prefs.l10n")
        XCTAssertEqual(store2.preferences.appLanguage, .traditionalChinese)

        store2.update { $0.appLanguage = .simplifiedChinese }
        let store3 = PreferencesStore(userDefaults: defaults, storageKey: "prefs.l10n")
        XCTAssertEqual(store3.preferences.appLanguage, .simplifiedChinese)

        // Simulate legacy persisted JSON from before `appLanguage` existed
        var customPrefs = AppPreferences()
        customPrefs.saveFormat = .webp
        customPrefs.defaultDelaySeconds = 7
        customPrefs.enableDeeplinks = true
        let encoded = try JSONEncoder().encode(customPrefs)
        var rawJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(rawJSON["appLanguage"])
        rawJSON.removeValue(forKey: "appLanguage")
        let legacyData = try JSONSerialization.data(withJSONObject: rawJSON)

        let decodedLegacy = try JSONDecoder().decode(AppPreferences.self, from: legacyData)
        XCTAssertEqual(decodedLegacy.appLanguage, .system)
        XCTAssertEqual(decodedLegacy.saveFormat, .webp)
        XCTAssertEqual(decodedLegacy.defaultDelaySeconds, 7)
        XCTAssertTrue(decodedLegacy.enableDeeplinks)

        // Loading legacy JSON directly through PreferencesStore must also default to .system
        defaults.set(legacyData, forKey: "prefs.legacy")
        let legacyStore = PreferencesStore(userDefaults: defaults, storageKey: "prefs.legacy")
        XCTAssertEqual(legacyStore.preferences.appLanguage, .system)
        XCTAssertEqual(legacyStore.preferences.saveFormat, .webp)
    }

    // MARK: - 4. AppCoordinator Live Integration

    func testAppCoordinatorAppliesLanguageAtStartAndTracksLivePreferenceChanges() {
        let store = PreferencesStore(userDefaults: defaults, storageKey: "prefs.coord")
        store.update { $0.appLanguage = .traditionalChinese }

        let coordinator = AppBootstrap.makeCoordinator(preferencesStore: store)
        coordinator.start(isUnitTestHost: true)

        XCTAssertEqual(LocalizationManager.shared.preferredLanguage, .traditionalChinese)
        XCTAssertEqual(LocalizationManager.shared.resolvedLanguage, .traditionalChinese)

        store.update { $0.appLanguage = .simplifiedChinese }
        XCTAssertEqual(LocalizationManager.shared.preferredLanguage, .simplifiedChinese)
        XCTAssertEqual(LocalizationManager.shared.resolvedLanguage, .simplifiedChinese)

        store.update { $0.appLanguage = .english }
        XCTAssertEqual(LocalizationManager.shared.preferredLanguage, .english)
        XCTAssertEqual(LocalizationManager.shared.resolvedLanguage, .english)
    }

    // MARK: - 5. Strict 3-Language .lproj Bundle Parity & Format Specifiers

    func testInfoPlistLocalizationMetadataAndAllThreeLprojBundlesExist() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["CFBundleDevelopmentRegion"] as? String, "en")

        let localizations = try XCTUnwrap(info["CFBundleLocalizations"] as? [String])
        XCTAssertTrue(localizations.contains("en"))
        XCTAssertTrue(localizations.contains("zh-Hans"))
        XCTAssertTrue(localizations.contains("zh-Hant"))

        for lang in ResolvedAppLanguage.allCases {
            let bundle = LocalizationManager.shared.exactBundle(for: lang)
            XCTAssertNotNil(bundle, "Missing \(lang.lprojCode).lproj inside Jiest.app/Contents/Resources")
            XCTAssertNotNil(
                bundle?.url(forResource: "Localizable", withExtension: "strings"),
                "Missing \(lang.lprojCode).lproj/Localizable.strings"
            )
            XCTAssertNotNil(
                bundle?.url(forResource: "InfoPlist", withExtension: "strings"),
                "Missing \(lang.lprojCode).lproj/InfoPlist.strings"
            )
        }
    }

    func testStrictThreeLanguageKeyAndFormatSpecifierParity() throws {
        for table in ["Localizable", "InfoPlist"] {
            let enDict = try loadStringsDictionary(table: table, language: .english)
            let zhHansDict = try loadStringsDictionary(table: table, language: .simplifiedChinese)
            let zhHantDict = try loadStringsDictionary(table: table, language: .traditionalChinese)

            if table == "Localizable" {
                XCTAssertGreaterThanOrEqual(enDict.count, 700, "Expected comprehensive Localizable.strings catalog")
            } else {
                XCTAssertGreaterThanOrEqual(enDict.count, 7, "Expected InfoPlist.strings usage descriptions")
            }

            let enKeys = Set(enDict.keys)
            let hansKeys = Set(zhHansDict.keys)
            let hantKeys = Set(zhHantDict.keys)

            XCTAssertEqual(enKeys, hansKeys, "Key mismatch between en and zh-Hans in \(table).strings")
            XCTAssertEqual(enKeys, hantKeys, "Key mismatch between en and zh-Hant in \(table).strings")

            for key in enKeys.sorted() {
                let enVal = try XCTUnwrap(enDict[key])
                let hansVal = try XCTUnwrap(zhHansDict[key])
                let hantVal = try XCTUnwrap(zhHantDict[key])

                XCTAssertFalse(
                    enVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "Empty en value for key \(key) in \(table).strings"
                )
                XCTAssertFalse(
                    hansVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "Empty zh-Hans value for key \(key) in \(table).strings"
                )
                XCTAssertFalse(
                    hantVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "Empty zh-Hant value for key \(key) in \(table).strings"
                )

                let enSpecs = extractFormatSpecifiers(from: enVal)
                let hansSpecs = extractFormatSpecifiers(from: hansVal)
                let hantSpecs = extractFormatSpecifiers(from: hantVal)

                XCTAssertEqual(
                    enSpecs,
                    hansSpecs,
                    "Format specifier mismatch (en vs zh-Hans) for key '\(key)' in \(table).strings: en=\(enSpecs) hans=\(hansSpecs)"
                )
                XCTAssertEqual(
                    enSpecs,
                    hantSpecs,
                    "Format specifier mismatch (en vs zh-Hant) for key '\(key)' in \(table).strings: en=\(enSpecs) hant=\(hantSpecs)"
                )
            }
        }
    }

    func testIdiomaticTranslationsAndCoreModelsAcrossAllThreeLanguages() {
        // Verify authentic Traditional Chinese terminology vs Mainland Simplified Chinese
        XCTAssertEqual(L10n.tr("preferences.window_title", language: .english), "Jiest Preferences")
        XCTAssertEqual(L10n.tr("preferences.window_title", language: .simplifiedChinese), "Jiest 偏好设置")
        XCTAssertEqual(L10n.tr("preferences.window_title", language: .traditionalChinese), "Jiest 偏好設定")

        XCTAssertEqual(L10n.tr("menubar.scrolling_capture", language: .simplifiedChinese), "滚动截图")
        XCTAssertEqual(L10n.tr("menubar.scrolling_capture", language: .traditionalChinese), "捲動截圖")

        XCTAssertEqual(L10n.tr("preferences.tab.hotkeys", language: .simplifiedChinese), "快捷键")
        XCTAssertEqual(L10n.tr("preferences.tab.hotkeys", language: .traditionalChinese), "快速鍵")
        XCTAssertEqual(L10n.tr("preferences.tab.privacy", language: .english), "Privacy")
        XCTAssertEqual(L10n.tr("preferences.tab.privacy", language: .simplifiedChinese), "隐私与打码")
        XCTAssertEqual(L10n.tr("preferences.tab.privacy", language: .traditionalChinese), "隱私與遮蔽")

        XCTAssertEqual(L10n.tr("hud.copied_to_clipboard", language: .simplifiedChinese), "已复制到剪贴板")
        XCTAssertEqual(L10n.tr("hud.copied_to_clipboard", language: .traditionalChinese), "已複製到剪貼簿")

        XCTAssertEqual(
            L10n.tr("preferences.general.auto_copy_after_capture", language: .english),
            "Auto-copy screenshot to clipboard after capture"
        )
        XCTAssertEqual(
            L10n.tr("preferences.general.auto_copy_after_capture", language: .simplifiedChinese),
            "截图后自动复制到剪贴板"
        )
        XCTAssertEqual(
            L10n.tr("preferences.general.auto_copy_after_capture", language: .traditionalChinese),
            "截圖後自動複製到剪貼簿"
        )

        XCTAssertEqual(L10n.tr("editor.sub.granularity", language: .simplifiedChinese), "颗粒度")
        XCTAssertEqual(L10n.tr("editor.sub.granularity", language: .traditionalChinese), "顆粒度")

        // Verify parameterized formatting in all 3 languages
        XCTAssertEqual(L10n.tr("capture_mode.delayed", language: .english, 5), "Delayed Capture (5s)")
        XCTAssertEqual(L10n.tr("capture_mode.delayed", language: .simplifiedChinese, 5), "延时截图 (5秒)")
        XCTAssertEqual(L10n.tr("capture_mode.delayed", language: .traditionalChinese, 5), "延遲截圖 (5秒)")

        // Verify all Core model displayName / errorDescription properties resolve cleanly in all 3 languages
        for resolved in ResolvedAppLanguage.allCases {
            let appLang: AppLanguage = switch resolved {
            case .english: .english
            case .simplifiedChinese: .simplifiedChinese
            case .traditionalChinese: .traditionalChinese
            }
            LocalizationManager.shared.apply(language: appLang)

            XCTAssertFalse(AppLanguage.system.pickerDisplayName(preferredLanguages: ["en-US"]).contains("language."))
            for tool in ToolType.allCases {
                XCTAssertFalse(tool.displayName.isEmpty)
                XCTAssertFalse(tool.displayName.hasPrefix("tool."))
            }
            for tab in PreferencesTab.allCases {
                XCTAssertFalse(tab.displayName.isEmpty)
                XCTAssertFalse(tab.displayName.hasPrefix("preferences."))
            }
            for key in ["editor.redact.select_all", "editor.redact.deselect_all", "editor.redact.scan_now", "editor.redact.rescan"] {
                XCTAssertNotEqual(L10n.tr(key), key)
            }
            for action in HotkeyAction.allCases {
                XCTAssertFalse(action.displayName.isEmpty)
                XCTAssertFalse(action.displayName.hasPrefix("hotkey_action."))
            }
            for format in ImageExportFormat.allCases {
                XCTAssertFalse(format.displayName.isEmpty)
                XCTAssertFalse(format.displayName.hasPrefix("format."))
            }
            let errText = JiestError.captureFailed("timeout").errorDescription ?? ""
            XCTAssertTrue(errText.contains("timeout"))
            XCTAssertFalse(errText.hasPrefix("error."))
        }
    }

    // MARK: - 6. Static Source & Preferences UI Regression Guards

    func testAllSourceL10nKeysExistInAllThreeLocalizableStrings() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Core
            .deletingLastPathComponent() // JiestTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let sourcesURL = repoRoot.appendingPathComponent("Sources", isDirectory: true)

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: sourcesURL.path),
            "Expected Sources directory at \(sourcesURL.path)"
        )

        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: sourcesURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ),
            "Failed to enumerate \(sourcesURL.path)"
        )

        let l10nRegex = try NSRegularExpression(
            pattern: #"L10n\.tr\(\s*"((?:\\.|[^"\\])*)""#,
            options: []
        )
        let cjkRegex = try NSRegularExpression(
            pattern: "[\u{4E00}-\u{9FFF}]",
            options: []
        )

        var keyLocations: [String: Set<String>] = [:]
        var scannedFileCount = 0

        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "swift" else { continue }
            scannedFileCount += 1

            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let range = NSRange(content.startIndex..<content.endIndex, in: content)
            let relativePath = fileURL.path.replacingOccurrences(of: repoRoot.path + "/", with: "")

            for match in l10nRegex.matches(in: content, options: [], range: range) {
                guard match.numberOfRanges > 1,
                      let keyRange = Range(match.range(at: 1), in: content) else {
                    continue
                }
                let rawKey = String(content[keyRange])
                guard !rawKey.contains("\\(") else { continue }
                let key = rawKey
                    .replacingOccurrences(of: #"\""#, with: #"""#)
                    .replacingOccurrences(of: #"\\"#, with: #"\"#)
                keyLocations[key, default: []].insert(relativePath)
            }
        }

        XCTAssertGreaterThan(scannedFileCount, 0)
        XCTAssertFalse(keyLocations.isEmpty)

        let tablesByLanguage: [(language: ResolvedAppLanguage, table: [String: String])] = [
            (.english, try loadStringsDictionary(table: "Localizable", language: .english)),
            (.simplifiedChinese, try loadStringsDictionary(table: "Localizable", language: .simplifiedChinese)),
            (.traditionalChinese, try loadStringsDictionary(table: "Localizable", language: .traditionalChinese)),
        ]

        var missingReport: [String] = []
        for entry in tablesByLanguage {
            let missingKeys = keyLocations.keys.filter { entry.table[$0] == nil }.sorted()
            if !missingKeys.isEmpty {
                let details = missingKeys.map { key in
                    let files = (keyLocations[key] ?? []).sorted().joined(separator: ", ")
                    return "  - \"\(key)\" (used in: \(files))"
                }.joined(separator: "\n")
                missingReport.append("[\(entry.language.lprojCode)] missing \(missingKeys.count) key(s):\n\(details)")
            }
        }

        XCTAssertTrue(
            missingReport.isEmpty,
            "Source L10n.tr keys missing from Localizable.strings:\n" + missingReport.joined(separator: "\n")
        )

        let enTable = tablesByLanguage[0].table
        let cjkInEnglish = enTable
            .filter { _, value in
                let nsRange = NSRange(value.startIndex..<value.endIndex, in: value)
                return cjkRegex.firstMatch(in: value, options: [], range: nsRange) != nil
            }
            .sorted { $0.key < $1.key }

        XCTAssertTrue(
            cjkInEnglish.isEmpty,
            "en.lproj/Localizable.strings contains CJK characters in \(cjkInEnglish.count) value(s):\n"
                + cjkInEnglish.map { "  - \"\($0.key)\" = \"\($0.value)\"" }.joined(separator: "\n")
        )
    }

    func testPreferencesWindowControllerHasNoHardcodedChineseUILiterals() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fileURL = repoRoot.appendingPathComponent("Sources/UI/Preferences/PreferencesWindowController.swift")
        let source = try String(contentsOf: fileURL, encoding: .utf8)

        let tokenRegex = try NSRegularExpression(
            pattern: #"(\"{3}[\s\S]*?\"{3}|"(?:\\.|[^"\\])*")|//[^\n]*|/\*[\s\S]*?\*/"#,
            options: []
        )
        let cjkRegex = try NSRegularExpression(pattern: "[\u{4E00}-\u{9FFF}]", options: [])

        let fullRange = NSRange(source.startIndex..<source.endIndex, in: source)
        var violations: [String] = []

        for match in tokenRegex.matches(in: source, options: [], range: fullRange) {
            let literalNSRange = match.range(at: 1)
            guard literalNSRange.location != NSNotFound,
                  let literalRange = Range(literalNSRange, in: source) else {
                continue
            }
            let literal = String(source[literalRange])
            let searchRange = NSRange(literal.startIndex..<literal.endIndex, in: literal)
            if cjkRegex.firstMatch(in: literal, options: [], range: searchRange) != nil {
                let lineNumber = source[..<literalRange.lowerBound].filter { $0 == "\n" }.count + 1
                violations.append("  - line \(lineNumber): \(literal)")
            }
        }

        XCTAssertTrue(
            violations.isEmpty,
            "PreferencesWindowController.swift contains hardcoded CJK string literal(s):\n" + violations.joined(separator: "\n")
        )

        LocalizationManager.shared.apply(language: .english)
        let catalogItems = PreferencesSearchCatalog.items()
        let cjkCatalogItems = catalogItems.compactMap { item -> String? in
            let titleRange = NSRange(item.title.startIndex..<item.title.endIndex, in: item.title)
            let sectionRange = NSRange(item.sectionTitle.startIndex..<item.sectionTitle.endIndex, in: item.sectionTitle)
            let hasTitleCJK = cjkRegex.firstMatch(in: item.title, options: [], range: titleRange) != nil
            let hasSectionCJK = cjkRegex.firstMatch(in: item.sectionTitle, options: [], range: sectionRange) != nil
            guard hasTitleCJK || hasSectionCJK else { return nil }
            return "  - section: \"\(item.sectionTitle)\", title: \"\(item.title)\""
        }

        XCTAssertTrue(
            cjkCatalogItems.isEmpty,
            "PreferencesSearchCatalog.items() returned CJK text in .english mode:\n" + cjkCatalogItems.joined(separator: "\n")
        )
    }

    // MARK: - Helpers

    private func loadStringsDictionary(table: String, language: ResolvedAppLanguage) throws -> [String: String] {
        let bundle = try XCTUnwrap(
            LocalizationManager.shared.exactBundle(for: language),
            "Missing exact .lproj bundle for \(language.lprojCode)"
        )
        let url = try XCTUnwrap(
            bundle.url(forResource: table, withExtension: "strings"),
            "Missing \(table).strings in \(language.lprojCode).lproj"
        )
        let raw = try XCTUnwrap(
            NSDictionary(contentsOf: url) as? [String: String],
            "Could not parse \(language.lprojCode).lproj/\(table).strings as [String: String]"
        )
        return raw
    }

    /// Extracts printf-style format specifiers (ignoring escaped `%%` and literal `% ` such as `"100% locally"`).
    /// Positional specifiers like `%2$@` are normalized by positional index so reordered translations compare accurately.
    private func extractFormatSpecifiers(from text: String) -> [String] {
        let pattern = #"%(?:(\d+)\$)?[-+#0]*(?:\d+)?(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j)?([@dDuUxXoOfeEgGcCsSpaAF%])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))

        var positional: [(Int, String)] = []
        var sequential: [String] = []

        for match in matches {
            let full = nsText.substring(with: match.range)
            if full == "%%" { continue }
            let typeChar = nsText.substring(with: match.range(at: 2))
            if match.range(at: 1).location != NSNotFound,
               let index = Int(nsText.substring(with: match.range(at: 1))) {
                positional.append((index, typeChar))
            } else {
                sequential.append(typeChar)
            }
        }

        if !positional.isEmpty {
            return positional.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        return sequential
    }
}
