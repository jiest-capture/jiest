import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class WindowBackgroundCompositorTests: XCTestCase {
    func testTransparentStylePreservesAlphaCornersShadowAndOpaqueBody() throws {
        let bodyColor = BSColor(r8: 240, g8: 242, b8: 248)
        let raw = CaptureTestFixtures.makeWindowWithShadowImage(
            bodyWidth: 200,
            bodyHeight: 140,
            shadowMargin: 30,
            cornerRadius: 12,
            bodyColor: bodyColor
        )

        let out = try XCTUnwrap(
            WindowBackgroundCompositor.composite(
                windowImage: raw,
                style: .transparent,
                scaleFactor: 2.0
            )
        )

        XCTAssertEqual(out.width, 260)
        XCTAssertEqual(out.height, 200)

        let buf = try XCTUnwrap(CapturePixelBuffer(cgImage: out))
        // Far outer corner remains completely transparent
        XCTAssertEqual(buf.rawRGBA(atX: 2, y: 2).a, 0)
        // Shadow zone just outside body retains translucent drop shadow alpha
        let shadowPx = buf.rawRGBA(atX: 24, y: 100)
        XCTAssertGreaterThan(shadowPx.a, 0)
        XCTAssertLessThan(shadowPx.a, 200)
        // Window interior remains fully opaque with exact body color
        let centerPx = buf.color(atX: 130, y: 100)
        XCTAssertEqual(centerPx.a8, 255)
        XCTAssertEqual(centerPx.r8, bodyColor.r8)
        XCTAssertEqual(centerPx.g8, bodyColor.g8)
        XCTAssertEqual(centerPx.b8, bodyColor.b8)
    }

    func testSolidColorStyleCompositesWindowOverConfiguredHexBackdrop() throws {
        let bodyColor = BSColor(r8: 250, g8: 250, b8: 250)
        let raw = CaptureTestFixtures.makeWindowWithShadowImage(
            bodyWidth: 160,
            bodyHeight: 120,
            shadowMargin: 24,
            cornerRadius: 10,
            bodyColor: bodyColor
        )

        // Default solid hex #C4C6C8 (196, 198, 200)
        let defaultOut = try XCTUnwrap(
            WindowBackgroundCompositor.composite(
                windowImage: raw,
                style: .solidColor(hex: WindowBackgroundStyle.defaultSolidHex),
                scaleFactor: 2.0,
                extraPaddingPoints: 10
            )
        )
        XCTAssertEqual(defaultOut.width, raw.width + 40)
        XCTAssertEqual(defaultOut.height, raw.height + 40)

        let buf = try XCTUnwrap(CapturePixelBuffer(cgImage: defaultOut))
        let corner = buf.color(atX: 3, y: 3)
        XCTAssertEqual(corner.r8, 196)
        XCTAssertEqual(corner.g8, 198)
        XCTAssertEqual(corner.b8, 200)
        XCTAssertEqual(corner.a8, 255)

        // Custom solid hex #2A5B84 (42, 91, 132)
        let customOut = try XCTUnwrap(
            WindowBackgroundCompositor.composite(
                windowImage: raw,
                style: .solidColor(hex: "#2A5B84"),
                scaleFactor: 1.0,
                extraPaddingPoints: 8
            )
        )
        let customBuf = try XCTUnwrap(CapturePixelBuffer(cgImage: customOut))
        let customCorner = customBuf.color(atX: 2, y: 2)
        XCTAssertEqual(customCorner.r8, 42)
        XCTAssertEqual(customCorner.g8, 91)
        XCTAssertEqual(customCorner.b8, 132)
        XCTAssertEqual(customCorner.a8, 255)
    }

    func testWallpaperStyleCompositesWindowOverWallpaperImageAndFallsBackGracefully() throws {
        let bodyColor = BSColor(r8: 252, g8: 252, b8: 252)
        let raw = CaptureTestFixtures.makeWindowWithShadowImage(
            bodyWidth: 160,
            bodyHeight: 120,
            shadowMargin: 24,
            cornerRadius: 10,
            bodyColor: bodyColor
        )
        let wallpaperColor = BSColor(r8: 28, g8: 168, b8: 112)
        let wallpaper = CaptureTestFixtures.makeSolidImage(width: 400, height: 300, color: wallpaperColor)

        let out = try XCTUnwrap(
            WindowBackgroundCompositor.composite(
                windowImage: raw,
                style: .wallpaper,
                scaleFactor: 2.0,
                wallpaperImage: wallpaper,
                extraPaddingPoints: 12
            )
        )
        let buf = try XCTUnwrap(CapturePixelBuffer(cgImage: out))
        // Corner reflects wallpaper color
        let corner = buf.color(atX: 4, y: 4)
        XCTAssertEqual(corner.r8, wallpaperColor.r8)
        XCTAssertEqual(corner.g8, wallpaperColor.g8)
        XCTAssertEqual(corner.b8, wallpaperColor.b8)
        XCTAssertEqual(corner.a8, 255)

        // Center reflects opaque window body
        let center = buf.color(atX: out.width / 2, y: out.height / 2)
        XCTAssertEqual(center.r8, bodyColor.r8)
        XCTAssertEqual(center.g8, bodyColor.g8)
        XCTAssertEqual(center.b8, bodyColor.b8)

        // Nil wallpaper still produces a valid opaque gradient backdrop without failing
        let fallbackOut = try XCTUnwrap(
            WindowBackgroundCompositor.composite(
                windowImage: raw,
                style: .wallpaper,
                scaleFactor: 2.0,
                wallpaperImage: nil,
                extraPaddingPoints: 8
            )
        )
        let fallbackBuf = try XCTUnwrap(CapturePixelBuffer(cgImage: fallbackOut))
        XCTAssertEqual(fallbackBuf.rawRGBA(atX: 2, y: 2).a, 255)
    }

    func testTrimShadowStripsDropShadowTightlyWhilePreservingRoundedCornerTransparency() throws {
        let bodyWidth = 200
        let bodyHeight = 140
        let shadowMargin = 30
        let raw = CaptureTestFixtures.makeWindowWithShadowImage(
            bodyWidth: bodyWidth,
            bodyHeight: bodyHeight,
            shadowMargin: shadowMargin,
            cornerRadius: 14,
            bodyColor: BSColor(r8: 245, g8: 245, b8: 245)
        )
        XCTAssertEqual(raw.width, bodyWidth + shadowMargin * 2)
        XCTAssertEqual(raw.height, bodyHeight + shadowMargin * 2)

        let trimmed = try XCTUnwrap(
            WindowBackgroundCompositor.composite(
                windowImage: raw,
                style: .trimShadow,
                scaleFactor: 2.0
            )
        )

        // Shadow margin trimmed away to exact window body dimensions
        XCTAssertEqual(trimmed.width, bodyWidth)
        XCTAssertEqual(trimmed.height, bodyHeight)

        let buf = try XCTUnwrap(CapturePixelBuffer(cgImage: trimmed))
        // Exact top-left pixel (0, 0) outside the 14px rounded corner stays translucent/transparent (not opaque fill)
        XCTAssertLessThan(buf.rawRGBA(atX: 0, y: 0).a, WindowBackgroundCompositor.trimShadowAlphaThreshold)
        // Center of trimmed window is fully opaque
        XCTAssertEqual(buf.rawRGBA(atX: bodyWidth / 2, y: bodyHeight / 2).a, 255)
    }
}
