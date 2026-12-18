import Carbon.HIToolbox
import ServiceManagement
import XCTest
@testable import Jiest

@MainActor
private final class MockCarbonHotKeyBackend: CarbonHotKeyBackend {
    struct RegisteredEntry: Equatable {
        let keyCode: UInt32
        let modifiers: UInt32
        let hotKeyID: UInt32
        let signature: OSType
    }

    var installCount = 0
    var removeCount = 0
    var registerCallCount = 0
    var unregisterCallCount = 0
    var failHotKeyIDs: Set<UInt32> = []
    var activeEntries: [UInt64: RegisteredEntry] = [:]

    private var onHotKeyID: (@MainActor (UInt32) -> Void)?
    private var nextToken: UInt64 = 1

    func installHandler(signature: OSType, onHotKeyID: @escaping @MainActor (UInt32) -> Void) -> OSStatus {
        _ = signature
        installCount += 1
        self.onHotKeyID = onHotKeyID
        return noErr
    }

    func removeHandler() {
        removeCount += 1
        onHotKeyID = nil
    }

    func registerHotKey(
        keyCode: UInt32,
        modifiers: UInt32,
        hotKeyID: UInt32,
        signature: OSType
    ) -> (status: OSStatus, token: UInt64?) {
        registerCallCount += 1
        if failHotKeyIDs.contains(hotKeyID) {
            return (OSStatus(eventHotKeyExistsErr), nil)
        }
        let token = nextToken
        nextToken += 1
        activeEntries[token] = RegisteredEntry(
            keyCode: keyCode,
            modifiers: modifiers,
            hotKeyID: hotKeyID,
            signature: signature
        )
        return (noErr, token)
    }

    func unregisterHotKey(token: UInt64) {
        unregisterCallCount += 1
        activeEntries.removeValue(forKey: token)
    }

    func simulateHotKeyPress(id: UInt32) {
        onHotKeyID?(id)
    }
}

@MainActor
private final class MockLaunchAtLoginBackend: LaunchAtLoginBackend {
    var status: SMAppService.Status = .notRegistered
    var registerCalls = 0
    var unregisterCalls = 0
    var shouldThrowOnRegister = false

    func register() throws {
        registerCalls += 1
        if shouldThrowOnRegister {
            throw NSError(domain: "LaunchAtLoginTest", code: 1, userInfo: nil)
        }
        status = .enabled
    }

    func unregister() throws {
        unregisterCalls += 1
        status = .notRegistered
    }
}

@MainActor
final class GlobalHotkeyAndLaunchAtLoginTests: XCTestCase {
    func testAllElevenHotkeyActionsMapDeterministicallyAndConvertCarbonModifiers() {
        XCTAssertEqual(HotkeyAction.allCases.count, 18)

        var seenIDs: Set<UInt32> = []
        for action in HotkeyAction.allCases {
            let id = GlobalHotkeyManager.hotKeyID(for: action)
            XCTAssertFalse(seenIDs.contains(id), "Duplicate Carbon hotKeyID for \(action)")
            seenIDs.insert(id)
            XCTAssertEqual(GlobalHotkeyManager.action(for: id), action)
        }
        XCTAssertNil(GlobalHotkeyManager.action(for: 999))

        let allMods: KeyModifiers = [.command, .shift, .option, .control]
        let expectedCarbon = UInt32(cmdKey) | UInt32(shiftKey) | UInt32(optionKey) | UInt32(controlKey)
        XCTAssertEqual(allMods.carbonModifiers, expectedCarbon)
        XCTAssertEqual(allMods.symbolString, "⌃⌥⇧⌘")

        let combo = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        XCTAssertEqual(combo.displayString, "⇧⌘4")
        XCTAssertTrue(GlobalHotkeyManager.isValidGlobalKeyCombo(combo))

        let f5Combo = KeyCombo(keyCode: UInt32(kVK_F5), modifiers: [])
        XCTAssertTrue(GlobalHotkeyManager.isValidGlobalKeyCombo(f5Combo))

        let bareLetter = KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: [])
        XCTAssertFalse(GlobalHotkeyManager.isValidGlobalKeyCombo(bareLetter))
    }

    func testGlobalHotkeyManagerRegistersDispatchesReRegistersAndCleansUpAllElevenActions() {
        let backend = MockCarbonHotKeyBackend()
        var openedURLs: [URL] = []
        let manager = GlobalHotkeyManager(backend: backend) { url in
            openedURLs.append(url)
            return true
        }

        // Assign distinct shortcuts to all HotkeyActions
        let keyCodes: [Int] = [
            kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
            kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0,
            kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_R, kVK_ANSI_D, kVK_ANSI_L,
            kVK_ANSI_P, kVK_ANSI_V, kVK_ANSI_B, kVK_ANSI_E, kVK_ANSI_F
        ]
        let totalActions = HotkeyAction.allCases.count
        var mapping: [HotkeyAction: KeyCombo] = [:]
        for (index, action) in HotkeyAction.allCases.enumerated() {
            mapping[action] = KeyCombo(keyCode: UInt32(keyCodes[index]), modifiers: [.command, .shift])
        }

        var firedActions: [HotkeyAction] = []
        manager.registerHotkeys(mapping) { action in
            firedActions.append(action)
        }

        XCTAssertEqual(backend.installCount, 1)
        XCTAssertEqual(backend.registerCallCount, totalActions)
        XCTAssertEqual(backend.activeEntries.count, totalActions)
        for action in HotkeyAction.allCases {
            XCTAssertTrue(manager.isRegistered(action), "Expected \(action) to be registered")
        }

        // Trigger all 12 Carbon hotkey IDs and verify exact callback dispatch
        for action in HotkeyAction.allCases {
            backend.simulateHotKeyPress(id: GlobalHotkeyManager.hotKeyID(for: action))
        }
        XCTAssertEqual(firedActions, HotkeyAction.allCases)

        // Calling registerHotkeys with the exact same mapping avoids unnecessary Carbon churn
        manager.registerHotkeys(mapping) { action in
            firedActions.append(action)
        }
        XCTAssertEqual(backend.registerCallCount, totalActions)
        XCTAssertEqual(backend.unregisterCallCount, 0)

        // Updating a shortcut unregisters previous hotkeys and registers the updated mapping
        let updatedMapping: [HotkeyAction: KeyCombo] = [
            .captureArea: KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .option]),
            .instantOCR: KeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: [.command, .option, .control])
        ]
        manager.registerHotkeys(updatedMapping) { action in
            firedActions.append(action)
        }
        XCTAssertEqual(backend.unregisterCallCount, totalActions)
        XCTAssertEqual(backend.activeEntries.count, 2)
        XCTAssertTrue(manager.isRegistered(.captureArea))
        XCTAssertTrue(manager.isRegistered(.instantOCR))
        XCTAssertFalse(manager.isRegistered(.captureFullscreen))

        // Failed Carbon registration is NOT marked registered
        backend.failHotKeyIDs = [GlobalHotkeyManager.hotKeyID(for: .captureFullscreen)]
        manager.registerHotkeys([
            .captureFullscreen: KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift])
        ]) { _ in }
        XCTAssertFalse(manager.isRegistered(.captureFullscreen))

        // Unregister all cleans up handler & tokens
        manager.unregisterAll()
        XCTAssertEqual(backend.activeEntries.count, 0)
        XCTAssertEqual(backend.removeCount, 1)

        // System Settings launcher opens Keyboard Shortcuts extension URL
        manager.openSystemKeyboardSettings()
        XCTAssertEqual(openedURLs.first?.absoluteString, "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Shortcuts")
    }

    func testLaunchAtLoginManagerStateTransitionsAndIdempotency() throws {
        let backend = MockLaunchAtLoginBackend()
        let manager = LaunchAtLoginManager(backend: backend)

        XCTAssertFalse(manager.isEnabled)
        XCTAssertFalse(manager.requiresApproval)

        // Disabling while already unregistered is a no-op
        try manager.setEnabled(false)
        XCTAssertEqual(backend.unregisterCalls, 0)

        // Enable registers once
        try manager.setEnabled(true)
        XCTAssertTrue(manager.isEnabled)
        XCTAssertEqual(backend.registerCalls, 1)

        // Enabling again while enabled is a no-op
        try manager.setEnabled(true)
        XCTAssertEqual(backend.registerCalls, 1)

        // Disable unregisters once
        try manager.setEnabled(false)
        XCTAssertFalse(manager.isEnabled)
        XCTAssertEqual(backend.unregisterCalls, 1)

        // Approval-required state is reported accurately and can be unregistered
        backend.status = .requiresApproval
        XCTAssertTrue(manager.requiresApproval)
        XCTAssertFalse(manager.isEnabled)
        try manager.setEnabled(false)
        XCTAssertEqual(backend.unregisterCalls, 2)

        // Errors propagate cleanly
        backend.shouldThrowOnRegister = true
        XCTAssertThrowsError(try manager.setEnabled(true))
    }
}
