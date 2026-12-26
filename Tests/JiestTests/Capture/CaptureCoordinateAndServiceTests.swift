import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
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

    func testAdvancedAreaUsesFreshSnapshotsWithoutAnotherDisplayQuery() async throws {
        let backend = MockScreenCaptureBackend()
        let main = DisplayInfo(displayID: 1, frame: CGRect(x: 0, y: 0, width: 200, height: 150), backingScaleFactor: 2, isMain: true)
        let left = DisplayInfo(displayID: 2, frame: CGRect(x: -200, y: 0, width: 200, height: 150), backingScaleFactor: 1, isMain: false)
        backend.displays = [main, left]
        backend.displayImages[1] = CaptureTestFixtures.makeSolidImage(width: 400, height: 300, color: .annotationRed)
        backend.displayImages[2] = CaptureTestFixtures.makeSolidImage(width: 200, height: 150, color: .annotationBlue)
        let service = ScreenCaptureService(preferencesStore: PreferencesStore(userDefaults: defaults), backend: backend, userDefaults: defaults)

        let first = try await service.prepareAreaOverlay(options: CaptureOptions())
        XCTAssertEqual(first.overlay.allDisplays, [main, left])
        XCTAssertEqual(first.frozenSnapshots.map(\.display), [main, left])
        XCTAssertEqual(backend.windowQueryCount, 1)

        backend.displays = [main]
        let nextImage = CaptureTestFixtures.makeSolidImage(width: 400, height: 300, color: .annotationGreen)
        backend.displayImages[1] = nextImage
        let next = try await service.prepareAreaOverlay(options: CaptureOptions(inlineWindowCapturePolicy: .disabled))
        XCTAssertEqual(next.overlay.allDisplays, [main])
        XCTAssertTrue(next.frozenSnapshots.first?.image === nextImage)
        XCTAssertEqual(backend.windowQueryCount, 1)
        XCTAssertEqual(backend.allDisplaysCaptureCount, 2)
        XCTAssertEqual(backend.displayQueryCount, 0)
    }

    func testLegacyAreaEnumeratesDisplaysWithoutFreezing() async throws {
        let backend = MockScreenCaptureBackend()
        backend.displays = [DisplayInfo(displayID: 1, frame: CGRect(x: 0, y: 0, width: 200, height: 150), backingScaleFactor: 2, isMain: true)]
        let service = ScreenCaptureService(preferencesStore: PreferencesStore(userDefaults: defaults), backend: backend, userDefaults: defaults)

        let prepared = try await service.prepareAreaOverlay(options: CaptureOptions(areaCaptureMode: .legacy))
        XCTAssertEqual(prepared.overlay.allDisplays, backend.displays)
        XCTAssertTrue(prepared.frozenSnapshots.isEmpty)
        XCTAssertEqual(backend.displayQueryCount, 1)
        XCTAssertEqual(backend.windowQueryCount, 1)
        XCTAssertEqual(backend.allDisplaysCaptureCount, 0)
    }

    func testAreaPermissionDenialSkipsScreenAndWindowAccess() async throws {
        let backend = MockScreenCaptureBackend()
        backend.permissions.screenRecordingGranted = false
        let service = ScreenCaptureService(preferencesStore: PreferencesStore(userDefaults: defaults), backend: backend, userDefaults: defaults)

        do {
            _ = try await service.captureArea(rect: nil, options: CaptureOptions())
            XCTFail("Expected screen recording permission denial")
        } catch let error as JiestError {
            XCTAssertEqual(error, .screenRecordingPermissionDenied)
        }
        XCTAssertEqual(backend.displayQueryCount, 0)
        XCTAssertEqual(backend.windowQueryCount, 0)
        XCTAssertEqual(backend.allDisplaysCaptureCount, 0)
    }

    func testLastCapturedRectPersistenceAndRepeatLastArea() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let backend = MockScreenCaptureBackend()
        let display = DisplayInfo(displayID: 1, frame: CGRect(x: 0, y: 0, width: 200, height: 150), backingScaleFactor: 2.0, isMain: true)
        backend.displays = [display]
        backend.displayImages[1] = CaptureTestFixtures.makeSolidImage(width: 400, height: 300, color: .annotationBlue)

        let capturedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let service1 = ScreenCaptureService(
            preferencesStore: store,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false,
            now: { capturedAt }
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

        XCTAssertEqual(areaRes.metadata.capturedAt, capturedAt)
        for policy in [InlineWindowCapturePolicy.disabled, .contentOnly] {
            _ = try await service1.captureArea(
                rect: CGRect(x: 2, y: 2, width: 25, height: 25),
                options: CaptureOptions(inlineWindowCapturePolicy: policy)
            )
            XCTAssertEqual(service1.lastCapturedRect, targetRect)
        }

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

    func testRecordingRegionMapsQuartzSelectionOntoAppKitRedBoxAndTopLeftSourceRect() {
        let primaryHeight: CGFloat = 900
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // 40pt below the top edge of the primary display.
        let quartzSelection = CGRect(x: 100, y: 40, width: 400, height: 200)
        let appKit = RecordingRegionGeometry.appKitRecordingRegion(
            fromQuartzCaptureRect: quartzSelection,
            primaryDisplayHeight: primaryHeight
        )
        XCTAssertEqual(appKit, CGRect(x: 100, y: 660, width: 400, height: 200))
        XCTAssertEqual(
            RecordingRegionGeometry.displayLocalSourceRect(appKitRegion: appKit, displayFrame: primary),
            CGRect(x: 100, y: 40, width: 400, height: 200)
        )

        let upperDisplay = CGRect(x: 0, y: 900, width: 1920, height: 1080)
        let upperQuartz = CGRect(x: 80, y: -1000, width: 300, height: 120)
        let upperAppKit = RecordingRegionGeometry.appKitRecordingRegion(
            fromQuartzCaptureRect: upperQuartz,
            primaryDisplayHeight: primaryHeight
        )
        XCTAssertEqual(upperAppKit, CGRect(x: 80, y: 1780, width: 300, height: 120))
        XCTAssertEqual(
            RecordingRegionGeometry.displayLocalSourceRect(appKitRegion: upperAppKit, displayFrame: upperDisplay),
            CGRect(x: 80, y: 80, width: 300, height: 120)
        )
    }

    func testGIFDestinationWithSpareCapacityKeepsEveryAddedFrame() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, 30, nil) else {
            XCTFail("Failed to create GIF destination")
            return
        }
        let fileProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary
        CGImageDestinationSetProperties(destination, fileProps)
        let image = CaptureTestFixtures.makeSolidImage(width: 16, height: 16, color: .annotationRed)
        let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
        CGImageDestinationAddImage(destination, image, frameProps)
        CGImageDestinationAddImage(destination, image, frameProps)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
    }

    func testH264PixelBufferWriterProducesPlayableMovie() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let width = 64
        let height = 64
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_000_000,
                AVVideoExpectedSourceFrameRateKey: 30
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
        )
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        for index in 0..<4 {
            var pixelBuffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            if let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) {
                CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
            }
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, index.isMultiple(of: 2) ? 0 : 255, CVPixelBufferGetBytesPerRow(buffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let time = CMTime(value: CMTimeValue(index), timescale: 30)
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: time), writer.error?.localizedDescription ?? "append failed")
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "writer failed")

        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration)
        XCTAssertTrue(playable)
        XCTAssertGreaterThan(duration.seconds, 0)
    }

    func testRecordingTimelineTrackerMaintainsStrictMonotonicPTSAcrossPauseAndResume() {
        var tracker = RecordingTimelineTracker(fps: 30)
        let t0 = CMTime(value: 1000, timescale: 30)
        let t1 = CMTime(value: 1001, timescale: 30)

        let adj0 = tracker.nextVideoPTS(for: t0)
        XCTAssertEqual(adj0, t0)
        if let adj0 { tracker.recordAppendedVideoPTS(adj0) }

        // Duplicate raw PTS must be rejected.
        XCTAssertNil(tracker.nextVideoPTS(for: t0))

        let adj1 = tracker.nextVideoPTS(for: t1)
        XCTAssertEqual(adj1, t1)
        if let adj1 { tracker.recordAppendedVideoPTS(adj1) }

        // Pause for 5 seconds, then resume.
        tracker.pause()
        XCTAssertNil(tracker.nextVideoPTS(for: CMTime(value: 1060, timescale: 30)))
        tracker.resume()

        let t2 = CMTime(value: 1151, timescale: 30)
        let adj2 = tracker.nextVideoPTS(for: t2)
        XCTAssertNotNil(adj2)
        if let adj2 {
            XCTAssertGreaterThan(CMTimeCompare(adj2, t1), 0)
            XCTAssertEqual(CMTimeSubtract(adj2, t1), CMTime(value: 1, timescale: 30))
            tracker.recordAppendedVideoPTS(adj2)
        }

        // Subsequent frame continues monotonically.
        let t3 = CMTime(value: 1152, timescale: 30)
        let adj3 = tracker.nextVideoPTS(for: t3)
        XCTAssertNotNil(adj3)
        if let adj2, let adj3 {
            XCTAssertGreaterThan(CMTimeCompare(adj3, adj2), 0)
        }
    }

    func testRecordingTimelineTrackerFiltersAudioBeforeSessionAndDuringResumeTransition() {
        var tracker = RecordingTimelineTracker(fps: 30)
        let t0 = CMTime(value: 300, timescale: 30)
        let t1 = CMTime(value: 301, timescale: 30)

        // Before session starts, audio is dropped.
        XCTAssertNil(tracker.nextAudioTiming(for: t0))

        if let adj0 = tracker.nextVideoPTS(for: t0) { tracker.recordAppendedVideoPTS(adj0) }
        // Audio earlier than firstAdjustedPTS is dropped.
        XCTAssertNil(tracker.nextAudioTiming(for: CMTime(value: 299, timescale: 30)))

        // Valid audio at t0 passes, duplicate t0 is dropped.
        let a0 = tracker.nextAudioTiming(for: t0)
        XCTAssertEqual(a0?.adjustedPTS, t0)
        if let a0 { tracker.recordAppendedAudioPTS(a0.adjustedPTS) }
        XCTAssertNil(tracker.nextAudioTiming(for: t0))

        if let adj1 = tracker.nextVideoPTS(for: t1) { tracker.recordAppendedVideoPTS(adj1) }
        tracker.pause()
        tracker.resume()

        // Audio arriving before the first resumed video frame updates pause offset must be dropped.
        XCTAssertNil(tracker.nextAudioTiming(for: CMTime(value: 450, timescale: 30)))

        let t2 = CMTime(value: 451, timescale: 30)
        if let adj2 = tracker.nextVideoPTS(for: t2) { tracker.recordAppendedVideoPTS(adj2) }

        let a2 = tracker.nextAudioTiming(for: t2)
        XCTAssertNotNil(a2)
        if let a2 {
            XCTAssertGreaterThan(CMTimeCompare(a2.adjustedPTS, t0), 0)
        }
    }

    func testH264WriterWithPauseResumeTimelineProducesPlayableMovie() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let width = 64
        let height = 64
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_000_000,
                AVVideoExpectedSourceFrameRateKey: 30
            ]
        ])
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())

        var tracker = RecordingTimelineTracker(fps: 30)
        let rawTimes: [CMTime] = [
            CMTime(value: 300, timescale: 30),
            CMTime(value: 301, timescale: 30),
            CMTime(value: 480, timescale: 30),
            CMTime(value: 481, timescale: 30)
        ]
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        var started = false
        for (idx, raw) in rawTimes.enumerated() {
            if idx == 2 {
                tracker.pause()
                tracker.resume()
            }
            let pts = try XCTUnwrap(tracker.nextVideoPTS(for: raw))
            if !started {
                writer.startSession(atSourceTime: pts)
                started = true
            }
            var pb: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pb)
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: pts))
            tracker.recordAppendedVideoPTS(pts)
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "writer failed")

        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
    }

    func testClippedAppKitRecordingRegionMatchesLargestDisplayIntersection() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let leftSecondary = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let displays = [primary, leftSecondary]

        // Selection spans mostly onto primary (300pt) and slightly onto leftSecondary (100pt).
        let crossDisplayAppKit = CGRect(x: -100, y: 200, width: 400, height: 300)
        let clipped = RecordingRegionGeometry.clippedAppKitRecordingRegion(
            appKitRegion: crossDisplayAppKit,
            displayFrames: displays
        )
        XCTAssertEqual(clipped, CGRect(x: 0, y: 200, width: 300, height: 300))
        XCTAssertEqual(
            RecordingRegionGeometry.displayLocalSourceRect(appKitRegion: clipped!, displayFrame: primary),
            CGRect(x: 0, y: 400, width: 300, height: 300)
        )

        // Negative-coordinate secondary display selection stays intact.
        let secondaryOnly = CGRect(x: -800, y: 120, width: 400, height: 240)
        XCTAssertEqual(
            RecordingRegionGeometry.clippedAppKitRecordingRegion(appKitRegion: secondaryOnly, displayFrames: displays),
            secondaryOnly
        )
    }

    @MainActor
    func testUnconstrainedRecordingBorderWindowPreservesExactFrameNearTopEdge() {
        let topEdgeFrame = NSRect(x: -3, y: 700, width: 406, height: 206)
        let window = UnconstrainedRecordingBorderWindow(
            contentRect: topEdgeFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        XCTAssertEqual(window.constrainFrameRect(topEdgeFrame, to: nil), topEdgeFrame)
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
