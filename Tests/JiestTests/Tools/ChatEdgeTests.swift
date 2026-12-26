import CoreGraphics
import XCTest
@testable import Jiest

final class ChatEdgeTests: XCTestCase {
    private var columns: [SensitiveRegion] {
        [10, 440].flatMap { x in
            [90, 235].map { y in
                SensitiveRegion(kind: .chatAvatars, imageBoundingBox: CGRect(x: x, y: y, width: 50, height: 50))
            }
        }
    }

    private func fixture(fragments: [CGRect]) throws -> CGImage {
        let context = ToolsTestFixtures.makeContext(width: 500, height: 400)
        context.translateBy(x: 0, y: 400)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(gray: 0.12, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 500, height: 400))
        for rect in columns.map(\.imageBoundingBox) + fragments {
            context.setFillColor(red: 0.3, green: 0.6, blue: 1, alpha: 1)
            context.fill(rect)
            context.setFillColor(red: 1, green: 0.7, blue: 0.4, alpha: 1)
            context.fill(rect.insetBy(dx: 12, dy: 0))
        }
        context.setFillColor(gray: 0.65, alpha: 1)
        context.fill(CGRect(x: 0, y: 396, width: 500, height: 4))
        return try XCTUnwrap(context.makeImage())
    }

    func testTopAndBottomFragmentsStopBeforeToolbar() throws {
        let top = CGRect(x: 10, y: 0, width: 50, height: 16)
        let bottom = CGRect(x: 440, y: 385, width: 50, height: 11)
        let image = try fixture(fragments: [top, bottom])
        let extra = SensitiveEntityScanner.clippedChatAvatars(in: image, detected: columns)
        XCTAssertEqual(extra.count, 2)
        XCTAssertTrue(extra.contains { $0.imageBoundingBox.contains(top) })
        XCTAssertTrue(extra.contains { $0.imageBoundingBox.contains(bottom) && $0.imageBoundingBox.maxY <= 396 })
        XCTAssertTrue(SensitiveEntityScanner.clippedChatAvatars(in: image, detected: columns + extra).isEmpty)
        let onePerSide = [columns[0], columns[2]]
        XCTAssertTrue(SensitiveEntityScanner.clippedChatAvatars(in: image, detected: onePerSide).isEmpty)
    }

    func testIgnoresHeaderAndNarrowToolbarIcon() throws {
        let image = try fixture(fragments: [
            CGRect(x: 0, y: 0, width: 500, height: 32),
            CGRect(x: 446, y: 370, width: 26, height: 26)
        ])
        XCTAssertTrue(SensitiveEntityScanner.clippedChatAvatars(in: image, detected: columns).isEmpty)
    }
}
