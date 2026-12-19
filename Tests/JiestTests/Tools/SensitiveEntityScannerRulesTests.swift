import AppKit
import XCTest
@testable import Jiest

final class SensitiveEntityScannerRulesTests: XCTestCase {
    private let allKinds = Set(SensitiveEntityKind.allCases)

    func testPhoneMatchesMainlandMobileBoundedByNonDigits() {
        let hits = SensitiveEntityScanner.matchTextEntities(
            in: "联系人13800138000。a13912345678 12800138000 013800138000 138001380001",
            enabledKinds: allKinds
        ).filter { $0.kind == .phone }.map { $0.match }

        XCTAssertEqual(hits, ["13800138000", "13912345678"])
    }

    func testIDCardIsSixDigitsPlusBirthdayPlusFourDigits() {
        let hits = SensitiveEntityScanner.matchTextEntities(
            in: "证110101199003078515号 320106198506151234 110101200002298515 110101199013078515 110101199002308515 1101011990030785150 11010119900230851X",
            enabledKinds: allKinds
        ).filter { $0.kind == .idCard }.map { $0.match }

        XCTAssertEqual(hits, ["110101199003078515", "320106198506151234", "110101200002298515"])
    }

    func testAddressRequiresMultipleAdministrativeMarkers() {
        let samples = [
            "我住在浙江省杭州市西湖区文三路100号",
            "收货地址：广东省深圳市南山区科技园科苑路15号",
            "广西壮族自治区南宁市青秀区",
            "李家村3组",
            "3栋2单元801号",
            "订单号12345",
            "超市打折",
            "北京市发布了杭州市的通知",
            "我知道这件事"
        ]
        let hits = samples.flatMap { sample in
            SensitiveEntityScanner.matchTextEntities(in: sample, enabledKinds: [.address])
                .filter { $0.kind == .address }
                .map { $0.match }
        }

        XCTAssertTrue(hits.contains("浙江省杭州市西湖区文三路100号"))
        XCTAssertTrue(hits.contains("广东省深圳市南山区科技园科苑路15号"))
        XCTAssertTrue(hits.contains("广西壮族自治区南宁市"))
        XCTAssertTrue(hits.contains("李家村3组"))
        XCTAssertTrue(hits.contains("3栋2单元801号"))
        XCTAssertFalse(hits.contains { $0.contains("订单号") })
        XCTAssertFalse(hits.contains { $0.contains("超市") })
        XCTAssertFalse(hits.contains { $0.contains("发布了") })
        XCTAssertFalse(hits.contains { $0.contains("知道") })
    }

    func testPrivateKeyLinesBeforeAndAfterBeginHeader() {
        let body = String(repeating: "A", count: 64)
        let unrelated = String(repeating: "B", count: 64)
        let text = """
        \(body)
        \(body)
        -----BEGIN RSA PRIVATE KEY-----
        \(body)
        \(String(repeating: "C", count: 44))=
        -----END RSA PRIVATE KEY-----
        \(unrelated)
        """
        let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.privateKey])
            .filter { $0.kind == .privateKey }
            .map { $0.match }

        XCTAssertEqual(hits.filter { $0 == body }.count, 3)
        XCTAssertFalse(hits.contains("-----BEGIN RSA PRIVATE KEY-----"))
        XCTAssertTrue(hits.contains(String(repeating: "C", count: 44) + "="))
        XCTAssertFalse(hits.contains("-----END RSA PRIVATE KEY-----"))
        XCTAssertFalse(hits.contains(unrelated))
    }

    func testPrivateKeyLinesBeforeEndFooterWithoutBeginHeader() {
        let body = String(repeating: "E", count: 64)
        let tail = String(repeating: "F", count: 32) + "=="
        let unrelated = String(repeating: "G", count: 64)
        let text = """
        \(body)
        \(body)
        \(tail)
        ----END PRIVATE KEY----
        \(unrelated)
        """
        let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.privateKey])
            .filter { $0.kind == .privateKey }
            .map { $0.match }

        XCTAssertEqual(hits.filter { $0 == body }.count, 2)
        XCTAssertTrue(hits.contains(tail))
        XCTAssertFalse(hits.contains("----END PRIVATE KEY----"))
        XCTAssertFalse(hits.contains(unrelated))
    }

    func testDisabledKindsAreNotDetected() {
        let text = "13800138000 110101199003078515 浙江省杭州市文三路100号"
        let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.email])
        XCTAssertTrue(hits.isEmpty)
    }

    func testCustomRuleCaseFlagOverridesAndBackreferences() {
        var rule = CustomRedactionRule(name: "Project", pattern: " Orchid \n")
        func matches(_ text: String) -> [String] {
            SensitiveEntityScanner.matchTextEntities(
                in: text, enabledKinds: [], customRegexPatterns: [rule.effectivePattern]
            ).map(\.match)
        }

        XCTAssertEqual(rule.effectivePattern, "(?i)Orchid")
        XCTAssertEqual(matches("ORCHID Orchid"), ["ORCHID", "Orchid"])
        rule.isCaseInsensitive = false
        XCTAssertEqual(rule.effectivePattern, "Orchid")
        XCTAssertEqual(matches("ORCHID Orchid"), ["Orchid"])
        rule.isCaseInsensitive = true
        rule.pattern = "(?-i)Orchid"
        XCTAssertEqual(matches("ORCHID Orchid"), ["Orchid"])
        rule.pattern = #"(\w+)\s+\1"#
        XCTAssertEqual(matches("Orchid ORCHID"), ["Orchid ORCHID"])
    }

    func testCustomKeywordsMatchLiteralSubstringsWithBuiltInsDisabled() {
        let hits = SensitiveEntityScanner.matchTextEntities(
            in: "banner A+B aab 13800138000", enabledKinds: [],
            customKeywords: ["ANN", "", "  \n", "a+b"]
        )
        XCTAssertEqual(hits.map(\.match), ["ann", "A+B"])
        XCTAssertTrue(hits.allSatisfy { $0.kind == .apiKey })
    }

    func testCustomRuleValidationRejectsBlankInvalidOrEmptyMatches() {
        var rule = CustomRedactionRule(name: " \n", pattern: "\t")
        XCTAssertEqual(rule.patternValidationError, L10n.tr("preferences.privacy.rules.error.empty_name"))
        rule.name = "Test"
        XCTAssertEqual(rule.effectivePattern, "")
        XCTAssertEqual(rule.patternValidationError, L10n.tr("preferences.privacy.rules.error.empty_pattern"))
        rule.pattern = "("
        XCTAssertNotNil(rule.patternValidationError)
        for pattern in [".*", #"\d*"#] {
            rule.pattern = pattern
            XCTAssertEqual(rule.patternValidationError, L10n.tr("preferences.privacy.rules.error.empty_match"))
        }
        rule.pattern = ".+"
        XCTAssertNil(rule.patternValidationError)
    }

    func testCustomRuleLengthLimitsExcludeImplicitCaseFlag() {
        var rule = CustomRedactionRule(
            name: String(repeating: "词", count: 40),
            pattern: String(repeating: "a", count: 512)
        )
        XCTAssertNil(rule.patternValidationError)
        rule.name += "词"
        XCTAssertEqual(rule.patternValidationError, L10n.tr("preferences.privacy.rules.error.too_long", 40))
        rule.name = "Test"
        rule.pattern += "a"
        XCTAssertEqual(rule.patternValidationError, L10n.tr("preferences.privacy.rules.error.too_long", 512))
    }

    func testScanLocatesCustomRegexAndKeywordWithBuiltInsDisabled() throws {
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 640, height: 240,
            lines: [
                ("SECRET", CGPoint(x: 40, y: 30), 40, .black),
                ("PROJECT", CGPoint(x: 340, y: 150), 40, .black)
            ]
        )
        let rule = CustomRedactionRule(name: "Project", pattern: "proj[a-z]+")
        let regions = try SensitiveEntityScanner.scan(
            in: image, config: AutoRedactionConfig(enabledKinds: []), primaryLanguage: "en-US",
            customRegexPatterns: [rule.effectivePattern], customKeywords: ["secret"]
        )
        XCTAssertTrue(regions.allSatisfy { $0.kind == .apiKey })
        let textAreas = [
            CGRect(x: 20, y: 10, width: 220, height: 85),
            CGRect(x: 320, y: 130, width: 245, height: 85)
        ]
        for area in textAreas {
            XCTAssertTrue(regions.contains { area.contains($0.imageBoundingBox) }, "No custom hit in \(area)")
        }
    }

    func testLegacyRedactionConfigGainsAddressAndPrivateKeyOnce() throws {
        let legacy = """
        {"enabledKinds":["email","phone","ipv4","ipv6","apiKey","jwt","creditCard","idCard","face"],"concealMode":"mosaic","concealIntensity":6}
        """
        let decoded = try JSONDecoder().decode(AutoRedactionConfig.self, from: Data(legacy.utf8))
        XCTAssertTrue(decoded.enabledKinds.contains(.address))
        XCTAssertTrue(decoded.enabledKinds.contains(.privateKey))

        let optedOut = try JSONDecoder().decode(
            AutoRedactionConfig.self,
            from: Data(#"{"enabledKinds":["email","phone"],"concealMode":"mosaic","concealIntensity":6,"kindSchema":1}"#.utf8)
        )
        XCTAssertFalse(optedOut.enabledKinds.contains(.address))
        XCTAssertFalse(optedOut.enabledKinds.contains(.privateKey))
        XCTAssertTrue(optedOut.enabledKinds.contains(.phone))
        XCTAssertFalse(optedOut.autoRedactOnCapture)

        let enabledCfg = AutoRedactionConfig(autoRedactOnCapture: true, enabledKinds: [.phone, .idCard], concealMode: .blur, concealIntensity: 7)
        let encoded = try JSONEncoder().encode(enabledCfg)
        let roundTripped = try JSONDecoder().decode(AutoRedactionConfig.self, from: encoded)
        XCTAssertTrue(roundTripped.autoRedactOnCapture)
        XCTAssertEqual(roundTripped.concealMode, .blur)
    }

    func testIndexGatewayUsesTheSamePhoneIDAddressAndPrivateKeyRules() {
        let body = String(repeating: "D", count: 64)
        let raw = """
        phone 13800138000 id 110101199003078515
        广东省深圳市南山区科技园15号
        \(body)
        -----BEGIN OPENSSH PRIVATE KEY-----
        \(body)
        -----END OPENSSH PRIVATE KEY-----
        """
        let redacted = OCRRedactionGateway.sanitizeForIndex(rawText: raw, policy: .redactHighRisk)
        XCTAssertFalse(redacted.displayText.contains("13800138000"))
        XCTAssertFalse(redacted.displayText.contains("110101199003078515"))
        XCTAssertFalse(redacted.displayText.contains("南山区科技园15号"))
        XCTAssertFalse(redacted.displayText.contains(body))
        XCTAssertTrue(redacted.displayText.contains("BEGIN OPENSSH PRIVATE KEY"))
        XCTAssertTrue(redacted.displayText.contains("[REDACTED_PHONE]"))
        XCTAssertTrue(redacted.displayText.contains("[REDACTED_ID]"))
        XCTAssertTrue(redacted.displayText.contains("[REDACTED_ADDRESS]"))
        XCTAssertTrue(redacted.displayText.contains("[REDACTED_KEY]"))
    }

    func testScanDetectsChineseAddressInMixedEnglishTerminalImageWhenPrimaryLanguageIsEnglish() throws {
        let width = 900
        let height = 160
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(calibratedWhite: 0.12, alpha: 1.0).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 22, weight: .regular),
            .foregroundColor: NSColor.white
        ]
        ("~ 重庆市丰都县董家镇公家场村2组" as NSString).draw(at: NSPoint(x: 20, y: 95), withAttributes: attrs)
        ("zsh: command not found: 重庆市丰都县董家镇公家场村2组" as NSString).draw(at: NSPoint(x: 20, y: 40), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        let cgImage = try XCTUnwrap(rep.cgImage)

        let regions = try SensitiveEntityScanner.scan(
            in: cgImage,
            config: AutoRedactionConfig(enabledKinds: [.address]),
            primaryLanguage: "en-US"
        )
        XCTAssertEqual(regions.count, 2, "Expected both mixed English/Chinese address lines to be detected")
        XCTAssertTrue(regions.allSatisfy { $0.kind == .address })
    }

    func testBirthdayMatchesSlashDashDotAndChineseDatesWithCalendarValidation() {
        let sample = """
        ➜  ~ 1992/10/26
        zsh: no such file or directory: 1992/10/26
        ➜  ~ 1992-10-26
        zsh: command not found: 1992-10-26
        birth 1992.02.29 and 1992年10月26日
        invalid 1993/02/29 and 1992-02-30 and mixed 1992/10-26
        """
        let hits = SensitiveEntityScanner.matchTextEntities(in: sample, enabledKinds: [.birthday]).map(\.match)
        XCTAssertEqual(hits, ["1992/10/26", "1992/10/26", "1992-10-26", "1992-10-26", "1992.02.29", "1992年10月26日"])
    }

    func testPartialPrivateKeyWithOCRDashesAndInterleavedSidebarRedactsOnlyKeyBody() {
        let text = """
        ---BEGIN PRIVATE KEY-—---
        证书锭
        MIG2AgEAMBAGByqGSM49AgEGBSuBBAAiBIGeMIGbAgEBBDC
        1UWXeerSU1G46D33T
        gongy
        下载
        hveepVVRL5r+nutwj01gksj5qGnDvbP15gd/8IL6xCiroWC
        hZANiAAQS1PUWLYNT
        -----BEGIN CERTIFICATE-----
        MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A
        """
        let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(hits, [
            "MIG2AgEAMBAGByqGSM49AgEGBSuBBAAiBIGeMIGbAgEBBDC",
            "1UWXeerSU1G46D33T",
            "hveepVVRL5r+nutwj01gksj5qGnDvbP15gd/8IL6xCiroWC",
            "hZANiAAQS1PUWLYNT"
        ])
    }

    func testPrivateKeyBodyToleratesMinorOCRSpaceAndMisreadCharAndShortWrappedTail() {
        let text = """
        -----BEGIN PRIVATE KEY-----
        30/c6MOLDCjUhYwbRL35HhGk2tS4LYpnPZN1eNwa7Blxmhy
        30/c6M OLDCjUhYwbRL35HhGk2tS4LYpnPZN1eNwa7Blxmhy
        30/c6MOLDCjUhYwbRL35HhGk|tS4LYpnPZN1eNwa7Blxmhy
        hZANiAAQ
        -----END PRIVATE KEY-----
        """
        let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(hits.count, 4)
        XCTAssertFalse(hits.contains("-----BEGIN PRIVATE KEY-----"))
        XCTAssertFalse(hits.contains("-----END PRIVATE KEY-----"))
    }
}
