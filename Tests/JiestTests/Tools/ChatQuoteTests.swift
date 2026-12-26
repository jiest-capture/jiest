import CoreGraphics
import XCTest
@testable import Jiest

final class ChatQuoteTests: XCTestCase {
    func testSplitQuoteSendersCoverMissingEdgeGlyphs() throws {
        let lines = [
            ChatOCRLine(text: "Alex.Wong", pixelBox: CGRect(x: 720, y: 100, width: 84, height: 18)),
            ChatOCRLine(text: "引用消息", pixelBox: CGRect(x: 802, y: 98, width: 90, height: 20)),
            ChatOCRLine(text: "Alex.Won", pixelBox: CGRect(x: 660, y: 300, width: 76, height: 19)),
            ChatOCRLine(text: "@组员", pixelBox: CGRect(x: 755, y: 299, width: 60, height: 20)),
            ChatOCRLine(text: "lex.Wong", pixelBox: CGRect(x: 730, y: 500, width: 76, height: 18)),
            ChatOCRLine(text: "引用", pixelBox: CGRect(x: 812, y: 500, width: 40, height: 20))
        ]
        let matches = SensitiveEntityScanner.detectChatQuoteSenders(lines: lines, knownNicknames: ["Alex.Wong"])
        XCTAssertEqual(matches.compactMap(\.sourceLineIndex), [0, 2, 4])
        let truncated = try XCTUnwrap(matches.first { $0.sourceLineIndex == 2 })
        XCTAssertGreaterThanOrEqual(truncated.pixelBox.maxX, 745)
        XCTAssertLessThan(truncated.pixelBox.maxX, 755)
        XCTAssertNil(truncated.rangeInLine)
        let leading = try XCTUnwrap(matches.first { $0.sourceLineIndex == 4 })
        XCTAssertLessThanOrEqual(leading.pixelBox.minX, 721)
    }

    func testMergedQuoteMatchesOnlyKnownSender() throws {
        for (text, expected) in [
            ("│ Alex Wong 引用的内容", "Alex Wong"),
            ("ALEX.WONG引用的内容", "ALEX.WONG"),
            ("Alex.Wong@组员 确认收到", "Alex.Wong"),
            ("小林 你发个消息", "小林")
        ] {
            let box = CGRect(x: 450, y: 50, width: 270, height: 20)
            let matches = SensitiveEntityScanner.detectChatQuoteSenders(
                lines: [ChatOCRLine(text: text, pixelBox: box)], knownNicknames: ["Alex", "Alex.Wong", "小林"]
            )
            let match = try XCTUnwrap(matches.first)
            XCTAssertEqual(match.preview, expected)
            let range = try XCTUnwrap(match.rangeInLine)
            XCTAssertEqual(String(text[range]), expected)
            XCTAssertLessThan(match.pixelBox.maxX, box.maxX)
        }
    }

    func testIgnoresIsolatedNamesUnrelatedWordsAndEmails() {
        let texts = ["Alex.Wong", "Alex.Wongton 你好", "Alex.Wong@example.org", "去找 Alex.Wong", "我 确认", "小林子"]
        let lines = texts.enumerated().map { index, text in
            ChatOCRLine(text: text, pixelBox: CGRect(x: 50, y: index * 60, width: 180, height: 20))
        }
        XCTAssertTrue(SensitiveEntityScanner.detectChatQuoteSenders(
            lines: lines, knownNicknames: ["Alex.Wong", "我", "小林"]
        ).isEmpty)
    }
}
