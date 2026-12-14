import CoreGraphics
import Foundation
import XCTest
@testable import Jiest

@MainActor
final class FullscreenWindowCaptureFixTests: XCTestCase {

    // MARK: - 1. WindowCaptureGeometryResolver: Fullscreen Inflated ContentRect Clamping

    func testGeometryResolverClampsInflatedFilterContentRectForFullscreenWindow() {
        let displayFrame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let windowFrame = displayFrame

        let horizontalInflatedRect = CGRect(x: 0, y: 0, width: 3456, height: 1117)
        let horizontalResolved = WindowCaptureGeometryResolver.resolve(
            windowFrame: windowFrame,
            filterContentRect: horizontalInflatedRect,
            filterPointPixelScale: 2.0,
            owningDisplayFrame: displayFrame,
            owningDisplayScale: 2.0,
            trimShadow: false
        )

        XCTAssertEqual(horizontalResolved.contentRect, displayFrame)
        XCTAssertEqual(horizontalResolved.pixelWidth, 3456)
        XCTAssertEqual(horizontalResolved.pixelHeight, 2234)
        XCTAssertEqual(horizontalResolved.scale, 2.0)
        XCTAssertTrue(horizontalResolved.isFullscreen)
        XCTAssertTrue(horizontalResolved.ignoreShadows)

        let verticalInflatedRect = CGRect(x: 0, y: 0, width: 1728, height: 2234)
        let verticalResolved = WindowCaptureGeometryResolver.resolve(
            windowFrame: windowFrame,
            filterContentRect: verticalInflatedRect,
            filterPointPixelScale: 2.0,
            owningDisplayFrame: displayFrame,
            owningDisplayScale: 2.0,
            trimShadow: false
        )

        XCTAssertEqual(verticalResolved.contentRect, displayFrame)
        XCTAssertEqual(verticalResolved.pixelWidth, 3456)
        XCTAssertEqual(verticalResolved.pixelHeight, 2234)
        XCTAssertEqual(verticalResolved.scale, 2.0)
        XCTAssertTrue(verticalResolved.isFullscreen)
        XCTAssertTrue(verticalResolved.ignoreShadows)
    }

    // MARK: - 2. WindowCaptureGeometryResolver: 1x External Display Scale

    func testGeometryResolverDoesNotOverScale1xExternalDisplay() {
        let externalDisplayFrame = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
        let windowFrame = externalDisplayFrame

        let withOwningScale = WindowCaptureGeometryResolver.resolve(
            windowFrame: windowFrame,
            filterContentRect: windowFrame,
            filterPointPixelScale: 1.0,
            owningDisplayFrame: externalDisplayFrame,
            owningDisplayScale: 1.0,
            trimShadow: false
        )

        XCTAssertEqual(withOwningScale.scale, 1.0)
        XCTAssertEqual(withOwningScale.pixelWidth, 1920)
        XCTAssertEqual(withOwningScale.pixelHeight, 1080)
        XCTAssertTrue(withOwningScale.isFullscreen)

        let withoutOwningScale = WindowCaptureGeometryResolver.resolve(
            windowFrame: windowFrame,
            filterContentRect: windowFrame,
            filterPointPixelScale: 1.0,
            owningDisplayFrame: externalDisplayFrame,
            owningDisplayScale: nil,
            trimShadow: false
        )

        XCTAssertEqual(withoutOwningScale.scale, 1.0)
        XCTAssertEqual(withoutOwningScale.pixelWidth, 1920)
        XCTAssertEqual(withoutOwningScale.pixelHeight, 1080)
    }

    // MARK: - 3. WindowCaptureGeometryResolver: Nearest Display Center Fallback

    func testGeometryResolverOwningDisplayFallsBackToNearestCenterWhenNoIntersection() {
        let displays = [
            DisplayInfo(
                displayID: 1,
                frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                backingScaleFactor: 2.0,
                isMain: true
            ),
            DisplayInfo(
                displayID: 2,
                frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
                backingScaleFactor: 1.0,
                isMain: false
            ),
        ]

        let offscreenWindowFrame = CGRect(x: 3500, y: 100, width: 800, height: 600)
        let owningDisplay = WindowCaptureGeometryResolver.resolveOwningDisplay(
            windowFrame: offscreenWindowFrame,
            displays: displays
        )

        XCTAssertEqual(owningDisplay?.displayID, 2)
    }

    // MARK: - 4. WindowCaptureGeometryResolver: Non-Fullscreen Spanning Window

    func testNonFullscreenSpanningWindowIsNotMisclassifiedAsFullscreen() {
        let windowFrame = CGRect(x: 200, y: 100, width: 2400, height: 700)
        let owningDisplayFrame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let filterContentRect = CGRect(x: 160, y: 60, width: 2480, height: 780)

        let resolved = WindowCaptureGeometryResolver.resolve(
            windowFrame: windowFrame,
            filterContentRect: filterContentRect,
            filterPointPixelScale: 2.0,
            owningDisplayFrame: owningDisplayFrame,
            owningDisplayScale: 2.0,
            trimShadow: false
        )

        XCTAssertFalse(resolved.isFullscreen)
        XCTAssertEqual(resolved.contentRect, filterContentRect)
        XCTAssertEqual(resolved.pixelWidth, 4960)
        XCTAssertEqual(resolved.pixelHeight, 1560)
        XCTAssertFalse(resolved.ignoreShadows)
    }

    // MARK: - 5. ScreenCaptureService.selectActiveWindow: Fullscreen Main Window Priority

    func testSelectActiveWindowPrefersFullscreenMainWindowOnMouseDisplayOverAuxiliaryLayer0Window() {
        let leftDisplay = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            backingScaleFactor: 2.0,
            isMain: true
        )
        let rightDisplay = DisplayInfo(
            displayID: 2,
            frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080),
            backingScaleFactor: 1.0,
            isMain: false
        )
        let displays = [leftDisplay, rightDisplay]
        let frontmostPID: pid_t = 4242
        let mouseLocationQuartz = CGPoint(x: 2200, y: 500)

        let windows = [
            WindowInfo(
                windowID: 5001,
                title: "",
                ownerName: "Code",
                ownerPID: frontmostPID,
                bundleIdentifier: "com.microsoft.VSCode",
                frame: CGRect(x: 0, y: 0, width: 3648, height: 1117),
                layer: 0
            ),
            WindowInfo(
                windowID: 5002,
                title: "Scratchpad",
                ownerName: "Code",
                ownerPID: frontmostPID,
                bundleIdentifier: "com.microsoft.VSCode",
                frame: CGRect(x: 100, y: 100, width: 800, height: 600),
                layer: 0
            ),
            WindowInfo(
                windowID: 5003,
                title: "Code",
                ownerName: "Code",
                ownerPID: frontmostPID,
                bundleIdentifier: "com.microsoft.VSCode",
                frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080),
                layer: 0
            ),
        ]

        let selected = ScreenCaptureService.selectActiveWindow(
            from: windows,
            displays: displays,
            frontmostPID: frontmostPID,
            mouseLocationQuartz: mouseLocationQuartz
        )

        XCTAssertEqual(selected?.windowID, 5003)
        XCTAssertEqual(selected?.title, "Code")
        XCTAssertEqual(selected?.frame, rightDisplay.frame)
    }

    // MARK: - 5b. Notched Display Fullscreen Window & Top-Bar Auxiliary Window

    func testNotchedDisplayFullscreenWindowIsRecognizedAndPreferredOverUntitledTopBar() {
        let notchedDisplay = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 2056, height: 1329),
            backingScaleFactor: 2.0,
            isMain: true
        )
        let pid: pid_t = 22507
        let topBarAux = WindowInfo(
            windowID: 2154567,
            title: "",
            ownerName: "iTerm2",
            ownerPID: pid,
            bundleIdentifier: "com.googlecode.iterm2",
            frame: CGRect(x: 0, y: 39, width: 2056, height: 68),
            layer: 0
        )
        let fullscreenMainUntitled = WindowInfo(
            windowID: 2154560,
            title: "",
            ownerName: "iTerm2",
            ownerPID: pid,
            bundleIdentifier: "com.googlecode.iterm2",
            frame: CGRect(x: 0, y: 75, width: 2056, height: 1254),
            layer: 0
        )

        XCTAssertTrue(
            WindowCaptureGeometryResolver.isFullscreenWindow(
                windowFrame: fullscreenMainUntitled.frame,
                owningDisplayFrame: notchedDisplay.frame
            )
        )
        XCTAssertFalse(
            WindowCaptureGeometryResolver.isFullscreenWindow(
                windowFrame: topBarAux.frame,
                owningDisplayFrame: notchedDisplay.frame
            )
        )

        let selected = ScreenCaptureService.selectActiveWindow(
            from: [topBarAux, fullscreenMainUntitled],
            displays: [notchedDisplay],
            frontmostPID: pid,
            mouseLocationQuartz: CGPoint(x: 1000, y: 560)
        )
        XCTAssertEqual(selected?.windowID, fullscreenMainUntitled.windowID)
    }

    // MARK: - 6. WindowCandidateFilter: No Unseen SC Reinjection, Stable CG Frame & Finder Desktop Filtering

    func testMergeAndFilterDoesNotReinjectUnseenSCWindowsAndPrefersStableCGFrame() {
        let displayFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let displays = [
            DisplayInfo(
                displayID: 1,
                frame: displayFrame,
                backingScaleFactor: 2.0,
                isMain: true
            ),
        ]
        let selfPID: pid_t = 99999

        let stableCGWindow = WindowInfo(
            windowID: 101,
            title: "Safari",
            ownerName: "Safari",
            ownerPID: 2001,
            bundleIdentifier: "com.apple.Safari",
            frame: displayFrame,
            layer: 0
        )
        let inflatedSCWindow = WindowInfo(
            windowID: 101,
            title: "Safari",
            ownerName: "Safari",
            ownerPID: 2001,
            bundleIdentifier: "com.apple.Safari",
            frame: CGRect(x: 0, y: 0, width: 3360, height: 900),
            layer: 0
        )
        let ghostSCWindow = WindowInfo(
            windowID: 999,
            title: "Other Space",
            ownerName: "Terminal",
            ownerPID: 2002,
            bundleIdentifier: "com.apple.Terminal",
            frame: displayFrame,
            layer: 0
        )

        let merged = WindowCandidateFilter.mergeAndFilter(
            cgWindows: [stableCGWindow],
            rejectedCGWindowIDs: [],
            scWindows: [inflatedSCWindow, ghostSCWindow],
            displays: displays,
            excludingSelf: true,
            selfPID: selfPID,
            isNonRegularProcess: { _ in false }
        )

        XCTAssertEqual(merged.map(\.windowID), [101])
        XCTAssertEqual(merged.first?.frame, displayFrame)

        let finderDesktopWindow = WindowInfo(
            windowID: 201,
            title: "",
            ownerName: "Finder",
            ownerPID: 2003,
            bundleIdentifier: "com.apple.finder",
            frame: displayFrame,
            layer: 0
        )
        let finderTitledWindow = WindowInfo(
            windowID: 202,
            title: "Downloads",
            ownerName: "Finder",
            ownerPID: 2003,
            bundleIdentifier: "com.apple.finder",
            frame: CGRect(x: 120, y: 100, width: 900, height: 600),
            layer: 0
        )

        let finderFiltered = WindowCandidateFilter.filter(
            [finderDesktopWindow, finderTitledWindow],
            displays: displays,
            excludingSelf: true,
            selfPID: selfPID,
            isNonRegularProcess: { _ in false }
        )

        XCTAssertEqual(finderFiltered.map(\.windowID), [202])
        XCTAssertEqual(finderFiltered.first?.title, "Downloads")
    }

    // MARK: - 7. WindowBackgroundCompositor: Oversized Transparent Canvas Sanitization

    func testSanitizeOversizedTransparentCanvasCropsTrailingPaddingWithoutAffectingDropShadow() throws {
        let horizontalOversized = try makeOpaqueRegionImage(
            width: 400,
            height: 200,
            opaqueWidth: 200,
            opaqueHeight: 200
        )
        let sanitizedHorizontal = WindowBackgroundCompositor.sanitizeOversizedTransparentCanvas(
            horizontalOversized,
            owningDisplayPixelSize: CGSize(width: 200, height: 200),
            isFullscreen: true
        )
        XCTAssertEqual(sanitizedHorizontal.width, 200)
        XCTAssertEqual(sanitizedHorizontal.height, 200)

        let verticalOversized = try makeOpaqueRegionImage(
            width: 200,
            height: 400,
            opaqueWidth: 200,
            opaqueHeight: 200
        )
        let sanitizedVertical = WindowBackgroundCompositor.sanitizeOversizedTransparentCanvas(
            verticalOversized,
            owningDisplayPixelSize: CGSize(width: 200, height: 200),
            isFullscreen: true
        )
        XCTAssertEqual(sanitizedVertical.width, 200)
        XCTAssertEqual(sanitizedVertical.height, 200)

        let shadowedWindow = CaptureTestFixtures.makeWindowWithShadowImage(
            bodyWidth: 200,
            bodyHeight: 140,
            shadowMargin: 30
        )
        XCTAssertEqual(shadowedWindow.width, 260)
        XCTAssertEqual(shadowedWindow.height, 200)

        let preservedShadowed = WindowBackgroundCompositor.sanitizeOversizedTransparentCanvas(
            shadowedWindow,
            owningDisplayPixelSize: CGSize(width: 1440, height: 900),
            isFullscreen: false
        )
        XCTAssertEqual(preservedShadowed.width, 260)
        XCTAssertEqual(preservedShadowed.height, 200)
    }

    // MARK: - Helpers

    private func makeOpaqueRegionImage(
        width: Int,
        height: Int,
        opaqueWidth: Int,
        opaqueHeight: Int
    ) throws -> CGImage {
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: height * bytesPerRow)

        for y in 0..<min(opaqueHeight, height) {
            let rowOffset = y * bytesPerRow
            for x in 0..<min(opaqueWidth, width) {
                let offset = rowOffset + x * 4
                bytes[offset] = 64
                bytes[offset + 1] = 128
                bytes[offset + 2] = 200
                bytes[offset + 3] = 255
            }
        }

        let buffer = CapturePixelBuffer(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            bytes: bytes
        )
        return try XCTUnwrap(buffer.makeCGImage())
    }
}
