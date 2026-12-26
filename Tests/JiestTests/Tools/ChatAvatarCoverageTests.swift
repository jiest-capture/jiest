import CoreGraphics
import XCTest
@testable import Jiest

final class ChatAvatarCoverageTests: XCTestCase {
    func testDarkChatCoversEveryAvatarIncludingClippedSelfAvatars() throws {
        try checkChat(dark: true, visibleRightWidth: 45)
    }

    func testLightChatCoversEveryAvatarAfterTighterCrop() throws {
        try checkChat(dark: false, visibleRightWidth: 32)
    }

    func testFragmentedLogoBetweenPhotoAvatarsIgnoresEmojiBubble() throws {
        try checkLogo(dark: true, photoRows: [72, 588])
    }

    func testFragmentedLogoWithoutOtherAvatarsInLightChat() throws {
        try checkLogo(dark: false, photoRows: [])
    }

    private func checkLogo(dark: Bool, photoRows: [CGFloat]) throws {
        let context = try chatContext(bounds: CGRect(x: 0, y: 0, width: 960, height: 868), dark: dark)
        let logo = CGRect(x: 27, y: 175, width: 40, height: 40)
        // The logo's nine colored strokes are disconnected on a transparent background.
        let strokes = [
            (14, 3, 10), (10, 10, 19), (0, 17, 6), (8, 17, 9), (21, 17, 10),
            (35, 17, 5), (4, 24, 30), (2, 31, 11), (25, 31, 12)
        ]
        for (index, stroke) in strokes.enumerated() {
            let (x, y, width) = stroke
            let rect = CGRect(x: x, y: y, width: width, height: 4)
            let blue = index.isMultiple(of: 2)
            context.setFillColor(red: blue ? 0.1 : 1, green: 0.5, blue: blue ? 1 : 0.1, alpha: 1)
            context.fill(rect.offsetBy(dx: logo.minX, dy: logo.minY))
        }
        let photos = photoRows.map { CGRect(x: logo.minX, y: $0, width: 40, height: 40) }
        for rect in photos { thumbnail(rect, in: context) }
        for rect in photos + [logo] {
            let emoji = rect == photos.last
            context.setFillColor(gray: 0.5, alpha: 1)
            context.fill(CGRect(x: 77, y: rect.minY + 4, width: 54, height: 10))
            context.setFillColor(gray: dark ? 0.18 : 1, alpha: 1)
            let bubble = CGRect(x: 77, y: rect.minY + 22, width: emoji ? 37 : 210, height: 34)
            context.fill(bubble)
            if emoji {
                context.setFillColor(red: 1, green: 0.78, blue: 0, alpha: 1)
                context.fillEllipse(in: bubble.insetBy(dx: 10, dy: 8))
            }
        }

        // A gray menu icon in the same gutter also consists of disconnected strokes.
        context.setFillColor(gray: 0.5, alpha: 1)
        for y in [330, 341, 352] {
            context.fill(CGRect(x: 27, y: y, width: 40, height: 4))
        }
        try assertCoverage(in: context, avatars: photos + [logo])
    }

    private func chatContext(bounds: CGRect, dark: Bool) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(bounds.width), height: Int(bounds.height),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(gray: dark ? 0.12 : 0.93, alpha: 1)
        context.fill(bounds)
        return context
    }

    private func thumbnail(_ rect: CGRect, in context: CGContext) {
        context.saveGState()
        context.addPath(CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil))
        context.clip()
        context.setFillColor(red: 0.24, green: 0.45, blue: 0.81, alpha: 1)
        context.fill(rect)
        context.setFillColor(red: 0.91, green: 0.72, blue: 0.49, alpha: 1)
        context.fillEllipse(in: rect.insetBy(dx: 6, dy: 6))
        context.restoreGState()
    }

    private func checkChat(dark: Bool, visibleRightWidth: CGFloat) throws {
        let bounds = CGRect(x: 0, y: 0, width: 1045, height: 1103)
        let context = try chatContext(bounds: bounds, dark: dark)
        let left = [164, 255, 346, 600, 904, 995].map {
            CGRect(x: 25, y: $0, width: 50, height: 50)
        }
        let right = [96, 464, 718, 836].map {
            CGRect(x: bounds.width - visibleRightWidth, y: CGFloat($0), width: 50, height: 50)
        }
        for rect in left + right { thumbnail(rect, in: context) }

        // A one-pixel gap can disappear when the detector downsamples the screenshot.
        context.setStrokeColor(red: 1, green: 0.23, blue: 0.19, alpha: 1)
        context.setLineWidth(6)
        context.stroke(CGRect(x: left[1].maxX + 4, y: left[1].minY + 3, width: 104, height: 18))
        context.stroke(CGRect(x: left[2].maxX + 2, y: left[2].minY + 3, width: 104, height: 18))
        thumbnail(CGRect(x: left[0].minX, y: 485, width: 140, height: 50), in: context)
        for rect in left {
            context.setFillColor(gray: dark ? 0.18 : 1, alpha: 1)
            context.fill(CGRect(x: rect.maxX + 14, y: rect.minY + 28, width: 160, height: 43))
        }
        for rect in right {
            let bubble = CGRect(x: rect.minX - 50, y: rect.minY, width: 36, height: 43)
            context.setFillColor(red: 0.21, green: 0.81, blue: 0.56, alpha: 1)
            context.fill(bubble)
            context.setFillColor(gray: 0.1, alpha: 1)
            context.fill(bubble.insetBy(dx: 14, dy: 11))
        }
        thumbnail(CGRect(x: 490, y: 390, width: 50, height: 50), in: context)
        // Identically narrow thumbnails away from the crop edge are not clipped avatars.
        for y in [290, 365] {
            thumbnail(CGRect(x: 865, y: y, width: 32, height: 50), in: context)
        }

        try assertCoverage(in: context, avatars: left + right)
    }

    private func assertCoverage(in context: CGContext, avatars: [CGRect]) throws {
        let image = try XCTUnwrap(context.makeImage())
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let regions = try SensitiveEntityScanner.scan(
            in: image, config: AutoRedactionConfig(enabledKinds: [.chatAvatars]), primaryLanguage: "auto"
        )
        XCTAssertTrue(regions.allSatisfy { $0.kind == .chatAvatars })
        let boxes = regions.map(\.imageBoundingBox)
        XCTAssertEqual(boxes.count, avatars.count, "Unexpected avatar regions: \(boxes)")
        for avatar in avatars {
            let visible = avatar.intersection(bounds)
            let box = try XCTUnwrap(boxes.first { $0.contains(visible) }, "Uncovered avatar: \(visible)")
            XCTAssertTrue(bounds.contains(box))
            XCTAssertTrue(visible.insetBy(dx: -6, dy: -6).contains(box), "Overbroad avatar mask: \(box)")
        }
    }
}
