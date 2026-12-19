import AppKit
import Carbon.HIToolbox
import Foundation

/// Abstraction over Carbon global hotkey C APIs so unit tests can verify registration,
/// re-registration, event dispatch, and cleanup without mutating system-wide hotkeys.
@MainActor
public protocol CarbonHotKeyBackend: AnyObject {
    func installHandler(signature: OSType, onHotKeyID: @escaping @MainActor (UInt32) -> Void) -> OSStatus
    func removeHandler()
    func registerHotKey(
        keyCode: UInt32,
        modifiers: UInt32,
        hotKeyID: UInt32,
        signature: OSType
    ) -> (status: OSStatus, token: UInt64?)
    func unregisterHotKey(token: UInt64)
}

/// Thread-safe bridge passed via `userData` to Carbon's C callback.
/// Only mutated/torn down on the main thread when the Carbon event handler is installed/removed.
private final class CarbonEventDispatchBridge: @unchecked Sendable {
    let signature: OSType
    let onHotKeyID: @MainActor (UInt32) -> Void

    init(signature: OSType, onHotKeyID: @escaping @MainActor (UInt32) -> Void) {
        self.signature = signature
        self.onHotKeyID = onHotKeyID
    }

    func dispatch(hotKeyID: UInt32) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                onHotKeyID(hotKeyID)
            }
        } else {
            let callback = onHotKeyID
            Task { @MainActor in
                callback(hotKeyID)
            }
        }
    }
}

private func jiestCarbonHotKeyCallback(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    _ = nextHandler
    guard let event, let userData else {
        return OSStatus(eventNotHandledErr)
    }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )

    guard status == noErr else {
        return status
    }

    let bridge = Unmanaged<CarbonEventDispatchBridge>.fromOpaque(userData).takeUnretainedValue()
    guard hotKeyID.signature == bridge.signature else {
        return OSStatus(eventNotHandledErr)
    }

    bridge.dispatch(hotKeyID: hotKeyID.id)
    return noErr
}

/// Production Carbon HIToolbox implementation of `CarbonHotKeyBackend`.
@MainActor
public final class LiveCarbonHotKeyBackend: CarbonHotKeyBackend {
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private nonisolated(unsafe) var registeredRefs: [UInt64: EventHotKeyRef] = [:]
    private nonisolated(unsafe) var dispatchBridge: CarbonEventDispatchBridge?
    private var nextToken: UInt64 = 1

    public init() {}

    deinit {
        for ref in registeredRefs.values {
            UnregisterEventHotKey(ref)
        }
        registeredRefs.removeAll()
        if let handlerRef = eventHandlerRef {
            RemoveEventHandler(handlerRef)
            eventHandlerRef = nil
        }
        dispatchBridge = nil
    }

    public func installHandler(signature: OSType, onHotKeyID: @escaping @MainActor (UInt32) -> Void) -> OSStatus {
        removeHandler()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let bridge = CarbonEventDispatchBridge(signature: signature, onHotKeyID: onHotKeyID)
        let userData = Unmanaged.passUnretained(bridge).toOpaque()
        var handlerRef: EventHandlerRef?

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            jiestCarbonHotKeyCallback,
            1,
            &eventSpec,
            userData,
            &handlerRef
        )

        if status == noErr, let handlerRef {
            self.dispatchBridge = bridge
            self.eventHandlerRef = handlerRef
        }
        return status
    }

    public func removeHandler() {
        if let handlerRef = eventHandlerRef {
            RemoveEventHandler(handlerRef)
            eventHandlerRef = nil
        }
        dispatchBridge = nil
    }

    public func registerHotKey(
        keyCode: UInt32,
        modifiers: UInt32,
        hotKeyID: UInt32,
        signature: OSType
    ) -> (status: OSStatus, token: UInt64?) {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return (OSStatus(eventNotHandledErr), nil) }
        let carbonID = EventHotKeyID(signature: signature, id: hotKeyID)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            carbonID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard status == noErr, let hotKeyRef else {
            return (status, nil)
        }
        let token = nextToken
        nextToken &+= 1
        registeredRefs[token] = hotKeyRef
        return (noErr, token)
    }

    public func unregisterHotKey(token: UInt64) {
        if let ref = registeredRefs.removeValue(forKey: token) {
            UnregisterEventHotKey(ref)
        }
    }
}

/// Production Carbon global hotkey manager supporting all 11 Jiest `HotkeyAction`s (SPEC §12.1).
@MainActor
public final class GlobalHotkeyManager: GlobalHotkeyManaging {
    /// FourCharCode `"JEST"` (`0x4A455354`) identifying Jiest's Carbon hotkeys.
    public static let hotKeySignature: OSType = 0x4A45_5354

    /// macOS Ventura/Sonoma/Sequoia/Tahoe Keyboard Shortcuts pane URL.
    public static let keyboardSettingsURLs: [URL] = [
        URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Shortcuts"),
        URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"),
        URL(string: "x-apple.systempreferences:com.apple.preference.keyboard?Shortcuts")
    ].compactMap { $0 }

    private let backend: any CarbonHotKeyBackend
    private let conflictService: SystemHotkeyConflictService
    private let openURL: @MainActor (URL) -> Bool

    private enum RegistrationFailureReason {
        case handlerInstallFailed(OSStatus)
        case invalidKeyCombo(KeyCombo)
        case registrationRefused(KeyCombo, OSStatus)

        func localizedStatus() -> HotkeyRegistrationStatus {
            switch self {
            case .handlerInstallFailed(let status):
                return .failed(
                    osStatus: status,
                    message: L10n.tr("hotkey_conflict.registration.handler_failed", status)
                )
            case .invalidKeyCombo(let combo):
                return .failed(
                    osStatus: OSStatus(paramErr),
                    message: L10n.tr("hotkey_conflict.registration.modifier_required", combo.displayString)
                )
            case .registrationRefused(let combo, let status):
                return .failed(
                    osStatus: status,
                    message: L10n.tr("hotkey_conflict.registration.refused", combo.displayString, status)
                )
            }
        }
    }

    private var handler: (@MainActor (HotkeyAction) -> Void)?
    private var registeredTokens: [HotkeyAction: UInt64] = [:]
    private var registeredMapping: [HotkeyAction: KeyCombo] = [:]
    private var lastRequestedMapping: [HotkeyAction: KeyCombo] = [:]
    private var registrationStatuses: [HotkeyAction: HotkeyRegistrationStatus] = [:]
    private var failureReasons: [HotkeyAction: RegistrationFailureReason] = [:]
    private var registeredWithConflictActions: Set<HotkeyAction> = []
    private var externalConflictStatuses: [KeyCombo: OSStatus] = [:]
    private var isHandlerInstalled = false

    public init(
        backend: (any CarbonHotKeyBackend)? = nil,
        conflictService: SystemHotkeyConflictService? = nil,
        openURL: (@MainActor (URL) -> Bool)? = nil
    ) {
        self.backend = backend ?? LiveCarbonHotKeyBackend()
        self.conflictService = conflictService ?? SystemHotkeyConflictService()
        self.openURL = openURL ?? { url in NSWorkspace.shared.open(url) }
    }

    /// Stable, deterministic Carbon hotkey ID (`1...19`, ID 4 reserved) for each `HotkeyAction`.
    public static func hotKeyID(for action: HotkeyAction) -> UInt32 {
        switch action {
        case .captureFullscreen: return 1
        case .captureArea: return 2
        case .captureActiveWindow: return 3
        case .captureScrollingDown: return 5
        case .captureScrollingUp: return 6
        case .repeatLastArea: return 7
        case .captureDelayed: return 8
        case .instantOCR: return 9
        case .loadFromClipboard: return 10
        case .showApp: return 11
        case .toggleCaptureStack: return 12
        case .toggleRecording: return 13
        case .disableAllClickThrough: return 14
        case .openLibrary: return 15
        case .togglePinnedVisibility: return 16
        case .pinClipboard: return 17
        case .toggleRecordingPause: return 18
        case .stopRecording: return 19
        }
    }

    /// Reverse lookup from Carbon hotkey ID back to `HotkeyAction`.
    public static func action(for hotKeyID: UInt32) -> HotkeyAction? {
        switch hotKeyID {
        case 1: return .captureFullscreen
        case 2: return .captureArea
        case 3: return .captureActiveWindow
        case 5: return .captureScrollingDown
        case 6: return .captureScrollingUp
        case 7: return .repeatLastArea
        case 8: return .captureDelayed
        case 9: return .instantOCR
        case 10: return .loadFromClipboard
        case 11: return .showApp
        case 12: return .toggleCaptureStack
        case 13: return .toggleRecording
        case 14: return .disableAllClickThrough
        case 15: return .openLibrary
        case 16: return .togglePinnedVisibility
        case 17: return .pinClipboard
        case 18: return .toggleRecordingPause
        case 19: return .stopRecording
        default: return nil
        }
    }

    /// Returns true if `combo` is a valid global shortcut (requires at least one modifier or a function key).
    public static func isValidGlobalKeyCombo(_ combo: KeyCombo) -> Bool {
        if !combo.modifiers.isEmpty {
            return true
        }
        return Self.functionKeyCodes.contains(Int(combo.keyCode))
    }

    private static let functionKeyCodes: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
        kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
        kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]

    public func registerHotkeys(
        _ mapping: [HotkeyAction: KeyCombo],
        handler: @escaping @MainActor (HotkeyAction) -> Void
    ) {
        self.handler = handler
        self.lastRequestedMapping = mapping

        // Avoid tearing down and re-registering Carbon hotkeys when unrelated preferences change,
        // unless a previously conflicting shortcut has now cleared and needs a fresh Carbon pass.
        if isHandlerInstalled
            && mapping == registeredMapping
            && registeredTokens.count == mapping.count
            && externalConflictStatuses.isEmpty
            && !hasResolvedConflictRequiringFreshRegistration(for: mapping)
        {
            refreshStatusesForRegisteredMapping(mapping)
            return
        }

        performRegistration(mapping: mapping)
    }

    public func unregisterAll() {
        unregisterTokensOnly()
        removeEventHandlerIfNeeded()
        handler = nil
        lastRequestedMapping.removeAll()
        registrationStatuses.removeAll()
        failureReasons.removeAll()
        registeredWithConflictActions.removeAll()
        externalConflictStatuses.removeAll()
    }

    public func isRegistered(_ action: HotkeyAction) -> Bool {
        registeredTokens[action] != nil
    }

    public var registeredActions: Set<HotkeyAction> {
        Set(registeredTokens.keys)
    }

    public func registrationStatus(for action: HotkeyAction) -> HotkeyRegistrationStatus {
        if isRegistered(action), let combo = registeredMapping[action] {
            let liveConflicts = conflictService.detectConflicts(
                for: combo,
                excluding: action,
                currentMapping: lastRequestedMapping
            )
            if let blockingConflict = liveConflicts.first {
                registeredWithConflictActions.insert(action)
                let status = HotkeyRegistrationStatus.conflict(blockingConflict)
                registrationStatuses[action] = status
                return status
            }
            registrationStatuses[action] = .registered
            return .registered
        }
        if let reason = failureReasons[action] {
            let status = reason.localizedStatus()
            registrationStatuses[action] = status
            return status
        }
        if let combo = lastRequestedMapping[action] {
            let liveConflicts = conflictService.detectConflicts(
                for: combo,
                excluding: action,
                currentMapping: lastRequestedMapping
            )
            if let knownConflict = liveConflicts.first {
                let status = HotkeyRegistrationStatus.conflict(knownConflict)
                registrationStatuses[action] = status
                return status
            }
            if let osStatus = externalConflictStatuses[combo] {
                let externalConflict = conflictService.makeExternalAppConflict(
                    for: combo,
                    osStatus: osStatus
                )
                let status = HotkeyRegistrationStatus.conflict(externalConflict)
                registrationStatuses[action] = status
                return status
            }
        }
        if let status = registrationStatuses[action] {
            return status
        }
        return .unassigned
    }

    public func detectConflicts(
        for combo: KeyCombo,
        excluding action: HotkeyAction?,
        currentMapping: [HotkeyAction: KeyCombo]
    ) -> [HotkeyConflict] {
        var conflicts = conflictService.detectConflicts(
            for: combo,
            excluding: action,
            currentMapping: currentMapping
        )

        if let osStatus = externalConflictStatuses[combo] {
            let alreadyExplainedBySystem = conflicts.contains { conflict in
                if case .macOSSystemShortcut = conflict.source {
                    return true
                }
                return false
            }
            if !alreadyExplainedBySystem {
                conflicts.append(
                    conflictService.makeExternalAppConflict(for: combo, osStatus: osStatus)
                )
            }
        }

        return conflicts
    }

    public func unbindSystemConflict(_ conflict: HotkeyConflict) async -> HotkeyUnbindResult {
        let result = await conflictService.unbindSystemConflict(conflict)
        if case .success = result, !lastRequestedMapping.isEmpty {
            if handler != nil {
                performRegistration(mapping: lastRequestedMapping)
            } else {
                refreshStatusesForRegisteredMapping(lastRequestedMapping)
            }
        }
        return result
    }

    public func restoreDisabledSystemShortcut(symbolicHotKeyID: Int) async -> Bool {
        let restored = await conflictService.restoreDisabledSystemShortcut(symbolicHotKeyID: symbolicHotKeyID)
        if restored, !lastRequestedMapping.isEmpty {
            refreshStatusesForRegisteredMapping(lastRequestedMapping)
        }
        return restored
    }

    public func probeMacOSScreenshotShortcuts() -> [MacOSScreenshotPresetStatus] {
        conflictService.probeMacOSScreenshotShortcuts()
    }

    public func openSystemKeyboardSettings() {
        for url in Self.keyboardSettingsURLs {
            if openURL(url) {
                return
            }
        }
        let fallbackApp = URL(fileURLWithPath: "/System/Applications/System Settings.app")
        _ = openURL(fallbackApp)
    }

    public func openSystemKeyboardShortcutsSettings() {
        openSystemKeyboardSettings()
    }

    private func performRegistration(mapping: [HotkeyAction: KeyCombo]) {
        unregisterTokensOnly()
        registrationStatuses.removeAll()
        failureReasons.removeAll()
        registeredWithConflictActions.removeAll()
        externalConflictStatuses.removeAll()

        guard !mapping.isEmpty else {
            removeEventHandlerIfNeeded()
            for action in HotkeyAction.allCases {
                registrationStatuses[action] = .unassigned
            }
            return
        }

        if !isHandlerInstalled {
            let status = backend.installHandler(signature: Self.hotKeySignature) { [weak self] id in
                self?.handleHotKeyPressed(id: id)
            }
            guard status == noErr else {
                BSLog.system.error("Failed to install Carbon hotkey event handler (OSStatus \(status)).")
                for action in HotkeyAction.allCases {
                    if mapping[action] != nil {
                        let reason = RegistrationFailureReason.handlerInstallFailed(status)
                        failureReasons[action] = reason
                        registrationStatuses[action] = reason.localizedStatus()
                    } else {
                        registrationStatuses[action] = .unassigned
                    }
                }
                return
            }
            isHandlerInstalled = true
        }

        // Register in deterministic order across all 11 actions.
        var appliedMapping: [HotkeyAction: KeyCombo] = [:]
        for action in HotkeyAction.allCases {
            guard let combo = mapping[action] else {
                registrationStatuses[action] = .unassigned
                continue
            }
            guard Self.isValidGlobalKeyCombo(combo) else {
                BSLog.system.warning("Skipping invalid global hotkey for \(action.rawValue, privacy: .public): \(combo.displayString, privacy: .public)")
                let reason = RegistrationFailureReason.invalidKeyCombo(combo)
                failureReasons[action] = reason
                registrationStatuses[action] = reason.localizedStatus()
                continue
            }

            let detectedConflicts = conflictService.detectConflicts(
                for: combo,
                excluding: action,
                currentMapping: mapping
            )

            let hotKeyID = Self.hotKeyID(for: action)
            let result = backend.registerHotKey(
                keyCode: combo.keyCode,
                modifiers: combo.modifiers.carbonModifiers,
                hotKeyID: hotKeyID,
                signature: Self.hotKeySignature
            )

            if result.status == noErr, let token = result.token {
                registeredTokens[action] = token
                appliedMapping[action] = combo
                if let blockingConflict = detectedConflicts.first {
                    registeredWithConflictActions.insert(action)
                    registrationStatuses[action] = .conflict(blockingConflict)
                } else {
                    registrationStatuses[action] = .registered
                }
            } else if result.status == OSStatus(eventHotKeyExistsErr) {
                BSLog.system.warning(
                    "Global hotkey \(combo.displayString, privacy: .public) for \(action.rawValue, privacy: .public) is already occupied (eventHotKeyExistsErr / \(result.status))."
                )
                if let knownConflict = detectedConflicts.first {
                    registrationStatuses[action] = .conflict(knownConflict)
                } else {
                    externalConflictStatuses[combo] = result.status
                    let externalConflict = conflictService.makeExternalAppConflict(
                        for: combo,
                        osStatus: result.status
                    )
                    registrationStatuses[action] = .conflict(externalConflict)
                }
            } else {
                BSLog.system.warning(
                    "Could not register global hotkey \(combo.displayString, privacy: .public) for \(action.rawValue, privacy: .public) (OSStatus \(result.status))."
                )
                let reason = RegistrationFailureReason.registrationRefused(combo, result.status)
                failureReasons[action] = reason
                registrationStatuses[action] = reason.localizedStatus()
            }
        }
        registeredMapping = appliedMapping
    }

    private func hasResolvedConflictRequiringFreshRegistration(
        for mapping: [HotkeyAction: KeyCombo]
    ) -> Bool {
        for action in registeredWithConflictActions {
            guard let combo = mapping[action] else { return true }
            let liveConflicts = conflictService.detectConflicts(
                for: combo,
                excluding: action,
                currentMapping: mapping
            )
            if liveConflicts.isEmpty {
                return true
            }
        }
        return false
    }

    private func refreshStatusesForRegisteredMapping(_ mapping: [HotkeyAction: KeyCombo]) {
        for action in HotkeyAction.allCases {
            guard let combo = mapping[action] else {
                registrationStatuses[action] = .unassigned
                continue
            }
            guard isRegistered(action) else {
                continue
            }
            let conflicts = conflictService.detectConflicts(
                for: combo,
                excluding: action,
                currentMapping: mapping
            )
            if let blockingConflict = conflicts.first {
                registeredWithConflictActions.insert(action)
                registrationStatuses[action] = .conflict(blockingConflict)
            } else {
                registrationStatuses[action] = .registered
            }
        }
    }

    private func handleHotKeyPressed(id: UInt32) {
        guard let action = Self.action(for: id) else {
            BSLog.system.warning("Received unknown Carbon hotkey ID: \(id)")
            return
        }
        guard isRegistered(action) else { return }
        BSLog.system.debug("Global hotkey triggered: \(action.rawValue, privacy: .public)")
        handler?(action)
    }

    private func unregisterTokensOnly() {
        for token in registeredTokens.values {
            backend.unregisterHotKey(token: token)
        }
        registeredTokens.removeAll()
        registeredMapping.removeAll()
    }

    private func removeEventHandlerIfNeeded() {
        guard isHandlerInstalled else { return }
        backend.removeHandler()
        isHandlerInstalled = false
    }
}
