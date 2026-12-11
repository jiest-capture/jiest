import AppKit
import Carbon.HIToolbox
import Foundation

// MARK: - Injectable Store, Activator & Running-App Abstractions

/// Strongly-typed, `Sendable` snapshot of a single entry in `com.apple.symbolichotkeys`
/// (`AppleSymbolicHotKeys.<id>`).
public struct SymbolicHotKeyEntry: Sendable, Equatable {
    public var enabled: Bool
    /// Raw `value.parameters` array (`[ascii, virtualKeyCode, modifierFlags]`) if stored in plist.
    public var parameters: [Int]?
    public var type: String?

    public init(enabled: Bool, parameters: [Int]? = nil, type: String? = "standard") {
        self.enabled = enabled
        self.parameters = parameters
        self.type = type
    }
}

/// Abstraction over macOS `com.apple.symbolichotkeys` (`AppleSymbolicHotKeys`) preferences so
/// unit tests run completely in memory without ever mutating real user preferences.
public protocol SymbolicHotKeysStore: Sendable {
    /// When `true`, known macOS built-in shortcuts that are enabled by default are treated as active
    /// even when omitted from `com.apple.symbolichotkeys.plist` (which macOS omits until modified).
    var assumesMacOSDefaultsForMissingEntries: Bool { get }

    func readAllEntries() -> [Int: SymbolicHotKeyEntry]
    func readEntry(id: Int) -> SymbolicHotKeyEntry?

    /// Updates ONLY `AppleSymbolicHotKeys["<id>"].enabled` while leaving all other entries intact.
    /// If the entry did not exist yet and `fallbackParameters` is provided, writes `value` so macOS
    /// preserves the shortcut definition when later re-enabled.
    @discardableResult
    func setEnabled(id: Int, enabled: Bool, fallbackParameters: [Int]?) -> Bool
}

/// Production `CFPreferences` implementation reading and updating `com.apple.symbolichotkeys`.
public final class LiveSymbolicHotKeysStore: SymbolicHotKeysStore {
    public static let domainName = "com.apple.symbolichotkeys"
    public static let rootKey = "AppleSymbolicHotKeys"

    public let assumesMacOSDefaultsForMissingEntries = true

    public init() {}

    public func readAllEntries() -> [Int: SymbolicHotKeyEntry] {
        let domain = Self.domainName as CFString
        let key = Self.rootKey as CFString
        CFPreferencesAppSynchronize(domain)

        guard let rawDict = CFPreferencesCopyAppValue(key, domain) as? [String: Any] else {
            return [:]
        }

        var entries: [Int: SymbolicHotKeyEntry] = [:]
        entries.reserveCapacity(rawDict.count)
        for (rawID, rawEntry) in rawDict {
            guard let id = Int(rawID), let dict = rawEntry as? [String: Any] else {
                continue
            }
            if let parsed = Self.parseEntry(dict) {
                entries[id] = parsed
            }
        }
        return entries
    }

    public func readEntry(id: Int) -> SymbolicHotKeyEntry? {
        readAllEntries()[id]
    }

    @discardableResult
    public func setEnabled(id: Int, enabled: Bool, fallbackParameters: [Int]?) -> Bool {
        let domain = Self.domainName as CFString
        let key = Self.rootKey as CFString
        CFPreferencesAppSynchronize(domain)

        var allEntries = (CFPreferencesCopyAppValue(key, domain) as? [String: Any]) ?? [:]
        let keyString = String(id)
        var targetEntry = (allEntries[keyString] as? [String: Any]) ?? [:]
        targetEntry["enabled"] = enabled

        if targetEntry["value"] == nil, let fallbackParameters {
            targetEntry["value"] = [
                "parameters": fallbackParameters,
                "type": "standard"
            ] as [String: Any]
        }

        allEntries[keyString] = targetEntry
        CFPreferencesSetAppValue(key, allEntries as CFDictionary, domain)
        let synced = CFPreferencesAppSynchronize(domain)
        guard synced else { return false }

        // Verify the preference daemon actually persisted the expected enabled state.
        return readEntry(id: id)?.enabled == enabled
    }

    private static func parseEntry(_ dict: [String: Any]) -> SymbolicHotKeyEntry? {
        let enabled: Bool
        if let boolVal = dict["enabled"] as? Bool {
            enabled = boolVal
        } else if let numVal = dict["enabled"] as? NSNumber {
            enabled = numVal.boolValue
        } else {
            return nil
        }

        var parameters: [Int]?
        var type: String?
        if let valueDict = dict["value"] as? [String: Any] {
            if let ints = valueDict["parameters"] as? [Int] {
                parameters = ints
            } else if let nums = valueDict["parameters"] as? [NSNumber] {
                parameters = nums.map(\.intValue)
            }
            type = valueDict["type"] as? String
        }
        return SymbolicHotKeyEntry(enabled: enabled, parameters: parameters, type: type)
    }
}

/// Thread-safe in-memory store for deterministic unit testing.
public final class InMemorySymbolicHotKeysStore: SymbolicHotKeysStore, @unchecked Sendable {
    public struct WriteRecord: Sendable, Equatable {
        public let id: Int
        public let enabled: Bool
        public let fallbackParameters: [Int]?
    }

    public let assumesMacOSDefaultsForMissingEntries: Bool

    private let lock = NSLock()
    private var entries: [Int: SymbolicHotKeyEntry]
    private var shouldFailWrite: Bool
    private var shouldIgnoreWritePersistence: Bool
    private var writeHistory: [WriteRecord] = []

    public init(
        entries: [Int: SymbolicHotKeyEntry] = [:],
        assumesMacOSDefaultsForMissingEntries: Bool = false,
        shouldFailWrite: Bool = false,
        shouldIgnoreWritePersistence: Bool = false
    ) {
        self.entries = entries
        self.assumesMacOSDefaultsForMissingEntries = assumesMacOSDefaultsForMissingEntries
        self.shouldFailWrite = shouldFailWrite
        self.shouldIgnoreWritePersistence = shouldIgnoreWritePersistence
    }

    public func readAllEntries() -> [Int: SymbolicHotKeyEntry] {
        lock.withLock { entries }
    }

    public func readEntry(id: Int) -> SymbolicHotKeyEntry? {
        lock.withLock { entries[id] }
    }

    @discardableResult
    public func setEnabled(id: Int, enabled: Bool, fallbackParameters: [Int]?) -> Bool {
        lock.withLock {
            writeHistory.append(WriteRecord(id: id, enabled: enabled, fallbackParameters: fallbackParameters))
            if shouldFailWrite {
                return false
            }
            if shouldIgnoreWritePersistence {
                // Simulates CFPreferencesAppSynchronize succeeding without persisting the flip.
                return true
            }
            var existing = entries[id] ?? SymbolicHotKeyEntry(enabled: enabled, parameters: fallbackParameters, type: "standard")
            existing.enabled = enabled
            if existing.parameters == nil, let fallbackParameters {
                existing.parameters = fallbackParameters
            }
            entries[id] = existing
            return true
        }
    }

    public func setShouldFailWrite(_ fail: Bool) {
        lock.withLock { shouldFailWrite = fail }
    }

    public func setShouldIgnoreWritePersistence(_ ignore: Bool) {
        lock.withLock { shouldIgnoreWritePersistence = ignore }
    }

    public func recordedWrites() -> [WriteRecord] {
        lock.withLock { writeHistory }
    }
}

/// Abstraction over macOS `activateSettings -u` so tests never launch host system processes.
public protocol SettingsActivator: Sendable {
    func activateSystemSettings() async -> Bool
}

/// Production activator invoking Apple's `activateSettings -u` to immediately reload symbolic hotkeys.
public final class LiveSettingsActivator: SettingsActivator {
    public static let defaultExecutablePath =
        "/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings"

    private let executablePath: String

    public init(executablePath: String = LiveSettingsActivator.defaultExecutablePath) {
        self.executablePath = executablePath
    }

    public func activateSystemSettings() async -> Bool {
        let path = executablePath
        guard FileManager.default.isExecutableFile(atPath: path) else {
            BSLog.system.warning("activateSettings executable not found at \(path, privacy: .public).")
            return false
        }

        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["-u"]
            process.standardOutput = Pipe()
            process.standardError = Pipe()

            let resumeGate = ResumeOnceGate()
            process.terminationHandler = { finishedProcess in
                if resumeGate.tryClaim() {
                    continuation.resume(returning: finishedProcess.terminationStatus == 0)
                }
            }

            do {
                try process.run()
            } catch {
                BSLog.system.error("Failed to launch activateSettings: \(error.localizedDescription, privacy: .public)")
                if resumeGate.tryClaim() {
                    continuation.resume(returning: false)
                }
            }
        }
    }
}

private final class ResumeOnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func tryClaim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}

/// Minimal `Sendable` snapshot of a running macOS application used for external hotkey conflict hints.
public struct RunningAppInfo: Sendable, Equatable {
    public let localizedName: String
    public let bundleIdentifier: String?

    public init(localizedName: String, bundleIdentifier: String? = nil) {
        self.localizedName = localizedName
        self.bundleIdentifier = bundleIdentifier
    }
}

/// Abstraction over `NSWorkspace.shared.runningApplications`.
public protocol RunningAppsProvider: Sendable {
    @MainActor func runningApplications() -> [RunningAppInfo]
}

/// Production provider reading `NSWorkspace.shared.runningApplications` (excluding Jiest itself).
public final class LiveRunningAppsProvider: RunningAppsProvider {
    public init() {}

    @MainActor
    public func runningApplications() -> [RunningAppInfo] {
        let selfBundleID = Bundle.main.bundleIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { app in
            if let selfBundleID, app.bundleIdentifier == selfBundleID {
                return nil
            }
            let name = app.localizedName ?? app.bundleIdentifier ?? ""
            guard !name.isEmpty else { return nil }
            return RunningAppInfo(localizedName: name, bundleIdentifier: app.bundleIdentifier)
        }
    }
}

// MARK: - Known macOS Symbolic Hotkey Catalog

/// Metadata describing a known macOS symbolic shortcut in `com.apple.symbolichotkeys`.
public struct KnownMacOSSymbolicHotKey: Sendable, Equatable {
    public let id: Int
    public let nameKey: String
    public let categoryKey: String
    public let defaultCombo: KeyCombo
    public let defaultASCII: Int
    public let defaultEnabledOnMacOS: Bool
    public let suggestedAction: HotkeyAction?

    public var name: String {
        L10n.tr(nameKey)
    }

    public var category: String {
        L10n.tr(categoryKey)
    }

    public var settingsPath: String {
        L10n.tr("hotkey_conflict.path.category", category)
    }

    public var defaultParameters: [Int] {
        [
            defaultASCII,
            Int(defaultCombo.keyCode),
            SystemHotkeyConflictService.symbolicModifierFlags(for: defaultCombo.modifiers)
        ]
    }
}

// MARK: - SystemHotkeyConflictService

/// Detects Jiest, macOS `com.apple.symbolichotkeys`, and external-app hotkey conflicts,
/// generates step-by-step unbind tutorials, and performs verified one-click unbind/restore of
/// macOS symbolic hotkeys.
public final class SystemHotkeyConflictService: Sendable {
    /// Deep link opening macOS System Settings → Keyboard → Keyboard Shortcuts.
    public static let keyboardShortcutsSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Shortcuts"
    )

    /// Mask constants used inside `AppleSymbolicHotKeys.<id>.value.parameters[2]`.
    public static let symbolicShiftMask: UInt64 = 0x20000
    public static let symbolicControlMask: UInt64 = 0x40000
    public static let symbolicOptionMask: UInt64 = 0x80000
    public static let symbolicCommandMask: UInt64 = 0x100000

    /// Known macOS symbolic shortcuts with localized names, System Settings locations,
    /// and default bindings.
    public static let knownSymbolicHotKeys: [KnownMacOSSymbolicHotKey] = [
        // Screenshots
        KnownMacOSSymbolicHotKey(
            id: 28,
            nameKey: "hotkey_conflict.macos.28",
            categoryKey: "hotkey_conflict.category.screenshots",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift]),
            defaultASCII: 51,
            defaultEnabledOnMacOS: true,
            suggestedAction: .captureFullscreen
        ),
        KnownMacOSSymbolicHotKey(
            id: 29,
            nameKey: "hotkey_conflict.macos.29",
            categoryKey: "hotkey_conflict.category.screenshots",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.control, .shift, .command]),
            defaultASCII: 51,
            defaultEnabledOnMacOS: true,
            suggestedAction: .captureFullscreen
        ),
        KnownMacOSSymbolicHotKey(
            id: 30,
            nameKey: "hotkey_conflict.macos.30",
            categoryKey: "hotkey_conflict.category.screenshots",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift]),
            defaultASCII: 52,
            defaultEnabledOnMacOS: true,
            suggestedAction: .captureArea
        ),
        KnownMacOSSymbolicHotKey(
            id: 31,
            nameKey: "hotkey_conflict.macos.31",
            categoryKey: "hotkey_conflict.category.screenshots",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.control, .shift, .command]),
            defaultASCII: 52,
            defaultEnabledOnMacOS: true,
            suggestedAction: .captureArea
        ),
        KnownMacOSSymbolicHotKey(
            id: 184,
            nameKey: "hotkey_conflict.macos.184",
            categoryKey: "hotkey_conflict.category.screenshots",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: [.command, .shift]),
            defaultASCII: 53,
            defaultEnabledOnMacOS: true,
            suggestedAction: .captureAnyWindow
        ),

        // Spotlight / Search
        KnownMacOSSymbolicHotKey(
            id: 64,
            nameKey: "hotkey_conflict.macos.64",
            categoryKey: "hotkey_conflict.category.spotlight",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.command]),
            defaultASCII: 32,
            defaultEnabledOnMacOS: true,
            suggestedAction: nil
        ),
        KnownMacOSSymbolicHotKey(
            id: 65,
            nameKey: "hotkey_conflict.macos.65",
            categoryKey: "hotkey_conflict.category.spotlight",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.option, .command]),
            defaultASCII: 32,
            defaultEnabledOnMacOS: true,
            suggestedAction: nil
        ),

        // Input Sources
        KnownMacOSSymbolicHotKey(
            id: 60,
            nameKey: "hotkey_conflict.macos.60",
            categoryKey: "hotkey_conflict.category.input_sources",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.control]),
            defaultASCII: 32,
            defaultEnabledOnMacOS: true,
            suggestedAction: nil
        ),
        KnownMacOSSymbolicHotKey(
            id: 61,
            nameKey: "hotkey_conflict.macos.61",
            categoryKey: "hotkey_conflict.category.input_sources",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.control, .option]),
            defaultASCII: 32,
            defaultEnabledOnMacOS: false,
            suggestedAction: nil
        ),

        // Mission Control & Spaces
        KnownMacOSSymbolicHotKey(
            id: 32,
            nameKey: "hotkey_conflict.macos.32",
            categoryKey: "hotkey_conflict.category.mission_control",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_UpArrow), modifiers: [.control]),
            defaultASCII: 65535,
            defaultEnabledOnMacOS: true,
            suggestedAction: nil
        ),
        KnownMacOSSymbolicHotKey(
            id: 33,
            nameKey: "hotkey_conflict.macos.33",
            categoryKey: "hotkey_conflict.category.mission_control",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_DownArrow), modifiers: [.control]),
            defaultASCII: 65535,
            defaultEnabledOnMacOS: true,
            suggestedAction: nil
        ),
        KnownMacOSSymbolicHotKey(
            id: 36,
            nameKey: "hotkey_conflict.macos.36",
            categoryKey: "hotkey_conflict.category.mission_control",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_F11), modifiers: []),
            defaultASCII: 65535,
            defaultEnabledOnMacOS: true,
            suggestedAction: nil
        ),
        KnownMacOSSymbolicHotKey(
            id: 37,
            nameKey: "hotkey_conflict.macos.37",
            categoryKey: "hotkey_conflict.category.mission_control",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_F12), modifiers: []),
            defaultASCII: 65535,
            defaultEnabledOnMacOS: false,
            suggestedAction: nil
        ),
        KnownMacOSSymbolicHotKey(
            id: 79,
            nameKey: "hotkey_conflict.macos.79",
            categoryKey: "hotkey_conflict.category.mission_control",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_LeftArrow), modifiers: [.control]),
            defaultASCII: 65535,
            defaultEnabledOnMacOS: true,
            suggestedAction: nil
        ),
        KnownMacOSSymbolicHotKey(
            id: 80,
            nameKey: "hotkey_conflict.macos.80",
            categoryKey: "hotkey_conflict.category.mission_control",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_LeftArrow), modifiers: [.control, .shift]),
            defaultASCII: 65535,
            defaultEnabledOnMacOS: false,
            suggestedAction: nil
        ),
        KnownMacOSSymbolicHotKey(
            id: 81,
            nameKey: "hotkey_conflict.macos.81",
            categoryKey: "hotkey_conflict.category.mission_control",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_RightArrow), modifiers: [.control]),
            defaultASCII: 65535,
            defaultEnabledOnMacOS: true,
            suggestedAction: nil
        ),
        KnownMacOSSymbolicHotKey(
            id: 82,
            nameKey: "hotkey_conflict.macos.82",
            categoryKey: "hotkey_conflict.category.mission_control",
            defaultCombo: KeyCombo(keyCode: UInt32(kVK_RightArrow), modifiers: [.control, .shift]),
            defaultASCII: 65535,
            defaultEnabledOnMacOS: false,
            suggestedAction: nil
        )
    ]

    public static let screenshotSymbolicHotKeyIDs: [Int] = [28, 29, 30, 31, 184]

    private static let knownByID: [Int: KnownMacOSSymbolicHotKey] = Dictionary(
        uniqueKeysWithValues: knownSymbolicHotKeys.map { ($0.id, $0) }
    )

    private struct KnownHotkeyAppMatcher: Sendable {
        let displayName: String
        let bundleIdentifiers: [String]
        let nameSubstrings: [String]
    }

    /// Prioritized list of common macOS screenshot, launcher, and hotkey-remapping utilities.
    private static let knownHotkeyApps: [KnownHotkeyAppMatcher] = [
        KnownHotkeyAppMatcher(
            displayName: "CleanShot X",
            bundleIdentifiers: ["pl.maketheweb.cleanshotx", "pl.maketheweb.cleanshotx-setapp"],
            nameSubstrings: ["cleanshot"]
        ),
        KnownHotkeyAppMatcher(
            displayName: "Snipaste",
            bundleIdentifiers: ["com.liule.Snipaste"],
            nameSubstrings: ["snipaste"]
        ),
        KnownHotkeyAppMatcher(
            displayName: "iShot",
            bundleIdentifiers: ["cn.better365.ishot", "cn.better365.ishotpro"],
            nameSubstrings: ["ishot"]
        ),
        KnownHotkeyAppMatcher(
            displayName: "Xnip",
            bundleIdentifiers: ["com.xm.Xnip"],
            nameSubstrings: ["xnip"]
        ),
        KnownHotkeyAppMatcher(
            displayName: "Raycast",
            bundleIdentifiers: ["com.raycast.macos"],
            nameSubstrings: ["raycast"]
        ),
        KnownHotkeyAppMatcher(
            displayName: "Alfred",
            bundleIdentifiers: ["com.runningwithcrayons.Alfred"],
            nameSubstrings: ["alfred"]
        ),
        KnownHotkeyAppMatcher(
            displayName: "Karabiner-Elements",
            bundleIdentifiers: ["org.pqrs.Karabiner-Elements", "org.pqrs.Karabiner-EventViewer"],
            nameSubstrings: ["karabiner"]
        )
    ]

    private let store: any SymbolicHotKeysStore
    private let activator: any SettingsActivator
    private let runningAppsProvider: any RunningAppsProvider

    public init(
        store: any SymbolicHotKeysStore = LiveSymbolicHotKeysStore(),
        activator: any SettingsActivator = LiveSettingsActivator(),
        runningAppsProvider: any RunningAppsProvider = LiveRunningAppsProvider()
    ) {
        self.store = store
        self.activator = activator
        self.runningAppsProvider = runningAppsProvider
    }

    // MARK: - Decoding & Formatting

    /// Decodes a `KeyCombo` from `AppleSymbolicHotKeys.<id>.value.parameters` (`[ascii, keyCode, flags]`).
    /// Cleanly maps Shift (`0x20000`), Control (`0x40000`), Option (`0x80000`), and Command (`0x100000`)
    /// while ignoring device-dependent, function-key, numeric-pad, and Caps Lock bits.
    public static func decodeKeyCombo(from parameters: [Int]) -> KeyCombo? {
        guard parameters.count >= 3 else { return nil }
        let keyCode = parameters[1]
        // 65535 (0xFFFF) is macOS's sentinel for an unassigned symbolic hotkey.
        guard keyCode >= 0 && keyCode < 0xFFFF else { return nil }

        let rawFlags = UInt64(bitPattern: Int64(parameters[2]))
        var modifiers: KeyModifiers = []
        if (rawFlags & symbolicShiftMask) != 0 { modifiers.insert(.shift) }
        if (rawFlags & symbolicControlMask) != 0 { modifiers.insert(.control) }
        if (rawFlags & symbolicOptionMask) != 0 { modifiers.insert(.option) }
        if (rawFlags & symbolicCommandMask) != 0 { modifiers.insert(.command) }

        return KeyCombo(keyCode: UInt32(keyCode), modifiers: modifiers)
    }

    /// Encodes `KeyModifiers` into the macOS `AppleSymbolicHotKeys` modifier mask.
    public static func symbolicModifierFlags(for modifiers: KeyModifiers) -> Int {
        var flags: UInt64 = 0
        if modifiers.contains(.shift) { flags |= symbolicShiftMask }
        if modifiers.contains(.control) { flags |= symbolicControlMask }
        if modifiers.contains(.option) { flags |= symbolicOptionMask }
        if modifiers.contains(.command) { flags |= symbolicCommandMask }
        return Int(flags)
    }

    /// Formats a `KeyCombo`, including arrow keys used by Mission Control shortcuts.
    public static func formattedDisplayString(for combo: KeyCombo) -> String {
        let keyLabel: String
        switch Int(combo.keyCode) {
        case kVK_LeftArrow: keyLabel = "←"
        case kVK_RightArrow: keyLabel = "→"
        case kVK_UpArrow: keyLabel = "↑"
        case kVK_DownArrow: keyLabel = "↓"
        default: keyLabel = KeyCombo.keyLabel(for: combo.keyCode)
        }
        return "\(combo.modifiers.symbolString)\(keyLabel)"
    }

    // MARK: - Conflict Detection

    /// Detects both internal Jiest conflicts and enabled macOS symbolic hotkey conflicts for `combo`.
    public func detectConflicts(
        for combo: KeyCombo,
        excluding action: HotkeyAction?,
        currentMapping: [HotkeyAction: KeyCombo]
    ) -> [HotkeyConflict] {
        var conflicts: [HotkeyConflict] = []

        // 1. Internal Jiest conflicts (deterministic order by HotkeyAction.allCases)
        for otherAction in HotkeyAction.allCases where otherAction != action {
            if currentMapping[otherAction] == combo {
                conflicts.append(makeInternalConflict(for: combo, existingAction: otherAction))
            }
        }

        // 2. Enabled macOS symbolic system shortcuts
        conflicts.append(contentsOf: detectSystemConflicts(for: combo))

        return conflicts
    }

    /// Detects all currently enabled macOS symbolic hotkeys whose active binding matches `combo`.
    public func detectSystemConflicts(for combo: KeyCombo) -> [HotkeyConflict] {
        let entries = store.readAllEntries()
        var matches: [(id: Int, conflict: HotkeyConflict)] = []
        var visitedIDs: Set<Int> = []

        // Check every entry explicitly present in the store first.
        for (id, entry) in entries {
            visitedIDs.insert(id)
            guard entry.enabled else { continue }

            let resolvedCombo: KeyCombo?
            if let parameters = entry.parameters {
                resolvedCombo = Self.decodeKeyCombo(from: parameters)
            } else {
                // Entries like "79": { "enabled": true } omit "value" and inherit macOS defaults.
                resolvedCombo = Self.knownByID[id]?.defaultCombo
            }

            guard resolvedCombo == combo else { continue }
            matches.append((id, makeSystemShortcutConflict(symbolicHotKeyID: id, combo: combo)))
        }

        // On real macOS, untouched default-enabled shortcuts (e.g. 28/29/30/31/184) are omitted from the plist.
        if store.assumesMacOSDefaultsForMissingEntries {
            for known in Self.knownSymbolicHotKeys where known.defaultEnabledOnMacOS && !visitedIDs.contains(known.id) {
                guard known.defaultCombo == combo else { continue }
                matches.append((known.id, makeSystemShortcutConflict(symbolicHotKeyID: known.id, combo: combo)))
            }
        }

        return matches
            .sorted { $0.id < $1.id }
            .map(\.conflict)
    }

    /// Probes the 5 standard macOS Screenshot shortcuts (`28`, `29`, `30`, `31`, `184`) for live takeover UI.
    public func probeMacOSScreenshotShortcuts() -> [MacOSScreenshotPresetStatus] {
        let entries = store.readAllEntries()

        return Self.screenshotSymbolicHotKeyIDs.compactMap { id in
            guard let known = Self.knownByID[id], let suggestedAction = known.suggestedAction else {
                return nil
            }

            let isEnabled: Bool
            let activeCombo: KeyCombo
            if let entry = entries[id] {
                isEnabled = entry.enabled
                if let parameters = entry.parameters, let decoded = Self.decodeKeyCombo(from: parameters) {
                    activeCombo = decoded
                } else {
                    activeCombo = known.defaultCombo
                }
            } else {
                isEnabled = store.assumesMacOSDefaultsForMissingEntries && known.defaultEnabledOnMacOS
                activeCombo = known.defaultCombo
            }

            let conflict = isEnabled
                ? makeSystemShortcutConflict(symbolicHotKeyID: id, combo: activeCombo)
                : nil

            return MacOSScreenshotPresetStatus(
                id: id,
                name: known.name,
                combo: activeCombo,
                suggestedAction: suggestedAction,
                isSystemEnabled: isEnabled,
                conflict: conflict
            )
        }
    }

    // MARK: - One-Click Unbind & Restore

    /// Disables a conflicting macOS symbolic hotkey (`enabled = false`) and immediately invokes
    /// `activateSettings -u`. Falls back gracefully to `.requiresManualSteps` if writing,
    /// verification, or activation fails.
    public func unbindSystemConflict(_ conflict: HotkeyConflict) async -> HotkeyUnbindResult {
        switch conflict.source {
        case let .macOSSystemShortcut(symbolicHotKeyID, _, _, _):
            let localizedName = Self.knownByID[symbolicHotKeyID]?.name
                ?? L10n.tr("hotkey_conflict.macos.generic_name", symbolicHotKeyID)
            let freshSteps = makeSystemShortcutConflict(
                symbolicHotKeyID: symbolicHotKeyID,
                combo: conflict.combo
            ).tutorialSteps
            let fallbackParameters = Self.knownByID[symbolicHotKeyID]?.defaultParameters ?? [
                65535,
                Int(conflict.combo.keyCode),
                Self.symbolicModifierFlags(for: conflict.combo.modifiers)
            ]

            let didWrite = store.setEnabled(
                id: symbolicHotKeyID,
                enabled: false,
                fallbackParameters: fallbackParameters
            )
            let verifiedDisabled = didWrite && (store.readEntry(id: symbolicHotKeyID)?.enabled == false)

            guard verifiedDisabled else {
                return .requiresManualSteps(
                    reason: L10n.tr("hotkey_conflict.unbind.write_failed", localizedName),
                    tutorialSteps: freshSteps,
                    settingsURL: conflict.systemSettingsURL ?? Self.keyboardShortcutsSettingsURL
                )
            }

            let didActivate = await activator.activateSystemSettings()
            guard didActivate else {
                return .requiresManualSteps(
                    reason: L10n.tr("hotkey_conflict.unbind.activate_failed", localizedName),
                    tutorialSteps: freshSteps,
                    settingsURL: conflict.systemSettingsURL ?? Self.keyboardShortcutsSettingsURL
                )
            }

            let display = Self.formattedDisplayString(for: conflict.combo)
            return .success(message: L10n.tr("hotkey_conflict.unbind.success", localizedName, display))

        case let .internalAction(existingAction):
            let display = Self.formattedDisplayString(for: conflict.combo)
            let freshSteps = makeInternalConflict(for: conflict.combo, existingAction: existingAction).tutorialSteps
            return .requiresManualSteps(
                reason: L10n.tr("hotkey_conflict.unbind.internal_reason", existingAction.displayName, display),
                tutorialSteps: freshSteps,
                settingsURL: nil
            )

        case let .externalApp(suspectedAppName, _):
            let display = Self.formattedDisplayString(for: conflict.combo)
            let reason: String
            if let suspectedAppName {
                reason = L10n.tr(
                    "hotkey_conflict.unbind.external_named_reason",
                    suspectedAppName,
                    display,
                    suspectedAppName
                )
            } else {
                reason = L10n.tr("hotkey_conflict.unbind.external_unknown_reason", display)
            }
            return .requiresManualSteps(
                reason: reason,
                tutorialSteps: conflict.tutorialSteps,
                settingsURL: conflict.systemSettingsURL ?? Self.keyboardShortcutsSettingsURL
            )
        }
    }

    /// Re-enables a previously disabled macOS symbolic hotkey (`enabled = true`) and reloads settings.
    public func restoreDisabledSystemShortcut(symbolicHotKeyID: Int) async -> Bool {
        let fallbackParameters = Self.knownByID[symbolicHotKeyID]?.defaultParameters
        let didWrite = store.setEnabled(
            id: symbolicHotKeyID,
            enabled: true,
            fallbackParameters: fallbackParameters
        )
        guard didWrite, store.readEntry(id: symbolicHotKeyID)?.enabled == true else {
            return false
        }
        return await activator.activateSystemSettings()
    }

    // MARK: - External App Diagnostics

    /// Builds an actionable `.externalApp` conflict when Carbon `RegisterEventHotKey` fails
    /// (for example with `eventHotKeyExistsErr` `-9878`).
    @MainActor
    public func makeExternalAppConflict(for combo: KeyCombo, osStatus: Int32) -> HotkeyConflict {
        let running = runningAppsProvider.runningApplications()
        let suspectedApps = detectSuspectedHotkeyApps(in: running)
        let primarySuspect = suspectedApps.first
        let display = Self.formattedDisplayString(for: combo)

        let summary: String
        let detail: String
        var tutorialSteps: [String]

        if let primarySuspect {
            let otherNames = suspectedApps.dropFirst().prefix(2)
            let suspectList = ([primarySuspect] + otherNames).joined(separator: ", ")
            summary = L10n.tr("hotkey_conflict.external.named_summary", primarySuspect)
            detail = L10n.tr("hotkey_conflict.external.named_detail", display, osStatus, suspectList)
            tutorialSteps = [
                L10n.tr("hotkey_conflict.external.step1_named", primarySuspect),
                L10n.tr("hotkey_conflict.external.step2", display),
                L10n.tr("hotkey_conflict.external.step3_named", primarySuspect, display, suspectList),
                L10n.tr("hotkey_conflict.external.step4", display)
            ]
        } else {
            summary = L10n.tr("hotkey_conflict.external.unknown_summary")
            detail = L10n.tr("hotkey_conflict.external.unknown_detail", display, osStatus)
            tutorialSteps = [
                L10n.tr("hotkey_conflict.external.unknown_step1", display),
                L10n.tr("hotkey_conflict.external.unknown_step2", display),
                L10n.tr("hotkey_conflict.external.unknown_step3")
            ]
        }

        return HotkeyConflict(
            id: "external-\(osStatus)-\(combo.keyCode)-\(combo.modifiers.rawValue)",
            combo: combo,
            source: .externalApp(suspectedAppName: primarySuspect, osStatus: osStatus),
            canAutoUnbind: false,
            summary: summary,
            detail: detail,
            tutorialSteps: tutorialSteps,
            systemSettingsURL: Self.keyboardShortcutsSettingsURL
        )
    }

    /// Scans `runningApps` for known global-hotkey-claiming utilities in priority order.
    public func detectSuspectedHotkeyApps(in runningApps: [RunningAppInfo]) -> [String] {
        var matched: [String] = []
        for candidate in Self.knownHotkeyApps {
            let isRunning = runningApps.contains { app in
                if let bundleID = app.bundleIdentifier?.lowercased(),
                   candidate.bundleIdentifiers.contains(where: { bundleID == $0.lowercased() || bundleID.hasPrefix($0.lowercased() + ".") })
                {
                    return true
                }
                let lowerName = app.localizedName.lowercased()
                return candidate.nameSubstrings.contains(where: { lowerName.contains($0) })
            }
            if isRunning {
                matched.append(candidate.displayName)
            }
        }
        return matched
    }

    // MARK: - Conflict Builders

    public func makeInternalConflict(for combo: KeyCombo, existingAction: HotkeyAction) -> HotkeyConflict {
        let display = Self.formattedDisplayString(for: combo)
        let actionName = existingAction.displayName
        return HotkeyConflict(
            id: "internal-\(existingAction.rawValue)-\(combo.keyCode)-\(combo.modifiers.rawValue)",
            combo: combo,
            source: .internalAction(existingAction),
            canAutoUnbind: true,
            summary: L10n.tr("hotkey_conflict.internal.summary", actionName),
            detail: L10n.tr("hotkey_conflict.internal.detail", display, actionName),
            tutorialSteps: [
                L10n.tr("hotkey_conflict.internal.step1", actionName, display),
                L10n.tr("hotkey_conflict.internal.step2", actionName)
            ],
            systemSettingsURL: nil
        )
    }

    public func makeSystemShortcutConflict(symbolicHotKeyID: Int, combo: KeyCombo) -> HotkeyConflict {
        let display = Self.formattedDisplayString(for: combo)

        if let known = Self.knownByID[symbolicHotKeyID] {
            let knownName = known.name
            let knownCategory = known.category
            let knownSettingsPath = known.settingsPath
            let steps = [
                L10n.tr("hotkey_conflict.macos.step1", knownName, display),
                L10n.tr("hotkey_conflict.macos.step2", knownSettingsPath),
                L10n.tr("hotkey_conflict.macos.step3", knownName, display),
                L10n.tr("hotkey_conflict.macos.step4", display)
            ]
            return HotkeyConflict(
                id: "macos-\(symbolicHotKeyID)-\(combo.keyCode)-\(combo.modifiers.rawValue)",
                combo: combo,
                source: .macOSSystemShortcut(
                    symbolicHotKeyID: symbolicHotKeyID,
                    name: knownName,
                    category: knownCategory,
                    settingsPath: knownSettingsPath
                ),
                canAutoUnbind: true,
                summary: L10n.tr("hotkey_conflict.macos.summary", knownName),
                detail: L10n.tr("hotkey_conflict.macos.detail", knownName, knownCategory, display),
                tutorialSteps: steps,
                systemSettingsURL: Self.keyboardShortcutsSettingsURL
            )
        }

        let genericName = L10n.tr("hotkey_conflict.macos.generic_name", symbolicHotKeyID)
        let genericCategory = L10n.tr("hotkey_conflict.category.keyboard_shortcuts")
        let genericPath = L10n.tr("hotkey_conflict.path.base")
        let steps = [
            L10n.tr("hotkey_conflict.macos.generic_step1", genericName, display),
            L10n.tr("hotkey_conflict.macos.generic_step2", genericPath, display),
            L10n.tr("hotkey_conflict.macos.generic_step3")
        ]
        return HotkeyConflict(
            id: "macos-\(symbolicHotKeyID)-\(combo.keyCode)-\(combo.modifiers.rawValue)",
            combo: combo,
            source: .macOSSystemShortcut(
                symbolicHotKeyID: symbolicHotKeyID,
                name: genericName,
                category: genericCategory,
                settingsPath: genericPath
            ),
            canAutoUnbind: true,
            summary: L10n.tr("hotkey_conflict.macos.generic_summary", genericName),
            detail: L10n.tr("hotkey_conflict.macos.generic_detail", symbolicHotKeyID, display),
            tutorialSteps: steps,
            systemSettingsURL: Self.keyboardShortcutsSettingsURL
        )
    }
}
