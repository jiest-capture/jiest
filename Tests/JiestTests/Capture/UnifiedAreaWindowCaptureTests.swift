import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class UnifiedAreaWindowCaptureTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "com.jiest.tests.unified-area-window.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
    }

    // MARK: - Helpers

    private func makeDisplay() -> DisplayInfo {
        DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            backingScaleFactor: 2.0,
            isMain: true
        )
    }

    private func makeWindow(
        id: CGWindowID,
        title: String,
        owner: String,
        frame: CGRect
    ) -> WindowInfo {
        WindowInfo(
            windowID: id,
            title: title,
            ownerName: owner,
            ownerPID: 1000 + Int32(id),
            bundleIdentifier: "com.example.\(owner.lowercased())",
            frame: frame,
            layer: 0
        )
    }

    private func makeCoordinator(
        windows: [WindowInfo],
        initialMouse: CGPoint,
        allowWindowSwitch: Bool = true,
        confirmBeforeFinish: Bool = false,
        initialModifierFlags: NSEvent.ModifierFlags = []
    ) -> AreaCaptureOverlayCoordinator {
        let display = makeDisplay()
        let snapshot = CaptureTestFixtures.makeSolidImage(width: 400, height: 300, color: .annotationBlue)
        return AreaCaptureOverlayCoordinator(
            mode: .advanced,
            displays: [display],
            frozenSnapshots: [(display, snapshot)],
            availableWindows: windows,
            primaryDisplayHeight: display.frame.height,
            initialMouseQuartz: initialMouse,
            unit: .pixels,
            colorFormat: .hex,
            allowWindowSwitch: allowWindowSwitch,
            confirmBeforeFinish: confirmBeforeFinish,
            enableSmartElementDetection: false,
            initialModifierFlags: initialModifierFlags
        )
    }

    private func mouseEvent(
        _ type: NSEvent.EventType,
        quartz: CGPoint,
        eventNumber: Int,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type,
                location: CGPoint(x: quartz.x, y: 600 - quartz.y),
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                eventNumber: eventNumber,
                clickCount: 1,
                pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1
            )
        )
    }

    private func keyDownEvent(
        keyCode: Int,
        characters: String = "",
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    // MARK: - 1. Click Without Drag -> Window Capture

    func testClickWithoutDragOverWindowCompletesWithWindowOutcome() async throws {
        let win = makeWindow(id: 10, title: "Safari", owner: "Safari", frame: CGRect(x: 100, y: 80, width: 400, height: 300))
        let coordinator = makeCoordinator(windows: [win], initialMouse: CGPoint(x: 200, y: 200))

        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 10)
        XCTAssertTrue(coordinator.shouldShowInlineWindowHighlight)

        let task = Task { @MainActor in await coordinator.run() }
        await Task.yield()

        // Left mouseDown + tiny jitter (< 4.0pt) + left mouseUp -> .window(win)
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 200, y: 200), eventNumber: 1),
            mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
        )
        XCTAssertTrue(coordinator.isMouseDownPending)
        XCTAssertFalse(coordinator.isDragging)

        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 202, y: 201), eventNumber: 2),
            mouseLocationOverrideQuartz: CGPoint(x: 202, y: 201)
        )
        XCTAssertTrue(coordinator.isMouseDownPending)
        XCTAssertFalse(coordinator.isDragging)

        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 202, y: 201), eventNumber: 3),
            mouseLocationOverrideQuartz: CGPoint(x: 202, y: 201)
        )

        let outcome = await task.value
        if case .window(let captured) = outcome {
            XCTAssertEqual(captured.windowID, 10)
        } else {
            XCTFail("Expected .window(10) outcome for click without drag, got \(outcome)")
        }
    }

    // MARK: - 2. Drag >= 4pt -> Area Rect & Monotonic Drag Latch

    func testDragExceedingThresholdCompletesWithRectAndDraggingBackNeverFiresWindow() async throws {
        let win = makeWindow(id: 20, title: "Xcode", owner: "Xcode", frame: CGRect(x: 50, y: 50, width: 600, height: 450))

        // Case A: Drag >= 4.0pt -> .rect
        do {
            let coordinator = makeCoordinator(windows: [win], initialMouse: CGPoint(x: 150, y: 150))
            let task = Task { @MainActor in await coordinator.run() }
            await Task.yield()

            coordinator.processOverlayEvent(
                try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 150, y: 150), eventNumber: 10),
                mouseLocationOverrideQuartz: CGPoint(x: 150, y: 150)
            )
            coordinator.processOverlayEvent(
                try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 260, y: 230), eventNumber: 11),
                mouseLocationOverrideQuartz: CGPoint(x: 260, y: 230)
            )
            XCTAssertTrue(coordinator.isDragging)
            XCTAssertFalse(coordinator.shouldShowInlineWindowHighlight)

            coordinator.processOverlayEvent(
                try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 260, y: 230), eventNumber: 12),
                mouseLocationOverrideQuartz: CGPoint(x: 260, y: 230)
            )

            let outcome = await task.value
            if case .rect(let rect) = outcome {
                XCTAssertEqual(rect, CGRect(x: 150, y: 150, width: 110, height: 80))
            } else {
                XCTFail("Expected .rect outcome for drag >= 4pt, got \(outcome)")
            }
        }

        // Case B: Drag out >= 4pt, then drag back to < 2x2 near origin -> resets to idle, NEVER fires .window
        do {
            let coordinator = makeCoordinator(windows: [win], initialMouse: CGPoint(x: 150, y: 150))
            defer { coordinator.cancel() }

            coordinator.processOverlayEvent(
                try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 150, y: 150), eventNumber: 20),
                mouseLocationOverrideQuartz: CGPoint(x: 150, y: 150)
            )
            coordinator.processOverlayEvent(
                try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 200, y: 200), eventNumber: 21),
                mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
            )
            XCTAssertTrue(coordinator.isDragging)

            coordinator.processOverlayEvent(
                try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 150.5, y: 150.5), eventNumber: 22),
                mouseLocationOverrideQuartz: CGPoint(x: 150.5, y: 150.5)
            )
            coordinator.processOverlayEvent(
                try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 150.5, y: 150.5), eventNumber: 23),
                mouseLocationOverrideQuartz: CGPoint(x: 150.5, y: 150.5)
            )

            XCTAssertFalse(coordinator.isFinished, "Dragging back to <2x2 must reset to idle, never trigger .window")
            XCTAssertFalse(coordinator.isDragging)
            XCTAssertFalse(coordinator.isMouseDownPending)
        }
    }

    // MARK: - 3. Empty Desktop Click Resets Without Completing

    func testClickOnEmptyDesktopResetsToIdleWithoutCompleting() throws {
        let win = makeWindow(id: 30, title: "Notes", owner: "Notes", frame: CGRect(x: 400, y: 300, width: 200, height: 200))
        let coordinator = makeCoordinator(windows: [win], initialMouse: CGPoint(x: 50, y: 50))
        defer { coordinator.cancel() }

        XCTAssertNil(coordinator.hoveredWindow)

        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 50, y: 50), eventNumber: 30),
            mouseLocationOverrideQuartz: CGPoint(x: 50, y: 50)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 50, y: 50), eventNumber: 31),
            mouseLocationOverrideQuartz: CGPoint(x: 50, y: 50)
        )

        XCTAssertFalse(coordinator.isFinished)
        XCTAssertFalse(coordinator.isMouseDownPending)
        XCTAssertFalse(coordinator.isDragging)
    }

    // MARK: - 4. Tab / Shift+Tab Overlapping Window Cycling

    func testTabAndShiftTabCycleOverlappingWindowsAndClickCapturesCycledWindow() async throws {
        let frontWin = makeWindow(id: 41, title: "Front", owner: "AppA", frame: CGRect(x: 100, y: 100, width: 300, height: 250))
        let backWin = makeWindow(id: 42, title: "Back", owner: "AppB", frame: CGRect(x: 80, y: 80, width: 400, height: 320))
        let coordinator = makeCoordinator(windows: [frontWin, backWin], initialMouse: CGPoint(x: 200, y: 200))

        XCTAssertEqual(coordinator.currentWindowOverlapCount, 2)
        XCTAssertEqual(coordinator.currentWindowOverlapDisplayIndex, 1)
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 41)

        // Tab -> cycles to backWin (id 42)
        XCTAssertTrue(coordinator.processOverlayKeyDown(try keyDownEvent(keyCode: kVK_Tab, characters: "\t")))
        XCTAssertEqual(coordinator.currentWindowOverlapDisplayIndex, 2)
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 42)

        // Shift+Tab -> cycles back to frontWin (id 41)
        XCTAssertTrue(coordinator.processOverlayKeyDown(try keyDownEvent(keyCode: kVK_Tab, characters: "\t", modifiers: [.shift])))
        XCTAssertEqual(coordinator.currentWindowOverlapDisplayIndex, 1)
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 41)

        // Tab again -> backWin (id 42), then click to capture it
        XCTAssertTrue(coordinator.processOverlayKeyDown(try keyDownEvent(keyCode: kVK_Tab, characters: "\t")))
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 42)

        let task = Task { @MainActor in await coordinator.run() }
        await Task.yield()

        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 200, y: 200), eventNumber: 40),
            mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 200, y: 200), eventNumber: 41),
            mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
        )

        let outcome = await task.value
        if case .window(let captured) = outcome {
            XCTAssertEqual(captured.windowID, 42)
        } else {
            XCTFail("Expected .window(42) after Tab cycling, got \(outcome)")
        }
    }

    // MARK: - 5. Space Toggles Inline Window Highlight

    func testSpaceTogglesWindowHighlightOffAndPreventsWindowClick() throws {
        let win = makeWindow(id: 50, title: "Terminal", owner: "Terminal", frame: CGRect(x: 100, y: 100, width: 350, height: 250))
        let coordinator = makeCoordinator(windows: [win], initialMouse: CGPoint(x: 200, y: 200))
        defer { coordinator.cancel() }

        XCTAssertTrue(coordinator.isWindowHighlightEnabled)
        XCTAssertTrue(coordinator.shouldAllowWindowClick)

        // Press Space -> disables inline window highlight
        XCTAssertTrue(coordinator.processOverlayKeyDown(try keyDownEvent(keyCode: kVK_Space, characters: " ")))
        XCTAssertFalse(coordinator.isWindowHighlightEnabled)
        XCTAssertFalse(coordinator.shouldShowInlineWindowHighlight)
        XCTAssertFalse(coordinator.shouldAllowWindowClick)

        // Clicking over the window while highlight is disabled must NOT emit .window
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 200, y: 200), eventNumber: 50),
            mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 200, y: 200), eventNumber: 51),
            mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
        )
        XCTAssertFalse(coordinator.isFinished)

        // Press Space again -> re-enables inline window highlight
        XCTAssertTrue(coordinator.processOverlayKeyDown(try keyDownEvent(keyCode: kVK_Space, characters: " ")))
        XCTAssertTrue(coordinator.isWindowHighlightEnabled)
        XCTAssertTrue(coordinator.shouldAllowWindowClick)
    }

    // MARK: - 6. confirmBeforeFinish Outside Click vs Outside Drag

    func testConfirmBeforeFinishOutsideClickExitsAdjustingWithoutWindowCaptureAndOutsideDragStartsNewRect() async throws {
        let win = makeWindow(id: 60, title: "Finder", owner: "Finder", frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let coordinator = makeCoordinator(
            windows: [win],
            initialMouse: CGPoint(x: 100, y: 100),
            confirmBeforeFinish: true
        )
        defer { coordinator.cancel() }

        // Drag initial selection -> enters adjustingSelection
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 100, y: 100), eventNumber: 60),
            mouseLocationOverrideQuartz: CGPoint(x: 100, y: 100)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 220, y: 200), eventNumber: 61),
            mouseLocationOverrideQuartz: CGPoint(x: 220, y: 200)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 220, y: 200), eventNumber: 62),
            mouseLocationOverrideQuartz: CGPoint(x: 220, y: 200)
        )
        XCTAssertTrue(coordinator.isAdjustingSelection)
        XCTAssertFalse(coordinator.isFinished)

        // Click outside the selection (< 4pt) -> exits adjustingSelection cleanly, MUST NOT emit .window
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 400, y: 400), eventNumber: 63),
            mouseLocationOverrideQuartz: CGPoint(x: 400, y: 400)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 400, y: 400), eventNumber: 64),
            mouseLocationOverrideQuartz: CGPoint(x: 400, y: 400)
        )
        XCTAssertFalse(coordinator.isAdjustingSelection)
        XCTAssertFalse(coordinator.isFinished)

        // Re-enter adjustingSelection, then drag outside >= 4pt -> starts a brand new selection
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 100, y: 100), eventNumber: 65),
            mouseLocationOverrideQuartz: CGPoint(x: 100, y: 100)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 200, y: 200), eventNumber: 66),
            mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 200, y: 200), eventNumber: 67),
            mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
        )
        XCTAssertTrue(coordinator.isAdjustingSelection)

        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 350, y: 350), eventNumber: 68),
            mouseLocationOverrideQuartz: CGPoint(x: 350, y: 350)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 480, y: 450), eventNumber: 69),
            mouseLocationOverrideQuartz: CGPoint(x: 480, y: 450)
        )
        XCTAssertTrue(coordinator.isDragging)
        XCTAssertFalse(coordinator.isAdjustingSelection)
    }

    // MARK: - 7. Right-Click During Gesture vs Idle

    func testRightClickCancelsActiveGestureWithoutClosingOverlayAndCancelsOverlayWhenIdle() async throws {
        let win = makeWindow(id: 70, title: "Mail", owner: "Mail", frame: CGRect(x: 100, y: 100, width: 400, height: 300))
        let coordinator = makeCoordinator(windows: [win], initialMouse: CGPoint(x: 200, y: 200))

        let task = Task { @MainActor in await coordinator.run() }
        await Task.yield()

        // Start dragging, then right-click -> cancels gesture only, overlay stays alive
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 200, y: 200), eventNumber: 70),
            mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 280, y: 260), eventNumber: 71),
            mouseLocationOverrideQuartz: CGPoint(x: 280, y: 260)
        )
        XCTAssertTrue(coordinator.isDragging)

        coordinator.processOverlayEvent(
            try mouseEvent(.rightMouseDown, quartz: CGPoint(x: 280, y: 260), eventNumber: 72),
            mouseLocationOverrideQuartz: CGPoint(x: 280, y: 260)
        )
        XCTAssertFalse(coordinator.isDragging)
        XCTAssertFalse(coordinator.isFinished, "Right-click during drag must cancel gesture only")

        // Left mouseUp after right-click cancel must be ignored (no accidental window capture)
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 280, y: 260), eventNumber: 73),
            mouseLocationOverrideQuartz: CGPoint(x: 280, y: 260)
        )
        XCTAssertFalse(coordinator.isFinished)

        // Now in idleHovering, right-click cancels the overlay session
        coordinator.processOverlayEvent(
            try mouseEvent(.rightMouseDown, quartz: CGPoint(x: 280, y: 260), eventNumber: 74),
            mouseLocationOverrideQuartz: CGPoint(x: 280, y: 260)
        )
        let outcome = await task.value
        if case .cancelled = outcome {
            // Expected
        } else {
            XCTFail("Expected .cancelled on idle right-click, got \(outcome)")
        }
    }

    // MARK: - 8. AppPreferences Lossless Legacy Hotkey Decoding & Migration

    func testLegacyCaptureAnyWindowHotkeyDecodesLosslesslyAndMigratesOnlyWhenSafe() throws {
        let baseData = try JSONEncoder().encode(AppPreferences())
        let baseJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: baseData) as? [String: Any])

        let comboWindow: [String: Any] = ["keyCode": kVK_ANSI_5, "modifiers": KeyModifiers([.command, .shift]).rawValue]
        let comboArea: [String: Any] = ["keyCode": kVK_ANSI_4, "modifiers": KeyModifiers([.command, .shift]).rawValue]
        let comboFull: [String: Any] = ["keyCode": kVK_ANSI_3, "modifiers": KeyModifiers([.command, .shift]).rawValue]

        // Case 1: Swift's alternating JSON Array format, captureArea unset -> migrates captureAnyWindow to captureArea
        var arrayJSON = baseJSON
        arrayJSON["hotkeys"] = ["captureAnyWindow", comboWindow, "captureFullscreen", comboFull]
        let arrayData = try JSONSerialization.data(withJSONObject: arrayJSON)
        let decodedArray = try JSONDecoder().decode(AppPreferences.self, from: arrayData)
        XCTAssertEqual(decodedArray.hotkeys[.captureArea], KeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: [.command, .shift]))
        XCTAssertEqual(decodedArray.hotkeys[.captureFullscreen], KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift]))
        XCTAssertEqual(decodedArray.hotkeys.count, 2)

        // Case 2: JSON Object format, captureArea already set -> drops captureAnyWindow without clobbering captureArea
        var objectJSON = baseJSON
        objectJSON["hotkeys"] = [
            "captureArea": comboArea,
            "captureAnyWindow": comboWindow,
            "captureFullscreen": comboFull
        ]
        let objectData = try JSONSerialization.data(withJSONObject: objectJSON)
        let decodedObject = try JSONDecoder().decode(AppPreferences.self, from: objectData)
        XCTAssertEqual(decodedObject.hotkeys[.captureArea], KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift]))
        XCTAssertEqual(decodedObject.hotkeys[.captureFullscreen], KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift]))
        XCTAssertEqual(decodedObject.hotkeys.count, 2)

        // Case 3: captureArea unset, but legacy captureAnyWindow combo collides with another action -> drops without creating duplicate
        var conflictJSON = baseJSON
        conflictJSON["hotkeys"] = ["captureAnyWindow", comboFull, "captureFullscreen", comboFull]
        let conflictData = try JSONSerialization.data(withJSONObject: conflictJSON)
        let decodedConflict = try JSONDecoder().decode(AppPreferences.self, from: conflictData)
        XCTAssertNil(decodedConflict.hotkeys[.captureArea])
        XCTAssertEqual(decodedConflict.hotkeys[.captureFullscreen], KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: [.command, .shift]))
    }

    // MARK: - 9. AppCoordinator Post-Action Routing Uses result.metadata.mode (.anyWindow)

    func testWindowCaptureFromUnifiedAreaUsesWindowPostActionRulesNotAreaPostAction() throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update {
            $0.afterCaptureActions = [.show]
            $0.areaPostAction = .none
        }
        let coordinator = AppBootstrap.makeCoordinator(preferencesStore: store)
        coordinator.start(isUnitTestHost: true)
        defer {
            if let manager = coordinator.uiServices.editorWindows as? EditorWindowManager {
                manager.activeEditorController?.close()
            }
        }

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let image = CaptureTestFixtures.makeSolidImage(width: 200, height: 140, color: .annotationGreen)

        // 1. Regular .area result with areaPostAction == .none does NOT open editor
        let areaResult = CaptureResult(
            image: image,
            scaleFactor: 2.0,
            metadata: CaptureMetadata(mode: .area, backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(areaResult, mode: .area, overridePostActions: nil)
        XCTAssertNil(manager.activeEditorController)

        // 2. .anyWindow result returned from unified .area trigger DOES open editor (follows afterCaptureActions [.show])
        let windowResult = CaptureResult(
            image: image,
            scaleFactor: 2.0,
            metadata: CaptureMetadata(mode: .anyWindow, sourceWindowTitle: "Safari", backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(windowResult, mode: .area, overridePostActions: nil)
        XCTAssertNotNil(manager.activeEditorController)
        XCTAssertEqual(manager.activeSessionID, windowResult.id)
    }

    // MARK: - 10. Multi-Window Stacking via Control/Command + Click Without Drag

    func testControlClickEntersMultiSelectStacksWindowsAndConfirmsInScreenZOrder() async throws {
        // frontWin (id 101) is ahead of backWin (id 102) in screen z-order
        let frontWin = makeWindow(id: 101, title: "Front", owner: "Safari", frame: CGRect(x: 60, y: 60, width: 260, height: 220))
        let backWin = makeWindow(id: 102, title: "Back", owner: "Terminal", frame: CGRect(x: 400, y: 120, width: 300, height: 240))
        let coordinator = makeCoordinator(windows: [frontWin, backWin], initialMouse: CGPoint(x: 500, y: 200))

        let task = Task { @MainActor in await coordinator.run() }
        await Task.yield()

        // 1. Control + Click (without drag) on backWin (id 102) -> enters multi-select mode, does NOT finish
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 500, y: 200), eventNumber: 100, modifiers: [.control]),
            mouseLocationOverrideQuartz: CGPoint(x: 500, y: 200)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 501, y: 201), eventNumber: 101, modifiers: [.control]),
            mouseLocationOverrideQuartz: CGPoint(x: 501, y: 201)
        )
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertFalse(coordinator.isFinished)
        XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [102])

        // 2. Plain click (no modifier needed once in multi-select mode) on frontWin (id 101) -> stacks second window
        coordinator.processOverlayEvent(
            try mouseEvent(.mouseMoved, quartz: CGPoint(x: 150, y: 150), eventNumber: 102),
            mouseLocationOverrideQuartz: CGPoint(x: 150, y: 150)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 150, y: 150), eventNumber: 103),
            mouseLocationOverrideQuartz: CGPoint(x: 150, y: 150)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 150, y: 150), eventNumber: 104),
            mouseLocationOverrideQuartz: CGPoint(x: 150, y: 150)
        )
        XCTAssertEqual(coordinator.selectedCount, 2)
        XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [102, 101])
        XCTAssertEqual(coordinator.combinedSelectionFrame, frontWin.frame.union(backWin.frame))

        // 3. Press Return -> completes with .windows ordered in screen z-order [101, 102]
        XCTAssertTrue(coordinator.processOverlayKeyDown(try keyDownEvent(keyCode: kVK_Return, characters: "\r")))
        let outcome = await task.value
        if case .windows(let captured) = outcome {
            XCTAssertEqual(captured.map(\.windowID), [101, 102])
        } else {
            XCTFail("Expected .windows([101, 102]) outcome, got \(outcome)")
        }
    }

    // MARK: - 11. Command + Click Multi-Select Toggle, Delete Undo, and Space Confirm

    func testCommandClickMultiSelectToggleDeleteAndSpaceConfirm() async throws {
        let winA = makeWindow(id: 201, title: "A", owner: "AppA", frame: CGRect(x: 50, y: 50, width: 220, height: 200))
        let winB = makeWindow(id: 202, title: "B", owner: "AppB", frame: CGRect(x: 350, y: 50, width: 220, height: 200))
        let coordinator = makeCoordinator(windows: [winA, winB], initialMouse: CGPoint(x: 120, y: 120))

        let task = Task { @MainActor in await coordinator.run() }
        await Task.yield()

        // Command + Click on winA -> enters multi-select
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 120, y: 120), eventNumber: 200, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 120, y: 120), eventNumber: 201, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
        )
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [201])

        // Add winB
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 420, y: 120), eventNumber: 202),
            mouseLocationOverrideQuartz: CGPoint(x: 420, y: 120)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 420, y: 120), eventNumber: 203),
            mouseLocationOverrideQuartz: CGPoint(x: 420, y: 120)
        )
        XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [201, 202])

        // Press Delete -> removes last selected (winB)
        XCTAssertTrue(coordinator.processOverlayKeyDown(try keyDownEvent(keyCode: kVK_Delete)))
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [201])

        // Click winA again -> toggles off and exits multi-select cleanly
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 120, y: 120), eventNumber: 204),
            mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 120, y: 120), eventNumber: 205),
            mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
        )
        XCTAssertFalse(coordinator.isMultiSelectMode)
        XCTAssertEqual(coordinator.selectedCount, 0)
        XCTAssertFalse(coordinator.isFinished)

        // Re-enter via Command + Click on winA, add winB, confirm with Space
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 120, y: 120), eventNumber: 206, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 120, y: 120), eventNumber: 207, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 420, y: 120), eventNumber: 208),
            mouseLocationOverrideQuartz: CGPoint(x: 420, y: 120)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 420, y: 120), eventNumber: 209),
            mouseLocationOverrideQuartz: CGPoint(x: 420, y: 120)
        )
        XCTAssertTrue(coordinator.processOverlayKeyDown(try keyDownEvent(keyCode: kVK_Space, characters: " ")))

        let outcome = await task.value
        if case .windows(let captured) = outcome {
            XCTAssertEqual(captured.map(\.windowID), [201, 202])
        } else {
            XCTFail("Expected .windows([201, 202]) on Space confirm, got \(outcome)")
        }
    }

    // MARK: - 12. Command + Drag Still Enters Area Drag (Never Multi-Select)

    func testCommandDragExceedingThresholdStillEntersAreaDragInsteadOfMultiSelect() async throws {
        let win = makeWindow(id: 301, title: "Editor", owner: "Xcode", frame: CGRect(x: 40, y: 40, width: 600, height: 480))
        let coordinator = makeCoordinator(windows: [win], initialMouse: CGPoint(x: 100, y: 100))

        let task = Task { @MainActor in await coordinator.run() }
        await Task.yield()

        // Hold Command + mouseDown + drag >= 4pt -> slow-cursor area drag, NOT multi-select
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 100, y: 100), eventNumber: 300, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 100, y: 100)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 260, y: 220), eventNumber: 301, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 260, y: 220)
        )
        XCTAssertTrue(coordinator.isDragging)
        XCTAssertFalse(coordinator.isMultiSelectMode)

        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 260, y: 220), eventNumber: 302, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 260, y: 220)
        )

        let outcome = await task.value
        if case .rect(let rect) = outcome {
            XCTAssertGreaterThan(rect.width, 10)
            XCTAssertGreaterThan(rect.height, 10)
        } else {
            XCTFail("Expected .rect outcome for Command+Drag, got \(outcome)")
        }
    }

    // MARK: - 13. Control + RightClick & HUD Confirm Button

    func testControlRightClickEntersMultiSelectAndHUDConfirmCompletes() async throws {
        let winA = makeWindow(id: 401, title: "WinA", owner: "AppA", frame: CGRect(x: 40, y: 40, width: 250, height: 220))
        let winB = makeWindow(id: 402, title: "WinB", owner: "AppB", frame: CGRect(x: 360, y: 40, width: 250, height: 220))
        let coordinator = makeCoordinator(windows: [winA, winB], initialMouse: CGPoint(x: 120, y: 120))

        let task = Task { @MainActor in await coordinator.run() }
        await Task.yield()

        // macOS can deliver Control+Click as rightMouseDown with .control flag
        coordinator.processOverlayEvent(
            try mouseEvent(.rightMouseDown, quartz: CGPoint(x: 120, y: 120), eventNumber: 400, modifiers: [.control]),
            mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
        )
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertFalse(coordinator.isFinished)
        XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [401])

        // Stack second window via plain click
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 420, y: 120), eventNumber: 401),
            mouseLocationOverrideQuartz: CGPoint(x: 420, y: 120)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 420, y: 120), eventNumber: 402),
            mouseLocationOverrideQuartz: CGPoint(x: 420, y: 120)
        )
        XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [401, 402])

        // Simulate HUD confirm button rect and click it
        let confirmRect = CGRect(x: 320, y: 540, width: 120, height: 28)
        coordinator.updateHUDButtonRects(confirmQuartz: confirmRect, cancelQuartz: nil, forDisplayID: 1)
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 380, y: 554), eventNumber: 403),
            mouseLocationOverrideQuartz: CGPoint(x: 380, y: 554)
        )

        let outcome = await task.value
        if case .windows(let captured) = outcome {
            XCTAssertEqual(captured.map(\.windowID), [401, 402])
        } else {
            XCTFail("Expected .windows([401, 402]) on HUD confirm click, got \(outcome)")
        }
    }

    // MARK: - 14. Hotkey Launch Latches Never Block Actual Control/Command Clicks

    func testHotkeyLaunchWithControlCommandHeldStillAllowsImmediateControlAndRightClickMultiSelect() async throws {
        let winA = makeWindow(id: 501, title: "WinA", owner: "AppA", frame: CGRect(x: 40, y: 40, width: 250, height: 220))
        let winB = makeWindow(id: 502, title: "WinB", owner: "AppB", frame: CGRect(x: 360, y: 40, width: 250, height: 220))

        // Case A: Launched via ⌃⌘A (initialModifierFlags = [.control, .command]) -> immediate Control+LeftClick enters multi-select
        do {
            let coordinator = makeCoordinator(
                windows: [winA, winB],
                initialMouse: CGPoint(x: 120, y: 120),
                initialModifierFlags: [.control, .command]
            )
            defer { coordinator.cancel() }

            coordinator.processOverlayEvent(
                try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 120, y: 120), eventNumber: 500, modifiers: [.control]),
                mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
            )
            coordinator.processOverlayEvent(
                try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 120, y: 120), eventNumber: 501, modifiers: [.control]),
                mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
            )
            XCTAssertTrue(coordinator.isMultiSelectMode)
            XCTAssertFalse(coordinator.isFinished)
            XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [501])
        }

        // Case B: Launched via ⌃⌘A -> immediate Control+RightClick enters multi-select instead of cancelling
        do {
            let coordinator = makeCoordinator(
                windows: [winA, winB],
                initialMouse: CGPoint(x: 120, y: 120),
                initialModifierFlags: [.control, .command]
            )
            defer { coordinator.cancel() }

            coordinator.processOverlayEvent(
                try mouseEvent(.rightMouseDown, quartz: CGPoint(x: 120, y: 120), eventNumber: 510, modifiers: [.control]),
                mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
            )
            XCTAssertTrue(coordinator.isMultiSelectMode)
            XCTAssertFalse(coordinator.isFinished)
            XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [501])
        }
    }

    // MARK: - 15. Command + Click Multi-Select Disables Slow Cursor Lag Across Clicks

    func testCommandHeldDuringMultiSelectDoesNotApplySlowCursorLag() async throws {
        let winA = makeWindow(id: 601, title: "WinA", owner: "AppA", frame: CGRect(x: 40, y: 40, width: 220, height: 200))
        let winB = makeWindow(id: 602, title: "WinB", owner: "AppB", frame: CGRect(x: 400, y: 40, width: 220, height: 200))
        let coordinator = makeCoordinator(windows: [winA, winB], initialMouse: CGPoint(x: 120, y: 120))
        defer { coordinator.cancel() }

        // Command + Click winA -> enters multi-select and disables slow cursor
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 120, y: 120), eventNumber: 600, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 120, y: 120), eventNumber: 601, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 120, y: 120)
        )
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertFalse(coordinator.isSlowCursorActive)

        // Keep holding Command while moving to winB -> cursor tracks 1:1 (no 0.25x lag)
        coordinator.processOverlayEvent(
            try mouseEvent(.mouseMoved, quartz: CGPoint(x: 480, y: 120), eventNumber: 602, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 480, y: 120)
        )
        XCTAssertFalse(coordinator.isSlowCursorActive)
        XCTAssertEqual(coordinator.cursorQuartz.x, 480, accuracy: 0.5)
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 602)

        // Command + Click winB -> stacks cleanly
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 480, y: 120), eventNumber: 603, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 480, y: 120)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 480, y: 120), eventNumber: 604, modifiers: [.command]),
            mouseLocationOverrideQuartz: CGPoint(x: 480, y: 120)
        )
        XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [601, 602])
    }

    // MARK: - 16. Control + Click Tolerates Trackpad Micro-Jitter (< 12pt)

    func testControlClickWithTrackpadMicroJitterStillEntersMultiSelect() throws {
        let win = makeWindow(id: 701, title: "Safari", owner: "Safari", frame: CGRect(x: 50, y: 50, width: 400, height: 300))
        let coordinator = makeCoordinator(windows: [win], initialMouse: CGPoint(x: 200, y: 200))
        defer { coordinator.cancel() }

        // Control + mouseDown, ~8pt jitter (< 12pt), mouseUp -> enters multi-select instead of area drag
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDown, quartz: CGPoint(x: 200, y: 200), eventNumber: 700, modifiers: [.control]),
            mouseLocationOverrideQuartz: CGPoint(x: 200, y: 200)
        )
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseDragged, quartz: CGPoint(x: 206, y: 205), eventNumber: 701, modifiers: [.control]),
            mouseLocationOverrideQuartz: CGPoint(x: 206, y: 205)
        )
        XCTAssertFalse(coordinator.isDragging)
        coordinator.processOverlayEvent(
            try mouseEvent(.leftMouseUp, quartz: CGPoint(x: 206, y: 205), eventNumber: 702, modifiers: [.control]),
            mouseLocationOverrideQuartz: CGPoint(x: 206, y: 205)
        )
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertEqual(coordinator.selectedWindows.map(\.windowID), [701])
    }
}
