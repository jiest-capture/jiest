import CoreGraphics
import Foundation
import XCTest
@testable import Jiest

@MainActor
final class MultiWindowCompositorTests: XCTestCase {

    // MARK: - Helpers

    private func makeWindowInfo(
        windowID: CGWindowID,
        frame: CGRect,
        title: String = "Test Window",
        ownerName: String = "JiestTestApp",
        ownerPID: pid_t = 1000,
        bundleIdentifier: String? = "com.jiest.test",
        layer: Int = 0,
        isOnScreen: Bool = true
    ) -> WindowInfo {
        WindowInfo(
            windowID: windowID,
            title: title,
            ownerName: ownerName,
            ownerPID: ownerPID,
            bundleIdentifier: bundleIdentifier,
            frame: frame,
            layer: layer,
            isOnScreen: isOnScreen
        )
    }

    private func assertColor(
        _ actual: BSColor,
        equals expected: BSColor,
        tolerance: Int = 2,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertLessThanOrEqual(
            abs(Int(actual.r8) - Int(expected.r8)),
            tolerance,
            "Red channel mismatch: actual=\(actual.r8), expected=\(expected.r8)",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            abs(Int(actual.g8) - Int(expected.g8)),
            tolerance,
            "Green channel mismatch: actual=\(actual.g8), expected=\(expected.g8)",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            abs(Int(actual.b8) - Int(expected.b8)),
            tolerance,
            "Blue channel mismatch: actual=\(actual.b8), expected=\(expected.b8)",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            abs(Int(actual.a8) - Int(expected.a8)),
            tolerance,
            "Alpha channel mismatch: actual=\(actual.a8), expected=\(expected.a8)",
            file: file,
            line: line
        )
    }

    // MARK: - Tests

    func testSideBySideWindowsPreserveExactHorizontalGap() throws {
        let red = BSColor(r8: 255, g8: 0, b8: 0, a8: 255)
        let blue = BSColor(r8: 0, g8: 0, b8: 255, a8: 255)

        let windowA = makeWindowInfo(windowID: 1, frame: CGRect(x: 100, y: 100, width: 120, height: 80), title: "Window A")
        let windowB = makeWindowInfo(windowID: 2, frame: CGRect(x: 300, y: 100, width: 100, height: 80), title: "Window B")

        let sliceA = CapturedWindowSlice(
            windowInfo: windowA,
            image: CaptureTestFixtures.makeSolidImage(width: 240, height: 160, color: red),
            scaleFactor: 2.0,
            displayID: 1,
            zOrderIndex: 0
        )
        let sliceB = CapturedWindowSlice(
            windowInfo: windowB,
            image: CaptureTestFixtures.makeSolidImage(width: 200, height: 160, color: blue),
            scaleFactor: 2.0,
            displayID: 1,
            zOrderIndex: 1
        )

        let output = try XCTUnwrap(
            MultiWindowCompositor.composite(slices: [sliceA, sliceB], style: .transparent)
        )

        XCTAssertEqual(output.scaleFactor, 2.0, accuracy: 0.001)
        XCTAssertEqual(output.image.width, 600)
        XCTAssertEqual(output.image.height, 160)
        XCTAssertEqual(output.unionWindowFrame, CGRect(x: 100, y: 100, width: 300, height: 80))

        let buffer = try XCTUnwrap(CapturePixelBuffer(cgImage: output.image))
        assertColor(buffer.color(atX: 40, y: 40), equals: red)
        XCTAssertEqual(buffer.color(atX: 320, y: 40).a8, 0)
        assertColor(buffer.color(atX: 500, y: 40), equals: blue)
    }

    func testDiagonalWindowsPreserveHorizontalAndVerticalOffsets() throws {
        let green = BSColor(r8: 0, g8: 255, b8: 0, a8: 255)
        let red = BSColor(r8: 255, g8: 0, b8: 0, a8: 255)

        let windowA = makeWindowInfo(windowID: 1, frame: CGRect(x: 50, y: 40, width: 100, height: 60), title: "Top-Left")
        let windowB = makeWindowInfo(windowID: 2, frame: CGRect(x: 210, y: 140, width: 100, height: 60), title: "Bottom-Right")

        let sliceA = CapturedWindowSlice(
            windowInfo: windowA,
            image: CaptureTestFixtures.makeSolidImage(width: 100, height: 60, color: green),
            scaleFactor: 1.0,
            displayID: 1,
            zOrderIndex: 0
        )
        let sliceB = CapturedWindowSlice(
            windowInfo: windowB,
            image: CaptureTestFixtures.makeSolidImage(width: 100, height: 60, color: red),
            scaleFactor: 1.0,
            displayID: 1,
            zOrderIndex: 1
        )

        let output = try XCTUnwrap(
            MultiWindowCompositor.composite(slices: [sliceA, sliceB], style: .transparent)
        )

        XCTAssertEqual(output.scaleFactor, 1.0, accuracy: 0.001)
        XCTAssertEqual(output.image.width, 260)
        XCTAssertEqual(output.image.height, 160)
        XCTAssertEqual(output.unionWindowFrame, CGRect(x: 50, y: 40, width: 260, height: 160))

        let buffer = try XCTUnwrap(CapturePixelBuffer(cgImage: output.image))
        assertColor(buffer.color(atX: 10, y: 10), equals: green)
        assertColor(buffer.color(atX: 250, y: 150), equals: red)
        XCTAssertEqual(buffer.color(atX: 250, y: 10).a8, 0)
        XCTAssertEqual(buffer.color(atX: 10, y: 150).a8, 0)
    }

    func testOverlappingWindowsRespectZOrder() throws {
        let red = BSColor(r8: 255, g8: 0, b8: 0, a8: 255)
        let blue = BSColor(r8: 0, g8: 0, b8: 255, a8: 255)

        let frontWindow = makeWindowInfo(windowID: 1, frame: CGRect(x: 100, y: 100, width: 100, height: 100), title: "Front")
        let backWindow = makeWindowInfo(windowID: 2, frame: CGRect(x: 150, y: 100, width: 100, height: 100), title: "Back")

        let frontSlice = CapturedWindowSlice(
            windowInfo: frontWindow,
            image: CaptureTestFixtures.makeSolidImage(width: 100, height: 100, color: red),
            scaleFactor: 1.0,
            displayID: 1,
            zOrderIndex: 0
        )
        let backSlice = CapturedWindowSlice(
            windowInfo: backWindow,
            image: CaptureTestFixtures.makeSolidImage(width: 100, height: 100, color: blue),
            scaleFactor: 1.0,
            displayID: 1,
            zOrderIndex: 1
        )

        // Pass in unsorted front-to-back order to verify compositor sorts back-to-front.
        let output = try XCTUnwrap(
            MultiWindowCompositor.composite(slices: [frontSlice, backSlice], style: .transparent)
        )

        XCTAssertEqual(output.image.width, 150)
        XCTAssertEqual(output.image.height, 100)
        XCTAssertEqual(output.unionWindowFrame, CGRect(x: 100, y: 100, width: 150, height: 100))

        let buffer = try XCTUnwrap(CapturePixelBuffer(cgImage: output.image))
        assertColor(buffer.color(atX: 75, y: 50), equals: red)
        assertColor(buffer.color(atX: 130, y: 50), equals: blue)
    }

    func testMixedDPIMultiMonitorCompositing() throws {
        let red = BSColor(r8: 255, g8: 0, b8: 0, a8: 255)
        let blue = BSColor(r8: 0, g8: 0, b8: 255, a8: 255)

        let windowA = makeWindowInfo(windowID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 80), title: "Retina Window")
        let windowB = makeWindowInfo(windowID: 2, frame: CGRect(x: 140, y: 20, width: 100, height: 80), title: "External Window")

        let sliceA = CapturedWindowSlice(
            windowInfo: windowA,
            image: CaptureTestFixtures.makeSolidImage(width: 200, height: 160, color: red),
            scaleFactor: 2.0,
            displayID: 1,
            zOrderIndex: 0
        )
        let sliceB = CapturedWindowSlice(
            windowInfo: windowB,
            image: CaptureTestFixtures.makeSolidImage(width: 100, height: 80, color: blue),
            scaleFactor: 1.0,
            displayID: 2,
            zOrderIndex: 1
        )

        let output = try XCTUnwrap(
            MultiWindowCompositor.composite(slices: [sliceA, sliceB], style: .transparent)
        )

        XCTAssertEqual(output.scaleFactor, 2.0, accuracy: 0.001)
        XCTAssertEqual(output.image.width, 480)
        XCTAssertEqual(output.image.height, 200)
        XCTAssertEqual(output.unionWindowFrame, CGRect(x: 0, y: 0, width: 240, height: 100))

        let buffer = try XCTUnwrap(CapturePixelBuffer(cgImage: output.image))
        assertColor(buffer.color(atX: 40, y: 40), equals: red)
        XCTAssertEqual(buffer.color(atX: 240, y: 80).a8, 0)
        assertColor(buffer.color(atX: 340, y: 100), equals: blue)
    }

    func testSolidColorAndWallpaperStylesFillGapBetweenWindows() throws {
        let red = BSColor(r8: 255, g8: 0, b8: 0, a8: 255)
        let blue = BSColor(r8: 0, g8: 0, b8: 255, a8: 255)
        let solidFill = BSColor(r8: 0x11, g8: 0x22, b8: 0x33, a8: 255)
        let yellow = BSColor(r8: 255, g8: 255, b8: 0, a8: 255)

        let windowA = makeWindowInfo(windowID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 80), title: "Left")
        let windowB = makeWindowInfo(windowID: 2, frame: CGRect(x: 160, y: 0, width: 100, height: 80), title: "Right")

        let slices = [
            CapturedWindowSlice(
                windowInfo: windowA,
                image: CaptureTestFixtures.makeSolidImage(width: 100, height: 80, color: red),
                scaleFactor: 1.0,
                displayID: 1,
                zOrderIndex: 0
            ),
            CapturedWindowSlice(
                windowInfo: windowB,
                image: CaptureTestFixtures.makeSolidImage(width: 100, height: 80, color: blue),
                scaleFactor: 1.0,
                displayID: 1,
                zOrderIndex: 1
            )
        ]

        let solidOutput = try XCTUnwrap(
            MultiWindowCompositor.composite(slices: slices, style: .solidColor(hex: "#112233"))
        )
        let solidBuffer = try XCTUnwrap(CapturePixelBuffer(cgImage: solidOutput.image))
        let solidGapPixel = solidBuffer.color(atX: 130, y: 40)
        assertColor(solidGapPixel, equals: solidFill)
        XCTAssertEqual(solidGapPixel.a8, 255)
        assertColor(solidBuffer.color(atX: 40, y: 40), equals: red)
        assertColor(solidBuffer.color(atX: 210, y: 40), equals: blue)

        let wallpaper = CaptureTestFixtures.makeSolidImage(width: 260, height: 80, color: yellow)
        let wallpaperOutput = try XCTUnwrap(
            MultiWindowCompositor.composite(slices: slices, style: .wallpaper, wallpaperImage: wallpaper)
        )
        let wallpaperBuffer = try XCTUnwrap(CapturePixelBuffer(cgImage: wallpaperOutput.image))
        let wallpaperGapPixel = wallpaperBuffer.color(atX: 130, y: 40)
        assertColor(wallpaperGapPixel, equals: yellow)
        XCTAssertEqual(wallpaperGapPixel.a8, 255)
        assertColor(wallpaperBuffer.color(atX: 40, y: 40), equals: red)
        assertColor(wallpaperBuffer.color(atX: 210, y: 40), equals: blue)
    }

    func testTrimShadowRemovesOuterShadowAndPreservesGap() throws {
        let red = BSColor(r8: 255, g8: 0, b8: 0, a8: 255)
        let blue = BSColor(r8: 0, g8: 0, b8: 255, a8: 255)

        let windowA = makeWindowInfo(windowID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 80), title: "Shadowed Left")
        let windowB = makeWindowInfo(windowID: 2, frame: CGRect(x: 160, y: 0, width: 100, height: 80), title: "Shadowed Right")

        let sliceA = CapturedWindowSlice(
            windowInfo: windowA,
            image: CaptureTestFixtures.makeWindowWithShadowImage(
                bodyWidth: 100,
                bodyHeight: 80,
                shadowMargin: 20,
                cornerRadius: 0,
                bodyColor: red
            ),
            scaleFactor: 1.0,
            displayID: 1,
            zOrderIndex: 0
        )
        let sliceB = CapturedWindowSlice(
            windowInfo: windowB,
            image: CaptureTestFixtures.makeWindowWithShadowImage(
                bodyWidth: 100,
                bodyHeight: 80,
                shadowMargin: 20,
                cornerRadius: 0,
                bodyColor: blue
            ),
            scaleFactor: 1.0,
            displayID: 1,
            zOrderIndex: 1
        )

        let output = try XCTUnwrap(
            MultiWindowCompositor.composite(slices: [sliceA, sliceB], style: .trimShadow)
        )

        XCTAssertEqual(output.image.width, 260)
        XCTAssertEqual(output.image.height, 80)
        XCTAssertEqual(output.unionWindowFrame, CGRect(x: 0, y: 0, width: 260, height: 80))

        let buffer = try XCTUnwrap(CapturePixelBuffer(cgImage: output.image))
        assertColor(buffer.color(atX: 0, y: 40), equals: red)
        assertColor(buffer.color(atX: 99, y: 40), equals: red)
        assertColor(buffer.color(atX: 160, y: 40), equals: blue)
        assertColor(buffer.color(atX: 259, y: 40), equals: blue)

        for x in 100..<160 {
            XCTAssertEqual(
                buffer.color(atX: x, y: 40).a8,
                0,
                "Expected transparent gap pixel at x=\(x), y=40"
            )
        }
    }

    func testShadowPreservationKeepsExactWindowBodyGap() throws {
        let red = BSColor(r8: 255, g8: 0, b8: 0, a8: 255)
        let blue = BSColor(r8: 0, g8: 0, b8: 255, a8: 255)

        let windowA = makeWindowInfo(windowID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 80), title: "Shadowed Left")
        let windowB = makeWindowInfo(windowID: 2, frame: CGRect(x: 160, y: 0, width: 100, height: 80), title: "Shadowed Right")

        let sliceA = CapturedWindowSlice(
            windowInfo: windowA,
            image: CaptureTestFixtures.makeWindowWithShadowImage(
                bodyWidth: 100,
                bodyHeight: 80,
                shadowMargin: 20,
                cornerRadius: 0,
                bodyColor: red
            ),
            scaleFactor: 1.0,
            displayID: 1,
            zOrderIndex: 0
        )
        let sliceB = CapturedWindowSlice(
            windowInfo: windowB,
            image: CaptureTestFixtures.makeWindowWithShadowImage(
                bodyWidth: 100,
                bodyHeight: 80,
                shadowMargin: 20,
                cornerRadius: 0,
                bodyColor: blue
            ),
            scaleFactor: 1.0,
            displayID: 1,
            zOrderIndex: 1
        )

        let output = try XCTUnwrap(
            MultiWindowCompositor.composite(slices: [sliceA, sliceB], style: .transparent)
        )

        XCTAssertGreaterThan(output.image.width, 260)
        XCTAssertGreaterThan(output.image.height, 80)

        let buffer = try XCTUnwrap(CapturePixelBuffer(cgImage: output.image))
        let sampleY = 60

        // Opaque red window body spans x = 20...119.
        XCTAssertLessThan(buffer.color(atX: 19, y: sampleY).a8, 255)
        assertColor(buffer.color(atX: 20, y: sampleY), equals: red)
        assertColor(buffer.color(atX: 119, y: sampleY), equals: red)
        XCTAssertLessThan(buffer.color(atX: 120, y: sampleY).a8, 255)

        // Opaque blue window body spans x = 180...279 (exact 60px gap between opaque bodies).
        XCTAssertLessThan(buffer.color(atX: 179, y: sampleY).a8, 255)
        assertColor(buffer.color(atX: 180, y: sampleY), equals: blue)
        assertColor(buffer.color(atX: 279, y: sampleY), equals: blue)
        XCTAssertLessThan(buffer.color(atX: 280, y: sampleY).a8, 255)

        for x in 120..<180 {
            XCTAssertLessThan(
                buffer.color(atX: x, y: sampleY).a8,
                255,
                "Expected non-opaque gap pixel between window bodies at x=\(x), y=\(sampleY)"
            )
        }
    }

    func testEmptySlicesReturnsNil() {
        XCTAssertNil(MultiWindowCompositor.composite(slices: [], style: .transparent))
    }
}
