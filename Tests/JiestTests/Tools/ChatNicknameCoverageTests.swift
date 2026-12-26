import CoreGraphics
import XCTest
@testable import Jiest

final class ChatNicknameCoverageTests: XCTestCase {
    private func nickname(_ y: CGFloat, text: String = "Nova.Test", width: CGFloat = 155) -> ChatOCRLine {
        ChatOCRLine(text: text, pixelBox: CGRect(x: 178, y: y + 10, width: width, height: 30))
    }

    private func body(_ y: CGFloat, text: String = "消息正文") -> ChatOCRLine {
        ChatOCRLine(text: text, pixelBox: CGRect(x: 202, y: y, width: 180, height: 42))
    }

    private func detect(
        _ lines: [ChatOCRLine],
        avatarRows: [CGFloat],
        bubbles: [CGRect] = []
    ) -> [ChatLayoutMatch] {
        SensitiveEntityScanner.detectChatNicknamesAndHeaders(
            lines: lines,
            avatarBoxes: avatarRows.map { CGRect(x: 50, y: $0, width: 100, height: 100) },
            imageWidth: 1800,
            imageHeight: 1200,
            incomingBubbleBoxes: bubbles
        )
    }

    func testMissingAvatarsRecoverAlignedNamesWithOCRNoiseAndAtBottom() throws {
        let lines = [
            nickname(180), body(260), nickname(420), body(500),
            nickname(780, text: "nova test"), body(860),
            nickname(1090)
        ]
        let matches = detect(lines, avatarRows: [180, 420])

        let expected = [0, 2, 4, 6]
        XCTAssertEqual(matches.count, expected.count)
        for (match, index) in zip(matches, expected) {
            XCTAssertEqual(match.sourceLineIndex, index)
            let line = lines[index]
            let range = try XCTUnwrap(match.rangeInLine)
            XCTAssertEqual(String(line.text[range]), line.text)
            XCTAssertTrue(match.pixelBox.contains(line.pixelBox))
        }
    }

    func testRepeatedNicknamesDoNotCauseUnlabelledMessageToBeMasked() {
        let lines = [nickname(180), body(260, text: "Nova.Test"), nickname(420), body(500), body(804)]
        let matches = detect(lines, avatarRows: [180, 420, 780])
        XCTAssertEqual(matches.map(\.pixelBox), [lines[0].pixelBox, lines[2].pixelBox])
    }

    func testUnlabelledMessageBubblesAreNotNicknames() {
        let lines = [body(204), body(444), body(804)]
        XCTAssertTrue(detect(lines, avatarRows: [180, 420, 780]).isEmpty)
    }

    func testMissingAvatarForFirstMessageFromNewSender() {
        let lines = [
            nickname(180), body(260),
            nickname(420), body(500),
            nickname(780, text: "小满", width: 64), body(860)
        ]
        let matches = detect(lines, avatarRows: [180, 420])
        XCTAssertEqual(matches.map(\.sourceLineIndex), [0, 2, 4])
        XCTAssertEqual(matches.last?.pixelBox, lines[4].pixelBox)
    }

    func testNoAvatarDetectionsStillCoverDistinctSendersAndOrganizationSuffix() {
        let lines = [
            nickname(180, text: "小满", width: 64), body(260),
            ChatOCRLine(text: "12月7日 15:43", pixelBox: CGRect(x: 785, y: 350, width: 230, height: 30)),
            nickname(420, text: "晴川@样例组", width: 184), body(500, text: "会议改期"),
            nickname(780, text: "Cora.Blue"), body(860, text: "收到")
        ]
        let matches = detect(lines, avatarRows: [])
        XCTAssertEqual(matches.map(\.sourceLineIndex), [0, 3, 5])
        XCTAssertEqual(matches.map(\.preview), ["小满", "晴川@样例组", "Cora.Blue"])
        XCTAssertEqual(matches.map(\.pixelBox), [lines[0].pixelBox, lines[3].pixelBox, lines[5].pixelBox])
    }

    func testCroppedBubbleAnchorsSplitEnterpriseNicknameWithoutAvatar() throws {
        let name = nickname(1120, text: "晴川", width: 64)
        let suffix = ChatOCRLine(text: "@样例组", pixelBox: CGRect(x: 251, y: 1131, width: 122, height: 30))
        let bubble = CGRect(x: 178, y: 1172, width: 320, height: 28)
        let matches = detect([name, suffix], avatarRows: [], bubbles: [bubble])

        XCTAssertEqual(matches.count, 1)
        let match = try XCTUnwrap(matches.first)
        XCTAssertEqual(match.kind, .chatNicknames)
        XCTAssertTrue(match.pixelBox.contains(name.pixelBox.union(suffix.pixelBox)))
        XCTAssertFalse(match.pixelBox.intersects(bubble))
    }

    func testCenteredTimeAndPlainTextWithoutNameRowsAreNotSenders() {
        let lines = [
            ChatOCRLine(text: "15:43", pixelBox: CGRect(x: 860, y: 120, width: 80, height: 30)),
            body(200, text: "本周计划"), body(260, text: "整理文档"), body(320, text: "确认日期")
        ]
        XCTAssertTrue(detect(lines, avatarRows: []).isEmpty)
    }

    func testIsolatedDocumentLabelWithIndentedTextDoesNotStartChatDetection() {
        let lines = [nickname(180, text: "工作安排"), body(260, text: "提交报告")]
        XCTAssertTrue(detect(lines, avatarRows: []).isEmpty)
    }
}
