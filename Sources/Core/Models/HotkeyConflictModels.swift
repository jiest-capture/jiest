import Foundation

/// Identifies the owner of a conflicting keyboard shortcut.
public enum HotkeyConflictSource: Sendable, Equatable {
    /// Another Jiest action already uses this `KeyCombo`.
    case internalAction(HotkeyAction)
    /// A macOS symbolic system hotkey (`com.apple.symbolichotkeys`) owns this `KeyCombo`.
    case macOSSystemShortcut(
        symbolicHotKeyID: Int,
        name: String,
        category: String,
        settingsPath: String
    )
    /// Another running application or macOS subsystem rejected Carbon registration.
    case externalApp(suspectedAppName: String?, osStatus: Int32)
}

/// Structured conflict diagnostic, auto-unbind capability, and step-by-step unbind guide.
public struct HotkeyConflict: Sendable, Equatable, Identifiable {
    public let id: String
    public let combo: KeyCombo
    public let source: HotkeyConflictSource
    public let canAutoUnbind: Bool
    public let summary: String
    public let detail: String
    public let tutorialSteps: [String]
    public let systemSettingsURL: URL?

    public init(
        id: String,
        combo: KeyCombo,
        source: HotkeyConflictSource,
        canAutoUnbind: Bool,
        summary: String,
        detail: String,
        tutorialSteps: [String],
        systemSettingsURL: URL? = nil
    ) {
        self.id = id
        self.combo = combo
        self.source = source
        self.canAutoUnbind = canAutoUnbind
        self.summary = summary
        self.detail = detail
        self.tutorialSteps = tutorialSteps
        self.systemSettingsURL = systemSettingsURL
    }

    /// Convenience accessor returning the symbolic hotkey ID when `source` is `.macOSSystemShortcut`.
    public var symbolicHotKeyID: Int? {
        if case let .macOSSystemShortcut(id, _, _, _) = source {
            return id
        }
        return nil
    }
}

/// Live registration and conflict state for a single Jiest `HotkeyAction`.
public enum HotkeyRegistrationStatus: Sendable, Equatable {
    case unassigned
    case registered
    case conflict(HotkeyConflict)
    case failed(osStatus: Int32, message: String)
}

/// Result of attempting to automatically unbind a conflicting macOS system shortcut.
public enum HotkeyUnbindResult: Sendable, Equatable {
    case success(message: String)
    case requiresManualSteps(reason: String, tutorialSteps: [String], settingsURL: URL?)
}

/// Live status of a standard macOS screenshot shortcut (`28`, `29`, `30`, `31`, `184`)
/// so Preferences can offer one-click takeover or guided unbinding.
public struct MacOSScreenshotPresetStatus: Sendable, Equatable, Identifiable {
    /// macOS symbolic hotkey identifier (`28`, `29`, `30`, `31`, or `184`).
    public let id: Int
    public let name: String
    public let combo: KeyCombo
    public let suggestedAction: HotkeyAction
    public let isSystemEnabled: Bool
    public let conflict: HotkeyConflict?

    public init(
        id: Int,
        name: String,
        combo: KeyCombo,
        suggestedAction: HotkeyAction,
        isSystemEnabled: Bool,
        conflict: HotkeyConflict?
    ) {
        self.id = id
        self.name = name
        self.combo = combo
        self.suggestedAction = suggestedAction
        self.isSystemEnabled = isSystemEnabled
        self.conflict = conflict
    }
}
