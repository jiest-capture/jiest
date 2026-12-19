import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
private final class MockEscapeCarbonHotKeyBackend: EscapeCarbonHotKeyBackend {
    private(set) var isBound: Bool = false
    private(set) var bindCount: Int = 0
    private(set) var unbindCount: Int = 0
    private(set) var lastSignature: OSType = 0
    private(set) var lastHotKeyID: UInt32 = 0
    private var onPressedCallback: (@MainActor () -> Void)?

    @discardableResult
    func bindEscape(
        signature: OSType,
        hotKeyID: UInt32,
        onPressed: @escaping @MainActor () -> Void
    ) -> Bool {
        bindCount += 1
        lastSignature = signature
        lastHotKeyID = hotKeyID
        isBound = true
        onPressedCallback = onPressed
        return true
    }

    func unbindEscape() {
        if isBound || onPressedCallback != nil {
            unbindCount += 1
        }
        isBound = false
        onPressedCallback = nil
    }

    func simulateEscapeHotKeyPress() {
        onPressedCallback?()
    }
}

@MainActor
final class AreaCaptureEscapeMonitorTests: XCTestCase {
    private static func makeEscapeKeyDownEvent(modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false,
                keyCode: UInt16(kVK_Escape)
            )
        )
    }

    private static func makeCommandPeriodKeyDownEvent() throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: ".",
                charactersIgnoringModifiers: ".",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_Period)
            )
        )
    }

    func testEscapeKeyMonitorBindsOnStartFiresOnceAndUnbindsImmediately() throws {
        let mockBackend = MockEscapeCarbonHotKeyBackend()
        let monitor = EscapeKeyMonitor(carbonBackend: mockBackend)

        XCTAssertFalse(monitor.isMonitoring)
        XCTAssertFalse(monitor.isCarbonEscapeBound)

        var escapeTriggerCount = 0
        monitor.start {
            escapeTriggerCount += 1
        }

        XCTAssertTrue(monitor.isMonitoring)
        XCTAssertTrue(monitor.isCarbonEscapeBound)
        XCTAssertEqual(mockBackend.bindCount, 1)
        XCTAssertEqual(mockBackend.lastSignature, EscapeKeyMonitor.escapeHotKeySignature)

        // Simulate global ESC hotkey press -> fires callback once and immediately unbinds ESC
        mockBackend.simulateEscapeHotKeyPress()
        XCTAssertEqual(escapeTriggerCount, 1)
        XCTAssertFalse(monitor.isMonitoring)
        XCTAssertFalse(monitor.isCarbonEscapeBound)
        XCTAssertEqual(mockBackend.unbindCount, 1)

        // Subsequent key events after stop are ignored
        let escEvent = try Self.makeEscapeKeyDownEvent()
        XCTAssertFalse(monitor.handleKeyEvent(escEvent))
        XCTAssertEqual(escapeTriggerCount, 1)
    }

    func testLiveEscapeBackendCannotClaimSystemEscapeInTestHost() {
        let liveBackend = LiveEscapeCarbonHotKeyBackend()
        let bound = liveBackend.bindEscape(
            signature: EscapeKeyMonitor.escapeHotKeySignature,
            hotKeyID: 77_777
        ) {}

        XCTAssertFalse(bound)
        liveBackend.unbindEscape()
        XCTAssertFalse(liveBackend.isBound)
    }

    func testAreaCaptureBindsEscOnStartAndCancelsAndExitsOnCarbonEscape() async {
        let display = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 400, height: 300),
            backingScaleFactor: 2.0,
            isMain: true
        )
        let snapshot = CaptureTestFixtures.makeSolidImage(width: 800, height: 600, color: .annotationBlue)
        let mockCarbon = MockEscapeCarbonHotKeyBackend()

        let coordinator = AreaCaptureOverlayCoordinator(
            mode: .advanced,
            displays: [display],
            frozenSnapshots: [(display, snapshot)],
            availableWindows: [],
            primaryDisplayHeight: 300,
            initialMouseQuartz: CGPoint(x: 120, y: 90),
            unit: .pixels,
            colorFormat: .hex,
            allowWindowSwitch: true,
            escapeCarbonBackend: mockCarbon
        )

        XCTAssertFalse(coordinator.escapeKeyMonitor.isMonitoring)
        XCTAssertFalse(mockCarbon.isBound)
        XCTAssertEqual(coordinator.overlayWindows.count, 1)

        let runTask = Task { @MainActor in
            await coordinator.run()
        }

        // Let `present()` execute on MainActor
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(15))

        XCTAssertTrue(coordinator.escapeKeyMonitor.isMonitoring)
        XCTAssertTrue(mockCarbon.isBound)
        XCTAssertFalse(coordinator.isFinished)
        XCTAssertEqual(coordinator.overlayWindows.count, 1)
        XCTAssertFalse(coordinator.overlayWindows.contains { $0.isVisible || $0.isKeyWindow })
        XCTAssertTrue(coordinator.overlayWindows.allSatisfy { $0.ignoresMouseEvents && !$0.canBecomeKey })

        // Simulate user pressing ESC -> cancels and exits Area Capture, unbinds ESC, tears down windows
        mockCarbon.simulateEscapeHotKeyPress()

        let outcome = await runTask.value
        if case .cancelled = outcome {
            // Expected
        } else {
            XCTFail("Expected .cancelled outcome when ESC is pressed during Area Capture, got \(outcome)")
        }

        XCTAssertTrue(coordinator.isFinished)
        XCTAssertFalse(coordinator.escapeKeyMonitor.isMonitoring)
        XCTAssertFalse(mockCarbon.isBound)
        XCTAssertTrue(coordinator.overlayWindows.isEmpty)
    }

    func testAreaCaptureCancelsViaWindowKeyDownCancelOperationAndCommandPeriod() async throws {
        let display = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 320, height: 240),
            backingScaleFactor: 2.0,
            isMain: true
        )

        // 1. Responder `keyDown` with Escape on `CaptureOverlayWindow`
        do {
            let mockCarbon = MockEscapeCarbonHotKeyBackend()
            let coordinator = AreaCaptureOverlayCoordinator(
                mode: .legacy,
                displays: [display],
                frozenSnapshots: [],
                availableWindows: [],
                primaryDisplayHeight: 240,
                initialMouseQuartz: CGPoint(x: 100, y: 100),
                unit: .pixels,
                colorFormat: .hex,
                escapeCarbonBackend: mockCarbon
            )
            let task = Task { @MainActor in await coordinator.run() }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))

            let overlayWin = try XCTUnwrap(coordinator.overlayWindows.first)
            overlayWin.keyDown(with: try Self.makeEscapeKeyDownEvent())

            let outcome = await task.value
            if case .cancelled = outcome {} else {
                XCTFail("Expected .cancelled from CaptureOverlayWindow.keyDown(Esc)")
            }
            XCTAssertFalse(mockCarbon.isBound)
            XCTAssertTrue(coordinator.overlayWindows.isEmpty)
        }

        // 2. Standard AppKit `cancelOperation(_:)` on `AreaCaptureOverlayView`
        do {
            let mockCarbon = MockEscapeCarbonHotKeyBackend()
            let coordinator = AreaCaptureOverlayCoordinator(
                mode: .legacy,
                displays: [display],
                frozenSnapshots: [],
                availableWindows: [],
                primaryDisplayHeight: 240,
                initialMouseQuartz: CGPoint(x: 100, y: 100),
                unit: .pixels,
                colorFormat: .hex,
                escapeCarbonBackend: mockCarbon
            )
            let task = Task { @MainActor in await coordinator.run() }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))

            let overlayWin = try XCTUnwrap(coordinator.overlayWindows.first)
            overlayWin.contentView?.cancelOperation(nil)

            let outcome = await task.value
            if case .cancelled = outcome {} else {
                XCTFail("Expected .cancelled from AreaCaptureOverlayView.cancelOperation")
            }
            XCTAssertFalse(mockCarbon.isBound)
        }

        // 3. `performKeyEquivalent` with `Cmd+.`
        do {
            let mockCarbon = MockEscapeCarbonHotKeyBackend()
            let coordinator = AreaCaptureOverlayCoordinator(
                mode: .legacy,
                displays: [display],
                frozenSnapshots: [],
                availableWindows: [],
                primaryDisplayHeight: 240,
                initialMouseQuartz: CGPoint(x: 100, y: 100),
                unit: .pixels,
                colorFormat: .hex,
                escapeCarbonBackend: mockCarbon
            )
            let task = Task { @MainActor in await coordinator.run() }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))

            let overlayWin = try XCTUnwrap(coordinator.overlayWindows.first)
            XCTAssertTrue(overlayWin.performKeyEquivalent(with: try Self.makeCommandPeriodKeyDownEvent()))

            let outcome = await task.value
            if case .cancelled = outcome {} else {
                XCTFail("Expected .cancelled from Cmd+. performKeyEquivalent")
            }
            XCTAssertFalse(mockCarbon.isBound)
        }
    }
}
