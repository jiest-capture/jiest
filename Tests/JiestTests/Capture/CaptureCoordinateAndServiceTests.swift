import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class CaptureCoordinateAndServiceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "com.jiest.tests.capture.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
    }

    func testAppKitAndQuartzCoordinateRoundTripsAcrossMultiMonitorArrangements() {
        let primaryHeight: CGFloat = 900

        // Primary display: AppKit (0, 0, 1440, 900) <-> Quartz (0, 0, 1440, 900)
        let primaryAppKit = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let primaryQuartz = CaptureCoordinateConverter.appKitToQuartz(rect: primaryAppKit, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(primaryQuartz, CGRect(x: 0, y: 0, width: 1440, height: 900))
        XCTAssertEqual(CaptureCoordinateConverter.quartzToAppKit(rect: primaryQuartz, primaryDisplayHeight: primaryHeight), primaryAppKit)

        // Secondary display stacked ABOVE primary: AppKit (0, 900, 1920, 1080) <-> Quartz (0, -1080, 1920, 1080)
        let aboveAppKit = CGRect(x: 0, y: 900, width: 1920, height: 1080)
        let aboveQuartz = CaptureCoordinateConverter.appKitToQuartz(rect: aboveAppKit, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(aboveQuartz, CGRect(x: 0, y: -1080, width: 1920, height: 1080))
        XCTAssertEqual(CaptureCoordinateConverter.quartzToAppKit(rect: aboveQuartz, primaryDisplayHeight: primaryHeight), aboveAppKit)

        // Secondary display to the RIGHT with top edges aligned: AppKit (1440, -180, 1920, 1080) <-> Quartz (1440, 0, 1920, 1080)
        let rightAppKit = CGRect(x: 1440, y: -180, width: 1920, height: 1080)
        let rightQuartz = CaptureCoordinateConverter.appKitToQuartz(rect: rightAppKit, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(rightQuartz, CGRect(x: 1440, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(CaptureCoordinateConverter.quartzToAppKit(rect: rightQuartz, primaryDisplayHeight: primaryHeight), rightAppKit)

        // Point conversion: AppKit bottom-left (100, 200) -> Quartz top-left (100, 700)
        let ptQuartz = CaptureCoordinateConverter.appKitToQuartz(point: CGPoint(x: 100, y: 200), primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(ptQuartz, CGPoint(x: 100, y: 700))
        XCTAssertEqual(CaptureCoordinateConverter.quartzToAppKit(point: ptQuartz, primaryDisplayHeight: primaryHeight), CGPoint(x: 100, y: 200))
    }

    func testRetinaScaleConversionAndMultiDisplaySpanningComposite() throws {
        // Left Retina 2x display (0,0,100,80) -> 200x160 pixels (red)
        let retinaDisplay = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 100, height: 80),
            backingScaleFactor: 2.0,
            isMain: true
        )
        let retinaImage = CaptureTestFixtures.makeSolidImage(width: 200, height: 160, color: .annotationRed)

        // Right 1x external display (100,0,100,80) -> 100x80 pixels (blue)
        let externalDisplay = DisplayInfo(
            displayID: 2,
            frame: CGRect(x: 100, y: 0, width: 100, height: 80),
            backingScaleFactor: 1.0,
            isMain: false
        )
        let externalImage = CaptureTestFixtures.makeSolidImage(width: 100, height: 80, color: .annotationBlue)

        // Single-display pixel rect mapping on 2x Retina display
        let pixelRect = try XCTUnwrap(
            CaptureCoordinateConverter.quartzRectToPixelRect(
                CGRect(x: 10, y: 15, width: 40, height: 25),
                inDisplayFrame: retinaDisplay.frame,
                imagePixelSize: CGSize(width: 200, height: 160)
            )
        )
        XCTAssertEqual(pixelRect, CGRect(x: 20, y: 30, width: 80, height: 50))

        // Spanning selection across seam [80 ..< 120] x [20 ..< 50] (40x30 pts -> 80x60 px at max scale 2.0)
        let spanningRect = CGRect(x: 80, y: 20, width: 40, height: 30)
        let composited = try XCTUnwrap(
            CaptureCoordinateConverter.cropAndComposite(
                quartzRect: spanningRect,
                from: [(retinaDisplay, retinaImage), (externalDisplay, externalImage)]
            )
        )

        XCTAssertEqual(composited.scaleFactor, 2.0)
        XCTAssertEqual(composited.image.width, 80)
        XCTAssertEqual(composited.image.height, 60)

        let buf = try XCTUnwrap(CapturePixelBuffer(cgImage: composited.image))
        // Left half comes from red Retina display
        let leftPx = buf.color(atX: 15, y: 30)
        XCTAssertEqual(leftPx.r8, BSColor.annotationRed.r8)
        XCTAssertEqual(leftPx.g8, BSColor.annotationRed.g8)
        XCTAssertEqual(leftPx.b8, BSColor.annotationRed.b8)
        // Right half comes from blue 1x external display
        let rightPx = buf.color(atX: 65, y: 30)
        XCTAssertEqual(rightPx.r8, BSColor.annotationBlue.r8)
        XCTAssertEqual(rightPx.g8, BSColor.annotationBlue.g8)
        XCTAssertEqual(rightPx.b8, BSColor.annotationBlue.b8)
    }

    func testFullscreenCaptureDefaultsToCursorDisplayAndHonorsIncludeCursor() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let backend = MockScreenCaptureBackend()
        let primary = DisplayInfo(displayID: 10, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScaleFactor: 2.0, isMain: true)
        let secondary = DisplayInfo(displayID: 20, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), backingScaleFactor: 1.0, isMain: false)
        backend.displays = [primary, secondary]
        backend.displayImages = [
            10: CaptureTestFixtures.makeSolidImage(width: 288, height: 180, color: .annotationRed),
            20: CaptureTestFixtures.makeSolidImage(width: 192, height: 108, color: .annotationGreen)
        ]
        // Cursor is on secondary display
        backend.mouseLocationQuartz = CGPoint(x: 1600, y: 400)

        let service = ScreenCaptureService(
            preferencesStore: store,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false
        )

        let res = try await service.captureFullscreen(displayID: nil, options: CaptureOptions(includeCursor: true))
        XCTAssertEqual(res.metadata.displayID, 20)
        XCTAssertEqual(res.metadata.mode, .fullscreen)
        XCTAssertEqual(res.scaleFactor, 1.0)
        XCTAssertEqual(backend.recordedDisplayCaptures.last?.displayID, 20)
        XCTAssertEqual(backend.recordedDisplayCaptures.last?.includeCursor, true)

        // Explicit displayID overrides mouse location
        let explicit = try await service.captureFullscreen(displayID: 10, options: CaptureOptions(includeCursor: false))
        XCTAssertEqual(explicit.metadata.displayID, 10)
        XCTAssertEqual(backend.recordedDisplayCaptures.last?.displayID, 10)
        XCTAssertEqual(backend.recordedDisplayCaptures.last?.includeCursor, false)
    }

    func testLastCapturedRectPersistenceAndRepeatLastArea() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let backend = MockScreenCaptureBackend()
        let display = DisplayInfo(displayID: 1, frame: CGRect(x: 0, y: 0, width: 200, height: 150), backingScaleFactor: 2.0, isMain: true)
        backend.displays = [display]
        backend.displayImages[1] = CaptureTestFixtures.makeSolidImage(width: 400, height: 300, color: .annotationBlue)

        let service1 = ScreenCaptureService(
            preferencesStore: store,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false
        )
        XCTAssertNil(service1.lastCapturedRect)

        // When no prior rect exists, repeatLastArea falls back to interactive area capture (cancelled in headless mode)
        do {
            _ = try await service1.repeatLastArea(options: CaptureOptions())
            XCTFail("Expected fallback interactive capture to cancel in headless mode")
        } catch let error as JiestError {
            XCTAssertEqual(error, .captureCancelled)
        }

        // Direct area capture records and persists `lastCapturedRect`
        let targetRect = CGRect(x: 20, y: 30, width: 80, height: 50)
        let areaRes = try await service1.captureArea(rect: targetRect, options: CaptureOptions())
        XCTAssertEqual(areaRes.image.width, 160)
        XCTAssertEqual(areaRes.image.height, 100)
        XCTAssertEqual(service1.lastCapturedRect, targetRect)

        // Fresh instance restores persisted `lastCapturedRect` from UserDefaults and repeats cleanly
        let service2 = ScreenCaptureService(
            preferencesStore: store,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false
        )
        XCTAssertEqual(service2.lastCapturedRect, targetRect)

        let repeatRes = try await service2.repeatLastArea(options: CaptureOptions())
        XCTAssertEqual(repeatRes.metadata.mode, .repeatArea)
        XCTAssertEqual(repeatRes.metadata.captureRect, targetRect)
        XCTAssertEqual(repeatRes.image.width, 160)
        XCTAssertEqual(repeatRes.image.height, 100)
    }

    func testActiveAndAnyWindowCaptureHonorsFrontmostAppAndBackgroundStyle() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let backend = MockScreenCaptureBackend()
        let display = DisplayInfo(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScaleFactor: 2.0, isMain: true)
        backend.displays = [display]
        backend.frontmostPID = 9001

        let bgWin = WindowInfo(windowID: 101, title: "Background", ownerName: "Notes", ownerPID: 8000, bundleIdentifier: "com.apple.Notes", frame: CGRect(x: 40, y: 40, width: 200, height: 140), layer: 0)
        let floatingWin = WindowInfo(windowID: 102, title: "Palette", ownerName: "Xcode", ownerPID: 9001, bundleIdentifier: "com.apple.dt.Xcode", frame: CGRect(x: 80, y: 80, width: 120, height: 80), layer: 3)
        let frontWin = WindowInfo(windowID: 103, title: "Jiest.xcodeproj", ownerName: "Xcode", ownerPID: 9001, bundleIdentifier: "com.apple.dt.Xcode", frame: CGRect(x: 100, y: 100, width: 200, height: 140), layer: 0)

        backend.windows = [floatingWin, bgWin, frontWin]
        let rawWinImg = CaptureTestFixtures.makeWindowWithShadowImage(bodyWidth: 200, bodyHeight: 140, shadowMargin: 20)
        backend.windowImages = [101: rawWinImg, 102: rawWinImg, 103: rawWinImg]

        let service = ScreenCaptureService(
            preferencesStore: store,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false
        )

        let activeRes = try await service.captureActiveWindow(
            options: CaptureOptions(windowBackgroundStyle: .solidColor(hex: "#C4C6C8"))
        )
        XCTAssertEqual(backend.recordedWindowCaptures.last?.windowID, 103)
        XCTAssertEqual(backend.recordedWindowCaptures.last?.style, .solidColor(hex: "#C4C6C8"))
        XCTAssertEqual(activeRes.metadata.mode, .activeWindow)
        XCTAssertEqual(activeRes.metadata.sourceAppName, "Xcode")
        XCTAssertEqual(activeRes.metadata.sourceWindowTitle, "Jiest.xcodeproj")
        XCTAssertEqual(activeRes.metadata.sourceBundleID, "com.apple.dt.Xcode")

        let anyRes = try await service.captureAnyWindow(
            windowID: 101,
            options: CaptureOptions(windowBackgroundStyle: .trimShadow)
        )
        XCTAssertEqual(anyRes.metadata.mode, .anyWindow)
        XCTAssertEqual(anyRes.metadata.sourceAppName, "Notes")
        XCTAssertEqual(anyRes.image.width, 200)
        XCTAssertEqual(anyRes.image.height, 140)
    }

    func testDelayedCaptureEmitsCountdownTicksAndSupportsCancellation() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let backend = MockScreenCaptureBackend()
        let display = DisplayInfo(displayID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 80), backingScaleFactor: 2.0, isMain: true)
        backend.displays = [display]
        backend.displayImages[1] = CaptureTestFixtures.makeSolidImage(width: 200, height: 160, color: .annotationPurple)

        let service = ScreenCaptureService(
            preferencesStore: store,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false,
            delayedTickDuration: .milliseconds(15)
        )

        let recorder = LockedTickRecorder()
        let result = try await service.captureDelayed(
            seconds: 3,
            target: .fullscreen,
            options: CaptureOptions()
        ) { tick in
            recorder.append(tick)
        }

        XCTAssertEqual(recorder.snapshot(), [3, 2, 1, 0])
        XCTAssertEqual(result.metadata.mode, .delayed(seconds: 3, target: .fullscreen))

        // Verify cancellation mid-countdown throws `.captureCancelled`
        let slowService = ScreenCaptureService(
            preferencesStore: store,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false,
            delayedTickDuration: .milliseconds(200)
        )
        let task = Task {
            try await slowService.captureDelayed(seconds: 5, target: .fullscreen, options: CaptureOptions(), onTick: nil)
        }
        try? await Task.sleep(for: .milliseconds(30))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected captureCancelled when delayed task is cancelled")
        } catch let error as JiestError {
            XCTAssertEqual(error, .captureCancelled)
        }
    }

    func testAreaCaptureOverlaySuppressesInitialHotkeyCommandStutterAndRepeatedKeyANudging() throws {
        let display = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 500, height: 400),
            backingScaleFactor: 2.0,
            isMain: true
        )
        let frozenImage = CaptureTestFixtures.makeSolidImage(width: 200, height: 160, color: .annotationBlue)

        let coordinator = AreaCaptureOverlayCoordinator(
            mode: .advanced,
            displays: [display],
            frozenSnapshots: [(display, frozenImage)],
            availableWindows: [],
            primaryDisplayHeight: 400,
            initialMouseQuartz: CGPoint(x: 100, y: 100),
            unit: .pixels,
            colorFormat: .hex,
            allowWindowSwitch: true,
            initialModifierFlags: [.control, .command]
        )
        defer { coordinator.cancel() }

        // 1. Initial `Control + Command + A` launch latches `requiresCommandReleaseBeforeSlowMode`
        //    so `isSlowCursorActive` stays false.
        XCTAssertTrue(coordinator.requiresCommandReleaseBeforeSlowMode)
        XCTAssertFalse(coordinator.isSlowCursorActive)

        // 2. Key-repeat or residual `Control + Command + A` keyDown MUST NOT trigger `A` (-1px) cursor nudging.
        let repeatedHotkeyA = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.control, .command],
                timestamp: 1.0,
                windowNumber: 0,
                context: nil,
                characters: "a",
                charactersIgnoringModifiers: "a",
                isARepeat: true,
                keyCode: UInt16(kVK_ANSI_A)
            )
        )
        XCTAssertTrue(coordinator.processOverlayKeyDown(repeatedHotkeyA))
        XCTAssertEqual(coordinator.cursorQuartz, CGPoint(x: 100, y: 100))

        // 3. Releasing `Control` slightly before `Command` (so `.command` is still held) MUST NOT
        //    activate `0.25x` slow-cursor mode, and moving the mouse tracks 1:1 with zero lag.
        let controlReleasedFlags = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .flagsChanged,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 1.02,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: UInt16(kVK_Control)
            )
        )
        coordinator.processOverlayEvent(controlReleasedFlags, mouseLocationOverrideQuartz: CGPoint(x: 100, y: 100))
        XCTAssertFalse(coordinator.isSlowCursorActive)

        let moveWhileReleasing = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .mouseMoved,
                location: CGPoint(x: 180, y: 260),
                modifierFlags: [.command],
                timestamp: 1.04,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 0,
                pressure: 0
            )
        )
        coordinator.processOverlayEvent(moveWhileReleasing, mouseLocationOverrideQuartz: CGPoint(x: 180, y: 140))
        XCTAssertEqual(coordinator.cursorQuartz, CGPoint(x: 180, y: 140))
        XCTAssertFalse(coordinator.isSlowCursorActive)

        // 4. Releasing `Command` clears the latch without any cursor jump.
        let commandReleasedFlags = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .flagsChanged,
                location: .zero,
                modifierFlags: [],
                timestamp: 1.06,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: UInt16(kVK_Command)
            )
        )
        coordinator.processOverlayEvent(commandReleasedFlags, mouseLocationOverrideQuartz: CGPoint(x: 180, y: 140))
        XCTAssertFalse(coordinator.requiresCommandReleaseBeforeSlowMode)
        XCTAssertFalse(coordinator.isSlowCursorActive)
        XCTAssertEqual(coordinator.cursorQuartz, CGPoint(x: 180, y: 140))

        // 5. Intentional subsequent `Command` press DOES engage `0.25x` slow-cursor precision mode,
        //    and releasing `Command` afterwards preserves the precision-aligned coordinate without snapping.
        let intentionalCommandDown = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .flagsChanged,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 1.10,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: UInt16(kVK_Command)
            )
        )
        coordinator.processOverlayEvent(intentionalCommandDown, mouseLocationOverrideQuartz: CGPoint(x: 180, y: 140))
        XCTAssertTrue(coordinator.isSlowCursorActive)

        let slowMove = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .mouseMoved,
                location: CGPoint(x: 260, y: 220),
                modifierFlags: [.command],
                timestamp: 1.12,
                windowNumber: 0,
                context: nil,
                eventNumber: 2,
                clickCount: 0,
                pressure: 0
            )
        )
        // Raw delta (+80, +40) * 0.25 -> (+20, +10) -> (200, 150)
        coordinator.processOverlayEvent(slowMove, mouseLocationOverrideQuartz: CGPoint(x: 260, y: 180))
        XCTAssertEqual(coordinator.cursorQuartz, CGPoint(x: 200, y: 150))

        coordinator.processOverlayEvent(commandReleasedFlags, mouseLocationOverrideQuartz: CGPoint(x: 260, y: 180))
        XCTAssertFalse(coordinator.isSlowCursorActive)
        XCTAssertEqual(coordinator.cursorQuartz, CGPoint(x: 200, y: 150))

        // 6. Plain `A` (no Cmd/Ctrl/Opt) still nudges -1px (-0.5pt at 2.0x Retina scale).
        let plainNudgeA = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 1.20,
                windowNumber: 0,
                context: nil,
                characters: "a",
                charactersIgnoringModifiers: "a",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_A)
            )
        )
        XCTAssertTrue(coordinator.processOverlayKeyDown(plainNudgeA))
        XCTAssertEqual(coordinator.cursorQuartz, CGPoint(x: 199.5, y: 150))
    }

    func testAreaCaptureOverlayViewConfiguresActiveAlwaysMouseMovedTrackingAndGPUFrozenBackground() throws {
        let display = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 300, height: 200),
            backingScaleFactor: 2.0,
            isMain: true
        )
        let frozenImage = CaptureTestFixtures.makeSolidImage(width: 60, height: 40, color: .annotationGreen)

        let coordinator = AreaCaptureOverlayCoordinator(
            mode: .advanced,
            displays: [display],
            frozenSnapshots: [(display, frozenImage)],
            availableWindows: [],
            primaryDisplayHeight: 200,
            initialMouseQuartz: CGPoint(x: 50, y: 50),
            unit: .pixels,
            colorFormat: .hex,
            initialModifierFlags: []
        )
        defer { coordinator.cancel() }

        let window = try XCTUnwrap(coordinator.overlayWindows.first)
        let container = try XCTUnwrap(window.contentView)
        XCTAssertEqual(container.subviews.count, 2)

        let bgView = try XCTUnwrap(container.subviews.first as? AreaFrozenBackgroundView)
        XCTAssertFalse(bgView.isFlipped)
        XCTAssertNotNil(bgView.layer?.contents)

        let hudView = try XCTUnwrap(container.subviews.last as? AreaCaptureOverlayView)
        hudView.updateTrackingAreas()
        let hasActiveAlwaysMouseMoved = hudView.trackingAreas.contains { area in
            area.options.contains(.mouseMoved) && area.options.contains(.activeAlways)
        }
        XCTAssertTrue(hasActiveAlwaysMouseMoved)
    }
}

private final class LockedTickRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: [Int] = []

    func append(_ value: Int) {
        lock.lock()
        ticks.append(value)
        lock.unlock()
    }

    func snapshot() -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return ticks
    }
}
