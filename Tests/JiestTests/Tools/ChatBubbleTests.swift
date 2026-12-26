import CoreGraphics
import XCTest
@testable import Jiest

final class ChatBubbleTests: XCTestCase {
    private func fixture(height: Int = 320, radius: CGFloat = 12, bubbleX: CGFloat = 100) -> CGImage {
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 800, height: height,
            lines: [("Nova.Support", CGPoint(x: 100, y: 70), 28, .black)]
        )
        let context = ToolsTestFixtures.makeContext(width: image.width, height: height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: height))
        let bubble = ToolsTestFixtures.cgRect(CGRect(x: bubbleX, y: 114, width: 350, height: 80), height: height)
        context.setFillColor(gray: 0.88, alpha: 1)
        context.addPath(CGPath(roundedRect: bubble, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
        return context.makeImage()!
    }

    func testScanWithoutAvatarOrMessageTextCoversSenderOnly() throws {
        let image = fixture()
        XCTAssertTrue(SensitiveEntityScanner.detectChatAvatarRegions(in: image).isEmpty)
        let hits = try SensitiveEntityScanner.scan(
            in: image, config: AutoRedactionConfig(enabledKinds: [.chatNicknames]), primaryLanguage: "en-US"
        )
        XCTAssertEqual(hits.count, 1)
        let box = try XCTUnwrap(hits.first?.imageBoundingBox)
        XCTAssertTrue(box.contains(CGPoint(x: 165, y: 84)))
        XCTAssertLessThan(box.maxY, 114)
    }

    func testCroppedBubbleNeedsRoundedCornerAlignedToLabel() {
        let line = ChatOCRLine(text: "Nova.Support", pixelBox: CGRect(x: 99, y: 70, width: 190, height: 30))
        func corners(in image: CGImage) -> [CGRect] {
            SensitiveEntityScanner.incomingBubbleCorners(below: [line], in: image)
        }
        XCTAssertEqual(corners(in: fixture(height: 132)).count, 1)
        XCTAssertTrue(corners(in: fixture(radius: 0)).isEmpty)
        XCTAssertTrue(corners(in: fixture(bubbleX: 165)).isEmpty)
        XCTAssertTrue(corners(in: fixture(height: 106)).isEmpty)
    }
}
