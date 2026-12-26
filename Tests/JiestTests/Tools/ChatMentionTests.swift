import XCTest
@testable import Jiest

final class ChatMentionTests: XCTestCase {
    private func mentions(_ text: String) -> [String] {
        SensitiveEntityScanner.matchChatTextEntities(in: text, enabledKinds: [.chatMentions])
            .map { String(text[$0.range]) }
    }

    func testAdjacentMentionsInBodyAndQuote() {
        let text = "🙂 @小林@华东分部 请确认\nAlex.Lee：@小林@华东分部 请确认"
        XCTAssertEqual(mentions(text), ["@小林", "@华东分部", "@小林", "@华东分部"])
        XCTAssertEqual(mentions("@Alex.Lee＠小林@Sam"), ["@Alex.Lee", "＠小林", "@Sam"])
    }

    func testPreservesOCRSpacesWithoutCrossingLinesOrHidingBody() {
        XCTAssertEqual(mentions("＠ 小林@　华东分部 项目进度"), ["＠ 小林", "@　华东分部"])
        XCTAssertEqual(mentions("﹫\u{00A0}Alex.Lee，收到"), ["﹫\u{00A0}Alex.Lee"])
        XCTAssertTrue(mentions("@  \r\n下一行").isEmpty)
    }

    func testRecoversMisreadMarkerOnlyBesideAnotherMention() {
        XCTAssertEqual(mentions("◎小林@华东分部 消息"), ["◎小林", "@华东分部"])
        XCTAssertEqual(mentions("◎事项一 请 @小林 确认"), ["@小林"])
        XCTAssertTrue(mentions("◎alice@example.com").isEmpty)
    }

    func testLeadingMentionBeforeColonIsNotAQuoteSender() {
        let hits = SensitiveEntityScanner.matchChatTextEntities(
            in: "│ ＠ 小林@华东分部：收到",
            enabledKinds: [.chatMentions, .chatNicknames]
        )
        XCTAssertEqual(hits.map(\.kind), [.chatMentions, .chatMentions])
        XCTAssertEqual(hits.map(\.match), ["＠ 小林", "@华东分部"])
    }

    func testExcludesEmailsSSHIdentifiersBroadcastsAndSenderSuffixes() {
        let text = """
        user@example.com user＠example.com ｕｓｅｒ＠ｅｘａｍｐｌｅ．ｃｏｍ sk-ssh-ed25519@openssh.com
        ＠ 所有人 @ ALL ﹫everyone ＠ｈｅｒｅ
        小林＠华东分部：@ 小赵 确认
        """
        XCTAssertEqual(mentions(text), ["@ 小赵"])
    }
}
