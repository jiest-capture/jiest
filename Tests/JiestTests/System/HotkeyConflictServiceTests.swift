import Carbon.HIToolbox
import XCTest
@testable import Jiest

private final class MockSettingsActivator: SettingsActivator, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    private var _shouldSucceed: Bool

    init(shouldSucceed: Bool = true) {
        self._shouldSucceed = shouldSucceed
    }

    var callCount: Int {
        lock.withLock { _callCount }
    }

    func setShouldSucceed(_ succeed: Bool) {
        lock.withLock { _shouldSucceed = succeed }
    }

    func activateSystemSettings() async -> Bool {
        lock.withLock {
            _callCount += 1
            return _shouldSucceed
        }
    }
}

private final class MockRunningAppsProvider: RunningAppsProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var apps: [RunningAppInfo]

    init(apps: [RunningAppInfo] = []) {
        self.apps = apps
    }

    func setApps(_ apps: [RunningAppInfo]) {
        lock.withLock { self.apps = apps }
    }

    @MainActor
    func runningApplications() -> [RunningAppInfo] {
        lock.withLock { apps }
    }
}

@MainActor
private final class DiagnosticMockCarbonBackend: CarbonHotKeyBackend {
    var registerCallCount = 0
    var unregisterCallCount = 0
    var statusByHotKeyID: [UInt32: OSStatus] = [:]
    var installStatus: OSStatus = noErr
    private var nextToken: UInt64 = 1

    func installHandler(signature: OSType, onHotKeyID: @escaping @MainActor (UInt32) -> Void) -> OSStatus {
        _ = signature
        _ = onHotKeyID
        return installStatus
    }

    func removeHandler() {}

    func registerHotKey(
        keyCode: UInt32,
        modifiers: UInt32,
        hotKeyID: UInt32,
        signature: OSType
    ) -> (status: OSStatus, token: UInt64?) {
        _ = keyCode
        _ = modifiers
        _ = signature
        registerCallCount += 1
        let status = statusByHotKeyID[hotKeyID] ?? noErr
        guard status == noErr else {
            return (status, nil)
        }
        let token = nextToken
        nextToken += 1
        return (noErr, token)
    }

    func unregisterHotKey(token: UInt64) {
        _ = token
        unregisterCallCount += 1
    }
}

@MainActor
final class HotkeyConflictServiceTests: XCTestCase {
    // MARK: - 1. Internal Conflict Detection

    func testInternalConflictDetectionExcludesTargetActionAndOrdersDeterministically() {
        let store = InMemorySymbolicHotKeysStore(entries: [:], assumesMacOSDefaultsForMissingEntries: false)
        let service = SystemHotkeyConflictService(
            store: store,
            activator: MockSettingsActivator(),
            runningAppsProvider: MockRunningAppsProvider()
        )

        let combo = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        let mapping: [HotkeyAction: KeyCombo] = [
            .captureArea: combo,
            .captureFullscreen: combo,
            .instantOCR: KeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: [.command, .option])
        ]

        // Checking for captureArea flags captureFullscreen, never captureArea itself.
        let conflictsForArea = service.detectConflicts(
            for: combo,
            excluding: .captureArea,
            currentMapping: mapping
        )
        XCTAssertEqual(conflictsForArea.count, 1)
        XCTAssertEqual(conflictsForArea.first?.source, .internalAction(.captureFullscreen))
        XCTAssertEqual(conflictsForArea.first?.canAutoUnbind, true)
        XCTAssertFalse(conflictsForArea.first?.tutorialSteps.isEmpty ?? true)

        // Checking without exclusion returns both in HotkeyAction.allCases order (.captureFullscreen before .captureArea).
        let conflictsAll = service.detectConflicts(
            for: combo,
            excluding: nil,
            currentMapping: mapping
        )
        XCTAssertEqual(conflictsAll.map(\.source), [
            .internalAction(.captureFullscreen),
            .internalAction(.captureArea)
        ])

        // Non-colliding combo returns empty.
        let unused = KeyCombo(keyCode: UInt32(kVK_ANSI_9), modifiers: [.command, .option, .control])
        XCTAssertTrue(service.detectConflicts(for: unused, excluding: nil, currentMapping: mapping).isEmpty)
    }

    // MARK: - 2. AppleSymbolicHotKeys Parsing & Known/Unknown IDs

    func testSymbolicHotKeyParameterDecodingIgnoresDeviceAndCapsLockBits() {
        // Shift (0x20000) | Command (0x100000) + CapsLock (0x10000) + SecondaryFn (0x800000) + device bits (0x108)
        let noisyShiftCmdFlags = 0x20000 | 0x100000 | 0x10000 | 0x800000 | 0x108
        let decoded = SystemHotkeyConflictService.decodeKeyCombo(from: [52, kVK_ANSI_4, noisyShiftCmdFlags])
        XCTAssertEqual(decoded, KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.shift, .command]))

        // Control (0x40000) | Option (0x80000) | Shift (0x20000) | Command (0x100000)
        let allModFlags = 0x20000 | 0x40000 | 0x80000 | 0x100000
        let decodedAll = SystemHotkeyConflictService.decodeKeyCombo(from: [32, kVK_Space, allModFlags])
        XCTAssertEqual(decodedAll, KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.control, .option, .shift, .command]))

        // Unassigned sentinel keyCode 65535 or short array returns nil.
        XCTAssertNil(SystemHotkeyConflictService.decodeKeyCombo(from: [65535, 65535, 0x100000]))
        XCTAssertNil(SystemHotkeyConflictService.decodeKeyCombo(from: [52, 21]))
    }

    func testDetectsKnownMacOSSymbolicHotKeysAndUnknownGenericID() {
        let shiftCmd = 0x20000 | 0x100000
        let ctrlShiftCmd = 0x40000 | 0x20000 | 0x100000
        let cmdOnly = 0x100000
        let optCmd = 0x80000 | 0x100000

        let store = InMemorySymbolicHotKeysStore(
            entries: [
                28: SymbolicHotKeyEntry(enabled: true, parameters: [51, kVK_ANSI_3, shiftCmd]),
                29: SymbolicHotKeyEntry(enabled: true, parameters: [51, kVK_ANSI_3, ctrlShiftCmd]),
                30: SymbolicHotKeyEntry(enabled: true, parameters: [52, kVK_ANSI_4, shiftCmd]),
                31: SymbolicHotKeyEntry(enabled: false, parameters: [52, kVK_ANSI_4, ctrlShiftCmd]), // disabled -> ignored
                184: SymbolicHotKeyEntry(enabled: true, parameters: [53, kVK_ANSI_5, shiftCmd]),
                64: SymbolicHotKeyEntry(enabled: true, parameters: [32, kVK_Space, cmdOnly]),
                79: SymbolicHotKeyEntry(enabled: true, parameters: nil), // value omitted -> defaults to Ctrl+Left
                999: SymbolicHotKeyEntry(enabled: true, parameters: [107, kVK_ANSI_K, optCmd]) // unknown ID
            ],
            assumesMacOSDefaultsForMissingEntries: false
        )
        let service = SystemHotkeyConflictService(
            store: store,
            activator: MockSettingsActivator(),
            runningAppsProvider: MockRunningAppsProvider()
        )

        // ID 28 (⇧⌘3)
        let c28 = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift]))
        XCTAssertEqual(c28.count, 1)
        if case let .macOSSystemShortcut(id, name, category, settingsPath) = c28[0].source {
            XCTAssertEqual(id, 28)
            XCTAssertEqual(name, L10n.tr("hotkey_conflict.macos.28"))
            XCTAssertEqual(category, L10n.tr("hotkey_conflict.category.screenshots"))
            XCTAssertTrue(settingsPath.contains(L10n.tr("hotkey_conflict.category.screenshots")))
        } else {
            XCTFail("Expected macOS shortcut 28 conflict")
        }
        XCTAssertTrue(c28[0].canAutoUnbind)
        XCTAssertNotNil(c28[0].systemSettingsURL)

        // ID 29 (⌃⇧⌘3)
        let c29 = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.control, .shift, .command]))
        XCTAssertEqual(c29.first?.symbolicHotKeyID, 29)

        // ID 30 (⇧⌘4)
        let c30 = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift]))
        XCTAssertEqual(c30.first?.symbolicHotKeyID, 30)

        // ID 31 (⌃⇧⌘4) is disabled -> no conflict
        let c31 = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.control, .shift, .command]))
        XCTAssertTrue(c31.isEmpty)

        // ID 184 (⇧⌘5)
        let c184 = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: [.command, .shift]))
        XCTAssertEqual(c184.first?.symbolicHotKeyID, 184)

        // ID 64 (⌘Space Spotlight)
        let c64 = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.command]))
        XCTAssertEqual(c64.count, 1)
        if case let .macOSSystemShortcut(id, name, category, _) = c64[0].source {
            XCTAssertEqual(id, 64)
            XCTAssertEqual(name, L10n.tr("hotkey_conflict.macos.64"))
            XCTAssertEqual(category, L10n.tr("hotkey_conflict.category.spotlight"))
        } else {
            XCTFail("Expected Spotlight 64 conflict")
        }

        // ID 79 (value-less enabled entry -> falls back to Ctrl+Left)
        let c79 = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_LeftArrow), modifiers: [.control]))
        XCTAssertEqual(c79.first?.symbolicHotKeyID, 79)

        // Unknown ID 999 (⌥⌘K) -> generic macOS conflict
        let c999 = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_ANSI_K), modifiers: [.option, .command]))
        XCTAssertEqual(c999.count, 1)
        if case let .macOSSystemShortcut(id, name, _, _) = c999[0].source {
            XCTAssertEqual(id, 999)
            XCTAssertTrue(name.contains("999"))
        } else {
            XCTFail("Expected generic macOS conflict for unknown ID 999")
        }
        XCTAssertTrue(c999[0].canAutoUnbind)
        XCTAssertFalse(c999[0].tutorialSteps.isEmpty)
    }

    func testMacOSDefaultOmittedEntriesDetectedWhenAssumingSystemDefaults() {
        // Simulates a fresh macOS plist where 28/29/30/31/184 are omitted (default enabled)
        // and 64 (Spotlight) is explicitly disabled.
        let store = InMemorySymbolicHotKeysStore(
            entries: [
                64: SymbolicHotKeyEntry(enabled: false, parameters: [32, kVK_Space, 0x100000])
            ],
            assumesMacOSDefaultsForMissingEntries: true
        )
        let service = SystemHotkeyConflictService(
            store: store,
            activator: MockSettingsActivator(),
            runningAppsProvider: MockRunningAppsProvider()
        )

        let areaConflict = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift]))
        XCTAssertEqual(areaConflict.first?.symbolicHotKeyID, 30)

        let spotlightConflict = service.detectSystemConflicts(for: KeyCombo(keyCode: UInt32(kVK_Space), modifiers: [.command]))
        XCTAssertTrue(spotlightConflict.isEmpty, "Explicitly disabled Spotlight entry must not be reported as a conflict")
    }

    // MARK: - 3. One-Click System Unbind, Restore & Fallbacks

    func testOneClickUnbindAndRestorePreservesOtherEntriesAndInvokesActivator() async {
        let shiftCmd = 0x20000 | 0x100000
        let store = InMemorySymbolicHotKeysStore(
            entries: [
                28: SymbolicHotKeyEntry(enabled: true, parameters: [51, kVK_ANSI_3, shiftCmd]),
                30: SymbolicHotKeyEntry(enabled: true, parameters: [52, kVK_ANSI_4, shiftCmd])
            ],
            assumesMacOSDefaultsForMissingEntries: false
        )
        let activator = MockSettingsActivator(shouldSucceed: true)
        let service = SystemHotkeyConflictService(
            store: store,
            activator: activator,
            runningAppsProvider: MockRunningAppsProvider()
        )

        let areaCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        let conflicts = service.detectSystemConflicts(for: areaCombo)
        XCTAssertEqual(conflicts.count, 1)

        // One-click unbind ID 30
        let unbindResult = await service.unbindSystemConflict(conflicts[0])
        if case let .success(message) = unbindResult {
            XCTAssertTrue(message.contains(L10n.tr("hotkey_conflict.macos.30")))
        } else {
            XCTFail("Expected .success unbind result, got \(unbindResult)")
        }

        XCTAssertEqual(activator.callCount, 1)
        XCTAssertEqual(store.readEntry(id: 30)?.enabled, false)
        // Entry 28 must remain completely untouched.
        XCTAssertEqual(store.readEntry(id: 28)?.enabled, true)
        XCTAssertTrue(service.detectSystemConflicts(for: areaCombo).isEmpty)

        // Restore ID 30
        let restored = await service.restoreDisabledSystemShortcut(symbolicHotKeyID: 30)
        XCTAssertTrue(restored)
        XCTAssertEqual(activator.callCount, 2)
        XCTAssertEqual(store.readEntry(id: 30)?.enabled, true)
        XCTAssertEqual(service.detectSystemConflicts(for: areaCombo).first?.symbolicHotKeyID, 30)
    }

    func testUnbindFallsBackToManualStepsOnWriteFailurePersistenceFailureOrActivatorFailure() async {
        let shiftCmd = 0x20000 | 0x100000
        let areaCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])

        // Case A: Store write fails
        do {
            let store = InMemorySymbolicHotKeysStore(
                entries: [30: SymbolicHotKeyEntry(enabled: true, parameters: [52, kVK_ANSI_4, shiftCmd])],
                shouldFailWrite: true
            )
            let activator = MockSettingsActivator(shouldSucceed: true)
            let service = SystemHotkeyConflictService(store: store, activator: activator, runningAppsProvider: MockRunningAppsProvider())
            let conflict = try XCTUnwrap(service.detectSystemConflicts(for: areaCombo).first)

            let result = await service.unbindSystemConflict(conflict)
            if case let .requiresManualSteps(reason, steps, url) = result {
                XCTAssertFalse(reason.isEmpty)
                XCTAssertFalse(steps.isEmpty)
                XCTAssertNotNil(url)
            } else {
                XCTFail("Expected .requiresManualSteps on write failure")
            }
            XCTAssertEqual(activator.callCount, 0, "Activator should not run when preference write fails")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Case B: Store write returns true, but re-read verification sees enabled == true
        do {
            let store = InMemorySymbolicHotKeysStore(
                entries: [30: SymbolicHotKeyEntry(enabled: true, parameters: [52, kVK_ANSI_4, shiftCmd])],
                shouldIgnoreWritePersistence: true
            )
            let activator = MockSettingsActivator(shouldSucceed: true)
            let service = SystemHotkeyConflictService(store: store, activator: activator, runningAppsProvider: MockRunningAppsProvider())
            let conflict = try XCTUnwrap(service.detectSystemConflicts(for: areaCombo).first)

            let result = await service.unbindSystemConflict(conflict)
            if case .requiresManualSteps = result {
                // expected
            } else {
                XCTFail("Expected .requiresManualSteps when verification read still reports enabled=true")
            }
            XCTAssertEqual(activator.callCount, 0)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Case C: Store write succeeds, but activateSettings -u fails
        do {
            let store = InMemorySymbolicHotKeysStore(
                entries: [30: SymbolicHotKeyEntry(enabled: true, parameters: [52, kVK_ANSI_4, shiftCmd])]
            )
            let activator = MockSettingsActivator(shouldSucceed: false)
            let service = SystemHotkeyConflictService(store: store, activator: activator, runningAppsProvider: MockRunningAppsProvider())
            let conflict = try XCTUnwrap(service.detectSystemConflicts(for: areaCombo).first)

            let result = await service.unbindSystemConflict(conflict)
            if case let .requiresManualSteps(reason, steps, url) = result {
                XCTAssertEqual(
                    reason,
                    L10n.tr("hotkey_conflict.unbind.activate_failed", L10n.tr("hotkey_conflict.macos.30"))
                )
                XCTAssertFalse(steps.isEmpty)
                XCTAssertNotNil(url)
            } else {
                XCTFail("Expected .requiresManualSteps on activator failure")
            }
            XCTAssertEqual(activator.callCount, 1)

            // Restore also returns false if activator fails.
            let restoreOK = await service.restoreDisabledSystemShortcut(symbolicHotKeyID: 30)
            XCTAssertFalse(restoreOK)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - 4. Live Carbon Registration Diagnostics & Suspected External Apps

    func testGlobalHotkeyManagerDetectsSilentMacOSSymbolicConflictAndClearsAfterUnbind() async {
        let shiftCmd = 0x20000 | 0x100000
        let store = InMemorySymbolicHotKeysStore(
            entries: [
                30: SymbolicHotKeyEntry(enabled: true, parameters: [52, kVK_ANSI_4, shiftCmd])
            ],
            assumesMacOSDefaultsForMissingEntries: false
        )
        let activator = MockSettingsActivator(shouldSucceed: true)
        let service = SystemHotkeyConflictService(
            store: store,
            activator: activator,
            runningAppsProvider: MockRunningAppsProvider()
        )
        let backend = DiagnosticMockCarbonBackend()
        var openedURLs: [URL] = []
        let manager = GlobalHotkeyManager(
            backend: backend,
            conflictService: service,
            openURL: { url in
                openedURLs.append(url)
                return true
            }
        )

        let areaCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        let ocrCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: [.command, .option])
        manager.registerHotkeys([
            .captureArea: areaCombo,
            .instantOCR: ocrCombo
        ]) { _ in }

        // Even though Carbon returned noErr, WindowServer intercepts enabled symbolic hotkey 30.
        XCTAssertEqual(manager.registrationStatus(for: .instantOCR), .registered)
        XCTAssertEqual(manager.registrationStatus(for: .captureFullscreen), .unassigned)

        guard case let .conflict(detectedConflict) = manager.registrationStatus(for: .captureArea) else {
            return XCTFail("Expected .conflict status for .captureArea while macOS 30 is enabled")
        }
        XCTAssertEqual(detectedConflict.symbolicHotKeyID, 30)
        XCTAssertTrue(detectedConflict.canAutoUnbind)

        // One-click unbind via GlobalHotkeyManager disables 30, activates settings, and re-registers cleanly.
        let unbindResult = await manager.unbindSystemConflict(detectedConflict)
        if case .success = unbindResult {
            // expected
        } else {
            XCTFail("Expected .success from manager.unbindSystemConflict")
        }
        XCTAssertEqual(activator.callCount, 1)
        XCTAssertEqual(manager.registrationStatus(for: .captureArea), .registered)
        XCTAssertGreaterThanOrEqual(backend.registerCallCount, 4, "Expected Carbon re-registration after unbind")

        // Restoring symbolic hotkey 30 surfaces the conflict again.
        let restored = await manager.restoreDisabledSystemShortcut(symbolicHotKeyID: 30)
        XCTAssertTrue(restored)
        if case let .conflict(restoredConflict) = manager.registrationStatus(for: .captureArea) {
            XCTAssertEqual(restoredConflict.symbolicHotKeyID, 30)
        } else {
            XCTFail("Expected .conflict after restoring macOS shortcut 30")
        }

        // Open shortcuts settings deep-link works cleanly.
        manager.openSystemKeyboardShortcutsSettings()
        XCTAssertEqual(
            openedURLs.first?.absoluteString,
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Shortcuts"
        )
    }

    func testCarbonHotKeyExistsErrReportsSuspectedExternalAppAndGenericFallback() {
        let store = InMemorySymbolicHotKeysStore(entries: [:], assumesMacOSDefaultsForMissingEntries: false)
        let runningApps = MockRunningAppsProvider(apps: [
            RunningAppInfo(localizedName: "Finder", bundleIdentifier: "com.apple.finder"),
            RunningAppInfo(localizedName: "Raycast", bundleIdentifier: "com.raycast.macos"),
            RunningAppInfo(localizedName: "CleanShot X", bundleIdentifier: "pl.maketheweb.cleanshotx")
        ])
        let service = SystemHotkeyConflictService(
            store: store,
            activator: MockSettingsActivator(),
            runningAppsProvider: runningApps
        )
        let backend = DiagnosticMockCarbonBackend()
        let areaID = GlobalHotkeyManager.hotKeyID(for: .captureArea)
        let ocrID = GlobalHotkeyManager.hotKeyID(for: .instantOCR)
        backend.statusByHotKeyID[areaID] = OSStatus(eventHotKeyExistsErr)
        backend.statusByHotKeyID[ocrID] = OSStatus(paramErr)

        let manager = GlobalHotkeyManager(backend: backend, conflictService: service)
        let areaCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_2), modifiers: [.command, .shift])
        let ocrCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: [.command, .option])

        manager.registerHotkeys([
            .captureArea: areaCombo,
            .instantOCR: ocrCombo
        ]) { _ in }

        XCTAssertFalse(manager.isRegistered(.captureArea))
        if case let .conflict(conflict) = manager.registrationStatus(for: .captureArea) {
            // Screenshot utility CleanShot X is prioritized over Raycast
            XCTAssertEqual(
                conflict.source,
                .externalApp(suspectedAppName: "CleanShot X", osStatus: OSStatus(eventHotKeyExistsErr))
            )
            XCTAssertFalse(conflict.canAutoUnbind)
            XCTAssertTrue(conflict.summary.contains("CleanShot X"))
            XCTAssertTrue(conflict.detail.contains("Raycast"))
            XCTAssertTrue(conflict.tutorialSteps.contains { $0.contains("CleanShot X") })
            XCTAssertNotNil(conflict.systemSettingsURL)
        } else {
            XCTFail("Expected .externalApp conflict for eventHotKeyExistsErr")
        }

        // detectConflicts also surfaces the live external app conflict for that combo.
        let detected = manager.detectConflicts(for: areaCombo, excluding: .captureArea, currentMapping: [.captureArea: areaCombo])
        XCTAssertEqual(detected.count, 1)
        if case .externalApp = detected[0].source {
            // expected
        } else {
            XCTFail("Expected live .externalApp conflict in detectConflicts")
        }

        // Non-eventHotKeyExistsErr reports .failed
        if case let .failed(osStatus, message) = manager.registrationStatus(for: .instantOCR) {
            XCTAssertEqual(osStatus, OSStatus(paramErr))
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Expected .failed status for paramErr")
        }

        // Without any known hotkey apps running, suspectedAppName is nil with actionable checklist.
        runningApps.setApps([RunningAppInfo(localizedName: "Finder", bundleIdentifier: "com.apple.finder")])
        manager.registerHotkeys([.captureArea: areaCombo]) { _ in }
        if case let .conflict(conflict) = manager.registrationStatus(for: .captureArea) {
            XCTAssertEqual(
                conflict.source,
                .externalApp(suspectedAppName: nil, osStatus: OSStatus(eventHotKeyExistsErr))
            )
            XCTAssertFalse(conflict.tutorialSteps.isEmpty)
        } else {
            XCTFail("Expected generic .externalApp conflict when no known hotkey app is running")
        }
    }

    // MARK: - 5. Probe macOS Screenshot Shortcuts

    func testProbeMacOSScreenshotShortcutsReflectsEnabledCustomAndDisabledStates() async {
        let shiftCmd = 0x20000 | 0x100000
        let optCmd = 0x80000 | 0x100000
        let store = InMemorySymbolicHotKeysStore(
            entries: [
                28: SymbolicHotKeyEntry(enabled: true, parameters: [51, kVK_ANSI_3, shiftCmd]),
                29: SymbolicHotKeyEntry(enabled: false, parameters: [51, kVK_ANSI_3, 0x40000 | shiftCmd]),
                // Custom rebound shortcut for ID 30 (⌥⌘4)
                30: SymbolicHotKeyEntry(enabled: true, parameters: [52, kVK_ANSI_4, optCmd]),
                31: SymbolicHotKeyEntry(enabled: false, parameters: [52, kVK_ANSI_4, 0x40000 | shiftCmd]),
                184: SymbolicHotKeyEntry(enabled: true, parameters: [53, kVK_ANSI_5, shiftCmd])
            ],
            assumesMacOSDefaultsForMissingEntries: false
        )
        let activator = MockSettingsActivator(shouldSucceed: true)
        let service = SystemHotkeyConflictService(
            store: store,
            activator: activator,
            runningAppsProvider: MockRunningAppsProvider()
        )
        let manager = GlobalHotkeyManager(backend: DiagnosticMockCarbonBackend(), conflictService: service)

        let presets = manager.probeMacOSScreenshotShortcuts()
        // ID 184 still conflicts, but the removed captureAnyWindow action has no takeover preset.
        XCTAssertEqual(presets.map(\.id), [28, 29, 30, 31])
        guard presets.count == 4 else { return }

        XCTAssertTrue(presets[0].isSystemEnabled)
        XCTAssertEqual(presets[0].combo, KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift]))
        XCTAssertEqual(presets[0].suggestedAction, .captureFullscreen)
        XCTAssertNotNil(presets[0].conflict)

        XCTAssertFalse(presets[1].isSystemEnabled)
        XCTAssertNil(presets[1].conflict)

        XCTAssertTrue(presets[2].isSystemEnabled)
        XCTAssertEqual(presets[2].combo, KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.option, .command]))
        XCTAssertEqual(presets[2].suggestedAction, .captureArea)
        XCTAssertEqual(presets[2].conflict?.symbolicHotKeyID, 30)

        XCTAssertFalse(presets[3].isSystemEnabled)
        XCTAssertNil(presets[3].conflict)

        let panel = KeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: [.command, .shift])
        XCTAssertEqual(service.detectSystemConflicts(for: panel).first?.symbolicHotKeyID, 184)

        // Unbinding preset 30 updates subsequent probe cleanly.
        if let conflict30 = presets[2].conflict {
            let result = await manager.unbindSystemConflict(conflict30)
            if case .success = result {
                let updated = manager.probeMacOSScreenshotShortcuts()
                XCTAssertEqual(updated.map(\.id), [28, 29, 30, 31])
                guard updated.count == 4 else { return }
                XCTAssertFalse(updated[2].isSystemEnabled)
                XCTAssertNil(updated[2].conflict)
                XCTAssertTrue(updated[0].isSystemEnabled)
                XCTAssertEqual(service.detectSystemConflicts(for: panel).first?.symbolicHotKeyID, 184)
            } else {
                XCTFail("Expected .success unbinding preset 30")
            }
        }
    }

    // MARK: - 6. Verifier-2 Regression Coverage

    func testKeyComboKeyLabelCoversPunctuationAndMissionControlArrowKeys() {
        XCTAssertEqual(KeyCombo.keyLabel(for: UInt32(kVK_ANSI_Minus)), "-")
        XCTAssertEqual(KeyCombo.keyLabel(for: UInt32(kVK_ANSI_Equal)), "=")
        XCTAssertEqual(KeyCombo.keyLabel(for: UInt32(kVK_ANSI_LeftBracket)), "[")
        XCTAssertEqual(KeyCombo.keyLabel(for: UInt32(kVK_ANSI_RightBracket)), "]")
        XCTAssertEqual(KeyCombo.keyLabel(for: UInt32(kVK_LeftArrow)), "←")
        XCTAssertEqual(KeyCombo.keyLabel(for: UInt32(kVK_RightArrow)), "→")
        XCTAssertEqual(KeyCombo.keyLabel(for: UInt32(kVK_UpArrow)), "↑")
        XCTAssertEqual(KeyCombo.keyLabel(for: UInt32(kVK_DownArrow)), "↓")

        let bracketCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_LeftBracket), modifiers: [.command, .shift])
        XCTAssertEqual(bracketCombo.displayString, "⇧⌘[")
        let moveLeftSpace = KeyCombo(keyCode: UInt32(kVK_LeftArrow), modifiers: [.control])
        XCTAssertEqual(moveLeftSpace.displayString, "⌃←")
    }

    func testRegisterHotkeysPerformsFreshCarbonPassAfterManualMacOSConflictClear() {
        let shiftCmd = 0x20000 | 0x100000
        let store = InMemorySymbolicHotKeysStore(
            entries: [
                30: SymbolicHotKeyEntry(enabled: true, parameters: [52, kVK_ANSI_4, shiftCmd])
            ],
            assumesMacOSDefaultsForMissingEntries: false
        )
        let service = SystemHotkeyConflictService(
            store: store,
            activator: MockSettingsActivator(),
            runningAppsProvider: MockRunningAppsProvider()
        )
        let backend = DiagnosticMockCarbonBackend()
        let manager = GlobalHotkeyManager(backend: backend, conflictService: service)

        let areaCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        let mapping: [HotkeyAction: KeyCombo] = [.captureArea: areaCombo]

        manager.registerHotkeys(mapping) { _ in }
        XCTAssertEqual(backend.registerCallCount, 1)
        if case let .conflict(conflict) = manager.registrationStatus(for: .captureArea) {
            XCTAssertEqual(conflict.symbolicHotKeyID, 30)
        } else {
            XCTFail("Expected initial macOS 30 conflict")
        }

        // Calling registerHotkeys while the conflict is unchanged avoids unnecessary Carbon churn.
        manager.registerHotkeys(mapping) { _ in }
        XCTAssertEqual(backend.registerCallCount, 1)

        // Simulate user manually disabling macOS 30 in System Settings, followed by reading status & clicking Re-check.
        store.setEnabled(id: 30, enabled: false, fallbackParameters: nil)
        XCTAssertEqual(manager.registrationStatus(for: .captureArea), .registered)

        manager.registerHotkeys(mapping) { _ in }
        XCTAssertEqual(backend.registerCallCount, 2, "Expected fresh Carbon RegisterEventHotKey pass after conflict cleared")
        XCTAssertEqual(manager.registrationStatus(for: .captureArea), .registered)
    }

    // MARK: - 7. Multi-Language Localization (en, zh-Hans, zh-Hant)

    func testSystemHotkeyConflictServiceEmitsAuthenticLocalizedStringsAcrossAllThreeLanguages() async throws {
        let previousLanguage = LocalizationManager.shared.preferredLanguage
        defer { LocalizationManager.shared.apply(language: previousLanguage) }

        let shiftCmd = 0x20000 | 0x100000
        let optCmd = 0x80000 | 0x100000
        let areaCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        let unknownCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_K), modifiers: [.option, .command])
        let externalCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_2), modifiers: [.command, .shift])

        struct Expectations {
            let language: AppLanguage
            let shortcut30Name: String
            let screenshotsCategory: String
            let screenshotsPath: String
            let macos30Summary: String
            let macos30DetailSubstring: String
            let macos30Step1Substring: String
            let macos30Step4Substring: String
            let generic999Summary: String
            let internalSummary: String
            let externalNamedSummary: String
            let externalUnknownSummary: String
            let unbindSuccessPrefix: String
            let unbindWriteFailedSubstring: String
            let unbindActivateFailedSubstring: String
            let unbindInternalSubstring: String
            let registrationRefusedSubstring: String
        }

        let cases: [Expectations] = [
            Expectations(
                language: .english,
                shortcut30Name: "Save picture of selected area as a file",
                screenshotsCategory: "Screenshots",
                screenshotsPath: "System Settings → Keyboard → Keyboard Shortcuts → Screenshots",
                macos30Summary: "Occupied by macOS \"Save picture of selected area as a file\"",
                macos30DetailSubstring: "intercepts ⇧⌘4",
                macos30Step1Substring: "One-Click Unbind System Shortcut",
                macos30Step4Substring: "Re-check",
                generic999Summary: "Occupied by macOS System Shortcut (#999)",
                internalSummary: "Already assigned to \"Fullscreen screenshot\"",
                externalNamedSummary: "Occupied by CleanShot X or another app",
                externalUnknownSummary: "Occupied by another running app or macOS",
                unbindSuccessPrefix: "Disabled macOS shortcut",
                unbindWriteFailedSubstring: "Could not automatically disable",
                unbindActivateFailedSubstring: "could not reload keyboard shortcuts",
                unbindInternalSubstring: "Unbind & Replace",
                registrationRefusedSubstring: "macOS refused global shortcut"
            ),
            Expectations(
                language: .simplifiedChinese,
                shortcut30Name: "将所选区域的图片存储为文件",
                screenshotsCategory: "截屏",
                screenshotsPath: "系统设置 → 键盘 → 键盘快捷键 → 截屏",
                macos30Summary: "已被 macOS「将所选区域的图片存储为文件」占用",
                macos30DetailSubstring: "会先于应用拦截 ⇧⌘4",
                macos30Step1Substring: "一键解绑系统热键",
                macos30Step4Substring: "重新检测",
                generic999Summary: "已被 macOS 系统快捷键 (#999) 占用",
                internalSummary: "已绑定至「全屏截图」",
                externalNamedSummary: "已被 CleanShot X 或其他应用占用",
                externalUnknownSummary: "已被其他运行中的应用或 macOS 占用",
                unbindSuccessPrefix: "已关闭 macOS 快捷键",
                unbindWriteFailedSubstring: "无法自动关闭 macOS 快捷键",
                unbindActivateFailedSubstring: "未能自动重载键盘快捷键",
                unbindInternalSubstring: "直接解绑并替换",
                registrationRefusedSubstring: "macOS 拒绝注册全局快捷键"
            ),
            Expectations(
                language: .traditionalChinese,
                shortcut30Name: "將所選區域的圖片儲存為檔案",
                screenshotsCategory: "截圖",
                screenshotsPath: "系統設定 → 鍵盤 → 鍵盤快速鍵 → 截圖",
                macos30Summary: "已被 macOS「將所選區域的圖片儲存為檔案」佔用",
                macos30DetailSubstring: "會先於應用程式攔截 ⇧⌘4",
                macos30Step1Substring: "一鍵解除系統快速鍵",
                macos30Step4Substring: "重新偵測",
                generic999Summary: "已被 macOS 系統快速鍵 (#999) 佔用",
                internalSummary: "已綁定至「全螢幕截圖」",
                externalNamedSummary: "已被 CleanShot X 或其他應用程式佔用",
                externalUnknownSummary: "已被其他執行中的應用程式或 macOS 佔用",
                unbindSuccessPrefix: "已停用 macOS 快速鍵",
                unbindWriteFailedSubstring: "無法自動停用 macOS 快速鍵",
                unbindActivateFailedSubstring: "無法自動重新載入鍵盤快速鍵",
                unbindInternalSubstring: "直接解除並取代",
                registrationRefusedSubstring: "macOS 拒絕註冊全域快速鍵"
            )
        ]

        let runningApps = MockRunningAppsProvider(apps: [
            RunningAppInfo(localizedName: "CleanShot X", bundleIdentifier: "pl.maketheweb.cleanshotx"),
            RunningAppInfo(localizedName: "Raycast", bundleIdentifier: "com.raycast.macos")
        ])

        for expected in cases {
            LocalizationManager.shared.apply(language: expected.language)

            let store = InMemorySymbolicHotKeysStore(
                entries: [
                    30: SymbolicHotKeyEntry(enabled: true, parameters: [52, kVK_ANSI_4, shiftCmd]),
                    999: SymbolicHotKeyEntry(enabled: true, parameters: [107, kVK_ANSI_K, optCmd])
                ],
                assumesMacOSDefaultsForMissingEntries: false
            )
            let activator = MockSettingsActivator(shouldSucceed: true)
            let service = SystemHotkeyConflictService(
                store: store,
                activator: activator,
                runningAppsProvider: runningApps
            )

            // 1. Known macOS shortcut conflict (ID 30)
            let macos30 = try XCTUnwrap(service.detectSystemConflicts(for: areaCombo).first)
            if case let .macOSSystemShortcut(id, name, category, settingsPath) = macos30.source {
                XCTAssertEqual(id, 30)
                XCTAssertEqual(name, expected.shortcut30Name)
                XCTAssertEqual(category, expected.screenshotsCategory)
                XCTAssertEqual(settingsPath, expected.screenshotsPath)
            } else {
                XCTFail("Expected .macOSSystemShortcut for ID 30 in \(expected.language)")
            }
            XCTAssertEqual(macos30.summary, expected.macos30Summary)
            XCTAssertTrue(macos30.detail.contains(expected.macos30DetailSubstring), "detail=\(macos30.detail)")
            XCTAssertEqual(macos30.tutorialSteps.count, 4)
            XCTAssertTrue(macos30.tutorialSteps[0].contains(expected.macos30Step1Substring))
            XCTAssertTrue(macos30.tutorialSteps[1].contains(expected.screenshotsPath))
            XCTAssertTrue(macos30.tutorialSteps[2].contains(expected.shortcut30Name))
            XCTAssertTrue(macos30.tutorialSteps[3].contains(expected.macos30Step4Substring))
            XCTAssertFalse(macos30.summary.contains("hotkey_conflict."))

            // Probe screenshot presets reflects localized name
            let presets = service.probeMacOSScreenshotShortcuts()
            let preset30 = try XCTUnwrap(presets.first { $0.id == 30 })
            XCTAssertEqual(preset30.name, expected.shortcut30Name)

            // 2. Generic unknown macOS symbolic hotkey (ID 999)
            let generic999 = try XCTUnwrap(service.detectSystemConflicts(for: unknownCombo).first)
            XCTAssertEqual(generic999.summary, expected.generic999Summary)
            XCTAssertTrue(generic999.detail.contains("999"))
            XCTAssertEqual(generic999.tutorialSteps.count, 3)

            // 3. Internal Jiest conflict
            let internalConflict = service.makeInternalConflict(for: areaCombo, existingAction: .captureFullscreen)
            XCTAssertEqual(internalConflict.summary, expected.internalSummary)
            XCTAssertTrue(internalConflict.detail.contains("⇧⌘4"))
            XCTAssertEqual(internalConflict.tutorialSteps.count, 2)

            // 4. External app conflicts (named + unknown)
            let namedExternal = service.makeExternalAppConflict(
                for: externalCombo,
                osStatus: OSStatus(eventHotKeyExistsErr)
            )
            XCTAssertEqual(namedExternal.summary, expected.externalNamedSummary)
            XCTAssertEqual(
                namedExternal.detail,
                L10n.tr(
                    "hotkey_conflict.external.named_detail",
                    "⇧⌘2",
                    OSStatus(eventHotKeyExistsErr),
                    "CleanShot X, Raycast"
                )
            )
            XCTAssertTrue(namedExternal.detail.contains("CleanShot X"))
            XCTAssertEqual(namedExternal.tutorialSteps.count, 4)

            let unknownService = SystemHotkeyConflictService(
                store: store,
                activator: activator,
                runningAppsProvider: MockRunningAppsProvider(apps: [])
            )
            let unknownExternal = unknownService.makeExternalAppConflict(
                for: externalCombo,
                osStatus: OSStatus(eventHotKeyExistsErr)
            )
            XCTAssertEqual(unknownExternal.summary, expected.externalUnknownSummary)
            XCTAssertEqual(
                unknownExternal.detail,
                L10n.tr(
                    "hotkey_conflict.external.unknown_detail",
                    "⇧⌘2",
                    OSStatus(eventHotKeyExistsErr)
                )
            )
            XCTAssertEqual(unknownExternal.tutorialSteps.count, 3)

            // 5. Unbind results: write failure, activator failure, success, internal, external
            store.setShouldFailWrite(true)
            let writeFailed = await service.unbindSystemConflict(macos30)
            if case let .requiresManualSteps(reason, steps, _) = writeFailed {
                XCTAssertTrue(reason.contains(expected.unbindWriteFailedSubstring), "reason=\(reason)")
                XCTAssertEqual(steps.count, 4)
            } else {
                XCTFail("Expected .requiresManualSteps on write failure")
            }

            store.setShouldFailWrite(false)
            activator.setShouldSucceed(false)
            let activateFailed = await service.unbindSystemConflict(macos30)
            if case let .requiresManualSteps(reason, _, _) = activateFailed {
                XCTAssertTrue(reason.contains(expected.unbindActivateFailedSubstring), "reason=\(reason)")
            } else {
                XCTFail("Expected .requiresManualSteps on activate failure")
            }

            // Re-enable in store before testing successful unbind
            store.setEnabled(id: 30, enabled: true, fallbackParameters: nil)
            activator.setShouldSucceed(true)
            let successUnbind = await service.unbindSystemConflict(macos30)
            if case let .success(message) = successUnbind {
                XCTAssertTrue(message.hasPrefix(expected.unbindSuccessPrefix), "message=\(message)")
                XCTAssertTrue(message.contains(expected.shortcut30Name))
                XCTAssertTrue(message.contains("⇧⌘4"))
            } else {
                XCTFail("Expected .success unbind message")
            }

            let internalUnbind = await service.unbindSystemConflict(internalConflict)
            if case let .requiresManualSteps(reason, _, _) = internalUnbind {
                XCTAssertTrue(reason.contains(expected.unbindInternalSubstring), "reason=\(reason)")
            } else {
                XCTFail("Expected .requiresManualSteps for internal conflict unbind")
            }

            let namedExtUnbind = await service.unbindSystemConflict(namedExternal)
            if case let .requiresManualSteps(reason, _, _) = namedExtUnbind {
                XCTAssertTrue(reason.contains("CleanShot X"))
                XCTAssertTrue(reason.contains("⇧⌘2"))
            } else {
                XCTFail("Expected .requiresManualSteps for named external conflict unbind")
            }

            let unknownExtUnbind = await unknownService.unbindSystemConflict(unknownExternal)
            if case let .requiresManualSteps(reason, _, _) = unknownExtUnbind {
                XCTAssertTrue(reason.contains("⇧⌘2"))
                XCTAssertFalse(reason.contains("hotkey_conflict."))
            } else {
                XCTFail("Expected .requiresManualSteps for unknown external conflict unbind")
            }

            // 6. GlobalHotkeyManager live failure message localization
            let backend = DiagnosticMockCarbonBackend()
            let ocrID = GlobalHotkeyManager.hotKeyID(for: .instantOCR)
            backend.statusByHotKeyID[ocrID] = OSStatus(paramErr)
            let manager = GlobalHotkeyManager(backend: backend, conflictService: service)
            let ocrCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: [.command, .option])
            manager.registerHotkeys([.instantOCR: ocrCombo]) { _ in }
            if case let .failed(_, message) = manager.registrationStatus(for: .instantOCR) {
                XCTAssertTrue(message.contains(expected.registrationRefusedSubstring), "message=\(message)")
                XCTAssertTrue(message.contains("-50"))
            } else {
                XCTFail("Expected .failed status for paramErr")
            }
        }

        // 7. Live language switch updates GlobalHotkeyManager cached conflict & failure statuses without re-registering
        LocalizationManager.shared.apply(language: .english)
        let liveStore = InMemorySymbolicHotKeysStore(entries: [:], assumesMacOSDefaultsForMissingEntries: false)
        let liveService = SystemHotkeyConflictService(
            store: liveStore,
            activator: MockSettingsActivator(shouldSucceed: true),
            runningAppsProvider: runningApps
        )
        let liveBackend = DiagnosticMockCarbonBackend()
        liveBackend.statusByHotKeyID[GlobalHotkeyManager.hotKeyID(for: .captureArea)] = OSStatus(eventHotKeyExistsErr)
        liveBackend.statusByHotKeyID[GlobalHotkeyManager.hotKeyID(for: .instantOCR)] = OSStatus(paramErr)
        let liveManager = GlobalHotkeyManager(backend: liveBackend, conflictService: liveService)
        let liveOcrCombo = KeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: [.command, .option])
        liveManager.registerHotkeys([
            .captureArea: externalCombo,
            .instantOCR: liveOcrCombo
        ]) { _ in }

        LocalizationManager.shared.apply(language: .simplifiedChinese)
        if case let .conflict(conflict) = liveManager.registrationStatus(for: .captureArea) {
            XCTAssertEqual(conflict.summary, "已被 CleanShot X 或其他应用占用")
        } else {
            XCTFail("Expected live zh-Hans external conflict after language switch")
        }
        if case let .failed(_, msg) = liveManager.registrationStatus(for: .instantOCR) {
            XCTAssertTrue(msg.contains("macOS 拒绝注册全局快捷键"), "msg=\(msg)")
        } else {
            XCTFail("Expected live zh-Hans failed message after language switch")
        }

        LocalizationManager.shared.apply(language: .traditionalChinese)
        if case let .conflict(conflict) = liveManager.registrationStatus(for: .captureArea) {
            XCTAssertEqual(conflict.summary, "已被 CleanShot X 或其他應用程式佔用")
        } else {
            XCTFail("Expected live zh-Hant external conflict after language switch")
        }
        if case let .failed(_, msg) = liveManager.registrationStatus(for: .instantOCR) {
            XCTAssertTrue(msg.contains("macOS 拒絕註冊全域快速鍵"), "msg=\(msg)")
        } else {
            XCTFail("Expected live zh-Hant failed message after language switch")
        }
    }
}
