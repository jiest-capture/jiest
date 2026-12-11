import AppKit
import Carbon.HIToolbox
import Foundation

/// Runtime helpers for interactive capture overlays (focus activation, unit-test host detection,
/// and restoring the previously active app when an overlay is cancelled via `Esc`).
@MainActor
internal enum CaptureRuntimeEnvironment {
    static var isUnitTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// Captures the currently active non-Jiest application before presenting a fullscreen overlay,
    /// allowing focus to be restored cleanly if the user cancels the capture with `Esc`.
    static func capturePreviousFrontmostApp() -> NSRunningApplication? {
        guard !isUnitTestHost,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        return front
    }

    /// Force-activates Jiest so borderless fullscreen `CaptureOverlayWindow`s receive key focus
    /// immediately even when Jiest runs as a background `LSUIElement` menu-bar agent.
    static func activateAppForInteractiveOverlay() {
        guard !isUnitTestHost else { return }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Restores keyboard focus to `previousApp` after an overlay is cancelled if Jiest has no
    /// other visible key-capable windows open (such as Editor or Preferences).
    static func restorePreviousAppIfAppropriate(_ previousApp: NSRunningApplication?) {
        guard !isUnitTestHost,
              let previousApp,
              !previousApp.isTerminated else {
            return
        }
        let hasVisibleJiestKeyWindow = NSApp.windows.contains { window in
            window.isVisible
                && !(window is CaptureOverlayWindow)
                && !(window is CaptureHUDPanel)
                && window.canBecomeKey
        }
        guard !hasVisibleJiestKeyWindow else { return }
        previousApp.activate()
    }
}

/// Abstraction over temporary Carbon `EventHotKey` binding for `Esc` (`kVK_Escape`),
/// allowing deterministic unit testing alongside production HIToolbox registration.
@MainActor
internal protocol EscapeCarbonHotKeyBackend: AnyObject {
    var isBound: Bool { get }
    @discardableResult
    func bindEscape(
        signature: OSType,
        hotKeyID: UInt32,
        onPressed: @escaping @MainActor () -> Void
    ) -> Bool
    func unbindEscape()
}

/// Thread-safe callback bridge passed as `userData` to Carbon's `InstallEventHandler` C callback.
private final class EscapeCarbonDispatchBridge: @unchecked Sendable {
    let signature: OSType
    let hotKeyID: UInt32
    let onEscape: @MainActor () -> Void

    init(signature: OSType, hotKeyID: UInt32, onEscape: @escaping @MainActor () -> Void) {
        self.signature = signature
        self.hotKeyID = hotKeyID
        self.onEscape = onEscape
    }

    func dispatch() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                onEscape()
            }
        } else {
            let callback = onEscape
            Task { @MainActor in
                callback()
            }
        }
    }
}

private func jiestEscapeCarbonHotKeyCallback(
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

    let bridge = Unmanaged<EscapeCarbonDispatchBridge>.fromOpaque(userData).takeUnretainedValue()
    // Return `eventNotHandledErr` for non-matching signatures (e.g. `GlobalHotkeyManager` "JEST")
    // so Carbon chains the event cleanly down the application event handler stack.
    guard hotKeyID.signature == bridge.signature && hotKeyID.id == bridge.hotKeyID else {
        return OSStatus(eventNotHandledErr)
    }

    bridge.dispatch()
    return noErr
}

/// Production Carbon HIToolbox backend registering a temporary `kVK_Escape` (`modifiers: 0`)
/// global hotkey while a capture overlay is active and guaranteed to unregister on `unbindEscape()` / `deinit`.
@MainActor
internal final class LiveEscapeCarbonHotKeyBackend: EscapeCarbonHotKeyBackend {
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private nonisolated(unsafe) var hotKeyRef: EventHotKeyRef?
    private nonisolated(unsafe) var dispatchBridge: EscapeCarbonDispatchBridge?

    var isBound: Bool {
        hotKeyRef != nil
    }

    init() {}

    deinit {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handlerRef = eventHandlerRef {
            RemoveEventHandler(handlerRef)
            eventHandlerRef = nil
        }
        dispatchBridge = nil
    }

    @discardableResult
    func bindEscape(
        signature: OSType,
        hotKeyID: UInt32,
        onPressed: @escaping @MainActor () -> Void
    ) -> Bool {
        unbindEscape()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let bridge = EscapeCarbonDispatchBridge(
            signature: signature,
            hotKeyID: hotKeyID,
            onEscape: onPressed
        )
        let userData = Unmanaged.passUnretained(bridge).toOpaque()

        var installedHandler: EventHandlerRef?
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            jiestEscapeCarbonHotKeyCallback,
            1,
            &eventSpec,
            userData,
            &installedHandler
        )
        guard handlerStatus == noErr, let installedHandler else {
            return false
        }

        let carbonID = EventHotKeyID(signature: signature, id: hotKeyID)
        var registeredHotKey: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_Escape),
            0,
            carbonID,
            GetApplicationEventTarget(),
            0,
            &registeredHotKey
        )

        guard registerStatus == noErr, let registeredHotKey else {
            RemoveEventHandler(installedHandler)
            return false
        }

        self.dispatchBridge = bridge
        self.eventHandlerRef = installedHandler
        self.hotKeyRef = registeredHotKey
        return true
    }

    func unbindEscape() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handlerRef = eventHandlerRef {
            RemoveEventHandler(handlerRef)
            eventHandlerRef = nil
        }
        dispatchBridge = nil
    }
}

/// Multi-channel `Esc` key listener bound exclusively while an interactive capture overlay is active.
///
/// Combines:
/// 1. Temporary Carbon `RegisterEventHotKey(kVK_Escape, 0)` (works without Accessibility permission,
///    across fullscreen spaces, menu-bar teardown races, and Secure Event Input, while consuming `Esc`
///    so underlying apps do not inadvertently dismiss dialogs).
/// 2. Local `NSEvent` `.keyDown` monitor (catches `Esc` with or without modifiers when Jiest is active).
/// 3. Global `NSEvent` `.keyDown` monitor (fallback when another app holds focus and Accessibility is granted).
///
/// Calling `stop()` (or deallocating the monitor) immediately unbinds every listener so `Esc` behaves
/// normally everywhere else in macOS as soon as capture exits.
@MainActor
internal final class EscapeKeyMonitor {
    /// FourCharCode `"JESC"` (`0x4A455343`), isolated from `GlobalHotkeyManager` (`"JEST"`).
    static let escapeHotKeySignature: OSType = 0x4A45_5343
    private static var nextHotKeyID: UInt32 = 10_000

    private let carbonBackend: (any EscapeCarbonHotKeyBackend)?
    private nonisolated(unsafe) var localKeyMonitor: Any?
    private nonisolated(unsafe) var globalKeyMonitor: Any?
    private var onEscape: (@MainActor () -> Void)?
    private(set) var isMonitoring: Bool = false

    var isCarbonEscapeBound: Bool {
        carbonBackend?.isBound ?? false
    }

    init(
        carbonBackend: (any EscapeCarbonHotKeyBackend)? = nil,
        enableLiveCarbonInUnitTests: Bool = false
    ) {
        if let carbonBackend {
            self.carbonBackend = carbonBackend
        } else if !CaptureRuntimeEnvironment.isUnitTestHost || enableLiveCarbonInUnitTests {
            self.carbonBackend = LiveEscapeCarbonHotKeyBackend()
        } else {
            self.carbonBackend = nil
        }
    }

    deinit {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
    }

    func start(onEscape: @escaping @MainActor () -> Void) {
        stop()

        self.onEscape = onEscape
        self.isMonitoring = true

        let hotKeyID = Self.nextHotKeyID
        Self.nextHotKeyID &+= 1

        _ = carbonBackend?.bindEscape(
            signature: Self.escapeHotKeySignature,
            hotKeyID: hotKeyID
        ) { [weak self] in
            self?.triggerEscape()
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.isMonitoring else { return event }
            if Self.isEscapeOrCancelEvent(event) {
                self.triggerEscape()
                return nil
            }
            return event
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if Int(event.keyCode) == kVK_Escape {
                Task { @MainActor [weak self] in
                    self?.triggerEscape()
                }
            }
        }
    }

    func stop() {
        isMonitoring = false
        onEscape = nil
        carbonBackend?.unbindEscape()

        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
    }

    /// Evaluates a key event directly (used by window/view responder-chain fallbacks and deterministic unit tests).
    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard isMonitoring, event.type == .keyDown, Self.isEscapeOrCancelEvent(event) else {
            return false
        }
        triggerEscape()
        return true
    }

    /// Programmatically triggers the bound escape action once and tears down all listeners immediately.
    func triggerEscape() {
        guard isMonitoring else { return }
        let callback = onEscape
        stop()
        callback?()
    }

    static func isEscapeOrCancelEvent(_ event: NSEvent) -> Bool {
        if Int(event.keyCode) == kVK_Escape {
            return true
        }
        // Standard macOS `Cmd+.` cancel shortcut
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command],
           event.charactersIgnoringModifiers == "." {
            return true
        }
        return false
    }
}
