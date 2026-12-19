import AppKit
import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class MultiWindowPickerAndServiceTests: XCTestCase {

    // MARK: - WindowPickerOverlayCoordinator Tests

    func testPlainClickFinishesImmediatelyInSingleSelectMode() async throws {
        let display = makeDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scaleFactor: 2.0)
        let winA = makeWindow(id: 101, appName: "Safari", frame: CGRect(x: 100, y: 100, width: 120, height: 80))
        let winB = makeWindow(id: 102, appName: "Terminal", frame: CGRect(x: 320, y: 100, width: 100, height: 80))

        let coordinator = WindowPickerOverlayCoordinator(
            displays: [display],
            windows: [winA, winB],
            primaryDisplayHeight: 900,
            initialMouseQuartz: CGPoint(x: 160, y: 140),
            selfPID: 99999,
            allowMultiSelect: true
        )

        let overlay = try XCTUnwrap(coordinator.overlayWindows.first)
        let click = Task { @MainActor in
            defer { coordinator.cancel() }
            XCTAssertFalse(overlay.isVisible)
            coordinator.updateHover(at: CGPoint(x: 160, y: 140), promoteDisplayFocus: true)
            XCTAssertFalse(overlay.isVisible)
            XCTAssertFalse(overlay.isKeyWindow)
            XCTAssertTrue(coordinator.handleLeftClick(at: CGPoint(x: 160, y: 140), modifiers: []))
        }
        let selected = await coordinator.runMultiSelect()
        await click.value
        XCTAssertEqual(selected, [winA])
        XCTAssertTrue(coordinator.overlayWindows.isEmpty)
        XCTAssertFalse(coordinator.isMultiSelectMode)
    }

    func testControlClickEntersMultiSelectAndStacksWindows() {
        let display = makeDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scaleFactor: 2.0)
        let winA = makeWindow(id: 101, appName: "Safari", frame: CGRect(x: 100, y: 100, width: 120, height: 80))
        let winB = makeWindow(id: 102, appName: "Terminal", frame: CGRect(x: 320, y: 100, width: 100, height: 80))

        let coordinator = WindowPickerOverlayCoordinator(
            displays: [display],
            windows: [winA, winB],
            primaryDisplayHeight: 900,
            initialMouseQuartz: CGPoint(x: 160, y: 140),
            selfPID: 99999,
            allowMultiSelect: true
        )

        defer { coordinator.cancel() }
        coordinator.updateHover(at: CGPoint(x: 160, y: 140), promoteDisplayFocus: true)
        let firstFinished = coordinator.handleLeftClick(at: CGPoint(x: 160, y: 140), modifiers: [.control])

        XCTAssertFalse(firstFinished)
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertEqual(coordinator.selectedWindows, [winA])
        XCTAssertEqual(coordinator.selectedWindowIDs, [winA.windowID])
        XCTAssertEqual(coordinator.selectedCount, 1)
        XCTAssertTrue(coordinator.isWindowSelected(winA.windowID))
        XCTAssertEqual(coordinator.selectionOrderNumber(for: winA.windowID), 1)

        coordinator.updateHover(at: CGPoint(x: 370, y: 140), promoteDisplayFocus: true)
        let secondFinished = coordinator.handleLeftClick(at: CGPoint(x: 370, y: 140), modifiers: [])

        XCTAssertFalse(secondFinished)
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertEqual(coordinator.selectedWindows, [winA, winB])
        XCTAssertEqual(coordinator.selectedWindowIDs, [winA.windowID, winB.windowID])
        XCTAssertEqual(coordinator.selectedCount, 2)
        XCTAssertEqual(coordinator.selectionOrderNumber(for: winA.windowID), 1)
        XCTAssertEqual(coordinator.selectionOrderNumber(for: winB.windowID), 2)
        XCTAssertEqual(coordinator.combinedSelectionFrame, winA.frame.union(winB.frame))
    }

    func testCommandClickEntersMultiSelectAndTogglesWindow() {
        let display = makeDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scaleFactor: 2.0)
        let winA = makeWindow(id: 101, appName: "Safari", frame: CGRect(x: 100, y: 100, width: 120, height: 80))
        let winB = makeWindow(id: 102, appName: "Terminal", frame: CGRect(x: 320, y: 100, width: 100, height: 80))

        let coordinator = WindowPickerOverlayCoordinator(
            displays: [display],
            windows: [winA, winB],
            primaryDisplayHeight: 900,
            initialMouseQuartz: CGPoint(x: 160, y: 140),
            selfPID: 99999,
            allowMultiSelect: true
        )

        defer { coordinator.cancel() }
        coordinator.updateHover(at: CGPoint(x: 160, y: 140), promoteDisplayFocus: true)
        let enterFinished = coordinator.handleLeftClick(at: CGPoint(x: 160, y: 140), modifiers: [.command])

        XCTAssertFalse(enterFinished)
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertEqual(coordinator.selectedWindows, [winA])

        let toggleFinished = coordinator.handleLeftClick(at: CGPoint(x: 160, y: 140), modifiers: [.command])

        XCTAssertFalse(toggleFinished)
        XCTAssertFalse(coordinator.isMultiSelectMode)
        XCTAssertTrue(coordinator.selectedWindows.isEmpty)
        XCTAssertEqual(coordinator.selectedCount, 0)
        XCTAssertFalse(coordinator.isWindowSelected(winA.windowID))
        XCTAssertNil(coordinator.selectionOrderNumber(for: winA.windowID))
        XCTAssertNil(coordinator.combinedSelectionFrame)
    }

    func testRemoveLastSelectedWindowAndHUDConfirmButton() {
        let display = makeDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scaleFactor: 2.0)
        let winA = makeWindow(id: 101, appName: "Safari", frame: CGRect(x: 100, y: 100, width: 120, height: 80))
        let winB = makeWindow(id: 102, appName: "Terminal", frame: CGRect(x: 320, y: 100, width: 100, height: 80))

        let coordinator = WindowPickerOverlayCoordinator(
            displays: [display],
            windows: [winA, winB],
            primaryDisplayHeight: 900,
            initialMouseQuartz: CGPoint(x: 160, y: 140),
            selfPID: 99999,
            allowMultiSelect: true
        )

        coordinator.updateHover(at: CGPoint(x: 160, y: 140), promoteDisplayFocus: true)
        XCTAssertFalse(coordinator.handleLeftClick(at: CGPoint(x: 160, y: 140), modifiers: [.control]))

        coordinator.updateHover(at: CGPoint(x: 370, y: 140), promoteDisplayFocus: true)
        XCTAssertFalse(coordinator.handleLeftClick(at: CGPoint(x: 370, y: 140), modifiers: [.control]))
        XCTAssertEqual(coordinator.selectedWindows, [winA, winB])

        coordinator.removeLastSelectedWindow()
        XCTAssertEqual(coordinator.selectedWindows, [winA])
        XCTAssertEqual(coordinator.selectedCount, 1)
        XCTAssertTrue(coordinator.isMultiSelectMode)
        XCTAssertFalse(coordinator.isWindowSelected(winB.windowID))

        coordinator.updateHover(at: CGPoint(x: 370, y: 140), promoteDisplayFocus: true)
        XCTAssertFalse(coordinator.handleLeftClick(at: CGPoint(x: 370, y: 140), modifiers: []))
        XCTAssertEqual(coordinator.selectedWindows, [winA, winB])

        let confirmRect = CGRect(x: 400, y: 820, width: 140, height: 32)
        coordinator.updateHUDButtonRects(confirmQuartz: confirmRect, cancelQuartz: nil, forDisplayID: 1)

        let confirmClickPoint = CGPoint(x: confirmRect.midX, y: confirmRect.midY)
        let confirmed = coordinator.handleLeftClick(at: confirmClickPoint, modifiers: [])

        XCTAssertTrue(confirmed)
        XCTAssertEqual(coordinator.selectedWindows, [winA, winB])
    }

    func testAllowMultiSelectFalseIgnoresControlClick() {
        let display = makeDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scaleFactor: 2.0)
        let winA = makeWindow(id: 101, appName: "Safari", frame: CGRect(x: 100, y: 100, width: 120, height: 80))
        let winB = makeWindow(id: 102, appName: "Terminal", frame: CGRect(x: 320, y: 100, width: 100, height: 80))

        let coordinator = WindowPickerOverlayCoordinator(
            displays: [display],
            windows: [winA, winB],
            primaryDisplayHeight: 900,
            initialMouseQuartz: CGPoint(x: 160, y: 140),
            selfPID: 99999,
            allowMultiSelect: false
        )

        coordinator.updateHover(at: CGPoint(x: 160, y: 140), promoteDisplayFocus: true)
        let finished = coordinator.handleLeftClick(at: CGPoint(x: 160, y: 140), modifiers: [.control])

        XCTAssertTrue(finished)
        XCTAssertFalse(coordinator.isMultiSelectMode)
    }

    // MARK: - ScreenCaptureService Multi-Window Tests

    func testCaptureWindowsServiceStitchesWithOriginalGapAndMetadata() async throws {
        let suiteName = "MultiWindowPickerAndServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let display = makeDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scaleFactor: 2.0)
        let winA = makeWindow(id: 101, appName: "Safari", frame: CGRect(x: 100, y: 100, width: 120, height: 80))
        let winB = makeWindow(id: 102, appName: "Terminal", frame: CGRect(x: 320, y: 100, width: 100, height: 80))

        let red = BSColor(r8: 255, g8: 0, b8: 0, a8: 255)
        let blue = BSColor(r8: 0, g8: 0, b8: 255, a8: 255)
        let redImage = CaptureTestFixtures.makeSolidImage(width: 240, height: 160, color: red)
        let blueImage = CaptureTestFixtures.makeSolidImage(width: 200, height: 160, color: blue)

        let backend = MockScreenCaptureBackend()
        backend.displays = [display]
        backend.windows = [winA, winB]
        backend.windowImages[101] = redImage
        backend.windowImages[102] = blueImage

        let preferencesStore = PreferencesStore(userDefaults: defaults)
        let service = ScreenCaptureService(
            preferencesStore: preferencesStore,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false,
            delayedTickDuration: .zero
        )

        let result = try await service.captureWindows(
            windowIDs: [101, 102],
            options: CaptureOptions(windowBackgroundStyle: .transparent)
        )

        // Union rect is (100, 100, 320, 80) at 2x scale -> 640x160 pixels.
        XCTAssertEqual(result.image.width, 640)
        XCTAssertEqual(result.image.height, 160)

        let buffer = try XCTUnwrap(CapturePixelBuffer(cgImage: result.image))

        // Window A occupies pixel x: [0, 240), gap occupies x: [240, 440), Window B occupies x: [440, 640).
        let pixelA = buffer.color(atX: 120, y: 80)
        XCTAssertGreaterThanOrEqual(pixelA.r8, 240)
        XCTAssertLessThanOrEqual(pixelA.g8, 15)
        XCTAssertLessThanOrEqual(pixelA.b8, 15)
        XCTAssertGreaterThanOrEqual(pixelA.a8, 240)

        let gapPixel = buffer.color(atX: 340, y: 80)
        XCTAssertEqual(gapPixel.a8, 0)

        let pixelB = buffer.color(atX: 540, y: 80)
        XCTAssertLessThanOrEqual(pixelB.r8, 15)
        XCTAssertLessThanOrEqual(pixelB.g8, 15)
        XCTAssertGreaterThanOrEqual(pixelB.b8, 240)
        XCTAssertGreaterThanOrEqual(pixelB.a8, 240)

        XCTAssertEqual(result.metadata.mode, .anyWindow)
        XCTAssertEqual(result.metadata.captureRect, CGRect(x: 100, y: 100, width: 320, height: 80))
        XCTAssertEqual(result.metadata.sourceAppName, "Safari + Terminal")
        XCTAssertEqual(backend.recordedRawWindowCaptures.map(\.windowID), [101, 102])
    }

    func testCaptureWindowsServiceWithSingleWindowUsesSingleWindowPath() async throws {
        let suiteName = "MultiWindowPickerAndServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let display = makeDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scaleFactor: 2.0)
        let winA = makeWindow(id: 101, appName: "Safari", frame: CGRect(x: 100, y: 100, width: 120, height: 80))
        let redImage = CaptureTestFixtures.makeSolidImage(width: 240, height: 160, color: BSColor(r8: 255, g8: 0, b8: 0, a8: 255))

        let backend = MockScreenCaptureBackend()
        backend.displays = [display]
        backend.windows = [winA]
        backend.windowImages[101] = redImage

        let preferencesStore = PreferencesStore(userDefaults: defaults)
        let service = ScreenCaptureService(
            preferencesStore: preferencesStore,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false,
            delayedTickDuration: .zero
        )

        let result = try await service.captureWindows(
            windowIDs: [101],
            options: CaptureOptions(windowBackgroundStyle: .transparent)
        )

        XCTAssertEqual(result.metadata.sourceAppName, "Safari")
        XCTAssertTrue(backend.recordedWindowCaptures.contains(where: { $0.windowID == 101 }))
        XCTAssertTrue(backend.recordedRawWindowCaptures.isEmpty)
    }

    // MARK: - Helpers

    private func makeDisplay(
        id: CGDirectDisplayID,
        frame: CGRect,
        scaleFactor: CGFloat
    ) -> DisplayInfo {
        DisplayInfo(
            displayID: id,
            frame: frame,
            backingScaleFactor: scaleFactor,
            isMain: id == 1
        )
    }

    private func makeWindow(
        id: CGWindowID,
        appName: String,
        frame: CGRect
    ) -> WindowInfo {
        WindowInfo(
            windowID: id,
            title: "\(appName) Window",
            ownerName: appName,
            ownerPID: pid_t(id),
            frame: frame,
            layer: 0,
            isOnScreen: true
        )
    }
}
