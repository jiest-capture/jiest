import AppKit
import CoreText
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
        XCTAssertTrue(decoded.enabledKinds.contains(.birthday))
        XCTAssertTrue(decoded.enabledKinds.contains(.cardSecurityCode))

        let schema2WithCard = try JSONDecoder().decode(
            AutoRedactionConfig.self,
            from: Data(#"{"enabledKinds":["email","creditCard"],"concealMode":"mosaic","concealIntensity":6,"kindSchema":2}"#.utf8)
        )
        XCTAssertTrue(schema2WithCard.enabledKinds.contains(.cardSecurityCode))

        let schema3OptedOut = try JSONDecoder().decode(
            AutoRedactionConfig.self,
            from: Data(#"{"enabledKinds":["email","creditCard"],"concealMode":"mosaic","concealIntensity":6,"kindSchema":3}"#.utf8)
        )
        XCTAssertFalse(schema3OptedOut.enabledKinds.contains(.cardSecurityCode))

        let optedOut = try JSONDecoder().decode(
            AutoRedactionConfig.self,
            from: Data(#"{"enabledKinds":["email","phone"],"concealMode":"mosaic","concealIntensity":6,"kindSchema":1}"#.utf8)
        )
        XCTAssertFalse(optedOut.enabledKinds.contains(.address))
        XCTAssertFalse(optedOut.enabledKinds.contains(.privateKey))
        XCTAssertFalse(optedOut.enabledKinds.contains(.cardSecurityCode))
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

    func testScanDetectsPrivateKeyBodyInLeftColumnWhenCertificatePaneIsOnTheRight() throws {
        let width = 2100
        let height = 460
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
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 20, weight: .regular),
            .foregroundColor: NSColor.black
        ]
        let keyLines = [
            "-----BEGIN PRIVATE KEY-----",
            "MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQDLBwd",
            "Ly8X0kxhUsrFXejTM1gGHfmxtoi9K9terMi08jipIwkC/B/xsmrbs5b",
            "unMReM+bbDSeB7z+HiBp5scqW6GRCsnxcOZvZM9vAxSINj94RsQktfT",
            "ymT1n2KoqpiofoZA7bmMZ0IB+n8f9Ek0UUcdA09CF1Tk5HXMU20usAq",
            "-----END PRIVATE KEY-----"
        ]
        let certLines = [
            "-----BEGIN CERTIFICATE-----",
            "MIIGhTCCB02gAwIBAgIQBfP9jkGa5xI19PVpfCAGVjANBgkqhkiG9w0",
            "MQSwCQYDVQQGEwJVUzEYMBYGA1UECgwPU1NMIENvcnBvcmF0aW9uMSY",
            "BAQSFADBPWJAYDVQQD"
        ]
        for (index, line) in keyLines.enumerated() {
            (line as NSString).draw(
                at: NSPoint(x: 40, y: CGFloat(height) - 40 - CGFloat(index) * 36),
                withAttributes: attrs
            )
        }
        for (index, line) in certLines.enumerated() {
            (line as NSString).draw(
                at: NSPoint(x: 1150, y: CGFloat(height) - 40 - CGFloat(index) * 36),
                withAttributes: attrs
            )
        }
        NSGraphicsContext.restoreGraphicsState()
        let cgImage = try XCTUnwrap(rep.cgImage)

        let regions = try SensitiveEntityScanner.scan(
            in: cgImage,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        )
        let keyRegions = regions.filter { $0.kind == .privateKey }
        let leftRegions = keyRegions.filter { $0.imageBoundingBox.maxX < 1100 }
        let rightRegions = keyRegions.filter { $0.imageBoundingBox.minX > 1100 }
        XCTAssertEqual(leftRegions.count, 4, "Expected the four private-key body lines in the left column; got \(leftRegions.map(\.imageBoundingBox))")
        XCTAssertEqual(rightRegions.count, 3, "Expected the three certificate body lines in the right column; got \(rightRegions.map(\.imageBoundingBox))")
        XCTAssertEqual(keyRegions.count, 7, "Both columns must be redacted independently with zero cross-column bleeding: \(keyRegions.map(\.imageBoundingBox))")
        // Verify BEGIN/END headers are not redacted (top row y ~ 15..45, bottom row y ~ 195..225 in top-left coords)
        XCTAssertFalse(
            keyRegions.contains { $0.imageBoundingBox.minY < 45 },
            "BEGIN headers in both columns must stay unredacted: \(keyRegions.map(\.imageBoundingBox))"
        )
        XCTAssertFalse(
            keyRegions.contains { $0.imageBoundingBox.maxX >= 1100 && $0.imageBoundingBox.minX < 1100 },
            "No redaction box may span across the column gutter: \(keyRegions.map(\.imageBoundingBox))"
        )
    }

    func testScanRedactsClippedLastPrivateKeyLine() throws {
        let width = 2000
        let height = 560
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
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 20, weight: .regular),
            .foregroundColor: NSColor.black
        ]
        let csrLines = [
            "-----BEGIN CERTIFICATE REQUEST-----",
            "MIICRTCCASOCAQAWADCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCg",
            "gEBAMsTgFU2kWezEJj5LWFM+IYTZjTPPtV1GiA0G+C3PNxvtlW6EbMU83sFp3Ey5",
            "2Kbd9jE0ZpKWxtpm1/RzlpPBKgSXUzmnGyERkwypauphm1UVMLb51id31c6alc09",
            "ML3St/F"
        ]
        let keyLines = [
            "-----BEGIN PRIVATE KEY-----",
            "MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQDLBwd",
            "3TRV/Cbg6Ly8X0kxhUsrFXejTM1gGHfmxtoi9K9terMi08jipIwkC/B/xsmrbs5b",
            "pp8r4k5t8unMReM+bbDSeB7z+HiBp5scqW6GRCsnxcOZvZM9vAxSINj94RsQktfT",
            "XNOIUM2CrymT1n2KoqpiofoZA7bmMZ0IB+n8f9Ek0UUcdA09CF1Tk5HXMU20usAq",
            "whWf+DA"
        ]
        func draw(_ lines: [String], x: CGFloat, clipLastLine: Bool) {
            for (index, line) in lines.enumerated() {
                let y = CGFloat(height) - 50 - CGFloat(index) * 36
                if clipLastLine && index == lines.count - 1 {
                    NSGraphicsContext.saveGraphicsState()
                    // Keep only the upper part of the glyphs, like a text view clipped by its bottom edge.
                    NSRect(x: x - 4, y: y + 10, width: 800, height: 30).clip()
                    (line as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
                    NSGraphicsContext.restoreGraphicsState()
                } else {
                    (line as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
                }
            }
        }
        draw(csrLines, x: 40, clipLastLine: false)
        draw(keyLines, x: 1080, clipLastLine: true)
        NSGraphicsContext.restoreGraphicsState()
        let cgImage = try XCTUnwrap(rep.cgImage)

        let regions = try SensitiveEntityScanner.scan(
            in: cgImage,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        )
        let keyRegions = regions.filter { $0.kind == .privateKey }
        let leftCSRRegions = keyRegions.filter { $0.imageBoundingBox.maxX < 1000 }
        let rightKeyRegions = keyRegions.filter { $0.imageBoundingBox.minX > 1000 }
        XCTAssertEqual(leftCSRRegions.count, 4, "All four left-hand CSR body lines must be redacted independently: \(leftCSRRegions.map(\.imageBoundingBox))")
        XCTAssertEqual(rightKeyRegions.count, 5, "Four full body lines plus the clipped last private-key line must be redacted: \(rightKeyRegions.map(\.imageBoundingBox))")
        XCTAssertEqual(keyRegions.count, 9, "No redaction box may bleed across the column gutter: \(keyRegions.map(\.imageBoundingBox))")
        let clippedBand = CGRect(x: 1050, y: 195, width: 400, height: 50)
        XCTAssertTrue(
            rightKeyRegions.contains { $0.imageBoundingBox.intersects(clippedBand) },
            "Clipped last private-key line was not redacted: \(rightKeyRegions.map(\.imageBoundingBox))"
        )
        XCTAssertFalse(
            keyRegions.contains { $0.imageBoundingBox.minY < 50 },
            "BEGIN CERTIFICATE REQUEST and BEGIN PRIVATE KEY headers must stay unredacted: \(keyRegions.map(\.imageBoundingBox))"
        )
    }

    func testPrivateKeyHeaderToleratesOCRGarbageAndShortWrappedLines() {
        let body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS"
        let text = """
        I—---BEGIN PRIVATE KEY----
        \(body)
        daAwIE2
        \(body)
        QsV4H/Z
        \(body)
        -----END PRIVATE KEY-----
        """
        let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.privateKey])
            .filter { $0.kind == .privateKey }
            .map(\.match)
        XCTAssertEqual(hits, [body, "daAwIE2", body, "QsV4H/Z", body])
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
        let textWithCert = """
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
        let certHits = SensitiveEntityScanner.matchTextEntities(in: textWithCert, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(certHits, [
            "MIG2AgEAMBAGByqGSM49AgEGBSuBBAAiBIGeMIGbAgEBBDC",
            "1UWXeerSU1G46D33T",
            "hveepVVRL5r+nutwj01gksj5qGnDvbP15gd/8IL6xCiroWC",
            "hZANiAAQS1PUWLYNT",
            "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A"
        ])

        // Generic non-SSH BEGIN PUBLIC KEY still acts as a non-protected boundary.
        let textWithPublicKey = textWithCert.replacingOccurrences(
            of: "-----BEGIN CERTIFICATE-----",
            with: "-----BEGIN PUBLIC KEY-----"
        )
        let publicKeyHits = SensitiveEntityScanner.matchTextEntities(in: textWithPublicKey, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(publicKeyHits, [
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

    // MARK: - Synthetic Image Rendering Helpers

    private enum RenderedLineClip {
        case none
        /// Keep only the upper `fraction` of cap height (bottom-edge clipping).
        case keepTop(fraction: CGFloat)
        /// Keep only the lower `fraction` of cap height plus descenders (top-edge clipping).
        case keepBottom(fraction: CGFloat)
    }

    private struct RenderedTextSpec {
        let text: String
        let origin: CGPoint
        let font: NSFont
        let color: NSColor
        let clip: RenderedLineClip

        init(
            _ text: String,
            at origin: CGPoint,
            font: NSFont = .monospacedSystemFont(ofSize: 20, weight: .regular),
            color: NSColor = .black,
            clip: RenderedLineClip = .none
        ) {
            self.text = text
            self.origin = origin
            self.font = font
            self.color = color
            self.clip = clip
        }
    }

    private struct RenderedRectSpec {
        let rect: CGRect
        let fill: NSColor?
        let stroke: NSColor?
        let lineWidth: CGFloat

        init(rect: CGRect, fill: NSColor? = nil, stroke: NSColor? = nil, lineWidth: CGFloat = 1) {
            self.rect = rect
            self.fill = fill
            self.stroke = stroke
            self.lineWidth = lineWidth
        }
    }

    /// Renders synthetic text and UI rectangles in canonical top-left pixel coordinates and returns
    /// both the resulting `CGImage` and the visible top-left pixel rect of each rendered text line.
    private func renderSyntheticImage(
        width: Int,
        height: Int,
        background: NSColor,
        rects: [RenderedRectSpec] = [],
        lines: [RenderedTextSpec]
    ) throws -> (image: CGImage, lineRects: [CGRect]) {
        let ctx = ToolsTestFixtures.makeContext(width: width, height: height)
        ctx.setFillColor(background.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        for spec in rects {
            let cgRect = ToolsTestFixtures.cgRect(spec.rect, height: height)
            if let fill = spec.fill {
                ctx.setFillColor(fill.cgColor)
                ctx.fill(cgRect)
            }
            if let stroke = spec.stroke {
                ctx.setStrokeColor(stroke.cgColor)
                ctx.setLineWidth(spec.lineWidth)
                ctx.stroke(cgRect)
            }
        }

        ctx.textMatrix = .identity
        var lineRects: [CGRect] = []
        lineRects.reserveCapacity(lines.count)

        for spec in lines {
            let attrs: [NSAttributedString.Key: Any] = [
                kCTFontAttributeName as NSAttributedString.Key: spec.font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: spec.color.cgColor
            ]
            let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: spec.text, attributes: attrs))
            let lineWidth = max(4, CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil)))
            let ascender = spec.font.ascender
            let descender = spec.font.descender
            let capHeight = spec.font.capHeight

            let lineTopCG = CGFloat(height) - spec.origin.y
            let baselineCG = lineTopCG - ascender
            let capTopCG = baselineCG + capHeight
            let lineBottomCG = baselineCG + descender

            ctx.saveGState()
            let visibleTopLeftRect: CGRect
            switch spec.clip {
            case .none:
                visibleTopLeftRect = CGRect(
                    x: spec.origin.x,
                    y: spec.origin.y,
                    width: lineWidth,
                    height: ascender - descender
                )
            case .keepTop(let fraction):
                let cutYCG = capTopCG - capHeight * fraction
                let clipCG = CGRect(
                    x: spec.origin.x - 4,
                    y: cutYCG,
                    width: lineWidth + 8,
                    height: (lineTopCG + 6) - cutYCG
                )
                ctx.clip(to: clipCG)
                visibleTopLeftRect = CGRect(
                    x: spec.origin.x,
                    y: CGFloat(height) - capTopCG,
                    width: lineWidth,
                    height: capHeight * fraction
                )
            case .keepBottom(let fraction):
                let cutYCG = baselineCG + capHeight * fraction
                let clipCG = CGRect(
                    x: spec.origin.x - 4,
                    y: lineBottomCG - 6,
                    width: lineWidth + 8,
                    height: cutYCG - (lineBottomCG - 6)
                )
                ctx.clip(to: clipCG)
                visibleTopLeftRect = CGRect(
                    x: spec.origin.x,
                    y: CGFloat(height) - cutYCG,
                    width: lineWidth,
                    height: cutYCG - lineBottomCG
                )
            }

            ctx.textPosition = CGPoint(x: spec.origin.x, y: baselineCG)
            CTLineDraw(ctLine, ctx)
            ctx.restoreGState()
            lineRects.append(visibleTopLeftRect)
        }

        let image = try XCTUnwrap(ctx.makeImage())
        return (image, lineRects)
    }

    private func region(_ region: SensitiveRegion, matchesLineRect lineRect: CGRect) -> Bool {
        let expandedX = lineRect.insetBy(dx: -6, dy: 0)
        let inter = region.imageBoundingBox.intersection(expandedX)
        guard !inter.isNull && !inter.isEmpty else { return false }
        return inter.height >= min(2.0, lineRect.height * 0.35)
    }

    // MARK: - Dark-Theme Private Key with All Kinds Enabled

    func testScanDarkThemePrivateKeyWithAllKindsAcrossPrimaryLanguages() throws {
        let outerBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let boxBg = NSColor(srgbRed: 0.13, green: 0.16, blue: 0.21, alpha: 1.0)
        let boxBorder = NSColor(srgbRed: 0.25, green: 0.30, blue: 0.38, alpha: 1.0)
        let headingColor = NSColor(srgbRed: 0.90, green: 0.93, blue: 0.97, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.85, green: 0.89, blue: 0.94, alpha: 1.0)
        let headingFont = NSFont.systemFont(ofSize: 22, weight: .semibold)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)

        let bodyLines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "daAwIE2",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "QsV4H/Z",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "a4noBeP",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1x",
            "oallIEL",
            "Y2zA6bC0dE4fG8hJ2kL6mN0pQ4rS8tU2vW6xY0zA4bC8dE2fG6hJ0kL4m",
            "LM6DT03"
        ]

        let boxX: CGFloat = 60
        let boxY: CGFloat = 88
        let boxW: CGFloat = 1060
        let textX: CGFloat = 84
        let headerY: CGFloat = 112
        let pitch: CGFloat = 38
        let lastLineTopY = headerY + CGFloat(bodyLines.count) * pitch
        // Clip the bottom edge of the textarea right through the middle of `LM6DT03` (~55% visible).
        let boxBottomY = lastLineTopY + (monoFont.ascender - monoFont.capHeight) + monoFont.capHeight * 0.55

        var specs: [RenderedTextSpec] = [
            RenderedTextSpec("私钥 (Private Key)", at: CGPoint(x: boxX, y: 40), font: headingFont, color: headingColor),
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: textX, y: headerY), font: monoFont, color: codeColor)
        ]
        for (idx, line) in bodyLines.enumerated() {
            let y = headerY + CGFloat(idx + 1) * pitch
            let clip: RenderedLineClip = (idx == bodyLines.count - 1) ? .keepTop(fraction: 0.55) : .none
            specs.append(RenderedTextSpec(line, at: CGPoint(x: textX, y: y), font: monoFont, color: codeColor, clip: clip))
        }

        let (image, lineRects) = try renderSyntheticImage(
            width: 1190,
            height: 635,
            background: outerBg,
            rects: [
                RenderedRectSpec(
                    rect: CGRect(x: boxX, y: boxY, width: boxW, height: boxBottomY - boxY),
                    fill: boxBg,
                    stroke: boxBorder,
                    lineWidth: 1.5
                )
            ],
            lines: specs
        )

        let headingRect = lineRects[0]
        let beginRect = lineRects[1]
        let bodyRects = Array(lineRects[2...])
        XCTAssertEqual(bodyRects.count, 10)

        for language in ["en-US", "zh-Hans", "auto"] {
            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: allKinds),
                primaryLanguage: language
            )
            let keyRegions = regions.filter { $0.kind == .privateKey }

            for (idx, rect) in bodyRects.enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[\(language)] Missing redaction for Base64 line #\(idx + 1) (\(bodyLines[idx])) at \(rect); got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            XCTAssertFalse(
                regions.contains { region($0, matchesLineRect: headingRect) },
                "[\(language)] Heading '私钥 (Private Key)' must NOT be redacted"
            )
            XCTAssertFalse(
                regions.contains { region($0, matchesLineRect: beginRect) },
                "[\(language)] Header '-----BEGIN PRIVATE KEY-----' must NOT be redacted"
            )
            for keyRegion in keyRegions {
                XCTAssertTrue(
                    bodyRects.contains { region(keyRegion, matchesLineRect: $0) },
                    "[\(language)] Unexpected privateKey box outside the 10 Base64 lines: \(keyRegion.imageBoundingBox)"
                )
            }
        }
    }

    // MARK: - Combined Chinese Address + Private Key Image

    func testScanCombinedChineseAddressAndPrivateKeyUnderEnglishAndChineseLanguages() throws {
        let darkBg = NSColor(srgbRed: 0.11, green: 0.13, blue: 0.17, alpha: 1.0)
        let textColor = NSColor(srgbRed: 0.92, green: 0.94, blue: 0.97, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 36

        let keyBody = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1x"
        ]

        var specs: [RenderedTextSpec] = [
            RenderedTextSpec("联系地址：重庆市丰都县董家镇公家场村2组", at: CGPoint(x: 48, y: 44), font: monoFont, color: textColor),
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 48, y: 170), font: monoFont, color: textColor)
        ]
        for (idx, line) in keyBody.enumerated() {
            specs.append(RenderedTextSpec(line, at: CGPoint(x: 48, y: 170 + CGFloat(idx + 1) * pitch), font: monoFont, color: textColor))
        }
        specs.append(
            RenderedTextSpec("-----END PRIVATE KEY-----", at: CGPoint(x: 48, y: 170 + CGFloat(keyBody.count + 1) * pitch), font: monoFont, color: textColor)
        )

        let (image, lineRects) = try renderSyntheticImage(
            width: 1120,
            height: 440,
            background: darkBg,
            lines: specs
        )
        let addressRect = lineRects[0]
        let beginRect = lineRects[1]
        let bodyRects = Array(lineRects[2..<(2 + keyBody.count)])
        let endRect = lineRects[2 + keyBody.count]

        for language in ["en-US", "zh-Hans"] {
            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.address, .privateKey]),
                primaryLanguage: language
            )
            let addressRegions = regions.filter { $0.kind == .address }
            let keyRegions = regions.filter { $0.kind == .privateKey }

            XCTAssertTrue(
                addressRegions.contains { region($0, matchesLineRect: addressRect) },
                "[\(language)] Expected Chinese address to be detected alongside private key; got \(regions)"
            )
            for (idx, rect) in bodyRects.enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[\(language)] Expected private key line #\(idx + 1) to be detected; got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: beginRect) || region($0, matchesLineRect: endRect) },
                "[\(language)] BEGIN/END headers must not be redacted"
            )
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: addressRect) },
                "[\(language)] Chinese address must not be classified as privateKey"
            )
        }
    }

    // MARK: - Header/Footer Variations, Encrypted PEM, Escaping, Long Lines & Short Tails

    func testPrivateKeyHeaderVariationsSingleDashTruncatedPGPAndLongPrefixSuffix() {
        // Use non-DER-prefix Base64 lines so each case genuinely tests header matching
        // rather than passing via unanchored DER-prefix fallback.
        let body1 = "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z"
        let body2 = "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4noBeP"

        // 1. Single-dash and unicode-dash headers
        let singleDash = """
        -BEGIN PRIVATE KEY----
        \(body1)
        \(body2)
        -END PRIVATE KEY----
        """
        let singleDashHits = SensitiveEntityScanner.matchTextEntities(in: singleDash, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(singleDashHits, [body1, body2])

        let unicodeDash = """
        -BEGIN PRIVATE KEY-————
        \(body1)
        \(body2)
        """
        let unicodeDashHits = SensitiveEntityScanner.matchTextEntities(in: unicodeDash, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(unicodeDashHits, [body1, body2])

        // 2. Truncated header (`-BEGIN PRIVATE` followed by Base64)
        let truncated = """
        -BEGIN PRIVATE
        \(body1)
        \(body2)
        """
        let truncatedHits = SensitiveEntityScanner.matchTextEntities(in: truncated, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(truncatedHits, [body1, body2])

        // Truncated header followed by non-Base64 prose must NOT redact prose
        let truncatedNonKey = """
        -BEGIN PRIVATE
        This is a regular note about access controls
        """
        XCTAssertTrue(
            SensitiveEntityScanner.matchTextEntities(in: truncatedNonKey, enabledKinds: [.privateKey]).isEmpty
        )

        // 3. PGP private key block
        let pgp = """
        -----BEGIN PGP PRIVATE KEY BLOCK-----
        \(body1)
        \(body2)
        -----END PGP PRIVATE KEY BLOCK-----
        """
        let pgpHits = SensitiveEntityScanner.matchTextEntities(in: pgp, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(pgpHits, [body1, body2])

        // 4. Header with prefix > 4 chars (`"key": "-----BEGIN PRIVATE KEY-----`) and suffix > 4 chars (trailing `复制`)
        let prefixed = """
        "key": "-----BEGIN PRIVATE KEY-----
        \(body1)
        \(body2)
        -----END PRIVATE KEY-----"
        """
        let prefixedHits = SensitiveEntityScanner.matchTextEntities(in: prefixed, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(prefixedHits, [body1, body2])

        let suffixed = """
        -----BEGIN PRIVATE KEY-----      复制
        \(body1)
        \(body2)
        -----END PRIVATE KEY-----      下载
        """
        let suffixedHits = SensitiveEntityScanner.matchTextEntities(in: suffixed, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(suffixedHits, [body1, body2])
    }

    func testPrivateKeyEncryptedPEMWithMetadataAndBlankLine() {
        // Encrypted PEM bodies are ciphertext (no ASN.1 DER prefix), so this strictly tests
        // skipping `Proc-Type`, `DEK-Info`, and the separating blank line without aborting scan.
        let body1 = "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z"
        let body2 = "F8gH9iJ0kL1mN2oP3qR4sT5uV6wX7yZ8aB9cD0eF1gH2iJ3kL4mN5oP6qR7sT8uV"
        let encryptedPEM = """
        -----BEGIN RSA PRIVATE KEY-----
        Proc-Type: 4,ENCRYPTED
        DEK-Info: AES-128-CBC,0123456789ABCDEF0123456789ABCDEF

        \(body1)
        \(body2)
        -----END RSA PRIVATE KEY-----
        """

        let hits = SensitiveEntityScanner.matchTextEntities(in: encryptedPEM, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertTrue(hits.contains(body1), "Encrypted PEM body line 1 must be detected; got \(hits)")
        XCTAssertTrue(hits.contains(body2), "Encrypted PEM body line 2 must be detected; got \(hits)")
        XCTAssertFalse(hits.contains("-----BEGIN RSA PRIVATE KEY-----"))
        XCTAssertFalse(hits.contains("-----END RSA PRIVATE KEY-----"))

        let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: encryptedPEM, policy: .redactHighRisk)
        XCTAssertFalse(sanitized.displayText.contains(body1))
        XCTAssertFalse(sanitized.displayText.contains(body2))
        XCTAssertTrue(sanitized.displayText.contains("BEGIN RSA PRIVATE KEY"))
    }

    func testPrivateKeyJSONEscapingLongLinesAndShortTailLines() {
        // 1. JSON-escaped `\/` in Base64 body lines (non-DER-prefix so `\/` tolerance is strictly tested)
        let escapedBody1 = #"k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ\/bN5tQsV4H\/Z"#
        let escapedBody2 = #"QsV4H\/Za4noBeP\/k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3q"#
        let jsonSlashPEM = """
        -----BEGIN PRIVATE KEY-----
        \(escapedBody1)
        \(escapedBody2)
        -----END PRIVATE KEY-----
        """
        let slashHits = SensitiveEntityScanner.matchTextEntities(in: jsonSlashPEM, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(slashHits, [escapedBody1, escapedBody2])

        // 2. Single-line `\n`-escaped PEM (literal `\n`)
        let payloadA = "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t"
        let payloadB = #"QsV4H\/Z"#
        let singleLineJSON = #""private_key": "-----BEGIN PRIVATE KEY-----\n\#(payloadA)\n\#(payloadB)\n-----END PRIVATE KEY-----""#
        let singleLineHits = SensitiveEntityScanner.matchTextEntities(in: singleLineJSON, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertFalse(singleLineHits.isEmpty, "Single-line \\n-escaped PEM payload must be detected")
        XCTAssertTrue(singleLineHits.joined().contains(payloadA), "Expected payloadA in hits: \(singleLineHits)")
        XCTAssertFalse(singleLineHits.joined().contains("BEGIN PRIVATE KEY"), "BEGIN header must remain unredacted: \(singleLineHits)")
        XCTAssertFalse(singleLineHits.joined().contains("END PRIVATE KEY"), "END footer must remain unredacted: \(singleLineHits)")

        let (maskedSingleLine, maskedCount) = SensitiveEntityScanner.maskPrivateKeys(in: singleLineJSON)
        XCTAssertGreaterThan(maskedCount, 0)
        XCTAssertFalse(maskedSingleLine.contains(payloadA))
        XCTAssertTrue(maskedSingleLine.contains("-----BEGIN PRIVATE KEY-----"))
        XCTAssertTrue(maskedSingleLine.contains("-----END PRIVATE KEY-----"))

        // 3. Long Base64 lines (> 96 chars)
        let longLine = "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z"
            + "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4noBeP"
        XCTAssertGreaterThan(longLine.count, 96)
        let longLinePEM = """
        -----BEGIN PRIVATE KEY-----
        \(longLine)
        -----END PRIVATE KEY-----
        """
        let longHits = SensitiveEntityScanner.matchTextEntities(in: longLinePEM, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(longHits, [longLine])

        // 4. Short tail lines: `Q==`, `8A=`, `==`, `abcd==`, and 2-class 7-char `oallIEL`
        let standardBody = "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t"
        for shortTail in ["Q==", "8A=", "==", "abcd==", "oallIEL"] {
            let pem = """
            -----BEGIN PRIVATE KEY-----
            \(standardBody)
            \(shortTail)
            -----END PRIVATE KEY-----
            """
            let hits = SensitiveEntityScanner.matchTextEntities(in: pem, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertTrue(hits.contains(standardBody), "Missing body for tail '\(shortTail)'")
            XCTAssertTrue(hits.contains(shortTail), "Short tail '\(shortTail)' inside PEM block must be detected; got \(hits)")
        }

        // Sandwiched 2-class 7-char `oallIEL` without END footer
        let sandwiched = """
        -----BEGIN PRIVATE KEY-----
        \(standardBody)
        oallIEL
        k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t
        """
        let sandwichedHits = SensitiveEntityScanner.matchTextEntities(in: sandwiched, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertTrue(sandwichedHits.contains("oallIEL"), "Sandwiched 2-class 7-char 'oallIEL' must be detected; got \(sandwichedHits)")
    }

    func testScanSingleLineJSONEscapedPEMRedactsPayloadAndPreservesHeaders() throws {
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let text = #"-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\n-----END PRIVATE KEY-----"#
        let (image, lineRects) = try renderSyntheticImage(
            width: 1500,
            height: 120,
            background: .white,
            lines: [
                RenderedTextSpec(text, at: CGPoint(x: 40, y: 45), font: monoFont, color: .black)
            ]
        )
        let fullLineRect = lineRects[0]
        let regions = try SensitiveEntityScanner.scan(
            in: image,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        )
        let keyRegions = regions.filter { $0.kind == .privateKey }
        XCTAssertFalse(keyRegions.isEmpty, "Single-line \\n-escaped PEM payload must be redacted in image scan")

        // The redaction box should cover the interior Base64 payload without swallowing the BEGIN/END headers.
        let leftHeaderProbe = CGRect(x: fullLineRect.minX, y: fullLineRect.minY, width: 120, height: fullLineRect.height)
        let rightFooterProbe = CGRect(x: fullLineRect.maxX - 120, y: fullLineRect.minY, width: 120, height: fullLineRect.height)
        let middlePayloadProbe = CGRect(x: fullLineRect.midX - 80, y: fullLineRect.minY, width: 160, height: fullLineRect.height)

        XCTAssertTrue(
            keyRegions.contains { $0.imageBoundingBox.intersects(middlePayloadProbe) },
            "Middle Base64 payload was not covered: \(keyRegions.map(\.imageBoundingBox))"
        )
        XCTAssertFalse(
            keyRegions.contains { $0.imageBoundingBox.intersects(leftHeaderProbe) },
            "BEGIN header on single-line escaped PEM must stay unredacted: \(keyRegions.map(\.imageBoundingBox))"
        )
        XCTAssertFalse(
            keyRegions.contains { $0.imageBoundingBox.intersects(rightFooterProbe) },
            "END footer on single-line escaped PEM must stay unredacted: \(keyRegions.map(\.imageBoundingBox))"
        )
    }

    // MARK: - Clipped Top & Bottom Lines and Clipped BEGIN Header (Real Vision OCR + Pixel Fallback)

    func testScanClippedBottomPrivateKeyLineAt50PercentAnd20Percent() throws {
        let darkBg = NSColor(srgbRed: 0.11, green: 0.13, blue: 0.18, alpha: 1.0)
        let lightText = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 22, weight: .regular)
        let pitch: CGFloat = 38

        let fullLines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1x"
        ]
        let clippedBottomLine = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7LM6DT"

        for fraction in [CGFloat(0.50), CGFloat(0.20)] {
            var specs: [RenderedTextSpec] = [
                RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 60, y: 40), font: monoFont, color: lightText)
            ]
            for (idx, line) in fullLines.enumerated() {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 60, y: 40 + CGFloat(idx + 1) * pitch), font: monoFont, color: lightText))
            }
            specs.append(
                RenderedTextSpec(
                    clippedBottomLine,
                    at: CGPoint(x: 60, y: 40 + CGFloat(fullLines.count + 1) * pitch),
                    font: monoFont,
                    color: lightText,
                    clip: .keepTop(fraction: fraction)
                )
            )

            let (image, lineRects) = try renderSyntheticImage(
                width: 1120,
                height: 340,
                background: darkBg,
                lines: specs
            )
            let beginRect = lineRects[0]
            let bodyRects = Array(lineRects[1...fullLines.count])
            let clippedRect = lineRects[fullLines.count + 1]

            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            )
            let keyRegions = regions.filter { $0.kind == .privateKey }

            for (idx, rect) in bodyRects.enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[bottom clip \(Int(fraction * 100))%] Full body line #\(idx + 1) missing"
                )
            }
            XCTAssertTrue(
                keyRegions.contains { region($0, matchesLineRect: clippedRect) },
                "[bottom clip \(Int(fraction * 100))%] Clipped bottom line at \(clippedRect) was not redacted; got \(keyRegions.map(\.imageBoundingBox))"
            )
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: beginRect) },
                "[bottom clip \(Int(fraction * 100))%] BEGIN header must not be redacted"
            )

            // Also verify image-edge cropping at 20% visibility so the clipped strokes touch the image bottom edge.
            if fraction == 0.20 {
                let cropHeight = Int(ceil(clippedRect.maxY)) + 1
                let edgeCropped = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: cropHeight)))
                let edgeKeyRegions = try SensitiveEntityScanner.scan(
                    in: edgeCropped,
                    config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                    primaryLanguage: "en-US"
                ).filter { $0.kind == .privateKey }
                XCTAssertTrue(
                    edgeKeyRegions.contains { region($0, matchesLineRect: clippedRect) },
                    "[bottom image-edge 20%] Clipped bottom line touching image edge at \(clippedRect) was not redacted; got \(edgeKeyRegions.map(\.imageBoundingBox))"
                )
            }
        }
    }

    func testScanClippedTopPrivateKeyLineAt45PercentAnd20PercentWithEndFooter() throws {
        let darkBg = NSColor(srgbRed: 0.11, green: 0.13, blue: 0.18, alpha: 1.0)
        let lightText = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 22, weight: .regular)
        let pitch: CGFloat = 38

        let clippedTopLine = "Y2zA6bC0dE4fG8hJ2kL6mN0pQ4rS8tU2vW6xY0zA4bC8dE2fG6hJ0kL4m"
        let fullLines = [
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1x",
            "3TRV/Cbg6Ly8X0kxhUsrFXejTM1gGHfmxtoi9K9terMi08jipIwkC/B=="
        ]

        for fraction in [CGFloat(0.45), CGFloat(0.20)] {
            var specs: [RenderedTextSpec] = [
                RenderedTextSpec(clippedTopLine, at: CGPoint(x: 60, y: 40), font: monoFont, color: lightText, clip: .keepBottom(fraction: fraction))
            ]
            for (idx, line) in fullLines.enumerated() {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 60, y: 40 + CGFloat(idx + 1) * pitch), font: monoFont, color: lightText))
            }
            specs.append(
                RenderedTextSpec("-----END PRIVATE KEY-----", at: CGPoint(x: 60, y: 40 + CGFloat(fullLines.count + 1) * pitch), font: monoFont, color: lightText)
            )

            let (image, lineRects) = try renderSyntheticImage(
                width: 1120,
                height: 340,
                background: darkBg,
                lines: specs
            )
            let clippedRect = lineRects[0]
            let bodyRects = Array(lineRects[1...fullLines.count])
            let endRect = lineRects[fullLines.count + 1]

            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            )
            let keyRegions = regions.filter { $0.kind == .privateKey }

            XCTAssertTrue(
                keyRegions.contains { region($0, matchesLineRect: clippedRect) },
                "[top clip \(Int(fraction * 100))%] Clipped top line at \(clippedRect) was not redacted; got \(keyRegions.map(\.imageBoundingBox))"
            )
            for (idx, rect) in bodyRects.enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[top clip \(Int(fraction * 100))%] Full body line #\(idx + 1) missing"
                )
            }
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: endRect) },
                "[top clip \(Int(fraction * 100))%] END footer must not be redacted"
            )

            // Also verify image-edge cropping at 20% visibility so the clipped strokes touch y = 0.
            if fraction == 0.20 {
                let cropTop = floor(clippedRect.minY)
                let cropRect = CGRect(x: 0, y: cropTop, width: CGFloat(image.width), height: CGFloat(image.height) - cropTop)
                let edgeCropped = try XCTUnwrap(image.cropping(to: cropRect))
                let shiftedClippedRect = clippedRect.offsetBy(dx: 0, dy: -cropTop)
                let edgeKeyRegions = try SensitiveEntityScanner.scan(
                    in: edgeCropped,
                    config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                    primaryLanguage: "en-US"
                ).filter { $0.kind == .privateKey }
                XCTAssertTrue(
                    edgeKeyRegions.contains { region($0, matchesLineRect: shiftedClippedRect) },
                    "[top image-edge 20%] Clipped top line touching image top edge at \(shiftedClippedRect) was not redacted; got \(edgeKeyRegions.map(\.imageBoundingBox))"
                )
            }
        }
    }

    func testScanClippedBeginHeaderAt50PercentStillRedactsBodyBelow() throws {
        let darkBg = NSColor(srgbRed: 0.11, green: 0.13, blue: 0.18, alpha: 1.0)
        let lightText = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 22, weight: .regular)
        let pitch: CGFloat = 38

        let pkcs8BodyLines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1x"
        ]
        // Also test non-DER-prefix Base64 body lines below clipped BEGIN header so the test proves
        // clipped-header/divider handling works even without an ASN.1 DER prefix.
        let nonDERBodyLines = [
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1x",
            "Y2zA6bC0dE4fG8hJ2kL6mN0pQ4rS8tU2vW6xY0zA4bC8dE2fG6hJ0kL4m"
        ]

        for (label, bodyLines) in [("PKCS#8", pkcs8BodyLines), ("Non-DER body", nonDERBodyLines)] {
            var specs: [RenderedTextSpec] = [
                RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 60, y: 36), font: monoFont, color: lightText, clip: .keepBottom(fraction: 0.50))
            ]
            for (idx, line) in bodyLines.enumerated() {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 60, y: 36 + CGFloat(idx + 1) * pitch), font: monoFont, color: lightText))
            }

            let (image, lineRects) = try renderSyntheticImage(
                width: 1120,
                height: 290,
                background: darkBg,
                lines: specs
            )
            let bodyRects = Array(lineRects[1...])

            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            )
            let keyRegions = regions.filter { $0.kind == .privateKey }

            for (idx, rect) in bodyRects.enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[\(label)] Body line #\(idx + 1) below clipped BEGIN header was not redacted; got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
        }
    }

    // MARK: - Unanchored Middle-of-Key Scroll (PKCS#8, OpenSSH, and Labeled Block)

    func testUnanchoredMiddleOfKeyBlocksRedactedForPKCS8OpenSSHAndPrivateKeyLabel() throws {
        let pkcs8Lines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwSdaAwIE2",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4noBeP",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1xoallIEL"
        ]
        let opensshLines = [
            "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtz",
            "c2gtZWQyNTUxOQAAACB4aBcDeFgHiJkLmNoPqRsTuVwXyZ0123456789+/ABCD==",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4noBeP"
        ]
        let middleLines = [
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4noBeP",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1xoallIEL",
            "Y2zA6bC0dE4fG8hJ2kL6mN0pQ4rS8tU2vW6xY0zA4bC8dE2fG6hJ0kL4mLM6DT03"
        ]

        // 1. Text-level checks
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: pkcs8Lines.joined(separator: "\n"), enabledKinds: [.privateKey]).map(\.match),
            pkcs8Lines
        )
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: opensshLines.joined(separator: "\n"), enabledKinds: [.privateKey]).map(\.match),
            opensshLines
        )
        let labeledText = (["私钥 (Private Key)"] + middleLines).joined(separator: "\n")
        let labeledHits = SensitiveEntityScanner.matchTextEntities(in: labeledText, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(labeledHits, middleLines)

        // 2. Real Vision OCR image checks
        let darkBg = NSColor(srgbRed: 0.11, green: 0.13, blue: 0.18, alpha: 1.0)
        let lightText = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let headingFont = NSFont.systemFont(ofSize: 22, weight: .semibold)
        let pitch: CGFloat = 36

        for (label, heading, lines) in [
            ("PKCS#8", nil as String?, pkcs8Lines),
            ("OpenSSH", nil as String?, opensshLines),
            ("Labeled Middle", "私钥 (Private Key)" as String?, middleLines)
        ] {
            var specs: [RenderedTextSpec] = []
            var y: CGFloat = 44
            if let heading {
                specs.append(RenderedTextSpec(heading, at: CGPoint(x: 48, y: y), font: headingFont, color: lightText))
                y += 46
            }
            let bodyStartIndex = specs.count
            for (idx, line) in lines.enumerated() {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 48, y: y + CGFloat(idx) * pitch), font: monoFont, color: lightText))
            }

            let (image, lineRects) = try renderSyntheticImage(
                width: 1180,
                height: 300,
                background: darkBg,
                lines: specs
            )
            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            )
            let keyRegions = regions.filter { $0.kind == .privateKey }

            for (idx, rect) in lineRects[bodyStartIndex...].enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[\(label)] Unanchored key line #\(idx + 1) was not redacted; got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            if heading != nil {
                XCTAssertFalse(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[0]) },
                    "[\(label)] Heading '私钥 (Private Key)' must not be redacted"
                )
            }
        }
    }

    // MARK: - False-Positive Guardrails

    func testFalsePositiveGuardrailsCSRCertificateAndPublicKeyStandaloneAndUnanchored() throws {
        let csrBody = [
            "MIICRTCCASOCAQAWADCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAMsT",
            "gFU2kWezEJj5LWFM+IYTZjTPPtV1GiA0G+C3PNxvtlW6EbMU83sFp3Ey52Kbd9jE",
            "0ZpKWxtpm1/RzlpPBKgSXUzmnGyERkwypauphm1UVMLb51id31c6alc09ML3St/F"
        ]
        let certBody = [
            "MIIGhTCCB02gAwIBAgIQBfP9jkGa5xI19PVpfCAGVjANBgkqhkiG9w0BAQsFADBP",
            "MQSwCQYDVQQGEwJVUzEYMBYGA1UECgwPU1NMIENvcnBvcmF0aW9uMSYwJAYDVQQD",
            "MIIDXTCCAkWgAwIBAgIJALa1B2c3D4e5MA0GCSqGSIb3DQEBCwUAMEUxCzAJBgNV"
        ]
        let certMIIDBody = [
            "MIIDXTCCAkWgAwIBAgIJALa1B2c3D4e5MA0GCSqGSIb3DQEBCwUAMEUxCzAJBgNV",
            "BAYTAlVTMRMwEQYDVQQIDApDYWxpZm9ybmlhMSEwHwYDVQQKDBhJbnRlcm5ldCBX",
            "aWRnaXRzIFB0eSBMdGQwHhcNMjQwMTAxMDAwMDAwWhcNMjUwMTAxMDAwMDAwWjBF"
        ]
        let certMIIFBody = [
            "MIIF2TCCA8GgAwIBAgIJAJ8kL2mN3pQ4MA0GCSqGSIb3DQEBCwUAMEUxCzAJBgNV",
            "BAYTAlVTMRMwEQYDVQQIDApDYWxpZm9ybmlhMSEwHwYDVQQKDBhJbnRlcm5ldCBX",
            "aWRnaXRzIFB0eSBMdGQwHhcNMjQwMTAxMDAwMDAwWhcNMjUwMTAxMDAwMDAwWjBF"
        ]
        let publicKeyBody = [
            "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAy8aB3cD4eF5gH6iJ7kL8",
            "mN9oP0qR1sT2uV3wX4yZ5aB6cD7eF8gH9iJ0kL1mN2oP3qR4sT5uV6wX7yZ8aB9c",
            "D0eF1gH2iJ3kL4mN5oP6qR7sT8uV9wX0yZ1aB2cD3eF4gH5iJ6kL7mN8oP9qIDAQ"
        ]
        let ecPublicKeyBody = [
            "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE+aWESj1JMhW64ePUPXNneRZMuv3o",
            "u9jgekQx787CFxptEkFMbgOQHfrMjAli4jxNoQUHGcSRF57uzDtAuVnSiQ=="
        ]

        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 34

        // 1. Generic non-SSH public keys (anchored & unanchored) MUST remain unredacted.
        let excludedPublicKeyCases: [(name: String, lines: [String])] = [
            ("Public Key anchored", ["-----BEGIN PUBLIC KEY-----"] + publicKeyBody + ["-----END PUBLIC KEY-----"]),
            ("RSA Public Key anchored", ["-----BEGIN RSA PUBLIC KEY-----"] + publicKeyBody + ["-----END RSA PUBLIC KEY-----"]),
            ("EC Public Key anchored", ["-----BEGIN EC PUBLIC KEY-----"] + ecPublicKeyBody + ["-----END EC PUBLIC KEY-----"]),
            ("SM2 Public Key anchored", ["-----BEGIN SM2 PUBLIC KEY-----"] + ecPublicKeyBody + ["-----END SM2 PUBLIC KEY-----"]),
            ("PGP Public Key anchored", ["-----BEGIN PGP PUBLIC KEY BLOCK-----"] + publicKeyBody + ["-----END PGP PUBLIC KEY BLOCK-----"]),
            ("Public Key RSA unanchored", publicKeyBody),
            ("Public Key EC unanchored", ecPublicKeyBody)
        ]

        for (name, lines) in excludedPublicKeyCases {
            let textHits = SensitiveEntityScanner.matchTextEntities(
                in: lines.joined(separator: "\n"),
                enabledKinds: [.privateKey]
            )
            XCTAssertTrue(textHits.isEmpty, "[\(name)] Must NOT match privateKey in text scanner; got \(textHits)")

            let specs = lines.enumerated().map { idx, line in
                RenderedTextSpec(line, at: CGPoint(x: 48, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black)
            }
            let (image, _) = try renderSyntheticImage(width: 1180, height: 320, background: .white, lines: specs)
            let imageRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }
            XCTAssertTrue(
                imageRegions.isEmpty,
                "[\(name)] Must NOT redact generic public key in image scan; got \(imageRegions.map(\.imageBoundingBox))"
            )
        }

        // 2. CSRs and X.509 Certificates (anchored & unanchored) MUST now be redacted, preserving BEGIN/END headers.
        let protectedCases: [(name: String, lines: [String], bodyRange: Range<Int>)] = [
            ("CSR anchored", ["-----BEGIN CERTIFICATE REQUEST-----"] + csrBody + ["-----END CERTIFICATE REQUEST-----"], 1..<(1 + csrBody.count)),
            ("Certificate anchored", ["-----BEGIN CERTIFICATE-----"] + certBody + ["-----END CERTIFICATE-----"], 1..<(1 + certBody.count)),
            ("CSR unanchored", csrBody, 0..<csrBody.count),
            ("Certificate MIIG unanchored", certBody, 0..<certBody.count),
            ("Certificate MIID unanchored", certMIIDBody, 0..<certMIIDBody.count),
            ("Certificate MIIF unanchored", certMIIFBody, 0..<certMIIFBody.count)
        ]

        for (name, lines, bodyRange) in protectedCases {
            let expectedBody = Array(lines[bodyRange])
            let textHits = SensitiveEntityScanner.matchTextEntities(
                in: lines.joined(separator: "\n"),
                enabledKinds: [.privateKey]
            ).map(\.match)
            XCTAssertEqual(textHits, expectedBody, "[\(name)] Must redact all CSR/Certificate body lines in text scanner; got \(textHits)")

            let specs = lines.enumerated().map { idx, line in
                RenderedTextSpec(line, at: CGPoint(x: 48, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black)
            }
            let (image, lineRects) = try renderSyntheticImage(width: 1180, height: 320, background: .white, lines: specs)
            let imageRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }

            for idx in bodyRange {
                XCTAssertTrue(
                    imageRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[\(name)] Body line #\(idx) was not redacted in image scan; got \(imageRegions.map(\.imageBoundingBox))"
                )
            }
            for idx in lines.indices where !bodyRange.contains(idx) {
                XCTAssertFalse(
                    imageRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[\(name)] Header/footer line #\(idx) must stay unredacted; got \(imageRegions.map(\.imageBoundingBox))"
                )
            }
        }
    }

    func testFalsePositiveGuardrailsSideBySidePrivateKeyWithPublicKeyAndCSR() throws {
        let monoFont = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
        let pitch: CGFloat = 34

        let privateKeyLines = [
            "-----BEGIN PRIVATE KEY-----",
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "-----END PRIVATE KEY-----"
        ]
        let publicKeyLines = [
            "-----BEGIN PUBLIC KEY-----",
            "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAy8aB3cD4eF5gH",
            "mN9oP0qR1sT2uV3wX4yZ5aB6cD7eF8gH9iJ0kL1mN2oP3qR4sT5uV6wX7",
            "D0eF1gH2iJ3kL4mN5oP6qR7sT8uV9wX0yZ1aB2cD3eF4gH5iJ6kL7IDAQ",
            "-----END PUBLIC KEY-----"
        ]
        let csrLines = [
            "-----BEGIN CERTIFICATE REQUEST-----",
            "MIICRTCCASOCAQAWADCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCg",
            "gEBAMsTgFU2kWezEJj5LWFM+IYTZjTPPtV1GiA0G+C3PNxvtlW6EbMU83",
            "2Kbd9jE0ZpKWxtpm1/RzlpPBKgSXUzmnGyERkwypauphm1UVMLb51id31",
            "-----END CERTIFICATE REQUEST-----"
        ]

        var specs: [RenderedTextSpec] = []
        for (idx, line) in csrLines.enumerated() {
            specs.append(RenderedTextSpec(line, at: CGPoint(x: 30, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black))
        }
        let pkStart = specs.count
        for (idx, line) in privateKeyLines.enumerated() {
            specs.append(RenderedTextSpec(line, at: CGPoint(x: 800, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black))
        }
        for (idx, line) in publicKeyLines.enumerated() {
            specs.append(RenderedTextSpec(line, at: CGPoint(x: 1570, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black))
        }

        let (image, lineRects) = try renderSyntheticImage(width: 2350, height: 280, background: .white, lines: specs)
        let regions = try SensitiveEntityScanner.scan(
            in: image,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        )
        let keyRegions = regions.filter { $0.kind == .privateKey }

        let csrBodyRects = Array(lineRects[1..<4])
        let pkBodyRects = Array(lineRects[(pkStart + 1)..<(pkStart + 4)])
        let leftCSRRegions = keyRegions.filter { $0.imageBoundingBox.maxX < 760 }
        let middlePKRegions = keyRegions.filter { $0.imageBoundingBox.minX > 760 && $0.imageBoundingBox.maxX < 1540 }

        XCTAssertEqual(leftCSRRegions.count, 3, "Expected all 3 left-column CSR body lines redacted independently; got \(leftCSRRegions.map(\.imageBoundingBox))")
        XCTAssertEqual(middlePKRegions.count, 3, "Expected all 3 middle-column Private Key body lines redacted independently; got \(middlePKRegions.map(\.imageBoundingBox))")
        XCTAssertEqual(keyRegions.count, 6, "Expected exactly 6 redacted body lines (3 CSR + 3 Private Key) with zero cross-column bleeding; got \(keyRegions.map(\.imageBoundingBox))")

        for (idx, rect) in csrBodyRects.enumerated() {
            XCTAssertTrue(
                leftCSRRegions.contains { region($0, matchesLineRect: rect) },
                "CSR body line #\(idx + 1) missing in 3-column layout"
            )
        }
        for (idx, rect) in pkBodyRects.enumerated() {
            XCTAssertTrue(
                middlePKRegions.contains { region($0, matchesLineRect: rect) },
                "Private key body line #\(idx + 1) missing in 3-column layout"
            )
        }
        XCTAssertTrue(
            keyRegions.allSatisfy { $0.imageBoundingBox.maxX < 1540 },
            "Right-hand Public Key column must never be redacted: \(keyRegions.map(\.imageBoundingBox))"
        )
        for headerIdx in [0, 4, pkStart, pkStart + 4] {
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: lineRects[headerIdx]) },
                "BEGIN/END header at index \(headerIdx) must stay unredacted"
            )
        }
    }

    func testFalsePositiveGuardrailTextareaHorizontalBordersDoNotCreateBogusRedactionBoxes() throws {
        let darkBg = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.16, alpha: 1.0)
        let darkBoxBg = NSColor(srgbRed: 0.14, green: 0.17, blue: 0.22, alpha: 1.0)
        let darkBorder = NSColor(srgbRed: 0.45, green: 0.50, blue: 0.60, alpha: 1.0)
        let darkText = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 36

        let bodyLines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1x"
        ]

        // Case 1: Horizontal textarea bottom border directly 1 line-pitch below the last body line (no END, no clipped text)
        let bottomBorderY: CGFloat = 50 + CGFloat(bodyLines.count + 1) * pitch + 6
        var bottomSpecs: [RenderedTextSpec] = [
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 70, y: 50), font: monoFont, color: darkText)
        ]
        for (idx, line) in bodyLines.enumerated() {
            bottomSpecs.append(RenderedTextSpec(line, at: CGPoint(x: 70, y: 50 + CGFloat(idx + 1) * pitch), font: monoFont, color: darkText))
        }
        let (bottomImage, bottomRects) = try renderSyntheticImage(
            width: 1120,
            height: 340,
            background: darkBg,
            rects: [
                RenderedRectSpec(
                    rect: CGRect(x: 50, y: 34, width: 1000, height: bottomBorderY - 34),
                    fill: darkBoxBg,
                    stroke: darkBorder,
                    lineWidth: 2
                )
            ],
            lines: bottomSpecs
        )
        let bottomKeyRegions = try SensitiveEntityScanner.scan(
            in: bottomImage,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }
        XCTAssertEqual(
            bottomKeyRegions.count,
            4,
            "Textarea bottom border with no clipped text must NOT create a bogus extra redaction box: \(bottomKeyRegions.map(\.imageBoundingBox))"
        )
        let bottomBorderBand = CGRect(x: 50, y: bottomBorderY - 4, width: 1000, height: 8)
        XCTAssertFalse(
            bottomKeyRegions.contains { $0.imageBoundingBox.intersects(bottomBorderBand) },
            "Bogus redaction box hit the textarea bottom border: \(bottomKeyRegions.map(\.imageBoundingBox))"
        )
        for rect in bottomRects[1...] {
            XCTAssertTrue(bottomKeyRegions.contains { region($0, matchesLineRect: rect) })
        }

        // Case 2: Horizontal textarea top border directly 1 line-pitch above the first body line (with END below, no BEGIN, no clipped text)
        let firstBodyY: CGFloat = 96
        let topBorderY: CGFloat = firstBodyY - pitch + 10
        var topSpecs: [RenderedTextSpec] = []
        for (idx, line) in bodyLines.enumerated() {
            topSpecs.append(RenderedTextSpec(line, at: CGPoint(x: 70, y: firstBodyY + CGFloat(idx) * pitch), font: monoFont, color: .black))
        }
        topSpecs.append(
            RenderedTextSpec("-----END PRIVATE KEY-----", at: CGPoint(x: 70, y: firstBodyY + CGFloat(bodyLines.count) * pitch), font: monoFont, color: .black)
        )
        let (topImage, topRects) = try renderSyntheticImage(
            width: 1120,
            height: 340,
            background: .white,
            rects: [
                RenderedRectSpec(
                    rect: CGRect(x: 50, y: topBorderY, width: 1000, height: 220),
                    fill: .white,
                    stroke: NSColor(calibratedWhite: 0.35, alpha: 1.0),
                    lineWidth: 2
                )
            ],
            lines: topSpecs
        )
        let topKeyRegions = try SensitiveEntityScanner.scan(
            in: topImage,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }
        XCTAssertEqual(
            topKeyRegions.count,
            4,
            "Textarea top border with no clipped text must NOT create a bogus extra redaction box: \(topKeyRegions.map(\.imageBoundingBox))"
        )
        let topBorderBand = CGRect(x: 50, y: topBorderY - 4, width: 1000, height: 8)
        XCTAssertFalse(
            topKeyRegions.contains { $0.imageBoundingBox.intersects(topBorderBand) },
            "Bogus redaction box hit the textarea top border: \(topKeyRegions.map(\.imageBoundingBox))"
        )
        for rect in topRects[0..<4] {
            XCTAssertTrue(topKeyRegions.contains { region($0, matchesLineRect: rect) })
        }
    }

    func testFalsePositiveGuardrailNormalUILabelsAndNonKeyTextAreNotRedacted() throws {
        // 1. Text-only checks: UI labels & normal prose without private keys
        let uiAndProse = """
        Copy
        下载
        gongy
        复制
        Download
        Settings
        ReleaseNotes2026
        https://example.com/docs/certificates/overview
        const title = "Configure TLS certificates and refresh tokens";
        """
        let proseHits = SensitiveEntityScanner.matchTextEntities(in: uiAndProse, enabledKinds: [.privateKey])
        XCTAssertTrue(proseHits.isEmpty, "UI labels and non-key text must not match privateKey: \(proseHits)")

        // 2. UI labels right after a partial PEM block without END footer must NOT be absorbed as key tails
        let trailingLabels = """
        -----BEGIN PRIVATE KEY-----
        MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS
        k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t
        Copy
        下载
        gongy
        """
        let trailingHits = SensitiveEntityScanner.matchTextEntities(in: trailingLabels, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(trailingHits.count, 2, "Only the two Base64 lines should match; got \(trailingHits)")
        XCTAssertFalse(trailingHits.contains("Copy"))
        XCTAssertFalse(trailingHits.contains("下载"))
        XCTAssertFalse(trailingHits.contains("gongy"))

        // 3. Rendered image check: UI labels in toolbar/sidebar next to a private key must NOT be redacted
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let uiFont = NSFont.systemFont(ofSize: 20, weight: .medium)
        let specs: [RenderedTextSpec] = [
            RenderedTextSpec("Copy", at: CGPoint(x: 40, y: 40), font: uiFont, color: .black),
            RenderedTextSpec("下载", at: CGPoint(x: 40, y: 90), font: uiFont, color: .black),
            RenderedTextSpec("gongy", at: CGPoint(x: 40, y: 140), font: uiFont, color: .black),
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 240, y: 40), font: monoFont, color: .black),
            RenderedTextSpec("MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS", at: CGPoint(x: 240, y: 76), font: monoFont, color: .black),
            RenderedTextSpec("k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t", at: CGPoint(x: 240, y: 112), font: monoFont, color: .black),
            RenderedTextSpec("-----END PRIVATE KEY-----", at: CGPoint(x: 240, y: 148), font: monoFont, color: .black)
        ]
        let (image, lineRects) = try renderSyntheticImage(width: 1120, height: 220, background: .white, lines: specs)
        let keyRegions = try SensitiveEntityScanner.scan(
            in: image,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        XCTAssertEqual(keyRegions.count, 2)
        for labelRect in lineRects[0..<3] {
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: labelRect) },
                "UI label at \(labelRect) must NOT be redacted"
            )
        }
    }

    func testFalsePositiveGuardrailMultiWordUIButtonsAndProseBelowPrivateKeyAreNotRedacted() throws {
        // 1D: Multi-word UI buttons below an unclosed private key must NOT be absorbed as key lines
        let body1 = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS"
        let body2 = "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t"
        let trailingButtons = """
        -----BEGIN PRIVATE KEY-----
        \(body1)
        \(body2)
        Download Key
        Save Changes
        Copy Private Key
        Public Key
        Click to Copy
        """
        let trailingHits = SensitiveEntityScanner.matchTextEntities(in: trailingButtons, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(trailingHits, [body1, body2], "Multi-word UI buttons must not be redacted: \(trailingHits)")

        // 1D: `Private Key` heading followed by multi-word English prose must NOT trigger unanchored fallback
        let headingProse = """
        Private Key
        Download Your Keyfile
        Upload Your Certificate
        """
        XCTAssertTrue(
            SensitiveEntityScanner.matchTextEntities(in: headingProse, enabledKinds: [.privateKey]).isEmpty,
            "Prose lines under 'Private Key' heading must not be redacted"
        )

        // 2D: Multi-word UI buttons below an unclosed private key in a rendered image
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let uiFont = NSFont.systemFont(ofSize: 20, weight: .medium)
        let pitch: CGFloat = 36
        let specs: [RenderedTextSpec] = [
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 48, y: 40), font: monoFont, color: .black),
            RenderedTextSpec(body1, at: CGPoint(x: 48, y: 40 + pitch), font: monoFont, color: .black),
            RenderedTextSpec(body2, at: CGPoint(x: 48, y: 40 + 2 * pitch), font: monoFont, color: .black),
            RenderedTextSpec("Download Key", at: CGPoint(x: 48, y: 40 + 2 * pitch + 56), font: uiFont, color: .black),
            RenderedTextSpec("Save Changes", at: CGPoint(x: 48, y: 40 + 2 * pitch + 96), font: uiFont, color: .black),
            RenderedTextSpec("Copy Private Key", at: CGPoint(x: 48, y: 40 + 2 * pitch + 136), font: uiFont, color: .black)
        ]
        let (image, lineRects) = try renderSyntheticImage(width: 1120, height: 320, background: .white, lines: specs)
        let keyRegions = try SensitiveEntityScanner.scan(
            in: image,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        XCTAssertEqual(keyRegions.count, 2, "Only the 2 Base64 body lines must be redacted; got \(keyRegions.map(\.imageBoundingBox))")
        for buttonRect in lineRects[3...] {
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: buttonRect) },
                "Multi-word UI button at \(buttonRect) must NOT be redacted"
            )
        }
    }

    func testFalsePositiveGuardrailClosedInlineJSONPEMDoesNotLeakBackwardIntoPublicKey() throws {
        let pubBody = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAy8aB3cD4eF5gH6iJ7kL8"
        let privPayload = "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3q"
        let inlineLine = #""private_key": "-----BEGIN PRIVATE KEY-----\n\#(privPayload)\n-----END PRIVATE KEY-----""#
        let text = """
        -----BEGIN PUBLIC KEY-----
        \(pubBody)
        \(inlineLine)
        """

        // 1D text scanner & OCRRedactionGateway
        let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertTrue(hits.joined().contains(privPayload), "Inline private key payload must be detected; got \(hits)")
        XCTAssertFalse(hits.joined().contains(pubBody), "Public key body above closed inline PEM must NOT be redacted; got \(hits)")

        let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: text, policy: .redactHighRisk)
        XCTAssertTrue(sanitized.displayText.contains(pubBody), "Public key body must survive OCRRedactionGateway")
        XCTAssertFalse(sanitized.displayText.contains(privPayload), "Inline private key payload must be masked")

        // 2D image scan
        let monoFont = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
        let specs: [RenderedTextSpec] = [
            RenderedTextSpec("-----BEGIN PUBLIC KEY-----", at: CGPoint(x: 40, y: 40), font: monoFont, color: .black),
            RenderedTextSpec(pubBody, at: CGPoint(x: 40, y: 76), font: monoFont, color: .black),
            RenderedTextSpec(inlineLine, at: CGPoint(x: 40, y: 112), font: monoFont, color: .black)
        ]
        let (image, lineRects) = try renderSyntheticImage(width: 1600, height: 200, background: .white, lines: specs)
        let keyRegions = try SensitiveEntityScanner.scan(
            in: image,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        XCTAssertFalse(keyRegions.isEmpty, "Inline private key payload must be detected in 2D scan")
        XCTAssertFalse(
            keyRegions.contains { region($0, matchesLineRect: lineRects[0]) },
            "BEGIN PUBLIC KEY header must NOT be redacted: \(keyRegions.map(\.imageBoundingBox))"
        )
        XCTAssertFalse(
            keyRegions.contains { region($0, matchesLineRect: lineRects[1]) },
            "Public key body above closed inline PEM must NOT be redacted: \(keyRegions.map(\.imageBoundingBox))"
        )
        XCTAssertTrue(
            keyRegions.contains { region($0, matchesLineRect: lineRects[2]) },
            "Inline private key line payload must be redacted"
        )
    }

    func testFalsePositiveGuardrailNarrowGutterSideBySideUnanchoredPrivateKeyAndCertificate() throws {
        let monoFont = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
        let pitch: CGFloat = 34
        let pkLines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwSdaA",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4n"
        ]
        let certLines = [
            "-----BEGIN CERTIFICATE-----",
            "MIIGhTCCB02gAwIBAgIQBfP9jkGa5xI19PVpfCAGVjANBgkqhkiG9w0BA",
            "MQSwCQYDVQQGEwJVUzEYMBYGA1UECgwPU1NMIENvcnBvcmF0aW9uMSYwJ"
        ]

        // 1400px image with ~45px (~3.2%) gutter between unanchored left PK and right Certificate pane
        var specs: [RenderedTextSpec] = []
        for (idx, line) in pkLines.enumerated() {
            specs.append(RenderedTextSpec(line, at: CGPoint(x: 20, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black))
        }
        for (idx, line) in certLines.enumerated() {
            specs.append(RenderedTextSpec(line, at: CGPoint(x: 705, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black))
        }

        let (image, lineRects) = try renderSyntheticImage(width: 1400, height: 220, background: .white, lines: specs)
        let keyRegions = try SensitiveEntityScanner.scan(
            in: image,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        let leftRegions = keyRegions.filter { $0.imageBoundingBox.maxX < 690 }
        let rightRegions = keyRegions.filter { $0.imageBoundingBox.minX > 690 }
        XCTAssertEqual(leftRegions.count, 3, "All 3 left-column unanchored private key lines must be redacted; got \(leftRegions.map(\.imageBoundingBox))")
        XCTAssertEqual(rightRegions.count, 2, "Both right-column certificate body lines must be redacted independently; got \(rightRegions.map(\.imageBoundingBox))")
        XCTAssertEqual(keyRegions.count, 5, "Zero boxes may cross the 45px gutter between columns: \(keyRegions.map(\.imageBoundingBox))")
        for rect in lineRects[0..<3] {
            XCTAssertTrue(leftRegions.contains { region($0, matchesLineRect: rect) })
        }
        XCTAssertFalse(
            keyRegions.contains { region($0, matchesLineRect: lineRects[3]) },
            "Right-column BEGIN CERTIFICATE header must stay unredacted"
        )
        for rect in lineRects[4..<6] {
            XCTAssertTrue(rightRegions.contains { region($0, matchesLineRect: rect) })
        }

        // Companion narrow-gutter guardrail: left unanchored Private Key + right BEGIN PUBLIC KEY -> right column stays untouched.
        let pubKeyLines = [
            "-----BEGIN PUBLIC KEY-----",
            "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAy8aB3cD4eF5gH",
            "mN9oP0qR1sT2uV3wX4yZ5aB6cD7eF8gH9iJ0kL1mN2oP3qR4sT5uV6wX7"
        ]
        var pubSpecs: [RenderedTextSpec] = []
        for (idx, line) in pkLines.enumerated() {
            pubSpecs.append(RenderedTextSpec(line, at: CGPoint(x: 20, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black))
        }
        for (idx, line) in pubKeyLines.enumerated() {
            pubSpecs.append(RenderedTextSpec(line, at: CGPoint(x: 705, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black))
        }
        let (pubImage, pubRects) = try renderSyntheticImage(width: 1400, height: 220, background: .white, lines: pubSpecs)
        let pubScanRegions = try SensitiveEntityScanner.scan(
            in: pubImage,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }
        XCTAssertEqual(pubScanRegions.count, 3, "Only the 3 left-column unanchored private key lines must be redacted next to PUBLIC KEY")
        for rect in pubRects[0..<3] {
            XCTAssertTrue(pubScanRegions.contains { region($0, matchesLineRect: rect) })
        }
        XCTAssertTrue(
            pubScanRegions.allSatisfy { $0.imageBoundingBox.maxX < 690 },
            "Right-hand Public Key column across narrow gutter must NOT be redacted: \(pubScanRegions.map(\.imageBoundingBox))"
        )
    }

    func testFalsePositiveGuardrailSmallFontBadgeBelowUnclosedTextareaBorderIsNotRedacted() throws {
        let darkBg = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.16, alpha: 1.0)
        let boxBg = NSColor(srgbRed: 0.14, green: 0.17, blue: 0.22, alpha: 1.0)
        let boxBorder = NSColor(srgbRed: 0.45, green: 0.50, blue: 0.60, alpha: 1.0)
        let lightText = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 22, weight: .regular)
        let badgeFont = NSFont.systemFont(ofSize: 14, weight: .medium)
        let pitch: CGFloat = 36

        let bodyLines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g"
        ]
        let borderBottomY: CGFloat = 199
        var specs: [RenderedTextSpec] = [
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 60, y: 40), font: monoFont, color: lightText)
        ]
        for (idx, line) in bodyLines.enumerated() {
            specs.append(RenderedTextSpec(line, at: CGPoint(x: 60, y: 40 + CGFloat(idx + 1) * pitch), font: monoFont, color: lightText))
        }
        specs.append(
            RenderedTextSpec("RSA-2048", at: CGPoint(x: 60, y: 205), font: badgeFont, color: lightText)
        )

        let (image, lineRects) = try renderSyntheticImage(
            width: 1120,
            height: 280,
            background: darkBg,
            rects: [
                RenderedRectSpec(
                    rect: CGRect(x: 40, y: 24, width: 1020, height: borderBottomY - 24),
                    fill: boxBg,
                    stroke: boxBorder,
                    lineWidth: 1.5
                )
            ],
            lines: specs
        )
        let badgeRect = lineRects.last!
        let keyRegions = try SensitiveEntityScanner.scan(
            in: image,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        XCTAssertEqual(
            keyRegions.count,
            3,
            "Only the 3 Base64 body lines inside the textarea must be redacted; got \(keyRegions.map(\.imageBoundingBox))"
        )
        XCTAssertFalse(
            keyRegions.contains { region($0, matchesLineRect: badgeRect) },
            "Small-font 'RSA-2048' badge outside textarea bottom border must NOT be redacted"
        )
    }

    // MARK: - Wrapped Base64 Tail Regression, Pathological Shapes, Fuzzing & FP Preservation

    func testScanDarkSideBySideCSRAndPrivateKeyWithTitleCaseWrappedTail() throws {
        let outerBg = NSColor(srgbRed: 0.055, green: 0.063, blue: 0.082, alpha: 1.0)
        let cardBg = NSColor(srgbRed: 0.075, green: 0.082, blue: 0.106, alpha: 1.0)
        let boxBg = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.13, alpha: 1.0)
        let cardBorder = NSColor(srgbRed: 0.18, green: 0.20, blue: 0.26, alpha: 1.0)
        let boxBorder = NSColor(srgbRed: 0.25, green: 0.28, blue: 0.35, alpha: 1.0)
        let iconStroke = NSColor(srgbRed: 0.60, green: 0.65, blue: 0.74, alpha: 1.0)
        let headingColor = NSColor(srgbRed: 0.91, green: 0.94, blue: 0.98, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.86, green: 0.90, blue: 0.95, alpha: 1.0)

        let titleFont = NSFont.systemFont(ofSize: 24, weight: .semibold)
        let headingFont = NSFont.systemFont(ofSize: 21, weight: .semibold)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)

        let csrBodyLines = [
            "MIICRTCCAS0CAQAwADCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCg",
            "gEBAKy3",
            "FYYYnIY4QU6t0tKWFITJt3A12ugd3m/9ijBWzb/GgsP4wfkeDJXQfV243",
            "Ljcjulf",
            "aHfc/aBywSx7/CKyFajksPZ2YumoCQYRmMVEd54anzfGSrY/GuHqWoXDs",
            "kpxqzrm",
            "d6TwuNy06V8fn3q7QDZ6kNfBizs5t/gcUtX0pv5St/FdB0vY7gvwppYrd",
            "YZDUDDG",
            "KcYAkJSY9ZKa6r5bv2knBU6iZyyWBMo3HgGqcpnsv8WEuuVHjznmZtHR9",
            "QH70pGd"
        ]
        let privateKeyBodyLines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "daAwIE2",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "QsV4H/Z",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "Ljcjulf",
            "H596u0A2epDXwYs70bf4HFLV9Kb+UrfxXQTr204L8KaWK3Vf3VMrssNGA",
            "JCUmPWS",
            "muq+W79pJwV0omcslgTKNx4BqnKZ7L/FhLrlR4855mbR0fTh+9KRnW6z4",
            "Vk97S2s"
        ]

        let leftBoxX: CGFloat = 60
        let rightBoxX: CGFloat = 1080
        let boxY: CGFloat = 160
        let boxW: CGFloat = 960
        let leftTextX = leftBoxX + 24
        let rightTextX = rightBoxX + 24
        let headerY: CGFloat = 184
        let pitch: CGFloat = 40
        let lastLineTopY = headerY + CGFloat(privateKeyBodyLines.count) * pitch
        let dividerY = ceil(lastLineTopY + (monoFont.ascender - monoFont.capHeight) + monoFont.capHeight * 0.55) + 1
        let footerBarH: CGFloat = 76
        let boxH = (dividerY - boxY) + footerBarH

        var rects: [RenderedRectSpec] = [
            RenderedRectSpec(rect: CGRect(x: 32, y: 24, width: 2056, height: 704), fill: cardBg, stroke: cardBorder, lineWidth: 1.5),
            RenderedRectSpec(rect: CGRect(x: 32, y: 94, width: 2056, height: 1.5), fill: cardBorder),
            RenderedRectSpec(rect: CGRect(x: leftBoxX, y: boxY, width: boxW, height: boxH), fill: boxBg, stroke: boxBorder, lineWidth: 1.5),
            RenderedRectSpec(rect: CGRect(x: leftBoxX, y: dividerY, width: boxW, height: 1.5), fill: boxBorder),
            RenderedRectSpec(rect: CGRect(x: rightBoxX, y: boxY, width: boxW, height: boxH), fill: boxBg, stroke: boxBorder, lineWidth: 1.5),
            RenderedRectSpec(rect: CGRect(x: rightBoxX, y: dividerY, width: boxW, height: 1.5), fill: boxBorder)
        ]

        var iconChromeRects: [CGRect] = []
        for bx in [leftBoxX, rightBoxX] {
            let copyBack = CGRect(x: bx + boxW - 94, y: dividerY + 24, width: 15, height: 18)
            let copyFront = CGRect(x: bx + boxW - 89, y: dividerY + 29, width: 15, height: 18)
            let dlTray = CGRect(x: bx + boxW - 46, y: dividerY + 39, width: 18, height: 8)
            let dlStem = CGRect(x: bx + boxW - 38, y: dividerY + 24, width: 2, height: 13)
            let resizeGrip = CGRect(x: bx + boxW - 14, y: dividerY - 12, width: 9, height: 9)
            rects.append(RenderedRectSpec(rect: copyBack, stroke: iconStroke, lineWidth: 1.5))
            rects.append(RenderedRectSpec(rect: copyFront, fill: boxBg, stroke: iconStroke, lineWidth: 1.5))
            rects.append(RenderedRectSpec(rect: dlTray, stroke: iconStroke, lineWidth: 1.5))
            rects.append(RenderedRectSpec(rect: dlStem, fill: iconStroke))
            rects.append(RenderedRectSpec(rect: resizeGrip, stroke: boxBorder, lineWidth: 1))
            iconChromeRects.append(copyBack.union(copyFront).union(dlTray).union(dlStem))
        }

        var specs: [RenderedTextSpec] = [
            RenderedTextSpec("生成结果", at: CGPoint(x: leftBoxX, y: 46), font: titleFont, color: headingColor),
            RenderedTextSpec("证书签名请求 (CSR)", at: CGPoint(x: leftBoxX, y: 118), font: headingFont, color: headingColor),
            RenderedTextSpec("私钥 (Private Key)", at: CGPoint(x: rightBoxX, y: 118), font: headingFont, color: headingColor),
            RenderedTextSpec("-----BEGIN CERTIFICATE REQUEST-----", at: CGPoint(x: leftTextX, y: headerY), font: monoFont, color: codeColor),
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: rightTextX, y: headerY), font: monoFont, color: codeColor)
        ]

        let csrStartIndex = specs.count
        for (idx, line) in csrBodyLines.enumerated() {
            let y = headerY + CGFloat(idx + 1) * pitch
            let clip: RenderedLineClip = (idx == csrBodyLines.count - 1) ? .keepTop(fraction: 0.55) : .none
            specs.append(RenderedTextSpec(line, at: CGPoint(x: leftTextX, y: y), font: monoFont, color: codeColor, clip: clip))
        }
        let pkStartIndex = specs.count
        for (idx, line) in privateKeyBodyLines.enumerated() {
            let y = headerY + CGFloat(idx + 1) * pitch
            let clip: RenderedLineClip = (idx == privateKeyBodyLines.count - 1) ? .keepTop(fraction: 0.55) : .none
            specs.append(RenderedTextSpec(line, at: CGPoint(x: rightTextX, y: y), font: monoFont, color: codeColor, clip: clip))
        }

        let (image, lineRects) = try renderSyntheticImage(
            width: 2120,
            height: 760,
            background: outerBg,
            rects: rects,
            lines: specs
        )

        let titleRect = lineRects[0]
        let csrHeadingRect = lineRects[1]
        let pkHeadingRect = lineRects[2]
        let csrBeginRect = lineRects[3]
        let pkBeginRect = lineRects[4]
        let csrBodyRects = Array(lineRects[csrStartIndex..<(csrStartIndex + csrBodyLines.count)])
        let pkBodyRects = Array(lineRects[pkStartIndex..<(pkStartIndex + privateKeyBodyLines.count)])
        XCTAssertEqual(csrBodyRects.count, 10)
        XCTAssertEqual(pkBodyRects.count, 10)

        let allBodyRects = csrBodyRects + pkBodyRects

        for language in ["en-US", "zh-Hans", "auto"] {
            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: allKinds),
                primaryLanguage: language
            )
            let keyRegions = regions.filter { $0.kind == .privateKey }

            for (idx, rect) in csrBodyRects.enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[\(language)] Missing redaction for left-hand CSR line #\(idx + 1) (\(csrBodyLines[idx])) at \(rect); got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            for (idx, rect) in pkBodyRects.enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[\(language)] Missing redaction for right-hand Private Key line #\(idx + 1) (\(privateKeyBodyLines[idx])) at \(rect); got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            for (label, forbiddenRect) in [
                ("生成结果", titleRect),
                ("证书签名请求 (CSR)", csrHeadingRect),
                ("私钥 (Private Key)", pkHeadingRect),
                ("-----BEGIN CERTIFICATE REQUEST-----", csrBeginRect),
                ("-----BEGIN PRIVATE KEY-----", pkBeginRect)
            ] {
                XCTAssertFalse(
                    regions.contains { region($0, matchesLineRect: forbiddenRect) },
                    "[\(language)] '\(label)' must NOT be redacted; got \(regions.map(\.imageBoundingBox))"
                )
            }
            for iconRect in iconChromeRects {
                XCTAssertFalse(
                    regions.contains { $0.imageBoundingBox.intersects(iconRect) },
                    "[\(language)] Bottom-right icon chrome at \(iconRect) must NOT be redacted; got \(regions.map(\.imageBoundingBox))"
                )
            }
            XCTAssertTrue(
                regions.allSatisfy { region in
                    let b = region.imageBoundingBox
                    let strictlyInLeft = b.minX >= leftBoxX - 10 && b.maxX <= leftBoxX + boxW + 10
                    let strictlyInRight = b.minX >= rightBoxX - 10 && b.maxX <= rightBoxX + boxW + 10
                    return region.kind == .privateKey && (strictlyInLeft || strictlyInRight)
                },
                "[\(language)] Every redaction box must stay strictly isolated inside either the left CSR pane or right Private Key pane (zero cross-column bleeding): \(regions)"
            )
            for keyRegion in keyRegions {
                XCTAssertTrue(
                    allBodyRects.contains { region(keyRegion, matchesLineRect: $0) },
                    "[\(language)] Unexpected privateKey box outside the 20 CSR + Private Key body lines: \(keyRegion.imageBoundingBox)"
                )
            }
        }
    }

    func testPathologicalWrappedBase64TailsSandwichedAndFinalInTextAndIndexGateway() {
        let body1 = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS"
        let body2 = "H596u0A2epDXwYs70bf4HFLV9Kb+UrfxXQTr204L8KaWK3Vf3VMrssNGA"
        let body3 = "muq+W79pJwV0omcslgTKNx4BqnKZ7L/FhLrlR4855mbR0fTh+9KRnW6z4"

        let pathologicalTails = [
            // TitleCase
            "Ljcjulf", "Mnbvcxz",
            // All-lowercase
            "kpxqzr", "abcdefg",
            // All-uppercase
            "ABCDEFG", "ZQXWVT",
            // All-digits
            "9482716",
            // 1-3 chars without '='
            "a", "Z9", "x/", "ab", "Q7m"
        ]

        // 1. Sandwiched (unclosed forward, closed forward, and END-only backward) + UI-word collisions ("Copy", "Save")
        for tail in pathologicalTails + ["Copy", "Save"] {
            let unclosedSandwiched = """
            -----BEGIN PRIVATE KEY-----
            \(body1)
            \(tail)
            \(body2)
            \(body3)
            """
            let hits = SensitiveEntityScanner.matchTextEntities(in: unclosedSandwiched, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(
                hits,
                [body1, tail, body2, body3],
                "Sandwiched tail '\(tail)' must be redacted without aborting subsequent lines; got \(hits)"
            )

            let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: unclosedSandwiched, policy: .redactHighRisk)
            let sanitizedLines = sanitized.displayText.components(separatedBy: "\n")
            XCTAssertEqual(
                sanitizedLines,
                ["-----BEGIN PRIVATE KEY-----", "[REDACTED_KEY]", "[REDACTED_KEY]", "[REDACTED_KEY]", "[REDACTED_KEY]"],
                "OCRRedactionGateway failed on sandwiched tail '\(tail)': \(sanitizedLines)"
            )

            let backwardSandwiched = """
            \(body1)
            \(tail)
            \(body2)
            -----END PRIVATE KEY-----
            """
            let backwardHits = SensitiveEntityScanner.matchTextEntities(in: backwardSandwiched, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(
                backwardHits,
                [body1, tail, body2],
                "END-only backward scan failed on sandwiched tail '\(tail)'; got \(backwardHits)"
            )
        }

        // 2. Final-line wrapped tails (both closed with END footer and unclosed without END footer)
        for tail in pathologicalTails {
            let closedFinal = """
            -----BEGIN PRIVATE KEY-----
            \(body1)
            \(body2)
            \(tail)
            -----END PRIVATE KEY-----
            """
            let closedHits = SensitiveEntityScanner.matchTextEntities(in: closedFinal, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(
                closedHits,
                [body1, body2, tail],
                "Closed final tail '\(tail)' must be redacted; got \(closedHits)"
            )
            let closedSanitized = OCRRedactionGateway.sanitizeForIndex(rawText: closedFinal, policy: .redactHighRisk)
            XCTAssertEqual(
                closedSanitized.displayText.components(separatedBy: "\n"),
                ["-----BEGIN PRIVATE KEY-----", "[REDACTED_KEY]", "[REDACTED_KEY]", "[REDACTED_KEY]", "-----END PRIVATE KEY-----"],
                "OCRRedactionGateway failed on closed final tail '\(tail)'"
            )

            let unclosedFinal = """
            -----BEGIN PRIVATE KEY-----
            \(body1)
            \(body2)
            \(tail)
            """
            let unclosedHits = SensitiveEntityScanner.matchTextEntities(in: unclosedFinal, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(
                unclosedHits,
                [body1, body2, tail],
                "Unclosed final tail '\(tail)' must be redacted; got \(unclosedHits)"
            )
            let unclosedSanitized = OCRRedactionGateway.sanitizeForIndex(rawText: unclosedFinal, policy: .redactHighRisk)
            XCTAssertEqual(
                unclosedSanitized.displayText.components(separatedBy: "\n"),
                ["-----BEGIN PRIVATE KEY-----", "[REDACTED_KEY]", "[REDACTED_KEY]", "[REDACTED_KEY]"],
                "OCRRedactionGateway failed on unclosed final tail '\(tail)'"
            )
        }
    }

    func testScanPathologicalWrappedBase64TailsSandwichedAndFinalInRenderedImages() throws {
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 38

        let wideBodies = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5t",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0g",
            "H596u0A2epDXwYs70bf4HFLV9Kb+UrfxXQTr204L8KaWK3Vf3VMrssNGA",
            "muq+W79pJwV0omcslgTKNx4BqnKZ7L/FhLrlR4855mbR0fTh+9KRnW6z4"
        ]
        let sandwichedBatches: [(name: String, tails: [String])] = [
            ("TitleCase & Lowercase & Uppercase & Digits", ["Ljcjulf", "Mnbvcxz", "kpxqzr", "abcdefg", "ABCDEFG", "ZQXWVT", "9482716"]),
            ("Short 1-3 char tails & sandwiched UI words", ["a", "Z9", "x/", "ab", "Q7m", "Copy", "Save"])
        ]

        // 1. Sandwiched wrapped tails in 2D rendered unclosed private keys
        for batch in sandwichedBatches {
            var bodyLines: [String] = []
            for (idx, tail) in batch.tails.enumerated() {
                bodyLines.append(wideBodies[idx % wideBodies.count])
                bodyLines.append(tail)
            }
            bodyLines.append(wideBodies[4])

            var specs: [RenderedTextSpec] = [
                RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 48, y: 36), font: monoFont, color: codeColor)
            ]
            for (idx, line) in bodyLines.enumerated() {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 48, y: 36 + CGFloat(idx + 1) * pitch), font: monoFont, color: codeColor))
            }

            let imageHeight = Int(ceil(36 + CGFloat(bodyLines.count + 2) * pitch)) + 20
            let (image, lineRects) = try renderSyntheticImage(
                width: 1100,
                height: imageHeight,
                background: darkBg,
                lines: specs
            )
            let beginRect = lineRects[0]
            let bodyRects = Array(lineRects[1...])

            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            )
            let keyRegions = regions.filter { $0.kind == .privateKey }

            for (idx, rect) in bodyRects.enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[\(batch.name)] Missing 2D redaction for sandwiched line #\(idx + 1) ('\(bodyLines[idx])') at \(rect); got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: beginRect) },
                "[\(batch.name)] BEGIN header must NOT be redacted"
            )
        }

        // 2. Final-line unclosed wrapped tails (no END footer) in 2D rendered images
        let unclosedFinalTails = [
            "Ljcjulf", "Mnbvcxz",
            "kpxqzr", "abcdefg",
            "ABCDEFG", "ZQXWVT",
            "9482716",
            "a", "Z9", "x/", "ab", "Q7m"
        ]
        for tail in unclosedFinalTails {
            let bodyLines = [wideBodies[0], wideBodies[1], tail]
            var specs: [RenderedTextSpec] = [
                RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 48, y: 36), font: monoFont, color: codeColor)
            ]
            for (idx, line) in bodyLines.enumerated() {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 48, y: 36 + CGFloat(idx + 1) * pitch), font: monoFont, color: codeColor))
            }
            let (image, lineRects) = try renderSyntheticImage(
                width: 1080,
                height: 230,
                background: darkBg,
                lines: specs
            )
            let beginRect = lineRects[0]
            let bodyRects = Array(lineRects[1...])

            let keyRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }

            for (idx, rect) in bodyRects.enumerated() {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: rect) },
                    "[2D unclosed final '\(tail)'] Missing redaction for line #\(idx + 1) ('\(bodyLines[idx])') at \(rect); got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: beginRect) },
                "[2D unclosed final '\(tail)'] BEGIN header must NOT be redacted"
            )
        }
    }

    func testDeterministicWrapWidthFuzzZeroMidKeyAborts() {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        let wrapWidths = [48, 52, 57, 60, 62, 63, 64]
        let keyCount = 50
        let linesPerKey = 24

        var state: UInt64 = 0x5EED_B45E_6410_2026
        func nextUInt64() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        func makeDeterministicKeyLines() -> [String] {
            var base64Lines: [String] = []
            base64Lines.reserveCapacity(linesPerKey)
            for _ in 0..<linesPerKey {
                var chars: [Character] = []
                chars.reserveCapacity(64)
                for _ in 0..<64 {
                    chars.append(alphabet[Int(nextUInt64() & 63)])
                }
                base64Lines.append(String(chars))
            }
            return base64Lines
        }

        func wrapLines(_ rawLines: [String], width: Int) -> [String] {
            var wrapped: [String] = []
            for line in rawLines {
                let chars = Array(line)
                var offset = 0
                while offset < chars.count {
                    let end = min(chars.count, offset + width)
                    wrapped.append(String(chars[offset..<end]))
                    offset = end
                }
            }
            return wrapped
        }

        for keyIndex in 0..<keyCount {
            let rawLines = makeDeterministicKeyLines()
            for width in wrapWidths {
                let wrapped = wrapLines(rawLines, width: width)

                // 1. Closed PEM (BEGIN ... END): 100% of wrapped lines must be redacted with zero aborts.
                let closedPEM = (["-----BEGIN PRIVATE KEY-----"] + wrapped + ["-----END PRIVATE KEY-----"]).joined(separator: "\n")
                let closedHits = SensitiveEntityScanner.matchTextEntities(in: closedPEM, enabledKinds: [.privateKey]).map(\.match)
                XCTAssertEqual(
                    closedHits,
                    wrapped,
                    "Closed key #\(keyIndex) wrapped at width \(width) dropped lines (\(closedHits.count)/\(wrapped.count))"
                )

                // 2. Unclosed PEM (no END footer, scrolled mid-key): zero mid-key aborts across all lines.
                let unclosedPEM = (["-----BEGIN PRIVATE KEY-----"] + wrapped).joined(separator: "\n")
                let unclosedHits = SensitiveEntityScanner.matchTextEntities(in: unclosedPEM, enabledKinds: [.privateKey]).map(\.match)
                let lastLineHasAlnum = wrapped.last?.contains(where: { $0.isASCII && ($0.isLetter || $0.isNumber) }) ?? false
                if lastLineHasAlnum {
                    XCTAssertEqual(
                        unclosedHits,
                        wrapped,
                        "Unclosed key #\(keyIndex) wrapped at width \(width) dropped lines (\(unclosedHits.count)/\(wrapped.count))"
                    )
                } else {
                    XCTAssertEqual(
                        unclosedHits,
                        Array(wrapped.dropLast()),
                        "Unclosed key #\(keyIndex) wrapped at width \(width) aborted before final symbol-only line"
                    )
                }

                // 3. OCRRedactionGateway parity on a representative sample across every wrap width.
                if keyIndex < 5 {
                    let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: closedPEM, policy: .redactHighRisk)
                    let expectedLines = ["-----BEGIN PRIVATE KEY-----"]
                        + Array(repeating: "[REDACTED_KEY]", count: wrapped.count)
                        + ["-----END PRIVATE KEY-----"]
                    XCTAssertEqual(
                        sanitized.displayText.components(separatedBy: "\n"),
                        expectedLines,
                        "OCRRedactionGateway mismatch on key #\(keyIndex) width \(width)"
                    )
                }
            }
        }
    }

    func testFalsePositivePreservationUIButtonsNonKeyPanesAndSidebar() throws {
        let body1 = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS"
        let body2 = "H596u0A2epDXwYs70bf4HFLV9Kb+UrfxXQTr204L8KaWK3Vf3VMrssNGA"
        let uiButtons = [
            "Copy", "Download", "Save", "Cancel",
            "Download Key", "Save Changes", "Copy Private Key", "RSA-2048"
        ]

        // 1. 1D: Every UI button below an unclosed private key must remain unredacted (individually and stacked).
        for button in uiButtons {
            let text = """
            -----BEGIN PRIVATE KEY-----
            \(body1)
            \(body2)
            \(button)
            """
            let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, [body1, body2], "UI button '\(button)' below unclosed key must NOT be redacted; got \(hits)")
            let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: text, policy: .redactHighRisk)
            XCTAssertTrue(sanitized.displayText.contains(button), "OCRRedactionGateway must preserve UI button '\(button)'")
        }

        // 2. 1D: Generic non-SSH Public Key blocks containing pathological wrapped tails remain unredacted,
        //        while CSR and Certificate blocks containing those same pathological tails ARE fully redacted.
        let excludedPublicKeyHeaders: [(header: String, footer: String, firstLine: String)] = [
            ("-----BEGIN PUBLIC KEY-----", "-----END PUBLIC KEY-----", "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAy8aB3cD4eF5gH"),
            ("-----BEGIN RSA PUBLIC KEY-----", "-----END RSA PUBLIC KEY-----", "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAy8aB3cD4eF5gH"),
            ("-----BEGIN EC PUBLIC KEY-----", "-----END EC PUBLIC KEY-----", "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE+aWESj1JMhW64ePUPXNne"),
            ("-----BEGIN SM2 PUBLIC KEY-----", "-----END SM2 PUBLIC KEY-----", "MFkwEwYHKoZIzj0CAQYIKoEcz1UBgi0DQgAEdZWxb+fvBtX/YcrExGgOE"),
            ("-----BEGIN PGP PUBLIC KEY BLOCK-----", "-----END PGP PUBLIC KEY BLOCK-----", "mQINBGaB3cD4eF5gH6iJ7kL8mN9oP0qR1sT2uV3wX4yZ5aB6cD7eF8gH9")
        ]
        for pub in excludedPublicKeyHeaders {
            let blockText = """
            \(pub.header)
            \(pub.firstLine)
            Ljcjulf
            FYYYnIY4QU6t0tKWFITJt3A12ugd3m/9ijBWzb/GgsP4wfkeDJXQfV243
            kpxqzr
            aHfc/aBywSx7/CKyFajksPZ2YumoCQYRmMVEd54anzfGSrY/GuHqWoXDs
            ABCDEFG
            d6TwuNy06V8fn3q7QDZ6kNfBizs5t/gcUtX0pv5St/FdB0vY7gvwppYrd
            9482716
            KcYAkJSY9ZKa6r5bv2knBU6iZyyWBMo3HgGqcpnsv8WEuuVHjznmZtHR9
            ab
            \(pub.footer)
            """
            let hits = SensitiveEntityScanner.matchTextEntities(in: blockText, enabledKinds: [.privateKey])
            XCTAssertTrue(hits.isEmpty, "Generic Public Key block '\(pub.header)' with wrapped tails must NOT be redacted; got \(hits)")
        }

        let protectedCSRAndCertHeaders: [(header: String, footer: String, firstLine: String)] = [
            ("-----BEGIN CERTIFICATE REQUEST-----", "-----END CERTIFICATE REQUEST-----", "MIICRTCCAS0CAQAwADCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCg"),
            ("-----BEGIN CERTIFICATE-----", "-----END CERTIFICATE-----", "MIIGhTCCB02gAwIBAgIQBfP9jkGa5xI19PVpfCAGVjANBgkqhkiG9w0BA")
        ]
        for protected in protectedCSRAndCertHeaders {
            let expectedBodyLines = [
                protected.firstLine,
                "Ljcjulf",
                "FYYYnIY4QU6t0tKWFITJt3A12ugd3m/9ijBWzb/GgsP4wfkeDJXQfV243",
                "kpxqzr",
                "aHfc/aBywSx7/CKyFajksPZ2YumoCQYRmMVEd54anzfGSrY/GuHqWoXDs",
                "ABCDEFG",
                "d6TwuNy06V8fn3q7QDZ6kNfBizs5t/gcUtX0pv5St/FdB0vY7gvwppYrd",
                "9482716",
                "KcYAkJSY9ZKa6r5bv2knBU6iZyyWBMo3HgGqcpnsv8WEuuVHjznmZtHR9",
                "ab"
            ]
            let blockText = ([protected.header] + expectedBodyLines + [protected.footer]).joined(separator: "\n")
            let hits = SensitiveEntityScanner.matchTextEntities(in: blockText, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, expectedBodyLines, "Protected block '\(protected.header)' with wrapped tails must redact all body lines; got \(hits)")
        }

        // 3. 1D: Interleaved `gongy` + `下载` sidebar remains unredacted while surrounding private key lines are redacted.
        let body3 = "muq+W79pJwV0omcslgTKNx4BqnKZ7L/FhLrlR4855mbR0fTh+9KRnW6z4"
        let sidebarText = """
        -----BEGIN PRIVATE KEY-----
        \(body1)
        Ljcjulf
        \(body2)
        gongy
        下载
        \(body3)
        JCUmPWS
        """
        let sidebarHits = SensitiveEntityScanner.matchTextEntities(in: sidebarText, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(sidebarHits, [body1, "Ljcjulf", body2, body3, "JCUmPWS"], "gongy/下载 sidebar must stay unredacted; got \(sidebarHits)")

        // 4. 2D: UI buttons directly below an unclosed private key (both WITH and WITHOUT a textarea border).
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let boxBg = NSColor(srgbRed: 0.13, green: 0.16, blue: 0.21, alpha: 1.0)
        let boxBorder = NSColor(srgbRed: 0.35, green: 0.40, blue: 0.49, alpha: 1.0)
        let lightText = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let uiFont = NSFont.systemFont(ofSize: 18, weight: .medium)
        let pitch: CGFloat = 36

        for withBorder in [true, false] {
            for button in uiButtons {
                let borderBottomY: CGFloat = 40 + 3 * pitch + 8
                let buttonY: CGFloat = withBorder ? borderBottomY + 10 : 40 + 3 * pitch + 2
                let rects: [RenderedRectSpec] = withBorder ? [
                    RenderedRectSpec(
                        rect: CGRect(x: 40, y: 24, width: 980, height: borderBottomY - 24),
                        fill: boxBg,
                        stroke: boxBorder,
                        lineWidth: 1.5
                    )
                ] : []
                let specs: [RenderedTextSpec] = [
                    RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 60, y: 40), font: monoFont, color: lightText),
                    RenderedTextSpec(body1, at: CGPoint(x: 60, y: 40 + pitch), font: monoFont, color: lightText),
                    RenderedTextSpec(body2, at: CGPoint(x: 60, y: 40 + 2 * pitch), font: monoFont, color: lightText),
                    RenderedTextSpec(button, at: CGPoint(x: 60, y: buttonY), font: uiFont, color: lightText)
                ]
                let (image, lineRects) = try renderSyntheticImage(
                    width: 1080,
                    height: 240,
                    background: darkBg,
                    rects: rects,
                    lines: specs
                )
                let keyRegions = try SensitiveEntityScanner.scan(
                    in: image,
                    config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                    primaryLanguage: "en-US"
                ).filter { $0.kind == .privateKey }

                XCTAssertEqual(
                    keyRegions.count,
                    2,
                    "[border=\(withBorder), button='\(button)'] Expected only 2 body lines redacted; got \(keyRegions.map(\.imageBoundingBox))"
                )
                XCTAssertFalse(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[3]) },
                    "[border=\(withBorder)] UI button '\(button)' below unclosed key must NOT be redacted"
                )
            }
        }

        // 5. 2D: Sidebar `gongy` + `下载` next to a dark wrapped private key + right-hand Certificate pane with `Ljcjulf`.
        let sideSpecs: [RenderedTextSpec] = [
            RenderedTextSpec("gongy", at: CGPoint(x: 32, y: 92), font: uiFont, color: lightText),
            RenderedTextSpec("下载", at: CGPoint(x: 32, y: 132), font: uiFont, color: lightText),
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 180, y: 40), font: monoFont, color: lightText),
            RenderedTextSpec(body1, at: CGPoint(x: 180, y: 40 + pitch), font: monoFont, color: lightText),
            RenderedTextSpec("Ljcjulf", at: CGPoint(x: 180, y: 40 + 2 * pitch), font: monoFont, color: lightText),
            RenderedTextSpec(body2, at: CGPoint(x: 180, y: 40 + 3 * pitch), font: monoFont, color: lightText),
            RenderedTextSpec("-----BEGIN CERTIFICATE-----", at: CGPoint(x: 1000, y: 40), font: monoFont, color: lightText),
            RenderedTextSpec("MIIGhTCCB02gAwIBAgIQBfP9jkGa5xI19PVpfCAGVjANBgkqhkiG9w0BA", at: CGPoint(x: 1000, y: 40 + pitch), font: monoFont, color: lightText),
            RenderedTextSpec("Ljcjulf", at: CGPoint(x: 1000, y: 40 + 2 * pitch), font: monoFont, color: lightText),
            RenderedTextSpec("MQSwCQYDVQQGEwJVUzEYMBYGA1UECgwPU1NMIENvcnBvcmF0aW9uMSYwJ", at: CGPoint(x: 1000, y: 40 + 3 * pitch), font: monoFont, color: lightText)
        ]
        let (sideImage, sideRects) = try renderSyntheticImage(
            width: 1820,
            height: 240,
            background: darkBg,
            lines: sideSpecs
        )
        let sideKeyRegions = try SensitiveEntityScanner.scan(
            in: sideImage,
            config: AutoRedactionConfig(enabledKinds: allKinds),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        for idx in [3, 4, 5, 7, 8, 9] {
            XCTAssertTrue(
                sideKeyRegions.contains { region($0, matchesLineRect: sideRects[idx]) },
                "Middle private-key and right certificate body line index \(idx) must be redacted; got \(sideKeyRegions.map(\.imageBoundingBox))"
            )
        }
        for forbiddenIdx in [0, 1, 2, 6] {
            XCTAssertFalse(
                sideKeyRegions.contains { region($0, matchesLineRect: sideRects[forbiddenIdx]) },
                "Sidebar/header line index \(forbiddenIdx) must NOT be redacted; got \(sideKeyRegions.map(\.imageBoundingBox))"
            )
        }
        XCTAssertTrue(
            sideKeyRegions.allSatisfy { $0.imageBoundingBox.maxX < 980 || $0.imageBoundingBox.minX > 980 },
            "No redaction box may span between Private Key and Certificate panes: \(sideKeyRegions.map(\.imageBoundingBox))"
        )

        // 5b. 2D companion: sidebar `gongy` + `下载` next to Private Key + right-hand PUBLIC KEY pane with `Ljcjulf` stays unredacted.
        let sidePubSpecs: [RenderedTextSpec] = [
            RenderedTextSpec("gongy", at: CGPoint(x: 32, y: 92), font: uiFont, color: lightText),
            RenderedTextSpec("下载", at: CGPoint(x: 32, y: 132), font: uiFont, color: lightText),
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 180, y: 40), font: monoFont, color: lightText),
            RenderedTextSpec(body1, at: CGPoint(x: 180, y: 40 + pitch), font: monoFont, color: lightText),
            RenderedTextSpec("Ljcjulf", at: CGPoint(x: 180, y: 40 + 2 * pitch), font: monoFont, color: lightText),
            RenderedTextSpec(body2, at: CGPoint(x: 180, y: 40 + 3 * pitch), font: monoFont, color: lightText),
            RenderedTextSpec("-----BEGIN PUBLIC KEY-----", at: CGPoint(x: 1000, y: 40), font: monoFont, color: lightText),
            RenderedTextSpec("MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAy8aB3cD4eF5gH", at: CGPoint(x: 1000, y: 40 + pitch), font: monoFont, color: lightText),
            RenderedTextSpec("Ljcjulf", at: CGPoint(x: 1000, y: 40 + 2 * pitch), font: monoFont, color: lightText),
            RenderedTextSpec("mN9oP0qR1sT2uV3wX4yZ5aB6cD7eF8gH9iJ0kL1mN2oP3qR4sT5uV6wX7", at: CGPoint(x: 1000, y: 40 + 3 * pitch), font: monoFont, color: lightText)
        ]
        let (sidePubImage, sidePubRects) = try renderSyntheticImage(
            width: 1820,
            height: 240,
            background: darkBg,
            lines: sidePubSpecs
        )
        let sidePubKeyRegions = try SensitiveEntityScanner.scan(
            in: sidePubImage,
            config: AutoRedactionConfig(enabledKinds: allKinds),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        for idx in 3...5 {
            XCTAssertTrue(sidePubKeyRegions.contains { region($0, matchesLineRect: sidePubRects[idx]) })
        }
        for forbiddenIdx in [0, 1, 2, 6, 7, 8, 9] {
            XCTAssertFalse(
                sidePubKeyRegions.contains { region($0, matchesLineRect: sidePubRects[forbiddenIdx]) },
                "Sidebar/header/public-key line index \(forbiddenIdx) must NOT be redacted; got \(sidePubKeyRegions.map(\.imageBoundingBox))"
            )
        }
    }

    func testScanEndOnlyDarkPrivateKeyWithKatakanaDashOCRAndLowXHeightTopTail() throws {
        let nonDERBody1 = "bB/M56u0A2epDXwYs70bf4HFLV9Kb+UrfxXQTr204L8KaWK3Vf3VMrssN"
        let nonDERBody2 = "H596u0A2epDXwYs70bf4HFLV9Kb+UrfxXQTr204L8KaWK3Vf3VMrssNGA"

        // 1. 1D: Katakana prolonged sound mark dashes (`ー` U+30FC / `ｰ` U+FF70) in BEGIN/END and non-key headers
        let katakanaKey = """
        ーーーーーBEGIN PRIVATE KEYーーーーー
        \(nonDERBody1)
        acemnos
        \(nonDERBody2)
        ーーーーーEND PRIVATE KEYーーーーー
        """
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: katakanaKey, enabledKinds: [.privateKey]).map(\.match),
            [nonDERBody1, "acemnos", nonDERBody2]
        )

        let halfwidthEndOnly = """
        Ljcjulf
        \(nonDERBody1)
        \(nonDERBody2)
        ｰｰｰｰｰEND PRIVATE KEYｰｰｰｰｰ
        """
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: halfwidthEndOnly, enabledKinds: [.privateKey]).map(\.match),
            ["Ljcjulf", nonDERBody1, nonDERBody2]
        )

        let katakanaCert = """
        ーーーーーBEGIN CERTIFICATEーーーーー
        MIIGhTCCB02gAwIBAgIQBfP9jkGa5xI19PVpfCAGVjANBgkqhkiG9w0BA
        acemnos
        ーーーーーEND CERTIFICATEーーーーー
        """
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: katakanaCert, enabledKinds: [.privateKey]).map(\.match),
            ["MIIGhTCCB02gAwIBAgIQBfP9jkGa5xI19PVpfCAGVjANBgkqhkiG9w0BA", "acemnos"],
            "Katakana-dash CERTIFICATE body lines must be redacted while preserving headers"
        )

        let katakanaPublicKey = """
        ーーーーーBEGIN PUBLIC KEYーーーーー
        MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAy8aB3cD4eF5gH
        acemnos
        ーーーーーEND PUBLIC KEYーーーーー
        """
        XCTAssertTrue(
            SensitiveEntityScanner.matchTextEntities(in: katakanaPublicKey, enabledKinds: [.privateKey]).isEmpty,
            "Katakana-dash PUBLIC KEY block must NOT be redacted"
        )

        // 2. 2D real Vision OCR: scrolled-down END-only dark keys (where Vision Rev 3 can decode dashes as U+30FC)
        //    with TitleCase (`Ljcjulf`), low x-height (`acemnos`), all-lowercase (`kpxqzr`), and 2-char (`ab`) top lines.
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 38

        for topTail in ["Ljcjulf", "acemnos", "kpxqzr", "ab"] {
            let specs: [RenderedTextSpec] = [
                RenderedTextSpec(topTail, at: CGPoint(x: 48, y: 36), font: monoFont, color: codeColor),
                RenderedTextSpec(nonDERBody1, at: CGPoint(x: 48, y: 36 + pitch), font: monoFont, color: codeColor),
                RenderedTextSpec(nonDERBody2, at: CGPoint(x: 48, y: 36 + 2 * pitch), font: monoFont, color: codeColor),
                RenderedTextSpec("-----END PRIVATE KEY-----", at: CGPoint(x: 48, y: 36 + 3 * pitch), font: monoFont, color: codeColor)
            ]
            let (image, lineRects) = try renderSyntheticImage(
                width: 1080,
                height: 220,
                background: darkBg,
                lines: specs
            )
            let keyRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }

            for idx in 0..<3 {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[END-only dark top='\(topTail)'] Missing redaction for body line #\(idx + 1) at \(lineRects[idx]); got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            XCTAssertFalse(
                keyRegions.contains { region($0, matchesLineRect: lineRects[3]) },
                "[END-only dark top='\(topTail)'] END PRIVATE KEY footer must NOT be redacted"
            )
        }
    }

    func testScanRecoversVisionDroppedSingleCharWrappedBase64LinesWithoutBlankLineFalsePositives() throws {
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 38

        // 1. Dark-theme unclosed key with 1-char 'o' wrapped line (Vision OCR can drop 'o' creating a 2x gap)
        let darkLines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwS",
            "o",
            "H596u0A2epDXwYs70bf4HFLV9Kb+UrfxXQTr204L8KaWK3Vf3VMrssNGA",
            "muq+W79pJwV0omcslgTKNx4BqnKZ7L/FhLrlR4855mbR0fTh+9KRnW6z4"
        ]
        var darkSpecs: [RenderedTextSpec] = [
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 48, y: 36), font: monoFont, color: codeColor)
        ]
        for (idx, line) in darkLines.enumerated() {
            darkSpecs.append(RenderedTextSpec(line, at: CGPoint(x: 48, y: 36 + CGFloat(idx + 1) * pitch), font: monoFont, color: codeColor))
        }
        let (darkImage, darkRects) = try renderSyntheticImage(
            width: 1080,
            height: 270,
            background: darkBg,
            lines: darkSpecs
        )
        let darkRegions = try SensitiveEntityScanner.scan(
            in: darkImage,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        for idx in 0..<darkLines.count {
            XCTAssertTrue(
                darkRegions.contains { region($0, matchesLineRect: darkRects[idx + 1]) },
                "[dark dropped 'o'] Missing redaction for line #\(idx + 1) ('\(darkLines[idx])') at \(darkRects[idx + 1]); got \(darkRegions.map(\.imageBoundingBox))"
            )
        }
        XCTAssertFalse(
            darkRegions.contains { region($0, matchesLineRect: darkRects[0]) },
            "[dark dropped 'o'] BEGIN header must NOT be redacted"
        )

        // 2. Light-theme wrap-63 alternating key with multiple 1-char wrapped tails ('h', 'e', 'q')
        let lightBodyLines = [
            "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC93aZwSdaAwIE",
            "h",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/",
            "e",
            "H596u0A2epDXwYs70bf4HFLV9Kb+UrfxXQTr204L8KaWK3Vf3VMrssNGAJCUmPW",
            "q",
            "muq+W79pJwV0omcslgTKNx4BqnKZ7L/FhLrlR4855mbR0fTh+9KRnW6z4Vk97S2"
        ]
        var lightSpecs: [RenderedTextSpec] = [
            RenderedTextSpec("-----BEGIN PRIVATE KEY-----", at: CGPoint(x: 48, y: 36), font: monoFont, color: .black)
        ]
        for (idx, line) in lightBodyLines.enumerated() {
            lightSpecs.append(RenderedTextSpec(line, at: CGPoint(x: 48, y: 36 + CGFloat(idx + 1) * pitch), font: monoFont, color: .black))
        }
        lightSpecs.append(
            RenderedTextSpec("-----END PRIVATE KEY-----", at: CGPoint(x: 48, y: 36 + CGFloat(lightBodyLines.count + 1) * pitch), font: monoFont, color: .black)
        )
        let (lightImage, lightRects) = try renderSyntheticImage(
            width: 1120,
            height: 430,
            background: .white,
            lines: lightSpecs
        )
        let lightRegions = try SensitiveEntityScanner.scan(
            in: lightImage,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        for idx in 0..<lightBodyLines.count {
            XCTAssertTrue(
                lightRegions.contains { region($0, matchesLineRect: lightRects[idx + 1]) },
                "[light wrap-63] Missing redaction for line #\(idx + 1) ('\(lightBodyLines[idx])') at \(lightRects[idx + 1]); got \(lightRegions.map(\.imageBoundingBox))"
            )
        }
        XCTAssertFalse(lightRegions.contains { region($0, matchesLineRect: lightRects[0]) })
        XCTAssertFalse(lightRegions.contains { region($0, matchesLineRect: lightRects.last!) })

        // 3. 2D encrypted PEM with an empty blank line after DEK-Info must NOT create a bogus box in the blank line
        let encSpecs: [RenderedTextSpec] = [
            RenderedTextSpec("-----BEGIN RSA PRIVATE KEY-----", at: CGPoint(x: 48, y: 36), font: monoFont, color: codeColor),
            RenderedTextSpec("Proc-Type: 4,ENCRYPTED", at: CGPoint(x: 48, y: 36 + pitch), font: monoFont, color: codeColor),
            RenderedTextSpec("DEK-Info: AES-128-CBC,0123456789ABCDEF0123456789ABCDEF", at: CGPoint(x: 48, y: 36 + 2 * pitch), font: monoFont, color: codeColor),
            // Intentionally leave y = 36 + 3 * pitch completely blank
            RenderedTextSpec("k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z", at: CGPoint(x: 48, y: 36 + 4 * pitch), font: monoFont, color: codeColor),
            RenderedTextSpec("F8gH9iJ0kL1mN2oP3qR4sT5uV6wX7yZ8aB9cD0eF1gH2iJ3kL4mN5oP6qR7sT8uV", at: CGPoint(x: 48, y: 36 + 5 * pitch), font: monoFont, color: codeColor),
            RenderedTextSpec("-----END RSA PRIVATE KEY-----", at: CGPoint(x: 48, y: 36 + 6 * pitch), font: monoFont, color: codeColor)
        ]
        let (encImage, encRects) = try renderSyntheticImage(
            width: 1120,
            height: 330,
            background: darkBg,
            lines: encSpecs
        )
        let encRegions = try SensitiveEntityScanner.scan(
            in: encImage,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        XCTAssertEqual(
            encRegions.count,
            2,
            "2D encrypted PEM must redact only the 2 Base64 body lines without touching the blank line: \(encRegions.map(\.imageBoundingBox))"
        )
        XCTAssertTrue(encRegions.contains { region($0, matchesLineRect: encRects[3]) })
        XCTAssertTrue(encRegions.contains { region($0, matchesLineRect: encRects[4]) })
        let blankBand = CGRect(x: 40, y: 36 + 3 * pitch, width: 900, height: 24)
        XCTAssertFalse(
            encRegions.contains { $0.imageBoundingBox.intersects(blankBand) },
            "Empty blank line in 2D encrypted PEM must NOT be redacted"
        )
    }

    // MARK: - Monospace Sub-Range Helper for Partial-Line 2D Assertions

    private func monospaceProbeRect(
        in lineRect: CGRect,
        totalChars: Int,
        startChar: Int,
        endChar: Int
    ) -> CGRect {
        let charWidth = lineRect.width / CGFloat(max(1, totalChars))
        let x = lineRect.minX + CGFloat(startChar) * charWidth
        let w = max(4, CGFloat(max(1, endChar - startChar)) * charWidth)
        return CGRect(x: x, y: lineRect.minY, width: w, height: lineRect.height)
    }

    // MARK: - CSRs (RSA, EC P-256/P-384, SM2)

    func testCSRsAcrossRSAECAndSM2AnchoredUnanchoredAndHeadingFallback() throws {
        // Real OpenSSL-generated RSA-2048, EC P-256, EC P-384, and SM2 CSR bodies
        let rsaCSRBody = [
            "MIICcTCCAVkCAQAwLDEYMBYGA1UEAwwPcnNhLmV4YW1wbGUuY29tMRAwDgYDVQQK",
            "DAdUZXN0T3JnMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA7h7qJzJU",
            "NJmEdoKn8tk2kP+3HSfmEkspewrlgyJQKcySTBFcBJe26xp9KO3+5DMXJWJW8OAT"
        ]
        let ec256CSRBody = [
            "MIHoMIGQAgEAMC4xGjAYBgNVBAMMEWVjMjU2LmV4YW1wbGUuY29tMRAwDgYDVQQK",
            "DAdUZXN0T3JnMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE+aWESj1JMhW64ePU",
            "PXNneRZMuv3ou9jgekQx787CFxptEkFMbgOQHfrMjAli4jxNoQUHGcSRF57uzDtA",
            "uVnSiaAAMAoGCCqGSM49BAMCA0cAMEQCIHF90mD2eIiK0RiM3dvodxObqcuruXcf",
            "Lm1QeJm4icMmAiBA1IL8kmEOjo1362MstSnKnSI1CT93QHGSKQuoiG/Z7A=="
        ]
        let ec384CSRBody = [
            "MIIBJTCBrQIBADAuMRowGAYDVQQDDBFlYzM4NC5leGFtcGxlLmNvbTEQMA4GA1UE",
            "CgwHVGVzdE9yZzB2MBAGByqGSM49AgEGBSuBBAAiA2IABChXVucIuM9EdxsJrrnl",
            "THnq467V2sYrRGzZR6T0RTHpcxX7cVEhYjVbbnJrkDRL7RYIdymYb0ekWWmm9zYg"
        ]
        let sm2CSRBody = [
            "MIHoMIGOAgEAMCwxGDAWBgNVBAMMD3NtMi5leGFtcGxlLmNvbTEQMA4GA1UECgwH",
            "VGVzdE9yZzBZMBMGByqGSM49AgEGCCqBHM9VAYItA0IABHWVsW/n7wbV/2HKxMRo",
            "DhI/Qgvurwr9DzIhQvE1MWNtEd/ZKNTqpklJeHVdlBdFyGZXhAmptgkjDr/d5PNJ",
            "lbWgADAKBggqgRzPVQGDdQNJADBGAiEA4B2Rw4oySQozgb4gIn+mAFmuYPCCTZc6",
            "SUSF4g/JxNoCIQCh5M9vnJnZvbzsuPHDn+81nOaekWbNHekH1kK2PR6+vQ=="
        ]
        let middleNonDERBody = [
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4noBeP",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1xoallIEL"
        ]

        // 1. 1D + OCRRedactionGateway: Anchored CSR headers across RSA, EC, and SM2
        let anchoredCases: [(name: String, header: String, footer: String, body: [String])] = [
            ("RSA CERTIFICATE REQUEST", "-----BEGIN CERTIFICATE REQUEST-----", "-----END CERTIFICATE REQUEST-----", rsaCSRBody),
            ("RSA NEW CERTIFICATE REQUEST", "-----BEGIN NEW CERTIFICATE REQUEST-----", "-----END NEW CERTIFICATE REQUEST-----", rsaCSRBody),
            ("EC P-256 CERTIFICATE REQUEST", "-----BEGIN CERTIFICATE REQUEST-----", "-----END CERTIFICATE REQUEST-----", ec256CSRBody),
            ("EC P-384 CERTIFICATE REQUEST", "-----BEGIN CERTIFICATE REQUEST-----", "-----END CERTIFICATE REQUEST-----", ec384CSRBody),
            ("SM2 CERTIFICATE REQUEST", "-----BEGIN SM2 CERTIFICATE REQUEST-----", "-----END SM2 CERTIFICATE REQUEST-----", sm2CSRBody),
            ("SM2 generic CERTIFICATE REQUEST", "-----BEGIN CERTIFICATE REQUEST-----", "-----END CERTIFICATE REQUEST-----", sm2CSRBody),
            ("X509 CERTIFICATE REQUEST", "-----BEGIN X509 CERTIFICATE REQUEST-----", "-----END X509 CERTIFICATE REQUEST-----", rsaCSRBody)
        ]

        for item in anchoredCases {
            let pem = ([item.header] + item.body + [item.footer]).joined(separator: "\n")
            let hits = SensitiveEntityScanner.matchTextEntities(in: pem, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, item.body, "[\(item.name)] Expected all CSR body lines matched; got \(hits)")

            let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: pem, policy: .redactHighRisk)
            let expectedLines = [item.header] + Array(repeating: "[REDACTED_KEY]", count: item.body.count) + [item.footer]
            XCTAssertEqual(
                sanitized.displayText.components(separatedBy: "\n"),
                expectedLines,
                "[\(item.name)] OCRRedactionGateway mismatch"
            )
        }

        // 2. 1D + OCRRedactionGateway: Unanchored CSRs (RSA MIIC..., EC P-256 MIH..., EC P-384 MIIB..., SM2 CSR) + heading fallback
        let unanchoredCases: [(name: String, heading: String?, body: [String])] = [
            ("Unanchored RSA CSR", nil, rsaCSRBody),
            ("Unanchored EC P-256 CSR", nil, ec256CSRBody),
            ("Unanchored EC P-384 CSR", nil, ec384CSRBody),
            ("Unanchored SM2 CSR", nil, sm2CSRBody),
            ("Heading fallback 证书签名请求 (CSR)", "证书签名请求 (CSR)", middleNonDERBody)
        ]

        for item in unanchoredCases {
            let text = ((item.heading.map { [$0] } ?? []) + item.body).joined(separator: "\n")
            let hits = SensitiveEntityScanner.matchTextEntities(in: text, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, item.body, "[\(item.name)] Expected all CSR lines matched; got \(hits)")

            let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: text, policy: .redactHighRisk)
            for line in item.body {
                XCTAssertFalse(sanitized.displayText.contains(line), "[\(item.name)] Gateway leaked CSR line")
            }
            if let heading = item.heading {
                XCTAssertTrue(sanitized.displayText.contains(heading), "[\(item.name)] Gateway must preserve heading")
            }
        }

        // 3. 2D real Vision OCR: Anchored SM2/NEW CSRs, unanchored RSA/EC/SM2 CSRs, and `证书签名请求 (CSR)` heading fallback
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let headingFont = NSFont.systemFont(ofSize: 22, weight: .semibold)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 36

        let imageCases: [(name: String, heading: String?, header: String?, body: [String], footer: String?)] = [
            ("2D SM2 CSR anchored", nil, "-----BEGIN SM2 CERTIFICATE REQUEST-----", sm2CSRBody, "-----END SM2 CERTIFICATE REQUEST-----"),
            ("2D NEW CSR anchored", nil, "-----BEGIN NEW CERTIFICATE REQUEST-----", rsaCSRBody, "-----END NEW CERTIFICATE REQUEST-----"),
            ("2D Unanchored RSA CSR", nil, nil, rsaCSRBody, nil),
            ("2D Unanchored EC P-256 CSR", nil, nil, ec256CSRBody, nil),
            ("2D Unanchored EC P-384 CSR", nil, nil, ec384CSRBody, nil),
            ("2D Unanchored SM2 CSR", nil, nil, sm2CSRBody, nil),
            ("2D CSR heading fallback", "证书签名请求 (CSR)", nil, middleNonDERBody, nil)
        ]

        for item in imageCases {
            var specs: [RenderedTextSpec] = []
            var y: CGFloat = 36
            var forbiddenIndices: [Int] = []
            if let heading = item.heading {
                forbiddenIndices.append(specs.count)
                specs.append(RenderedTextSpec(heading, at: CGPoint(x: 48, y: y), font: headingFont, color: codeColor))
                y += 46
            }
            if let header = item.header {
                forbiddenIndices.append(specs.count)
                specs.append(RenderedTextSpec(header, at: CGPoint(x: 48, y: y), font: monoFont, color: codeColor))
                y += pitch
            }
            let bodyStart = specs.count
            for line in item.body {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 48, y: y), font: monoFont, color: codeColor))
                y += pitch
            }
            let bodyEnd = specs.count
            if let footer = item.footer {
                forbiddenIndices.append(specs.count)
                specs.append(RenderedTextSpec(footer, at: CGPoint(x: 48, y: y), font: monoFont, color: codeColor))
                y += pitch
            }

            let (image, lineRects) = try renderSyntheticImage(
                width: 1180,
                height: Int(ceil(y)) + 40,
                background: darkBg,
                lines: specs
            )
            let keyRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: item.heading != nil ? "zh-Hans" : "en-US"
            ).filter { $0.kind == .privateKey }

            for idx in bodyStart..<bodyEnd {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[\(item.name)] Missing redaction for CSR line #\(idx - bodyStart + 1); got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            for idx in forbiddenIndices {
                XCTAssertFalse(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[\(item.name)] Heading/header/footer at index \(idx) must stay unredacted; got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
        }
    }

    // MARK: - Certificates & Multi-Certificate Chains (RSA, EC P-256/P-384, SM2)

    func testCertificatesAcrossRSAECAndSM2ChainsUnanchoredAndHeadingFallback() throws {
        let rsaCertBody = [
            "MIIDGDCCAgCgAwIBAgIUG1cc/oTKehkasCEl33dWjPjrQoQwDQYJKoZIhvcNAQEL",
            "BQAwLDEYMBYGA1UEAwwPcnNhLmV4YW1wbGUuY29tMRAwDgYDVQQKDAdUZXN0T3Jn",
            "MB4XDTI2MTIyMDAwMjc0OFoXDTI3MTIyMDAwMjc0OFowLDEYMBYGA1UEAwwPcnNh"
        ]
        let ec256CertBody = [
            "MIIBkDCCATagAwIBAgIUAwQavv833onX9IkQr+52x8KdY08wCgYIKoZIzj0EAwIw",
            "LjEaMBgGA1UEAwwRZWMyNTYuZXhhbXBsZS5jb20xEDAOBgNVBAoMB1Rlc3RPcmcw",
            "HhcNMjYxMjIwMDAyNzQ4WhcNMjcxMjIwMDAyNzQ4WjAuMRowGAYDVQQDDBFlYzI1"
        ]
        let ec384CertBody = [
            "MIIBzTCCAVOgAwIBAgIUdwf9RiXJMh3VXZ9NoE8V1Dl2zLYwCgYIKoZIzj0EAwIw",
            "LjEaMBgGA1UEAwwRZWMzODQuZXhhbXBsZS5jb20xEDAOBgNVBAoMB1Rlc3RPcmcw",
            "HhcNMjYxMjIwMDAyODAzWhcNMjcxMjIwMDAyODAzWjAuMRowGAYDVQQDDBFlYzM4"
        ]
        let sm2CertBody = [
            "MIIBjDCCATKgAwIBAgIUGE24jxMAnFVI+BbCCYq8/v1w6fswCgYIKoEcz1UBg3Uw",
            "LDEYMBYGA1UEAwwPc20yLmV4YW1wbGUuY29tMRAwDgYDVQQKDAdUZXN0T3JnMB4X",
            "DTI2MTIyMDAwMjc0OFoXDTI3MTIyMDAwMjc0OFowLDEYMBYGA1UEAwwPc20yLmV4"
        ]
        let pkcs7Body = [
            "MIIBYAYJKoZIhvcNAQcCoIIBUTCCAU0CAQExADALBgkqhkiG9w0BBwGgggE1MIIB",
            "MQYJKoZIhvcNAQcBoIIBIgSCAh4wggIaMIIBAgYJKoZIhvcNAQcBoIH1BIHyMIIB"
        ]
        let middleNonDERBody = [
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4noBeP",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1xoallIEL"
        ]

        // 1. 1D + OCRRedactionGateway: All certificate PEM header variants
        let certHeaderCases: [(name: String, header: String, footer: String, body: [String])] = [
            ("BEGIN CERTIFICATE (RSA)", "-----BEGIN CERTIFICATE-----", "-----END CERTIFICATE-----", rsaCertBody),
            ("BEGIN TRUSTED CERTIFICATE", "-----BEGIN TRUSTED CERTIFICATE-----", "-----END TRUSTED CERTIFICATE-----", rsaCertBody),
            ("BEGIN X509 CERTIFICATE", "-----BEGIN X509 CERTIFICATE-----", "-----END X509 CERTIFICATE-----", ec256CertBody),
            ("BEGIN X.509 CERTIFICATE", "-----BEGIN X.509 CERTIFICATE-----", "-----END X.509 CERTIFICATE-----", ec384CertBody),
            ("BEGIN SM2 CERTIFICATE", "-----BEGIN SM2 CERTIFICATE-----", "-----END SM2 CERTIFICATE-----", sm2CertBody),
            ("BEGIN PKCS7", "-----BEGIN PKCS7-----", "-----END PKCS7-----", pkcs7Body)
        ]

        for item in certHeaderCases {
            let pem = ([item.header] + item.body + [item.footer]).joined(separator: "\n")
            let hits = SensitiveEntityScanner.matchTextEntities(in: pem, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, item.body, "[\(item.name)] Expected all certificate body lines matched; got \(hits)")

            let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: pem, policy: .redactHighRisk)
            let expectedLines = [item.header] + Array(repeating: "[REDACTED_KEY]", count: item.body.count) + [item.footer]
            XCTAssertEqual(
                sanitized.displayText.components(separatedBy: "\n"),
                expectedLines,
                "[\(item.name)] OCRRedactionGateway mismatch"
            )
        }

        // 2. 1D + OCRRedactionGateway: Multi-certificate chain (3 consecutive BEGIN CERTIFICATE...END CERTIFICATE blocks)
        let chainLines =
            ["-----BEGIN CERTIFICATE-----"] + rsaCertBody + ["-----END CERTIFICATE-----"] +
            ["-----BEGIN CERTIFICATE-----"] + ec256CertBody + ["-----END CERTIFICATE-----"] +
            ["-----BEGIN CERTIFICATE-----"] + sm2CertBody + ["-----END CERTIFICATE-----"]
        let chainText = chainLines.joined(separator: "\n")
        let expectedChainBodies = rsaCertBody + ec256CertBody + sm2CertBody
        let chainHits = SensitiveEntityScanner.matchTextEntities(in: chainText, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(chainHits, expectedChainBodies, "All 3 certs in chain must have their bodies redacted; got \(chainHits)")

        let sanitizedChain = OCRRedactionGateway.sanitizeForIndex(rawText: chainText, policy: .redactHighRisk)
        XCTAssertEqual(
            sanitizedChain.displayText.components(separatedBy: "-----BEGIN CERTIFICATE-----").count - 1,
            3,
            "All 3 BEGIN CERTIFICATE headers must be preserved in chain"
        )
        XCTAssertEqual(
            sanitizedChain.displayText.components(separatedBy: "-----END CERTIFICATE-----").count - 1,
            3,
            "All 3 END CERTIFICATE footers must be preserved in chain"
        )
        for line in expectedChainBodies {
            XCTAssertFalse(sanitizedChain.displayText.contains(line), "Chain leaked certificate body line")
        }

        // 3. 1D: Unanchored X.509 certs (RSA, EC P-256, EC P-384, SM2) + `证书 (Certificate)` heading fallback
        for (name, lines) in [
            ("Unanchored RSA cert", rsaCertBody),
            ("Unanchored EC P-256 cert", ec256CertBody),
            ("Unanchored EC P-384 cert", ec384CertBody),
            ("Unanchored SM2 cert", sm2CertBody)
        ] {
            let hits = SensitiveEntityScanner.matchTextEntities(in: lines.joined(separator: "\n"), enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, lines, "[\(name)] Unanchored certificate must be detected; got \(hits)")
        }
        let certHeadingText = (["证书 (Certificate)"] + middleNonDERBody).joined(separator: "\n")
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: certHeadingText, enabledKinds: [.privateKey]).map(\.match),
            middleNonDERBody,
            "`证书 (Certificate)` heading fallback must redact middle-of-cert Base64 lines"
        )

        // 4. 2D real Vision OCR: Multi-certificate chain (2 consecutive certs), SM2 cert, PKCS7, unanchored certs & heading fallback
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let headingFont = NSFont.systemFont(ofSize: 22, weight: .semibold)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 36

        // 4a. 2-certificate chain in one column (RSA leaf + SM2 intermediate)
        let twoCertChainLines =
            ["-----BEGIN CERTIFICATE-----"] + rsaCertBody + ["-----END CERTIFICATE-----"] +
            ["-----BEGIN CERTIFICATE-----"] + sm2CertBody + ["-----END CERTIFICATE-----"]
        let chainBodyIndices = Set([1, 2, 3, 6, 7, 8])
        let chainHeaderIndices = Set([0, 4, 5, 9])
        let chainSpecs = twoCertChainLines.enumerated().map { idx, line in
            RenderedTextSpec(line, at: CGPoint(x: 48, y: 36 + CGFloat(idx) * pitch), font: monoFont, color: codeColor)
        }
        let (chainImage, chainRects) = try renderSyntheticImage(
            width: 1180,
            height: Int(ceil(36 + CGFloat(twoCertChainLines.count + 1) * pitch)) + 20,
            background: darkBg,
            lines: chainSpecs
        )
        let chainRegions = try SensitiveEntityScanner.scan(
            in: chainImage,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        for idx in chainBodyIndices {
            XCTAssertTrue(
                chainRegions.contains { region($0, matchesLineRect: chainRects[idx]) },
                "[2D cert chain] Missing redaction for cert body line #\(idx); got \(chainRegions.map(\.imageBoundingBox))"
            )
        }
        for idx in chainHeaderIndices {
            XCTAssertFalse(
                chainRegions.contains { region($0, matchesLineRect: chainRects[idx]) },
                "[2D cert chain] Header/footer line #\(idx) must stay unredacted; got \(chainRegions.map(\.imageBoundingBox))"
            )
        }

        // 4b. Anchored SM2 cert / PKCS7, unanchored RSA/EC/SM2 certs + `证书 (Certificate)` heading fallback in 2D
        let cert2DCases: [(name: String, heading: String?, header: String?, body: [String], footer: String?)] = [
            ("2D BEGIN SM2 CERTIFICATE", nil, "-----BEGIN SM2 CERTIFICATE-----", sm2CertBody, "-----END SM2 CERTIFICATE-----"),
            ("2D BEGIN PKCS7", nil, "-----BEGIN PKCS7-----", pkcs7Body, "-----END PKCS7-----"),
            ("2D Unanchored RSA cert", nil, nil, rsaCertBody, nil),
            ("2D Unanchored EC P-256 cert", nil, nil, ec256CertBody, nil),
            ("2D Unanchored SM2 cert", nil, nil, sm2CertBody, nil),
            ("2D Certificate heading fallback", "证书 (Certificate)", nil, middleNonDERBody, nil)
        ]
        for item in cert2DCases {
            var specs: [RenderedTextSpec] = []
            var forbiddenIndices: [Int] = []
            var y: CGFloat = 36
            if let heading = item.heading {
                forbiddenIndices.append(specs.count)
                specs.append(RenderedTextSpec(heading, at: CGPoint(x: 48, y: y), font: headingFont, color: codeColor))
                y += 46
            }
            if let header = item.header {
                forbiddenIndices.append(specs.count)
                specs.append(RenderedTextSpec(header, at: CGPoint(x: 48, y: y), font: monoFont, color: codeColor))
                y += pitch
            }
            let bodyStart = specs.count
            for line in item.body {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 48, y: y), font: monoFont, color: codeColor))
                y += pitch
            }
            let bodyEnd = specs.count
            if let footer = item.footer {
                forbiddenIndices.append(specs.count)
                specs.append(RenderedTextSpec(footer, at: CGPoint(x: 48, y: y), font: monoFont, color: codeColor))
                y += pitch
            }
            let (image, lineRects) = try renderSyntheticImage(
                width: 1180,
                height: Int(ceil(y)) + 40,
                background: darkBg,
                lines: specs
            )
            let keyRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: item.heading != nil ? "zh-Hans" : "en-US"
            ).filter { $0.kind == .privateKey }

            for idx in bodyStart..<bodyEnd {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[\(item.name)] Missing redaction for line #\(idx - bodyStart + 1); got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            for idx in forbiddenIndices {
                XCTAssertFalse(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[\(item.name)] Heading/header/footer at index \(idx) must stay unredacted"
                )
            }
        }
    }

    // MARK: - Encrypted / Protected Keys (RSA, EC, SM2, Ed25519)

    func testEncryptedAndProtectedKeysAcrossRSAECSM2AndEd25519() throws {
        // Real OpenSSL PBES2 encrypted PKCS#8 payloads
        let rsaEncPKCS8 = [
            "MIIFNTBfBgkqhkiG9w0BBQ0wUjAxBgkqhkiG9w0BBQwwJAQQtWYZyn8XuNX2EMOJ",
            "NAc63wICCAAwDAYIKoZIhvcNAgkFADAdBglghkgBZQMEASoEEE5EhJ3NSUV9Z3N4",
            "xFMR2mUEggTQIEt5FVOobsUiDa7W8WhaDavKwP7miF2MQE3H4NQ1nyp8EFyLyW6L"
        ]
        let ec256EncPKCS8 = [
            "MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBDaGnv3E3BmCvDk4MOV",
            "XRbaAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQa+36pvo1CozaMU+s",
            "31ZO1wSBkMJ2mfNWKExwRGtY19HMPxo/toMkJLjx8Z8n9zb+18kybMBLr3xLN/Mu"
        ]
        let ec384EncPKCS8 = [
            "MIIBJDBfBgkqhkiG9w0BBQ0wUjAxBgkqhkiG9w0BBQwwJAQQH4D7yCzXhWcQTHJf",
            "hunxIwICCAAwDAYIKoZIhvcNAgkFADAdBglghkgBZQMEASoEEA15RT7G7F0ZIP8j",
            "236rWogEgcCbn2ecfJKM8TpQ867AhZ7fgMDfM4yj9Pj64QMqJUOyvpD2jzFiLS1o"
        ]
        let sm2EncPKCS8 = [
            "MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBBWehDfnGk5Iu/E6Wqv",
            "goizAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQe+X79335T0tZFjPV",
            "klBtrwSBkB/USu5m0dWYjzxIdfv73KZVSH4X7FFPRp+1S1jBwLSSHJde3MGeiWT1"
        ]
        let ed25519EncPKCS8 = [
            "MIGjMF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBDy0F+CRThWFBHKaRnE",
            "VbwhAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQSyyRM0QgI0zA6gQY",
            "5CV21QRA12wwyDUHOVDKcUcncYQodMJ5I5gL5D+kugsyMQSLysOWvtqPaPG4zwic"
        ]
        let legacyCipherBody = [
            "rRviqRPCbKHMUvr4VkQvCzW1Lqa/NPD/4jGXyBN8bQmgp+8LMyUGua4n4CPxgtmM",
            "u2toDy7tl8fZ0nfLlYFNq9hlmCFSOiDwpv7bTxNM0vyjYcLNst60nH65iGA4nM7U",
            "rPKgJU5dqXUZh+RyHglbMqBqpT8SnTcms5IOZU5Buqs="
        ]

        // 1. 1D + OCRRedactionGateway: Anchored encrypted & protected headers
        let anchoredEncCases: [(name: String, header: String, footer: String, body: [String])] = [
            ("PKCS#8 RSA Encrypted", "-----BEGIN ENCRYPTED PRIVATE KEY-----", "-----END ENCRYPTED PRIVATE KEY-----", rsaEncPKCS8),
            ("PKCS#8 EC256 Encrypted", "-----BEGIN ENCRYPTED PRIVATE KEY-----", "-----END ENCRYPTED PRIVATE KEY-----", ec256EncPKCS8),
            ("PKCS#8 EC384 Encrypted", "-----BEGIN ENCRYPTED PRIVATE KEY-----", "-----END ENCRYPTED PRIVATE KEY-----", ec384EncPKCS8),
            ("PKCS#8 SM2 Encrypted", "-----BEGIN ENCRYPTED PRIVATE KEY-----", "-----END ENCRYPTED PRIVATE KEY-----", sm2EncPKCS8),
            ("PKCS#8 Ed25519 Encrypted", "-----BEGIN ENCRYPTED PRIVATE KEY-----", "-----END ENCRYPTED PRIVATE KEY-----", ed25519EncPKCS8),
            ("BEGIN ENCRYPTED SM2 PRIVATE KEY", "-----BEGIN ENCRYPTED SM2 PRIVATE KEY-----", "-----END ENCRYPTED SM2 PRIVATE KEY-----", legacyCipherBody),
            ("BEGIN PROTECTED KEY", "-----BEGIN PROTECTED KEY-----", "-----END PROTECTED KEY-----", legacyCipherBody),
            ("BEGIN ENCRYPTED KEY", "-----BEGIN ENCRYPTED KEY-----", "-----END ENCRYPTED KEY-----", legacyCipherBody)
        ]

        for item in anchoredEncCases {
            let pem = ([item.header] + item.body + [item.footer]).joined(separator: "\n")
            let hits = SensitiveEntityScanner.matchTextEntities(in: pem, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, item.body, "[\(item.name)] All encrypted body lines must be detected; got \(hits)")

            let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: pem, policy: .redactHighRisk)
            let expectedLines = [item.header] + Array(repeating: "[REDACTED_KEY]", count: item.body.count) + [item.footer]
            XCTAssertEqual(sanitized.displayText.components(separatedBy: "\n"), expectedLines, "[\(item.name)] Gateway mismatch")
        }

        // 2. 1D + OCRRedactionGateway: Legacy encrypted PEM (RSA, EC, SM2) with Proc-Type + DEK-Info + blank line
        for keyType in ["RSA PRIVATE KEY", "EC PRIVATE KEY", "SM2 PRIVATE KEY"] {
            let legacyPEM = """
            -----BEGIN \(keyType)-----
            Proc-Type: 4,ENCRYPTED
            DEK-Info: AES-256-CBC,566A37324D8CEE1171C1B34B4BC70C7F

            \(legacyCipherBody[0])
            \(legacyCipherBody[1])
            \(legacyCipherBody[2])
            -----END \(keyType)-----
            """
            let hits = SensitiveEntityScanner.matchTextEntities(in: legacyPEM, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, legacyCipherBody, "[Legacy encrypted \(keyType)] Expected only the 3 Base64 body lines; got \(hits)")

            let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: legacyPEM, policy: .redactHighRisk)
            XCTAssertTrue(sanitized.displayText.contains("Proc-Type: 4,ENCRYPTED"))
            XCTAssertTrue(sanitized.displayText.contains("DEK-Info: AES-256-CBC,566A37324D8CEE1171C1B34B4BC70C7F"))
            for line in legacyCipherBody {
                XCTAssertFalse(sanitized.displayText.contains(line))
            }
        }

        // 3. 1D: Unanchored encrypted PKCS#8 (PBES2 OID) across RSA, EC256, EC384, SM2, Ed25519
        for (name, body) in [
            ("Unanchored RSA PBES2", rsaEncPKCS8),
            ("Unanchored EC256 PBES2", ec256EncPKCS8),
            ("Unanchored EC384 PBES2", ec384EncPKCS8),
            ("Unanchored SM2 PBES2", sm2EncPKCS8),
            ("Unanchored Ed25519 PBES2", ed25519EncPKCS8)
        ] {
            let hits = SensitiveEntityScanner.matchTextEntities(in: body.joined(separator: "\n"), enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, body, "[\(name)] Unanchored encrypted PKCS#8 PBES2 must be detected; got \(hits)")
        }

        // 4. 2D real Vision OCR: Legacy encrypted SM2 PEM (preserving metadata & blank line) + anchored PROTECTED KEY + unanchored PBES2
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 36

        let sm2LegacySpecs: [RenderedTextSpec] = [
            RenderedTextSpec("-----BEGIN SM2 PRIVATE KEY-----", at: CGPoint(x: 48, y: 36), font: monoFont, color: codeColor),
            RenderedTextSpec("Proc-Type: 4,ENCRYPTED", at: CGPoint(x: 48, y: 36 + pitch), font: monoFont, color: codeColor),
            RenderedTextSpec("DEK-Info: AES-256-CBC,566A37324D8CEE1171C1B34B4BC70C7F", at: CGPoint(x: 48, y: 36 + 2 * pitch), font: monoFont, color: codeColor),
            // Blank line at y = 36 + 3 * pitch
            RenderedTextSpec(legacyCipherBody[0], at: CGPoint(x: 48, y: 36 + 4 * pitch), font: monoFont, color: codeColor),
            RenderedTextSpec(legacyCipherBody[1], at: CGPoint(x: 48, y: 36 + 5 * pitch), font: monoFont, color: codeColor),
            RenderedTextSpec(legacyCipherBody[2], at: CGPoint(x: 48, y: 36 + 6 * pitch), font: monoFont, color: codeColor),
            RenderedTextSpec("-----END SM2 PRIVATE KEY-----", at: CGPoint(x: 48, y: 36 + 7 * pitch), font: monoFont, color: codeColor)
        ]
        let (sm2LegacyImg, sm2LegacyRects) = try renderSyntheticImage(width: 1180, height: 370, background: darkBg, lines: sm2LegacySpecs)
        let sm2LegacyRegions = try SensitiveEntityScanner.scan(
            in: sm2LegacyImg,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        XCTAssertEqual(sm2LegacyRegions.count, 3, "Legacy encrypted SM2 PEM must redact only the 3 Base64 body lines; got \(sm2LegacyRegions.map(\.imageBoundingBox))")
        for idx in 3...5 {
            XCTAssertTrue(sm2LegacyRegions.contains { region($0, matchesLineRect: sm2LegacyRects[idx]) })
        }
        for idx in [0, 1, 2, 6] {
            XCTAssertFalse(sm2LegacyRegions.contains { region($0, matchesLineRect: sm2LegacyRects[idx]) })
        }
        let blankBand = CGRect(x: 40, y: 36 + 3 * pitch, width: 900, height: 24)
        XCTAssertFalse(sm2LegacyRegions.contains { $0.imageBoundingBox.intersects(blankBand) })

        // 2D Unanchored PBES2 encrypted PKCS#8 (SM2) + BEGIN PROTECTED KEY
        let unanchoredSpecs = sm2EncPKCS8.enumerated().map { idx, line in
            RenderedTextSpec(line, at: CGPoint(x: 48, y: 36 + CGFloat(idx) * pitch), font: monoFont, color: codeColor)
        }
        let (unanchoredImg, unanchoredRects) = try renderSyntheticImage(width: 1180, height: 210, background: darkBg, lines: unanchoredSpecs)
        let unanchoredRegions = try SensitiveEntityScanner.scan(
            in: unanchoredImg,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }
        for (idx, rect) in unanchoredRects.enumerated() {
            XCTAssertTrue(
                unanchoredRegions.contains { region($0, matchesLineRect: rect) },
                "[2D unanchored SM2 PBES2] Missing line #\(idx + 1); got \(unanchoredRegions.map(\.imageBoundingBox))"
            )
        }

        let protectedSpecs: [RenderedTextSpec] = [
            RenderedTextSpec("-----BEGIN PROTECTED KEY-----", at: CGPoint(x: 48, y: 36), font: monoFont, color: codeColor),
            RenderedTextSpec(legacyCipherBody[0], at: CGPoint(x: 48, y: 36 + pitch), font: monoFont, color: codeColor),
            RenderedTextSpec(legacyCipherBody[1], at: CGPoint(x: 48, y: 36 + 2 * pitch), font: monoFont, color: codeColor),
            RenderedTextSpec("-----END PROTECTED KEY-----", at: CGPoint(x: 48, y: 36 + 3 * pitch), font: monoFont, color: codeColor)
        ]
        let (protectedImg, protectedRects) = try renderSyntheticImage(width: 1180, height: 220, background: darkBg, lines: protectedSpecs)
        let protectedRegions = try SensitiveEntityScanner.scan(
            in: protectedImg,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }
        XCTAssertTrue(protectedRegions.contains { region($0, matchesLineRect: protectedRects[1]) })
        XCTAssertTrue(protectedRegions.contains { region($0, matchesLineRect: protectedRects[2]) })
        XCTAssertFalse(protectedRegions.contains { region($0, matchesLineRect: protectedRects[0]) })
        XCTAssertFalse(protectedRegions.contains { region($0, matchesLineRect: protectedRects[3]) })
    }

    // MARK: - SSH Keys (OpenSSH Single-Line, Wrapped, Private, RFC 4716, PuTTY .ppk v2 & v3)

    func testSSHKeysSingleLineWrappedRFC4716AndPuTTY() throws {
        // Real ssh-keygen & RFC wire-format OpenSSH blobs
        let rsaBlob = "AAAAB3NzaC1yc2EAAAADAQABAAABAQCdJfA0qZ/x7FDiNVaDm1R5OBeGYsFeE8JInWhSslQHhPV+deG/9Y5MYPUmRWTdndr31hkSmPPsbdY8RAqdSsHHLLEeDwNom2oaJrUVghMOVVzRFiav5wGWXZ/Ti+lqJluw1aucqmo1h/SfPMVdy/rq2UABWHuvVGRHMoqyZBWtf8qTCMXlW7pWBYHDXxEfHOLK9RmFD+EX9pdtT+1Z33leYf8mVZysKU8fToXESYgUkWtRqATvLxhLB89zfhEA8buX4A7gJYYQ2MvZaPNxwy5wfeEoNkAoVUvIAmz/dAkn8Q91X/bL00DbdkgixK23xuwfIdlLe47xx84Mq6RRcYvl"
        let ed25519Blob = "AAAAC3NzaC1lZDI1NTE5AAAAIKbbC3rJUkAV9WGjN8Fe81qDvbtIlaje+N4rrw6UBqLe"
        let ecdsa256Blob = "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBLCtXtHHwIjjiemkys+oDOzAgSzZX8YtOSzj1nKuYFFWvRbycvcYqb6MNSOM05N0uNKUtk8L6jOWQXL71WyK96U="
        let ecdsa384Blob = "AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBBekpxKpqATdEBot/LBthsOHlenmxzAWJUFDUc5hPu912Wf+SwFPXWhKNOEgQ+XqTUrQfXaTpoN6K6OEXnmiPQwHOasZ2JcF1OkfdxtXFSVl9Isx9UOYBhZlnz8m3I94pw=="
        let sm2Blob = "AAAAB3NzaC1zbTIAAAAJc20ycDI1NnYxAAAAQQQBAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj9A"
        let skEd25519Blob = "AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIAoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpAAAABHNzaDo="
        let certEd25519Blob = "AAAAIHNzaC1lZDI1NTE5LWNlcnQtdjAxQG9wZW5zc2guY29tAAAAIBERERERERERERERERERERERERERERERERERERERERERAAAAICIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiAAAAAAAAAAEAAAABAAAACXVzZXItY2VydAAAAAcAAAADb3BzAAAAAGVT8QAAAAAAa0nSAAAAAAAAAAAAAAAAAAAAADMAAAALc3NoLWVkMjU1MTkAAAAgMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMAAABTAAAAC3NzaC1lZDI1NTE5AAAAQEREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREQ="

        // 1. 1D + OCRRedactionGateway: Single-line OpenSSH keys (with/without authorized_keys options & plain comment)
        let singleLineSSH: [(name: String, prefix: String, blob: String, comment: String?)] = [
            ("ssh-rsa", "ssh-rsa", rsaBlob, "deploy-rsa-01"),
            ("ssh-ed25519", "ssh-ed25519", ed25519Blob, "deploy-ed25519"),
            ("ssh-ed25519 no comment", "ssh-ed25519", ed25519Blob, nil),
            ("ecdsa-sha2-nistp256", "ecdsa-sha2-nistp256", ecdsa256Blob, "bastion-p256"),
            ("ecdsa-sha2-nistp384", "ecdsa-sha2-nistp384", ecdsa384Blob, "bastion-p384"),
            ("ssh-sm2", "ssh-sm2", sm2Blob, "sm2-gateway"),
            ("sk-ssh-ed25519@openssh.com", "sk-ssh-ed25519@openssh.com", skEd25519Blob, "yubikey-token"),
            ("ssh-ed25519-cert-v01@openssh.com", "ssh-ed25519-cert-v01@openssh.com", certEd25519Blob, "prod-cert"),
            ("authorized_keys options", #"command="/usr/bin/backup",no-port-forwarding ssh-ed25519"#, ed25519Blob, "backup-agent")
        ]

        for item in singleLineSSH {
            let line = item.comment.map { "\(item.prefix) \(item.blob) \($0)" } ?? "\(item.prefix) \(item.blob)"
            let hits = SensitiveEntityScanner.matchTextEntities(in: line, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, [item.blob], "[\(item.name)] Expected ONLY the Base64 blob redacted; got \(hits)")

            let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: line, policy: .redactHighRisk)
            XCTAssertFalse(sanitized.displayText.contains(item.blob), "[\(item.name)] Gateway leaked SSH blob")
            XCTAssertTrue(sanitized.displayText.contains("[REDACTED_KEY]"), "[\(item.name)] Gateway missing [REDACTED_KEY]")
            XCTAssertTrue(sanitized.displayText.contains(item.prefix), "[\(item.name)] Gateway must preserve key-type/options prefix")
            if let comment = item.comment {
                XCTAssertTrue(sanitized.displayText.contains(comment), "[\(item.name)] Gateway must preserve plain comment '\(comment)'")
            }
        }

        // 1b. 1D + OCRRedactionGateway: Multi-line wrapped OpenSSH keys (with trailing plain comment) & unanchored SSH blobs
        let wrappedSSHText = """
        ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAy
        NTYAAABBBLCtXtHHwIjjiemkys+oDOzAgSzZX8YtOSzj1nKuYFFWvRbycvcYqb6M
        NSOM05N0uNKUtk8L6jOWQXL71WyK96U= deploy-bastion
        """
        let wrappedSSHHits = SensitiveEntityScanner.matchTextEntities(in: wrappedSSHText, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(
            wrappedSSHHits,
            [
                "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAy",
                "NTYAAABBBLCtXtHHwIjjiemkys+oDOzAgSzZX8YtOSzj1nKuYFFWvRbycvcYqb6M",
                "NSOM05N0uNKUtk8L6jOWQXL71WyK96U="
            ],
            "Wrapped OpenSSH key must redact all 3 Base64 chunks while preserving key-type and plain comment; got \(wrappedSSHHits)"
        )
        let sanitizedWrappedSSH = OCRRedactionGateway.sanitizeForIndex(rawText: wrappedSSHText, policy: .redactHighRisk)
        XCTAssertTrue(sanitizedWrappedSSH.displayText.contains("ecdsa-sha2-nistp256"))
        XCTAssertTrue(sanitizedWrappedSSH.displayText.contains("deploy-bastion"))
        XCTAssertFalse(sanitizedWrappedSSH.displayText.contains("AAAAE2VjZHNh"))
        XCTAssertFalse(sanitizedWrappedSSH.displayText.contains("NSOM05N0uNKUtk8"))

        for (name, blob) in [
            ("Unanchored ssh-rsa blob", rsaBlob),
            ("Unanchored ssh-ed25519 blob", ed25519Blob),
            ("Unanchored ecdsa-sha2-nistp256 blob", ecdsa256Blob),
            ("Unanchored ssh-sm2 blob", sm2Blob)
        ] {
            let unanchoredHits = SensitiveEntityScanner.matchTextEntities(in: blob, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(unanchoredHits, [blob], "[\(name)] Unanchored OpenSSH Base64 blob must be detected; got \(unanchoredHits)")
        }

        // 2. 1D + OCRRedactionGateway: BEGIN OPENSSH PRIVATE KEY + RFC 4716 SSH2 Public & Encrypted Private Key
        let openSSHPrivBody = [
            "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW",
            "QyNTUxOQAAACCm2wt6yVJAFfVhozfBXvNag727SJWo3vjeK68OlAai3gAAAJjT3Lyi09y8",
            "AAAED9YhA5QC80zLjkAGvx86SgCMKwMbXxgxzSnxDWkoYWl6bbC3rJUkAV9WGjN8Fe81qD"
        ]
        let openSSHPrivPEM = (["-----BEGIN OPENSSH PRIVATE KEY-----"] + openSSHPrivBody + ["-----END OPENSSH PRIVATE KEY-----"]).joined(separator: "\n")
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: openSSHPrivPEM, enabledKinds: [.privateKey]).map(\.match),
            openSSHPrivBody
        )

        let rfc4716PubBody = [
            "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBLCtXtHHwIjjiemkys",
            "+oDOzAgSzZX8YtOSzj1nKuYFFWvRbycvcYqb6MNSOM05N0uNKUtk8L6jOWQXL71WyK96U="
        ]
        let rfc4716Pub = """
        ---- BEGIN SSH2 PUBLIC KEY ----
        Subject: ops-deploy
        Comment: "256-bit ECDSA key"
        \(rfc4716PubBody[0])
        \(rfc4716PubBody[1])
        ---- END SSH2 PUBLIC KEY ----
        """
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: rfc4716Pub, enabledKinds: [.privateKey]).map(\.match),
            rfc4716PubBody,
            "RFC 4716 SSH2 PUBLIC KEY must redact Base64 body while preserving headers and Comment/Subject metadata"
        )
        let sanitizedRFC4716Pub = OCRRedactionGateway.sanitizeForIndex(rawText: rfc4716Pub, policy: .redactHighRisk)
        XCTAssertTrue(sanitizedRFC4716Pub.displayText.contains("---- BEGIN SSH2 PUBLIC KEY ----"))
        XCTAssertTrue(sanitizedRFC4716Pub.displayText.contains("Subject: ops-deploy"))
        XCTAssertTrue(sanitizedRFC4716Pub.displayText.contains(#"Comment: "256-bit ECDSA key""#))
        for line in rfc4716PubBody {
            XCTAssertFalse(sanitizedRFC4716Pub.displayText.contains(line))
        }

        let rfc4716EncBody = [
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z",
            "F8gH9iJ0kL1mN2oP3qR4sT5uV6wX7yZ8aB9cD0eF1gH2iJ3kL4mN5oP6qR7sT8uV"
        ]
        let rfc4716Enc = """
        ---- BEGIN SSH2 ENCRYPTED PRIVATE KEY ----
        Subject: bastion-root
        Comment: "encrypted ssh2 key"
        \(rfc4716EncBody[0])
        \(rfc4716EncBody[1])
        ---- END SSH2 ENCRYPTED PRIVATE KEY ----
        """
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: rfc4716Enc, enabledKinds: [.privateKey]).map(\.match),
            rfc4716EncBody,
            "RFC 4716 SSH2 ENCRYPTED PRIVATE KEY must redact Base64 body while preserving headers and metadata"
        )

        // 3. 1D + OCRRedactionGateway: PuTTY .ppk v2 (unencrypted & aes256-cbc) and v3 (Argon2id encrypted)
        let ppkPub1 = "AAAAC3NzaC1lZDI1NTE5AAAAIKbbC3rJUkAV9WGjN8Fe81qDvbtIlaje+N4rrw6U"
        let ppkPub2 = "BqLe"
        let ppkPriv1 = "AAAAIP1iEDlALzTMuOQAa/HzpKAIwrAxtfGDHNKfENaShhaX"
        let ppkPriv2 = "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3q"
        let ppkMacV2 = "4f8e1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b"
        let ppkHashV2 = "9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b"
        let ppkSaltV3 = "0123456789abcdef0123456789abcdef"
        let ppkMacV3 = "8f7e6d5c4b3a291807f6e5d4c3b2a1908f7e6d5c4b3a291807f6e5d4c3b2a190"

        let ppkV2Unencrypted = """
        PuTTY-User-Key-File-2: ssh-ed25519
        Encryption: none
        Comment: prod-v2-key
        Public-Lines: 2
        \(ppkPub1)
        \(ppkPub2)
        Private-Lines: 1
        \(ppkPriv1)
        Private-MAC: \(ppkMacV2)
        """
        let ppkV2Hits = SensitiveEntityScanner.matchTextEntities(in: ppkV2Unencrypted, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(ppkV2Hits, [ppkPub1, ppkPub2, ppkPriv1, ppkMacV2], "PuTTY v2 must redact Public-Lines, Private-Lines, and Private-MAC value; got \(ppkV2Hits)")

        let ppkV2Encrypted = """
        PuTTY-User-Key-File-2: ssh-rsa
        Encryption: aes256-cbc
        Comment: encrypted-v2
        Public-Lines: 1
        \(ppkPub1)
        Private-Lines: 2
        \(ppkPriv1)
        \(ppkPriv2)
        Private-Hash: \(ppkHashV2)
        """
        let ppkV2EncHits = SensitiveEntityScanner.matchTextEntities(in: ppkV2Encrypted, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(ppkV2EncHits, [ppkPub1, ppkPriv1, ppkPriv2, ppkHashV2], "PuTTY v2 encrypted must redact key lines and Private-Hash value; got \(ppkV2EncHits)")

        let ppkV3Encrypted = """
        PuTTY-User-Key-File-3: ssh-ed25519
        Encryption: aes256-cbc
        Comment: prod-v3-argon2
        Public-Lines: 2
        \(ppkPub1)
        \(ppkPub2)
        Key-Derivation: Argon2id
        Argon2-Memory: 8192
        Argon2-Passes: 13
        Argon2-Parallelism: 1
        Argon2-Salt: \(ppkSaltV3)
        Private-Lines: 2
        \(ppkPriv1)
        \(ppkPriv2)
        Private-MAC: \(ppkMacV3)
        """
        let ppkV3Hits = SensitiveEntityScanner.matchTextEntities(in: ppkV3Encrypted, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(
            ppkV3Hits,
            [ppkPub1, ppkPub2, ppkSaltV3, ppkPriv1, ppkPriv2, ppkMacV3],
            "PuTTY v3 encrypted must redact Public-Lines, Argon2-Salt value, Private-Lines, and Private-MAC value; got \(ppkV3Hits)"
        )
        let sanitizedPPKV3 = OCRRedactionGateway.sanitizeForIndex(rawText: ppkV3Encrypted, policy: .redactHighRisk)
        for label in ["PuTTY-User-Key-File-3:", "Encryption: aes256-cbc", "Comment: prod-v3-argon2", "Public-Lines: 2", "Key-Derivation: Argon2id", "Argon2-Salt:", "Private-Lines: 2", "Private-MAC:"] {
            XCTAssertTrue(sanitizedPPKV3.displayText.contains(label), "PuTTY v3 gateway must preserve label '\(label)'")
        }
        for secret in [ppkPub1, ppkPriv1, ppkPriv2, ppkSaltV3, ppkMacV3] {
            XCTAssertFalse(sanitizedPPKV3.displayText.contains(secret), "PuTTY v3 gateway leaked '\(secret)'")
        }

        // 4. 2D real Vision OCR: Single-line OpenSSH keys (prefix & plain comment preserved, Base64 payload redacted)
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 42

        let ssh2DSingleCases: [(prefix: String, blob: String, comment: String)] = [
            ("ssh-ed25519", ed25519Blob, "deploy-box"),
            ("ssh-sm2", sm2Blob, "sm2-node")
        ]
        for item in ssh2DSingleCases {
            let fullLine = "\(item.prefix) \(item.blob) \(item.comment)"
            let (image, lineRects) = try renderSyntheticImage(
                width: 1900,
                height: 120,
                background: darkBg,
                lines: [RenderedTextSpec(fullLine, at: CGPoint(x: 40, y: 40), font: monoFont, color: codeColor)]
            )
            let keyRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }

            let lineRect = lineRects[0]
            let prefixProbe = monospaceProbeRect(in: lineRect, totalChars: fullLine.count, startChar: 0, endChar: max(3, item.prefix.count - 2))
            let blobStart = item.prefix.count + 1
            let blobMidProbe = monospaceProbeRect(in: lineRect, totalChars: fullLine.count, startChar: blobStart + 4, endChar: blobStart + item.blob.count - 4)
            let commentStart = blobStart + item.blob.count + 1
            let commentProbe = monospaceProbeRect(in: lineRect, totalChars: fullLine.count, startChar: commentStart + 2, endChar: fullLine.count)

            XCTAssertTrue(
                keyRegions.contains { $0.imageBoundingBox.intersects(blobMidProbe) },
                "[2D single-line \(item.prefix)] Base64 payload was not redacted; got \(keyRegions.map(\.imageBoundingBox))"
            )
            XCTAssertFalse(
                keyRegions.contains { $0.imageBoundingBox.intersects(prefixProbe) },
                "[2D single-line \(item.prefix)] Key-type prefix must remain unredacted; got \(keyRegions.map(\.imageBoundingBox))"
            )
            XCTAssertFalse(
                keyRegions.contains { $0.imageBoundingBox.intersects(commentProbe) },
                "[2D single-line \(item.prefix)] Plain comment '\(item.comment)' must remain unredacted; got \(keyRegions.map(\.imageBoundingBox))"
            )
        }

        // 5. 2D real Vision OCR: Multi-line wrapped OpenSSH `ssh-rsa` & `ecdsa-sha2-nistp256` in dark textarea with clipped bottom line
        let wrappedSSHCases: [(name: String, prefix: String, lines: [String])] = [
            (
                "Wrapped ssh-rsa with clipped bottom",
                "ssh-rsa",
                [
                    "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCdJfA0qZ/x7FDiNVaDm1R5OBeG",
                    "YsFeE8JInWhSslQHhPV+deG/9Y5MYPUmRWTdndr31hkSmPPsbdY8RAqdSsHHLLEe",
                    "DwNom2oaJrUVghMOVVzRFiav5wGWXZ/Ti+lqJluw1aucqmo1h/SfPMVdy/rq2UAB",
                    "WHuvVGRHMoqyZBWtf8qTCMXlW7pWBYHDXxEfHOLK9RmFD+EX9pdtT+1Z33leYf8m",
                    "VZysKU8fToXESYgUkWtRqATvLxhLB89zfhEA8buX4A7gJYYQ2MvZaPNxwy5wfeEo"
                ]
            ),
            (
                "Wrapped ecdsa-sha2-nistp256 with clipped bottom",
                "ecdsa-sha2-nistp256",
                [
                    "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAy",
                    "NTYAAABBBLCtXtHHwIjjiemkys+oDOzAgSzZX8YtOSzj1nKuYFFWvRbycvcYqb6M",
                    "NSOM05N0uNKUtk8L6jOWQXL71WyK96Uk7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4p",
                    "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4noBeP"
                ]
            )
        ]

        let boxBg = NSColor(srgbRed: 0.13, green: 0.16, blue: 0.21, alpha: 1.0)
        let boxBorder = NSColor(srgbRed: 0.28, green: 0.33, blue: 0.42, alpha: 1.0)
        for item in wrappedSSHCases {
            let boxX: CGFloat = 44
            let boxY: CGFloat = 32
            let textX: CGFloat = 68
            let firstY: CGFloat = 52
            let wrapPitch: CGFloat = 38
            let lastLineTopY = firstY + CGFloat(item.lines.count - 1) * wrapPitch
            let boxBottomY = lastLineTopY + (monoFont.ascender - monoFont.capHeight) + monoFont.capHeight * 0.55

            let specs = item.lines.enumerated().map { idx, line in
                RenderedTextSpec(
                    line,
                    at: CGPoint(x: textX, y: firstY + CGFloat(idx) * wrapPitch),
                    font: monoFont,
                    color: codeColor,
                    clip: idx == item.lines.count - 1 ? .keepTop(fraction: 0.55) : .none
                )
            }
            let (image, lineRects) = try renderSyntheticImage(
                width: 1180,
                height: Int(ceil(boxBottomY)) + 70,
                background: darkBg,
                rects: [
                    RenderedRectSpec(
                        rect: CGRect(x: boxX, y: boxY, width: 1080, height: boxBottomY - boxY),
                        fill: boxBg,
                        stroke: boxBorder,
                        lineWidth: 1.5
                    )
                ],
                lines: specs
            )
            let keyRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }

            // First line: key-type prefix preserved, Base64 payload redacted
            let firstLine = item.lines[0]
            let prefixProbe = monospaceProbeRect(in: lineRects[0], totalChars: firstLine.count, startChar: 0, endChar: max(3, item.prefix.count - 2))
            let payloadProbe = monospaceProbeRect(in: lineRects[0], totalChars: firstLine.count, startChar: item.prefix.count + 3, endChar: firstLine.count - 2)
            XCTAssertTrue(
                keyRegions.contains { $0.imageBoundingBox.intersects(payloadProbe) },
                "[\(item.name)] Line #1 Base64 payload not redacted; got \(keyRegions.map(\.imageBoundingBox))"
            )
            XCTAssertFalse(
                keyRegions.contains { $0.imageBoundingBox.intersects(prefixProbe) },
                "[\(item.name)] Line #1 key-type prefix '\(item.prefix)' must remain unredacted; got \(keyRegions.map(\.imageBoundingBox))"
            )
            // All continuation lines including the clipped bottom line must be redacted
            for idx in 1..<item.lines.count {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[\(item.name)] Wrapped continuation line #\(idx + 1) (clipped=\(idx == item.lines.count - 1)) not redacted; got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
        }

        // 6. 2D real Vision OCR: RFC 4716 SSH2 key & PuTTY .ppk v3 encrypted
        let rfcSpecs: [RenderedTextSpec] = [
            RenderedTextSpec("---- BEGIN SSH2 ENCRYPTED PRIVATE KEY ----", at: CGPoint(x: 48, y: 36), font: monoFont, color: codeColor),
            RenderedTextSpec("Subject: bastion-root", at: CGPoint(x: 48, y: 36 + pitch), font: monoFont, color: codeColor),
            RenderedTextSpec(#"Comment: "encrypted ssh2 key""#, at: CGPoint(x: 48, y: 36 + 2 * pitch), font: monoFont, color: codeColor),
            RenderedTextSpec(rfc4716EncBody[0], at: CGPoint(x: 48, y: 36 + 3 * pitch), font: monoFont, color: codeColor),
            RenderedTextSpec(rfc4716EncBody[1], at: CGPoint(x: 48, y: 36 + 4 * pitch), font: monoFont, color: codeColor),
            RenderedTextSpec("---- END SSH2 ENCRYPTED PRIVATE KEY ----", at: CGPoint(x: 48, y: 36 + 5 * pitch), font: monoFont, color: codeColor)
        ]
        let (rfcImg, rfcRects) = try renderSyntheticImage(width: 1180, height: 320, background: darkBg, lines: rfcSpecs)
        let rfcRegions = try SensitiveEntityScanner.scan(
            in: rfcImg,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }
        for idx in [3, 4] {
            XCTAssertTrue(rfcRegions.contains { region($0, matchesLineRect: rfcRects[idx]) }, "[2D RFC 4716] Missing body line #\(idx)")
        }
        for idx in [0, 1, 2, 5] {
            XCTAssertFalse(rfcRegions.contains { region($0, matchesLineRect: rfcRects[idx]) }, "[2D RFC 4716] Header/metadata line #\(idx) must stay unredacted")
        }

        let ppkLines = [
            "PuTTY-User-Key-File-3: ssh-ed25519",
            "Encryption: aes256-cbc",
            "Comment: prod-v3-argon2",
            "Public-Lines: 2",
            ppkPub1,
            ppkPub2,
            "Key-Derivation: Argon2id",
            "Argon2-Memory: 8192",
            "Argon2-Passes: 13",
            "Argon2-Parallelism: 1",
            "Argon2-Salt: \(ppkSaltV3)",
            "Private-Lines: 2",
            ppkPriv1,
            ppkPriv2,
            "Private-MAC: \(ppkMacV3)"
        ]
        let ppkSpecs = ppkLines.enumerated().map { idx, line in
            RenderedTextSpec(line, at: CGPoint(x: 48, y: 32 + CGFloat(idx) * 34), font: monoFont, color: codeColor)
        }
        let (ppkImg, ppkRects) = try renderSyntheticImage(
            width: 1220,
            height: Int(ceil(32 + CGFloat(ppkLines.count + 1) * 34)) + 20,
            background: darkBg,
            lines: ppkSpecs
        )
        let ppkRegions = try SensitiveEntityScanner.scan(
            in: ppkImg,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }

        // Full Base64 key lines under Public-Lines and Private-Lines redacted
        for idx in [4, 5, 12, 13] {
            XCTAssertTrue(
                ppkRegions.contains { region($0, matchesLineRect: ppkRects[idx]) },
                "[2D PuTTY v3] Missing key line #\(idx) ('\(ppkLines[idx])'); got \(ppkRegions.map(\.imageBoundingBox))"
            )
        }
        // Pure metadata header lines remain unredacted
        for idx in [0, 1, 2, 3, 6, 7, 8, 9, 11] {
            XCTAssertFalse(
                ppkRegions.contains { region($0, matchesLineRect: ppkRects[idx]) },
                "[2D PuTTY v3] Metadata line #\(idx) ('\(ppkLines[idx])') must stay unredacted; got \(ppkRegions.map(\.imageBoundingBox))"
            )
        }
        // Argon2-Salt & Private-MAC: label preserved, hex value redacted
        for (idx, label) in [(10, "Argon2-Salt:"), (14, "Private-MAC:")] {
            let line = ppkLines[idx]
            let labelProbe = monospaceProbeRect(in: ppkRects[idx], totalChars: line.count, startChar: 0, endChar: label.count - 2)
            let valueProbe = monospaceProbeRect(in: ppkRects[idx], totalChars: line.count, startChar: label.count + 3, endChar: line.count - 2)
            XCTAssertTrue(
                ppkRegions.contains { $0.imageBoundingBox.intersects(valueProbe) },
                "[2D PuTTY v3] '\(label)' value was not redacted; got \(ppkRegions.map(\.imageBoundingBox))"
            )
            XCTAssertFalse(
                ppkRegions.contains { $0.imageBoundingBox.intersects(labelProbe) },
                "[2D PuTTY v3] '\(label)' field name must stay unredacted; got \(ppkRegions.map(\.imageBoundingBox))"
            )
        }
    }

    // MARK: - SM2 & EC Private Keys (Anchored & Unanchored)

    func testSM2AndECPrivateKeysAnchoredAndUnanchored() throws {
        // Real SM2 PKCS#8 (with & without pubkey), SM2 SEC1, EC P-256 SEC1/PKCS#8, EC P-384 SEC1/PKCS#8
        let sm2PKCS8WithPub = [
            "MIGHAgEAMBMGByqGSM49AgEGCCqBHM9VAYItBG0wawIBAQQgzDOMTuaZezx6cIfR",
            "zxGuTQNt4pEwg6ee2Y2aeGu/FfWhRANCAAR1lbFv5+8G1f9hysTEaA4SP0IL7q8K",
            "/Q8yIULxNTFjbRHf2SjU6qZJSXh1XZQXRchmV4QJqbYJIw6/3eTzSZW1"
        ]
        let sm2PKCS8NoPub = [
            "MEECAQAwEwYHKoZIzj0CAQYIKoEcz1UBgi0EJzAlAgEBBCATOF2Cp8zxFjtgharP",
            "9Bk+Y4it0vccQWaLsNX6H0Rpjg=="
        ]
        let sm2SEC1 = [
            "MHcCAQEEIBM4XYKnzPEWO2CFqs/0GT5jiK3S9xxBZouw1fofRGmOoAoGCCqBHM9V",
            "AYItoUQDQgAEBzxxptsQRXqv5BlOg7jtIleMwfYrYJXK/zRpntMIPXKn3BFGe7Dl",
            "Gk+Eue4jWI3C9yxhlssANWqf1Ak+c6jdEg=="
        ]
        let ec256SEC1 = [
            "MHcCAQEEIJmEhFsLuscpEFDOV7glf6ctygxD92gt4FYpH/6nDtFHoAoGCCqGSM49",
            "AwEHoUQDQgAE+aWESj1JMhW64ePUPXNneRZMuv3ou9jgekQx787CFxptEkFMbgOQ",
            "HfrMjAli4jxNoQUHGcSRF57uzDtAuVnSiQ=="
        ]
        let ec256PKCS8 = [
            "MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgmYSEWwu6xykQUM5X",
            "uCV/py3KDEP3aC3gVikf/qcO0UehRANCAAT5pYRKPUkyFbrh49Q9c2d5Fky6/ei7",
            "2OB6RDHvzsIXGm0SQUxuA5Ad+syMCWLiPE2hBQcZxJEXnu7MO0C5WdKJ"
        ]
        let ec384SEC1 = [
            "MIGkAgEBBDDo8DEGBq/ilB94/uM5PcC5FGzwHBHjcFuYKRii8rAIcuidJIA0A6bH",
            "/eHLf1m9sMagBwYFK4EEACKhZANiAAQoV1bnCLjPRHcbCa655Ux56uOu1drGK0Rs",
            "2Uek9EUx6XMV+3FRIWI1W25ya5A0S+0WCHcpmG9HpFlppvc2ILrORpvKcN8Pp8QI",
            "9tWn6akE7GokQxtoM+qpgewDhQDwD8A="
        ]

        // 1. 1D + OCRRedactionGateway: Anchored SM2 & EC Private Keys
        let anchoredCases: [(name: String, header: String, footer: String, body: [String])] = [
            ("BEGIN SM2 PRIVATE KEY (PKCS8)", "-----BEGIN SM2 PRIVATE KEY-----", "-----END SM2 PRIVATE KEY-----", sm2PKCS8WithPub),
            ("BEGIN SM2 PRIVATE KEY (SEC1)", "-----BEGIN SM2 PRIVATE KEY-----", "-----END SM2 PRIVATE KEY-----", sm2SEC1),
            ("BEGIN EC PRIVATE KEY (SM2)", "-----BEGIN EC PRIVATE KEY-----", "-----END EC PRIVATE KEY-----", sm2SEC1),
            ("BEGIN EC PRIVATE KEY (P-256)", "-----BEGIN EC PRIVATE KEY-----", "-----END EC PRIVATE KEY-----", ec256SEC1),
            ("BEGIN EC PRIVATE KEY (P-384)", "-----BEGIN EC PRIVATE KEY-----", "-----END EC PRIVATE KEY-----", ec384SEC1),
            ("BEGIN PRIVATE KEY (SM2 with pub)", "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", sm2PKCS8WithPub),
            ("BEGIN PRIVATE KEY (SM2 without pub)", "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", sm2PKCS8NoPub),
            ("BEGIN PRIVATE KEY (P-256)", "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", ec256PKCS8)
        ]

        for item in anchoredCases {
            let pem = ([item.header] + item.body + [item.footer]).joined(separator: "\n")
            let hits = SensitiveEntityScanner.matchTextEntities(in: pem, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, item.body, "[\(item.name)] Expected all key lines matched; got \(hits)")

            let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: pem, policy: .redactHighRisk)
            let expectedLines = [item.header] + Array(repeating: "[REDACTED_KEY]", count: item.body.count) + [item.footer]
            XCTAssertEqual(sanitized.displayText.components(separatedBy: "\n"), expectedLines, "[\(item.name)] Gateway mismatch")
        }

        // 2. 1D: Unanchored SM2 & EC Private Keys (no BEGIN/END headers)
        let unanchoredCases: [(name: String, body: [String])] = [
            ("Unanchored SM2 PKCS8 with pub", sm2PKCS8WithPub),
            ("Unanchored SM2 PKCS8 without pub", sm2PKCS8NoPub),
            ("Unanchored SM2 SEC1", sm2SEC1),
            ("Unanchored EC P-256 SEC1", ec256SEC1),
            ("Unanchored EC P-256 PKCS8", ec256PKCS8),
            ("Unanchored EC P-384 SEC1", ec384SEC1)
        ]
        for item in unanchoredCases {
            let hits = SensitiveEntityScanner.matchTextEntities(in: item.body.joined(separator: "\n"), enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, item.body, "[\(item.name)] Unanchored key must be detected; got \(hits)")
        }

        // 3. 2D real Vision OCR: Anchored SM2 PRIVATE KEY + unanchored SM2 (with & without pub) & EC P-256 SEC1
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let pitch: CGFloat = 36

        let imageCases: [(name: String, header: String?, body: [String], footer: String?)] = [
            ("2D BEGIN SM2 PRIVATE KEY", "-----BEGIN SM2 PRIVATE KEY-----", sm2PKCS8WithPub, "-----END SM2 PRIVATE KEY-----"),
            ("2D Unanchored SM2 PKCS8 with pub", nil, sm2PKCS8WithPub, nil),
            ("2D Unanchored SM2 PKCS8 without pub", nil, sm2PKCS8NoPub, nil),
            ("2D Unanchored EC P-256 SEC1", nil, ec256SEC1, nil)
        ]
        for item in imageCases {
            var specs: [RenderedTextSpec] = []
            var forbiddenIndices: [Int] = []
            var y: CGFloat = 36
            if let header = item.header {
                forbiddenIndices.append(specs.count)
                specs.append(RenderedTextSpec(header, at: CGPoint(x: 48, y: y), font: monoFont, color: codeColor))
                y += pitch
            }
            let bodyStart = specs.count
            for line in item.body {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 48, y: y), font: monoFont, color: codeColor))
                y += pitch
            }
            let bodyEnd = specs.count
            if let footer = item.footer {
                forbiddenIndices.append(specs.count)
                specs.append(RenderedTextSpec(footer, at: CGPoint(x: 48, y: y), font: monoFont, color: codeColor))
                y += pitch
            }

            let (image, lineRects) = try renderSyntheticImage(
                width: 1180,
                height: Int(ceil(y)) + 40,
                background: darkBg,
                lines: specs
            )
            let keyRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }

            for idx in bodyStart..<bodyEnd {
                XCTAssertTrue(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[\(item.name)] Missing redaction for line #\(idx - bodyStart + 1); got \(keyRegions.map(\.imageBoundingBox))"
                )
            }
            for idx in forbiddenIndices {
                XCTAssertFalse(
                    keyRegions.contains { region($0, matchesLineRect: lineRects[idx]) },
                    "[\(item.name)] Header/footer at index \(idx) must stay unredacted"
                )
            }
        }
    }

    // MARK: - Expanded False-Positive Guardrails (Public Keys, New Headings/Prose, Badges, UI Buttons)

    func testFalsePositiveGuardrailsNewHeadingsProsePublicKeysAndBadges() throws {
        // 1. 1D + OCRRedactionGateway: Closed inline PEM below BEGIN SM2 PUBLIC KEY must NOT leak backward
        let sm2PubBody = "MFkwEwYHKoZIzj0CAQYIKoEcz1UBgi0DQgAEdZWxb+fvBtX/YcrExGgOEj9CC+6v"
        let privPayload = "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3q"
        let inlineLine = #""private_key": "-----BEGIN SM2 PRIVATE KEY-----\n\#(privPayload)\n-----END SM2 PRIVATE KEY-----""#
        let sm2PubThenInline = """
        -----BEGIN SM2 PUBLIC KEY-----
        \(sm2PubBody)
        \(inlineLine)
        """
        let inlineHits = SensitiveEntityScanner.matchTextEntities(in: sm2PubThenInline, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertTrue(inlineHits.joined().contains(privPayload), "Inline SM2 private key payload must be detected; got \(inlineHits)")
        XCTAssertFalse(inlineHits.joined().contains(sm2PubBody), "SM2 public key body above closed inline PEM must NOT leak backward; got \(inlineHits)")
        let sanitizedInline = OCRRedactionGateway.sanitizeForIndex(rawText: sm2PubThenInline, policy: .redactHighRisk)
        XCTAssertTrue(sanitizedInline.displayText.contains(sm2PubBody))
        XCTAssertFalse(sanitizedInline.displayText.contains(privPayload))

        // 2. 1D & 2D: Prose and UI buttons under CSR / Certificate / SSH Keys / SM2 headings must NOT be redacted
        let proseUnderHeadings = """
        CSR
        Generate a certificate signing request for your domain
        Copy Download Save

        Certificate
        Upload your TLS certificate chain in PEM format
        证书管理与自动续期配置说明

        SSH Keys
        Add an Ed25519 or ECDSA public key for repository access
        Download Key
        Save Changes

        SM2
        国密算法支持签名与加密证书配置
        """
        let proseHits = SensitiveEntityScanner.matchTextEntities(in: proseUnderHeadings, enabledKinds: [.privateKey])
        XCTAssertTrue(proseHits.isEmpty, "Prose/UI buttons under CSR/Certificate/SSH Keys/SM2 headings must NOT be redacted; got \(proseHits)")

        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let boxBg = NSColor(srgbRed: 0.13, green: 0.16, blue: 0.21, alpha: 1.0)
        let boxBorder = NSColor(srgbRed: 0.42, green: 0.47, blue: 0.56, alpha: 1.0)
        let lightText = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let headingFont = NSFont.systemFont(ofSize: 21, weight: .semibold)
        let bodyFont = NSFont.systemFont(ofSize: 18, weight: .regular)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let badgeFont = NSFont.systemFont(ofSize: 14, weight: .medium)

        let proseSpecs: [RenderedTextSpec] = [
            RenderedTextSpec("CSR", at: CGPoint(x: 48, y: 36), font: headingFont, color: lightText),
            RenderedTextSpec("Generate a certificate signing request for your domain", at: CGPoint(x: 48, y: 74), font: bodyFont, color: lightText),
            RenderedTextSpec("Certificate", at: CGPoint(x: 48, y: 122), font: headingFont, color: lightText),
            RenderedTextSpec("证书管理与自动续期配置说明", at: CGPoint(x: 48, y: 160), font: bodyFont, color: lightText),
            RenderedTextSpec("SSH Keys", at: CGPoint(x: 48, y: 208), font: headingFont, color: lightText),
            RenderedTextSpec("Configure RSA, ECDSA, and SM2 keys for host authentication", at: CGPoint(x: 48, y: 246), font: bodyFont, color: lightText),
            RenderedTextSpec("SM2", at: CGPoint(x: 48, y: 294), font: headingFont, color: lightText),
            RenderedTextSpec("Download Key   Save Changes   Copy", at: CGPoint(x: 48, y: 332), font: bodyFont, color: lightText)
        ]
        let (proseImg, _) = try renderSyntheticImage(width: 1120, height: 390, background: darkBg, lines: proseSpecs)
        let proseRegions = try SensitiveEntityScanner.scan(
            in: proseImg,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "zh-Hans"
        ).filter { $0.kind == .privateKey }
        XCTAssertTrue(proseRegions.isEmpty, "2D prose/UI under CSR/Certificate/SSH Keys/SM2 headings must NOT be redacted; got \(proseRegions.map(\.imageBoundingBox))")

        // 3. 1D & 2D: Metadata badges (`RSA-2048`, `SM2`, `ECDSA`, `PKCS#8`, `X.509`) below unclosed textarea borders must NOT be redacted
        let badges = ["RSA-2048", "SM2", "ECDSA", "PKCS#8", "X.509"]
        let certBody = [
            "MIIBjDCCATKgAwIBAgIUGE24jxMAnFVI+BbCCYq8/v1w6fswCgYIKoEcz1UBg3Uw",
            "LDEYMBYGA1UEAwwPc20yLmV4YW1wbGUuY29tMRAwDgYDVQQKDAdUZXN0T3JnMB4X",
            "DTI2MTIyMDAwMjc0OFoXDTI3MTIyMDAwMjc0OFowLDEYMBYGA1UEAwwPc20yLmV4"
        ]
        for badge in badges {
            let textWithBadge = (["-----BEGIN SM2 CERTIFICATE-----"] + certBody + [badge]).joined(separator: "\n")
            let hits = SensitiveEntityScanner.matchTextEntities(in: textWithBadge, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, certBody, "Metadata badge '\(badge)' below unclosed cert must NOT be redacted in 1D; got \(hits)")

            let pitch: CGFloat = 36
            let borderBottomY: CGFloat = 40 + 4 * pitch + 8
            var specs: [RenderedTextSpec] = [
                RenderedTextSpec("-----BEGIN SM2 CERTIFICATE-----", at: CGPoint(x: 60, y: 40), font: monoFont, color: lightText)
            ]
            for (idx, line) in certBody.enumerated() {
                specs.append(RenderedTextSpec(line, at: CGPoint(x: 60, y: 40 + CGFloat(idx + 1) * pitch), font: monoFont, color: lightText))
            }
            specs.append(RenderedTextSpec(badge, at: CGPoint(x: 60, y: borderBottomY + 8), font: badgeFont, color: lightText))

            let (badgeImg, badgeRects) = try renderSyntheticImage(
                width: 1120,
                height: 290,
                background: darkBg,
                rects: [
                    RenderedRectSpec(
                        rect: CGRect(x: 40, y: 24, width: 1020, height: borderBottomY - 24),
                        fill: boxBg,
                        stroke: boxBorder,
                        lineWidth: 1.5
                    )
                ],
                lines: specs
            )
            let badgeRegions = try SensitiveEntityScanner.scan(
                in: badgeImg,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }

            XCTAssertEqual(
                badgeRegions.count,
                certBody.count,
                "[2D badge '\(badge)'] Only the 3 cert body lines inside textarea must be redacted; got \(badgeRegions.map(\.imageBoundingBox))"
            )
            XCTAssertFalse(
                badgeRegions.contains { region($0, matchesLineRect: badgeRects.last!) },
                "[2D badge '\(badge)'] Metadata badge below textarea border must NOT be redacted"
            )
        }

        // 4. 1D: `gongy` + `下载` sidebar and UI buttons below unclosed CSR/Certificate blocks stay unredacted
        let csrWithSidebarAndButtons = """
        -----BEGIN CERTIFICATE REQUEST-----
        MIHoMIGOAgEAMCwxGDAWBgNVBAMMD3NtMi5leGFtcGxlLmNvbTEQMA4GA1UECgwH
        gongy
        下载
        VGVzdE9yZzBZMBMGByqGSM49AgEGCCqBHM9VAYItA0IABHWVsW/n7wbV/2HKxMRo
        Copy
        Download
        Save
        Download Key
        Save Changes
        """
        let csrSidebarHits = SensitiveEntityScanner.matchTextEntities(in: csrWithSidebarAndButtons, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertEqual(
            csrSidebarHits,
            [
                "MIHoMIGOAgEAMCwxGDAWBgNVBAMMD3NtMi5leGFtcGxlLmNvbTEQMA4GA1UECgwH",
                "VGVzdE9yZzBZMBMGByqGSM49AgEGCCqBHM9VAYItA0IABHWVsW/n7wbV/2HKxMRo"
            ],
            "Sidebar (gongy/下载) and UI buttons below unclosed SM2 CSR must NOT be redacted; got \(csrSidebarHits)"
        )
    }

    // MARK: - Adversarial Regression Tests (Round 3 QA Findings)

    func testRound3QARegressionsConfigPathsShortOpenSSHTailsPuTTYTitleCaseAndOCRTolerance() throws {
        let darkBg = NSColor(srgbRed: 0.09, green: 0.11, blue: 0.15, alpha: 1.0)
        let codeColor = NSColor(srgbRed: 0.88, green: 0.91, blue: 0.96, alpha: 1.0)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 20, weight: .regular)
        let uiFont = NSFont.systemFont(ofSize: 20, weight: .semibold)
        let pitch: CGFloat = 36

        // 1. CamelCase config keys & Unix file paths under Certificate / SSH Key headings must NOT be redacted (1D, Gateway, 2D dark & light)
        let configAndPaths = """
        Certificate Settings
        enableStrictHostKeyChecking
        allowLegacyCertificateChain
        SSH Key Management
        ~/.ssh/id_ed25519.pub
        /etc/ssl/certs/sm2-server.crt
        """
        XCTAssertTrue(
            SensitiveEntityScanner.matchTextEntities(in: configAndPaths, enabledKinds: [.privateKey]).isEmpty,
            "CamelCase config keys and Unix key/cert file paths under headings must NOT match privateKey"
        )
        let sanitizedConfig = OCRRedactionGateway.sanitizeForIndex(rawText: configAndPaths, policy: .redactHighRisk)
        XCTAssertEqual(sanitizedConfig.displayText, configAndPaths, "OCRRedactionGateway must preserve config keys & paths untouched")

        let configLines = configAndPaths.components(separatedBy: "\n")
        for (theme, bg, fg) in [("dark", darkBg, codeColor), ("light", NSColor.white, NSColor.black)] {
            let specs = configLines.enumerated().map { idx, line in
                RenderedTextSpec(
                    line,
                    at: CGPoint(x: 48, y: 36 + CGFloat(idx) * pitch),
                    font: (idx == 0 || idx == 3) ? uiFont : monoFont,
                    color: fg
                )
            }
            let (image, _) = try renderSyntheticImage(width: 960, height: 290, background: bg, lines: specs)
            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }
            XCTAssertTrue(
                regions.isEmpty,
                "[\(theme)] CamelCase config keys & Unix file paths under headings must NOT be redacted in 2D; got \(regions.map(\.imageBoundingBox))"
            )
        }

        // 2. 2-line wrapped OpenSSH keys with short / TitleCase / padding 2nd line (1D + 2D)
        let openSSHLine1 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA/wFa/QluDp5npZ0MRQvCGHZBGJLEICaEHOMM"
        let openSSHLine1Blob = "AAAAC3NzaC1lZDI1NTE5AAAAIA/wFa/QluDp5npZ0MRQvCGHZBGJLEICaEHOMM"
        for tail in ["EzTnXE", "Ljcjulf", "ab=="] {
            let wrapped = "\(openSSHLine1)\n\(tail)"
            let hits = SensitiveEntityScanner.matchTextEntities(in: wrapped, enabledKinds: [.privateKey]).map(\.match)
            XCTAssertEqual(hits, [openSSHLine1Blob, tail], "2-line wrapped OpenSSH with tail '\(tail)' must redact both lines; got \(hits)")

            let specs = [
                RenderedTextSpec(openSSHLine1, at: CGPoint(x: 48, y: 40), font: monoFont, color: codeColor),
                RenderedTextSpec(tail, at: CGPoint(x: 48, y: 40 + pitch), font: monoFont, color: codeColor)
            ]
            let (image, rects) = try renderSyntheticImage(width: 1180, height: 150, background: darkBg, lines: specs)
            let keyRegions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }
            let prefixProbe = monospaceProbeRect(in: rects[0], totalChars: openSSHLine1.count, startChar: 0, endChar: 9)
            let blobProbe = monospaceProbeRect(in: rects[0], totalChars: openSSHLine1.count, startChar: 14, endChar: openSSHLine1.count - 2)
            XCTAssertTrue(keyRegions.contains { $0.imageBoundingBox.intersects(blobProbe) }, "[2D 2-line SSH '\(tail)'] Line 1 blob missing")
            XCTAssertFalse(keyRegions.contains { $0.imageBoundingBox.intersects(prefixProbe) }, "[2D 2-line SSH '\(tail)'] Prefix must stay unredacted")
            XCTAssertTrue(keyRegions.contains { region($0, matchesLineRect: rects[1]) }, "[2D 2-line SSH '\(tail)'] 2nd line '\(tail)' missing; got \(keyRegions.map(\.imageBoundingBox))")
        }

        // 3. PuTTY .ppk v2 TitleCase final line (`Ljcjulf`) directly above `Private-MAC:` (1D, Gateway, 2D)
        let ppkTailLines = [
            "PuTTY-User-Key-File-2: ssh-rsa",
            "Encryption: none",
            "Comment: qa-ppk-tail",
            "Public-Lines: 1",
            "AAAAB3NzaC1yc2EAAAADAQABAAABAQCdJfA0qZ/x7FDiNVaDm1R5OBeGYsFeE8JI",
            "Private-Lines: 4",
            "k7Kp4vR9xN2mQ8wL5jH3fT6yB1cV0nM4pD8sG2hK7rW9xZ3qF6vJ1bN5tQsV4H/Z",
            "R8tY2uI6oP0aS4dF8gH2jK6lZ0xC4vB8nM2qW6eR0tY4uI8oP2aS6dF0ga4noBeP",
            "H9jK3lM7nP1qR5sT9vW3xY7zA1bC5dE9fG3hJ7kL1mN5pQ9rS3tU7vW1xoallIEL",
            "Ljcjulf",
            "Private-MAC: 4f8a9c1e2b3d4e5f60718293a4b5c6d7e8f90a1b"
        ]
        let ppkTailText = ppkTailLines.joined(separator: "\n")
        let ppkTailHits = SensitiveEntityScanner.matchTextEntities(in: ppkTailText, enabledKinds: [.privateKey]).map(\.match)
        XCTAssertTrue(ppkTailHits.contains("Ljcjulf"), "PuTTY TitleCase tail 'Ljcjulf' above Private-MAC must be redacted; got \(ppkTailHits)")
        XCTAssertTrue(ppkTailHits.contains("4f8a9c1e2b3d4e5f60718293a4b5c6d7e8f90a1b"))

        let ppkTailSpecs = ppkTailLines.enumerated().map { idx, line in
            RenderedTextSpec(line, at: CGPoint(x: 48, y: 32 + CGFloat(idx) * 34), font: monoFont, color: codeColor)
        }
        let (ppkTailImg, ppkTailRects) = try renderSyntheticImage(width: 1180, height: 440, background: darkBg, lines: ppkTailSpecs)
        let ppkTailRegions = try SensitiveEntityScanner.scan(
            in: ppkTailImg,
            config: AutoRedactionConfig(enabledKinds: [.privateKey]),
            primaryLanguage: "en-US"
        ).filter { $0.kind == .privateKey }
        for idx in [4, 6, 7, 8, 9] {
            XCTAssertTrue(
                ppkTailRegions.contains { region($0, matchesLineRect: ppkTailRects[idx]) },
                "[2D PuTTY TitleCase tail] Missing redaction at line #\(idx) ('\(ppkTailLines[idx])'); got \(ppkTailRegions.map(\.imageBoundingBox))"
            )
        }

        // 4 & 5. Light-theme unanchored SM2 CSR (with mid-line OCR glitch resilience) & SM2 SEC1 (MHcCAQEE -> MHCCAQEE resilience)
        let sm2CSRLight = [
            "MIHsMIGTAgEAMDExHzAdBgNVBAMMFnNtMi12ZXJpZnkuZXhhbXBsZS5jb20xDjAM",
            "BgNVBAoMBVFBT3JnMFkwEwYHKoZIzj0CAQYIKoEcz1UBgi0DQgAE+aWESj1JMhW6",
            "4ePUPXNneRZMuv3ou9jgekQx787CFxptEkFMbgOQHfrMjAli4jxNoQUHGcSRF57u"
        ]
        let sm2SEC1Light = [
            "MHcCAQEEIHKFuzcGHVh7vX2M4KXyTBo+tXN2r9G8Vj1W9muteyxOoAoGCCqBHM9V",
            "AYItoUQDQgAEBzxxptsQRXqv5BlOg7jtIleMwfYrYJXK/zRpntMIPXKn3BFGe7Dl",
            "Gk+Eue4jWI3C9yxhlssANWqf1Ak+c6jdEg=="
        ]
        // Also directly test 1D resilience to mid-line glitch char and MHCCAQEE case misread
        let sm2CSRGlitched1D = "MIHsMIGTAgEAMDExHzAdBgNVBAMMFnN†Mi12ZXJpZnkuZXhhbXBsZS5jb20xDjAM\n" + sm2CSRLight[1] + "\n" + sm2CSRLight[2]
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: sm2CSRGlitched1D, enabledKinds: [.privateKey]).count,
            3,
            "Unanchored SM2 CSR with single mid-line OCR glitch must still classify via clean DER prefix"
        )
        let sm2SEC1CaseMisread1D = "MHCCAQEEIHKFuzcGHVh7vX2M4KXyTBo+tXN2r9G8Vj1W9muteyxOoAoGCCqBHM9V\n" + sm2SEC1Light[1]
        XCTAssertEqual(
            SensitiveEntityScanner.matchTextEntities(in: sm2SEC1CaseMisread1D, enabledKinds: [.privateKey]).count,
            2,
            "Unanchored SM2 SEC1 with OCR c->C misread (MHCCAQEE) must still be detected"
        )

        for (label, lines) in [("Light unanchored SM2 CSR", sm2CSRLight), ("Light unanchored SM2 SEC1", sm2SEC1Light)] {
            let specs = lines.enumerated().map { idx, line in
                RenderedTextSpec(line, at: CGPoint(x: 48, y: 40 + CGFloat(idx) * pitch), font: monoFont, color: .black)
            }
            let (img, rects) = try renderSyntheticImage(width: 1180, height: 200, background: .white, lines: specs)
            let regions = try SensitiveEntityScanner.scan(
                in: img,
                config: AutoRedactionConfig(enabledKinds: [.privateKey]),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }
            for (idx, rect) in rects.enumerated() {
                XCTAssertTrue(
                    regions.contains { region($0, matchesLineRect: rect) },
                    "[\(label)] Missing line #\(idx + 1) in 2D light-theme OCR; got \(regions.map(\.imageBoundingBox))"
                )
            }
        }

        // 6. Wide single-line dark OpenSSH keys (sk-ssh-ed25519@openssh.com & ecdsa-sha2-nistp256) where Vision may glue/split observations
        let wideSSHCases: [(prefix: String, blob: String, comment: String)] = [
            ("sk-ssh-ed25519@openssh.com", "AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIAoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpAAAABHNzaDo=", "yubikey-ops"),
            ("ecdsa-sha2-nistp256", "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBLCtXtHHwIjjiemkys+oDOzAgSzZX8YtOSzj1nKuYFFWvRbycvcYqb6MNSOM05N0uNKUtk8L6jOWQXL71WyK96U=", "ops-ecdsa-box")
        ]
        for item in wideSSHCases {
            let fullLine = "\(item.prefix) \(item.blob) \(item.comment)"
            let (img, rects) = try renderSyntheticImage(
                width: 2250,
                height: 140,
                background: darkBg,
                lines: [RenderedTextSpec(fullLine, at: CGPoint(x: 36, y: 50), font: monoFont, color: codeColor)]
            )
            let keyRegions = try SensitiveEntityScanner.scan(
                in: img,
                config: AutoRedactionConfig(enabledKinds: allKinds),
                primaryLanguage: "en-US"
            ).filter { $0.kind == .privateKey }

            let lineRect = rects[0]
            let blobStart = item.prefix.count + 1
            let blobHeadProbe = monospaceProbeRect(in: lineRect, totalChars: fullLine.count, startChar: blobStart + 4, endChar: blobStart + 28)
            let blobTailProbe = monospaceProbeRect(in: lineRect, totalChars: fullLine.count, startChar: blobStart + item.blob.count - 24, endChar: blobStart + item.blob.count - 3)
            let prefixProbe = monospaceProbeRect(in: lineRect, totalChars: fullLine.count, startChar: 0, endChar: min(item.prefix.count - 2, 16))
            let commentStart = blobStart + item.blob.count + 1
            let commentProbe = monospaceProbeRect(in: lineRect, totalChars: fullLine.count, startChar: commentStart + 2, endChar: fullLine.count)

            XCTAssertTrue(
                keyRegions.contains { $0.imageBoundingBox.intersects(blobHeadProbe) },
                "[2D wide \(item.prefix)] Head of Base64 blob missing; got \(keyRegions.map(\.imageBoundingBox))"
            )
            XCTAssertTrue(
                keyRegions.contains { $0.imageBoundingBox.intersects(blobTailProbe) },
                "[2D wide \(item.prefix)] Tail of Base64 blob missing (possible horizontal Vision split); got \(keyRegions.map(\.imageBoundingBox))"
            )
            XCTAssertFalse(
                keyRegions.contains { $0.imageBoundingBox.intersects(prefixProbe) },
                "[2D wide \(item.prefix)] Key-type prefix must stay unredacted"
            )
            XCTAssertFalse(
                keyRegions.contains { $0.imageBoundingBox.intersects(commentProbe) },
                "[2D wide \(item.prefix)] Plain comment '\(item.comment)' must stay unredacted"
            )
        }
    }
}
