import CoreGraphics
import Foundation
import XCTest
@testable import Jiest

final class ChatRedactionDetectorsTests: XCTestCase {

    // MARK: - Helpers

    private func makeChatTextFixture() -> String {
        """
        春雪 AI 社区 (467)
        @Jasmine_Tang 这几张展期的OV签发下，DCV、OV全部绿的
        蓝剑波@公钥重庆: @Alvin.Wang 缓存优化的改动发布了吗？
        SHECA-证书产品-唐佳辉：都签发了
        """
    }

    private func matches(
        in text: String,
        enabledKinds: Set<SensitiveEntityKind>
    ) -> [(kind: SensitiveEntityKind, match: String)] {
        SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: enabledKinds)
    }

    private func makeSyntheticDarkChatImage(
        width: Int = 800,
        height: Int = 1000
    ) throws -> (
        image: CGImage,
        leftAvatarRectsTopLeft: [CGRect],
        rightAvatarRectsTopLeft: [CGRect],
        mediaCardRectTopLeft: CGRect
    ) {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw NSError(
                domain: "ChatRedactionDetectorsTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"]
            )
        }

        func toCG(_ rect: CGRect) -> CGRect {
            CGRect(
                x: rect.origin.x,
                y: CGFloat(height) - rect.origin.y - rect.size.height,
                width: rect.size.width,
                height: rect.size.height
            )
        }

        // Dark mode chat canvas (#191919).
        context.setFillColor(red: 25.0 / 255.0, green: 25.0 / 255.0, blue: 25.0 / 255.0, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        func drawAvatar(topLeftRect: CGRect, colors: [(CGFloat, CGFloat, CGFloat)]) {
            let rect = toCG(topLeftRect)
            let path = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            context.saveGState()
            context.addPath(path)
            context.clip()

            let stripeHeight = rect.height / CGFloat(colors.count)
            for (index, rgb) in colors.enumerated() {
                context.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1.0)
                context.fill(
                    CGRect(
                        x: rect.minX,
                        y: rect.minY + CGFloat(index) * stripeHeight,
                        width: rect.width,
                        height: stripeHeight + 1
                    )
                )
            }

            context.setFillColor(red: 0.96, green: 0.96, blue: 0.98, alpha: 0.85)
            context.fillEllipse(in: rect.insetBy(dx: 12, dy: 12))
            context.restoreGState()
        }

        let leftAvatars: [CGRect] = [
            CGRect(x: 20, y: 120, width: 42, height: 42),
            CGRect(x: 20, y: 240, width: 42, height: 42),
            CGRect(x: 20, y: 560, width: 42, height: 42)
        ]

        let rightAvatars: [CGRect] = [
            CGRect(x: 738, y: 180, width: 42, height: 42),
            CGRect(x: 738, y: 420, width: 42, height: 42),
            CGRect(x: 738, y: 700, width: 42, height: 42)
        ]

        let avatarPalettes: [[(CGFloat, CGFloat, CGFloat)]] = [
            [(0.90, 0.32, 0.25), (0.98, 0.72, 0.24), (0.20, 0.56, 0.88)],
            [(0.22, 0.72, 0.45), (0.95, 0.84, 0.30), (0.18, 0.38, 0.65)],
            [(0.62, 0.35, 0.82), (0.94, 0.48, 0.62), (0.28, 0.75, 0.84)]
        ]

        for (index, rect) in leftAvatars.enumerated() {
            drawAvatar(topLeftRect: rect, colors: avatarPalettes[index % avatarPalettes.count])
        }
        for (index, rect) in rightAvatars.enumerated() {
            drawAvatar(topLeftRect: rect, colors: avatarPalettes[(index + 1) % avatarPalettes.count])
        }

        // Subtle dark-gray message bubbles next to left avatars.
        context.setFillColor(red: 44.0 / 255.0, green: 44.0 / 255.0, blue: 44.0 / 255.0, alpha: 1.0)
        for rect in leftAvatars {
            let bubbleTopLeft = CGRect(x: rect.maxX + 12, y: rect.minY + 4, width: 170, height: 34)
            let bubblePath = CGPath(roundedRect: toCG(bubbleTopLeft), cornerWidth: 6, cornerHeight: 6, transform: nil)
            context.addPath(bubblePath)
            context.fillPath()
        }

        // Large colorful video/media thumbnail card (260x180 at x=72) resembling 《葡萄成熟时》.
        let mediaCardTopLeft = CGRect(x: 72, y: 330, width: 260, height: 180)
        let mediaCardCG = toCG(mediaCardTopLeft)
        let mediaPath = CGPath(roundedRect: mediaCardCG, cornerWidth: 8, cornerHeight: 8, transform: nil)
        context.saveGState()
        context.addPath(mediaPath)
        context.clip()

        let cardBands: [(CGFloat, CGFloat, CGFloat)] = [
            (0.24, 0.36, 0.18),
            (0.68, 0.45, 0.22),
            (0.88, 0.82, 0.65),
            (0.56, 0.28, 0.32),
            (0.30, 0.48, 0.36),
            (0.92, 0.72, 0.28)
        ]
        let bandHeight = mediaCardCG.height / CGFloat(cardBands.count)
        for (index, rgb) in cardBands.enumerated() {
            context.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1.0)
            context.fill(
                CGRect(
                    x: mediaCardCG.minX,
                    y: mediaCardCG.minY + CGFloat(index) * bandHeight,
                    width: mediaCardCG.width,
                    height: bandHeight + 1
                )
            )
        }
        context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.9)
        context.fill(CGRect(x: mediaCardCG.minX + 36, y: mediaCardCG.midY - 10, width: 188, height: 20))
        context.restoreGState()

        guard let image = context.makeImage() else {
            throw NSError(
                domain: "ChatRedactionDetectorsTests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImage from CGContext"]
            )
        }

        return (image, leftAvatars, rightAvatars, mediaCardTopLeft)
    }

    // MARK: - 1. Defaults and migration

    func testChatRedactionKindsAreEnabledByDefaultAndCanBeDisabled() {
        let defaults = AutoRedactionConfig.defaultEnabledKinds
        let chatKinds: Set<SensitiveEntityKind> = [.chatNicknames, .chatAvatars, .chatMentions]
        XCTAssertTrue(defaults.isSuperset(of: chatKinds))

        let text = makeChatTextFixture()
        let hits = matches(in: text, enabledKinds: defaults)
        XCTAssertTrue(hits.contains { $0.kind == .chatNicknames })
        XCTAssertTrue(hits.contains { $0.kind == .chatMentions })
        let disabled = matches(in: text, enabledKinds: defaults.subtracting(chatKinds))
        XCTAssertFalse(disabled.contains { chatKinds.contains($0.kind) })
    }

    func testLegacyDefaultsGainChatKindsOnceWithoutChangingIndividualSelections() throws {
        func migrate(_ kinds: Set<SensitiveEntityKind>) throws -> AutoRedactionConfig {
            let data = try JSONSerialization.data(withJSONObject: [
                "kindSchema": 3, "enabledKinds": kinds.map(\.rawValue), "autoRedactOnCapture": true
            ])
            return try JSONDecoder().decode(AutoRedactionConfig.self, from: data)
        }
        let core = Set(SensitiveEntityGroup.core.kinds)
        for original in [core, core.union([.officialSeals, .qrAndBarcode])] {
            var upgraded = try migrate(original)
            XCTAssertTrue(upgraded.autoRedactOnCapture)
            XCTAssertEqual(upgraded.enabledKinds, original.union([.chatNicknames, .chatAvatars, .chatMentions]))
            upgraded.enabledKinds = original
            let saved = try JSONEncoder().encode(upgraded)
            XCTAssertEqual(try JSONDecoder().decode(AutoRedactionConfig.self, from: saved), upgraded)
        }
        for selected in [core.union([.chatAvatars]), [.email], []] {
            XCTAssertEqual(try migrate(selected).enabledKinds, selected)
        }
    }

    func testImageScanRespectsIndependentChatSelectionsAndKeepsEdgeMasksOnCanvas() throws {
        let left = CGRect(x: 30, y: 75, width: 88, height: 88)
        let right = CGRect(x: 932, y: 295, width: 68, height: 88)
        let blue = BSColor(red: 0.15, green: 0.48, blue: 0.85)
        let gold = BSColor(red: 0.98, green: 0.75, blue: 0.21)
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 1000, height: 500, lines: [
                ("Nova.Lee", CGPoint(x: 140, y: 79), 27, .black),
                ("@Taylor", CGPoint(x: 164, y: 154), 32, .black),
                ("Received", CGPoint(x: 700, y: 315), 32, .black),
                ("Nova.Lee  Please confirm", CGPoint(x: 476, y: 395), 26, .black)
            ],
            coloredRects: [left, right].flatMap { [($0, blue), ($0.insetBy(dx: 16, dy: 16), gold)] }
        )
        func scan(_ kinds: Set<SensitiveEntityKind>) throws -> [SensitiveRegion] {
            try SensitiveEntityScanner.scan(
                in: image, config: AutoRedactionConfig(enabledKinds: kinds), primaryLanguage: "en-US"
            )
        }
        let names = try scan([.chatNicknames])
        XCTAssertTrue(names.allSatisfy { $0.kind == .chatNicknames })
        XCTAssertTrue(names.contains { $0.imageBoundingBox.contains(CGPoint(x: 193, y: 95)) })
        XCTAssertTrue(names.contains { $0.imageBoundingBox.contains(CGPoint(x: 523, y: 410)) })
        XCTAssertFalse(names.contains { $0.imageBoundingBox.contains(CGPoint(x: 685, y: 410)) })
        let mentions = try scan([.chatMentions])
        XCTAssertEqual(mentions.map(\.kind), [.chatMentions])
        XCTAssertTrue(try XCTUnwrap(mentions.first).imageBoundingBox.contains(CGPoint(x: 209, y: 171)))
        XCTAssertTrue(try scan([.email]).isEmpty)

        let regions = try scan(AutoRedactionConfig.defaultEnabledKinds)
        XCTAssertEqual(regions.filter { $0.kind == .chatAvatars }.count, 2)
        let processing = CoreImageProcessingService()
        let renderer = CanvasRenderer(
            imageProcessing: processing, imageEncoding: MultiFormatImageEncodingService(imageProcessing: processing)
        )
        let output = try RedactionSnapshot.renderMasks(
            regions, on: ScreenshotDocument(baseImage: image, scaleFactor: 2), config: .init(), renderer: renderer
        ).image
        XCTAssertEqual(output.width, image.width)
        XCTAssertEqual(output.height, image.height)
        for box in [left, right] {
            XCTAssertGreaterThan(ToolsTestFixtures.meanAbsoluteError(between: image, and: output, in: box), 5)
        }
    }

    func testFormFieldsAndWindowTitlesAreNotChatSenders() throws {
        let image = ToolsTestFixtures.makeCoreTextImage(width: 800, height: 380, lines: [
            ("Inbox (15)", CGPoint(x: 32, y: 24), 31, .black),
            ("Shipping: Express", CGPoint(x: 70, y: 143), 32, .black)
        ])
        let regions = try SensitiveEntityScanner.scan(in: image, config: .init(), primaryLanguage: "en-US")
        XCTAssertTrue(regions.filter { SensitiveEntityKind.chatKinds.contains($0.kind) }.isEmpty)
    }

    // MARK: - 2. Message-Body @ Mentions

    func testMessageBodyMentionsMatchExpectedHandles() {
        let enabled: Set<SensitiveEntityKind> = [.chatMentions]

        let ovLine = "@Jasmine_Tang 这几张展期的OV签发下，DCV、OV全部绿的"
        let ovMatches = matches(in: ovLine, enabledKinds: enabled)
            .filter { $0.kind == .chatMentions }
            .map(\.match)
        XCTAssertTrue(ovMatches.contains("@Jasmine_Tang"), "Expected @Jasmine_Tang in \(ovMatches)")

        let otherCases: [(text: String, expected: String)] = [
            ("请 @Alvin.Wang 确认发布状态", "@Alvin.Wang"),
            ("麻烦 @张三 跟进一下", "@张三"),
            ("回复 @途 收到了", "@途")
        ]

        for item in otherCases {
            let found = matches(in: item.text, enabledKinds: enabled)
                .filter { $0.kind == .chatMentions }
                .map(\.match)
            XCTAssertTrue(
                found.contains(item.expected),
                "Expected \(item.expected) in '\(item.text)', got: \(found)"
            )
        }
    }

    func testMessageBodyMentionsExcludeEmailsAndBroadcastTags() {
        let enabled: Set<SensitiveEntityKind> = [.chatMentions]

        let excludedInputs = [
            "alice@example.com",
            "sk-ssh-ed25519@openssh.com",
            "@所有人 请查收通知",
            "@all please review",
            "@here server restart in 5m",
            "@channel deploy complete"
        ]

        for input in excludedInputs {
            let found = matches(in: input, enabledKinds: enabled)
                .filter { $0.kind == .chatMentions }
                .map(\.match)
            XCTAssertTrue(
                found.isEmpty,
                "Expected no .chatMentions matches for '\(input)', got: \(found)"
            )
        }
    }

    // MARK: - 3. Quote-Block Sender Nickname + @ Mention

    func testQuoteBlockSenderAndMention() {
        let enabled: Set<SensitiveEntityKind> = [.chatNicknames, .chatMentions]

        let alvinQuote = "蓝剑波@公钥重庆: @Alvin.Wang 缓存优化的改动发布了吗？"
        let alvinResults = matches(in: alvinQuote, enabledKinds: enabled)
        let alvinNicknames = alvinResults.filter { $0.kind == .chatNicknames }.map(\.match)
        let alvinMentions = alvinResults.filter { $0.kind == .chatMentions }.map(\.match)

        XCTAssertTrue(alvinNicknames.contains("蓝剑波@公钥重庆"), "Got nicknames: \(alvinNicknames)")
        XCTAssertTrue(alvinMentions.contains("@Alvin.Wang"), "Got mentions: \(alvinMentions)")
        XCTAssertFalse(
            alvinMentions.contains("@公钥重庆"),
            "Sender company suffix @公钥重庆 must not be detected as a mention: \(alvinMentions)"
        )

        let jasmineQuote = "蓝剑波@公钥重庆: @Jasmine_Tang 这几张展期的OV签发下"
        let jasmineResults = matches(in: jasmineQuote, enabledKinds: enabled)
        let jasmineNicknames = jasmineResults.filter { $0.kind == .chatNicknames }.map(\.match)
        let jasmineMentions = jasmineResults.filter { $0.kind == .chatMentions }.map(\.match)

        XCTAssertTrue(jasmineNicknames.contains("蓝剑波@公钥重庆"), "Got nicknames: \(jasmineNicknames)")
        XCTAssertTrue(jasmineMentions.contains("@Jasmine_Tang"), "Got mentions: \(jasmineMentions)")
        XCTAssertFalse(
            jasmineMentions.contains("@公钥重庆"),
            "Sender company suffix @公钥重庆 must not be detected as a mention: \(jasmineMentions)"
        )
    }

    func testQuoteBlockFullWidthColonSender() {
        let enabled: Set<SensitiveEntityKind> = [.chatNicknames]
        let quote = "SHECA-证书产品-唐佳辉：都签发了"

        let nicknames = matches(in: quote, enabledKinds: enabled)
            .filter { $0.kind == .chatNicknames }
            .map(\.match)

        XCTAssertTrue(
            nicknames.contains("SHECA-证书产品-唐佳辉"),
            "Expected full-width colon quote sender, got: \(nicknames)"
        )
    }

    func testNonChatColonLabelsAreNotMatchedAsQuoteSender() {
        let enabled: Set<SensitiveEntityKind> = [.chatNicknames]
        let nonChatLabels = [
            "key: [图片]",
            "原唱：陈奕迅",
            "https://order.imtrust.cn",
            "04:17"
        ]

        for label in nonChatLabels {
            let nicknames = matches(in: label, enabledKinds: enabled)
                .filter { $0.kind == .chatNicknames }
                .map(\.match)
            XCTAssertTrue(
                nicknames.isEmpty,
                "Expected no quote-sender nickname for '\(label)', got: \(nicknames)"
            )
        }
    }

    // MARK: - 4. Synthetic Dark-Mode Chat Avatar Detection

    func testDetectChatAvatarRegionsFindsGutterAvatarsAndIgnoresMediaCard() throws {
        let fixture = try makeSyntheticDarkChatImage(width: 800, height: 1000)
        let regions = SensitiveEntityScanner.detectChatAvatarRegions(in: fixture.image)

        XCTAssertGreaterThanOrEqual(
            regions.count,
            4,
            "Expected at least 4 of the 6 left/right avatars to be detected, got \(regions.count)"
        )

        let avatarBoxes = regions.map(\.imageBoundingBox)
        let leftHits = avatarBoxes.filter { $0.midX < 120 }
        let rightHits = avatarBoxes.filter { $0.midX > 680 }

        XCTAssertFalse(leftHits.isEmpty, "Expected left-gutter avatars to be detected")
        XCTAssertFalse(rightHits.isEmpty, "Expected right-gutter self avatars to be detected")

        let card = fixture.mediaCardRectTopLeft
        for box in avatarBoxes {
            XCTAssertLessThan(
                box.width,
                150,
                "Detected box too wide to be a chat avatar (likely media card): \(box)"
            )
            XCTAssertLessThan(
                box.height,
                120,
                "Detected box too tall to be a chat avatar (likely media card): \(box)"
            )
            XCTAssertFalse(
                card.contains(CGPoint(x: box.midX, y: box.midY)),
                "Large media card region must not be detected as an avatar: \(box)"
            )
        }
    }

    // MARK: - 5. Avatar-Anchored Nickname & Top-Bar Header Layout Detection

    func testDetectChatNicknamesAndHeadersMatchesScreenshotLayout() {
        let imageWidth: CGFloat = 1400
        let imageHeight: CGFloat = 1100

        let lines: [ChatOCRLine] = [
            ChatOCRLine(text: "春雪 AI 社区 (467)", pixelBox: CGRect(x: 24, y: 24, width: 220, height: 28)),
            ChatOCRLine(text: "途", pixelBox: CGRect(x: 78, y: 120, width: 20, height: 18)),
            ChatOCRLine(text: "我要是女人", pixelBox: CGRect(x: 84, y: 150, width: 96, height: 22)),
            ChatOCRLine(text: "@所有人", pixelBox: CGRect(x: 1290, y: 128, width: 78, height: 22)),
            ChatOCRLine(text: "04:17", pixelBox: CGRect(x: 680, y: 360, width: 44, height: 18)),
            ChatOCRLine(text: "群唯一 GPT年卡 plus用户", pixelBox: CGRect(x: 78, y: 398, width: 184, height: 18)),
            ChatOCRLine(text: "我就是废物点心", pixelBox: CGRect(x: 84, y: 428, width: 126, height: 22))
        ]

        let avatarBoxes: [CGRect] = [
            CGRect(x: 24, y: 120, width: 42, height: 42),
            CGRect(x: 24, y: 398, width: 42, height: 42)
        ]

        let layoutMatches = SensitiveEntityScanner.detectChatNicknamesAndHeaders(
            lines: lines,
            avatarBoxes: avatarBoxes,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )

        let nicknameMatches = layoutMatches.filter { $0.kind == .chatNicknames }
        let previews = nicknameMatches.map(\.preview)

        guard let headerMatch = nicknameMatches.first(where: { $0.preview.contains("春雪 AI 社区") }) else {
            return XCTFail("Expected top-bar header '春雪 AI 社区' to be detected, got: \(previews)")
        }
        XCTAssertFalse(
            headerMatch.preview.contains("(467)"),
            "Header match should exclude member count suffix '(467)', got: \(headerMatch.preview)"
        )
        XCTAssertGreaterThan(headerMatch.confidence, 0)
        if let sourceIndex = headerMatch.sourceLineIndex {
            XCTAssertEqual(sourceIndex, 0)
        }
        if let range = headerMatch.rangeInLine {
            let sliced = String(lines[0].text[range])
            XCTAssertEqual(sliced, "春雪 AI 社区")
        }

        XCTAssertTrue(
            nicknameMatches.contains(where: { $0.preview == "途" }),
            "Expected 1-char nickname '途' to be detected, got: \(previews)"
        )
        XCTAssertTrue(
            nicknameMatches.contains(where: { $0.preview == "群唯一 GPT年卡 plus用户" }),
            "Expected nickname '群唯一 GPT年卡 plus用户' to be detected, got: \(previews)"
        )

        let excludedPreviews = ["04:17", "@所有人", "我要是女人", "我就是废物点心"]
        for excluded in excludedPreviews {
            XCTAssertFalse(
                nicknameMatches.contains(where: { $0.preview.contains(excluded) }),
                "Expected '\(excluded)' NOT to be detected as a nickname, got: \(previews)"
            )
        }
    }
}
