import CoreGraphics
import Foundation
import XCTest
@testable import Jiest

final class CardSecurityCodeRedactionTests: XCTestCase {

    // MARK: - Default-ON & Schema Migration

    func testCardSecurityCodeIsEnabledByDefaultInCoreGroup() {
        XCTAssertTrue(SensitiveEntityKind.cardSecurityCode.isEnabledByDefault)
        XCTAssertEqual(SensitiveEntityKind.cardSecurityCode.group, .core)
        XCTAssertTrue(AutoRedactionConfig.defaultEnabledKinds.contains(.cardSecurityCode))
        XCTAssertTrue(AutoRedactionConfig().enabledKinds.contains(.cardSecurityCode))
    }

    func testSchemaMigrationEnablesCardSecurityCodeOnceAndRespectsOptOut() throws {
        let schema2DefaultJSON = """
        {"enabledKinds":["email","phone","ipv4","ipv6","apiKey","jwt","creditCard","idCard","address","privateKey","birthday","face"],"concealMode":"mosaic","concealIntensity":6,"kindSchema":2}
        """
        let migrated = try JSONDecoder().decode(AutoRedactionConfig.self, from: Data(schema2DefaultJSON.utf8))
        XCTAssertTrue(migrated.enabledKinds.contains(.cardSecurityCode))

        let schema2EmptyJSON = """
        {"enabledKinds":[],"concealMode":"mosaic","concealIntensity":6,"kindSchema":2}
        """
        let emptyMigrated = try JSONDecoder().decode(AutoRedactionConfig.self, from: Data(schema2EmptyJSON.utf8))
        XCTAssertFalse(emptyMigrated.enabledKinds.contains(.cardSecurityCode))

        let schema3OptedOutJSON = """
        {"enabledKinds":["email","creditCard"],"concealMode":"mosaic","concealIntensity":6,"kindSchema":3}
        """
        let optedOut = try JSONDecoder().decode(AutoRedactionConfig.self, from: Data(schema3OptedOutJSON.utf8))
        XCTAssertFalse(optedOut.enabledKinds.contains(.cardSecurityCode))
    }

    // MARK: - 1D Text Detection (Inline & Multi-Line)

    func testInlineForwardMatchesOnlyExactThreeDigitsAcrossKeywordVariants() {
        let samples: [(input: String, expected: [String])] = [
            ("CVV 163", ["163"]),
            ("CVV: 163", ["163"]),
            ("CVV：163", ["163"]),
            ("CV2 042", ["042"]),
            ("CV2: 007", ["007"]),
            ("CV2：999", ["999"]),
            ("CVV2: 321", ["321"]),
            ("CVC 654", ["654"]),
            ("CVC2 - 876", ["876"]),
            ("CVV/CVC: 163", ["163"]),
            ("CVV (3 digits): 248", ["248"]),
            ("Security code (CVV): 519", ["519"]),
            ("CVV码：735", ["735"]),
            ("CV2安全码084", ["084"]),
            ("CVV163", ["163"]),
            ("CVC042", ["042"]),
            ("Expiry 09/2031  CVV 163.", ["163"]),
            ("Card A CVV: 111  Card B CV2: 222", ["111", "222"])
        ]

        for sample in samples {
            let hits = SensitiveEntityScanner.matchTextEntities(
                in: sample.input,
                enabledKinds: [.cardSecurityCode]
            )
            XCTAssertEqual(
                hits.map(\.match),
                sample.expected,
                "Unexpected matches for '\(sample.input)'"
            )
            XCTAssertTrue(hits.allSatisfy { $0.kind == .cardSecurityCode })
        }
    }

    func testInlineReverseMatchesDigitsBeforeKeywordWithoutStealingFromForwardValue() {
        let parenHits = SensitiveEntityScanner.matchTextEntities(
            in: "163 (CVV) and 042（CV2）",
            enabledKinds: [.cardSecurityCode]
        )
        XCTAssertEqual(parenHits.map(\.match), ["163", "042"])

        let bareReverse = SensitiveEntityScanner.matchTextEntities(
            in: "163 CVV",
            enabledKinds: [.cardSecurityCode]
        )
        XCTAssertEqual(bareReverse.map(\.match), ["163"])

        // When CVV already has a forward value, it must NOT steal the preceding 3-digit number.
        let forwardWins = SensitiveEntityScanner.matchTextEntities(
            in: "Order 123 CVV 456",
            enabledKinds: [.cardSecurityCode]
        )
        XCTAssertEqual(forwardWins.map(\.match), ["456"])
    }

    func testMultilineStackedAndTabularTextMatchesNextLineThreeDigits() {
        let stacked = """
        Card details
        Expiry date
        09/2031
        CVV
        163
        Done
        """
        let stackedHits = SensitiveEntityScanner.matchTextEntities(
            in: stacked,
            enabledKinds: AutoRedactionConfig.defaultEnabledKinds
        ).filter { $0.kind == .cardSecurityCode }
        XCTAssertEqual(stackedHits.map(\.match), ["163"])

        let cv2WithBlankLine = """
        CV2

        007
        """
        let cv2Hits = SensitiveEntityScanner.matchTextEntities(
            in: cv2WithBlankLine,
            enabledKinds: [.cardSecurityCode]
        )
        XCTAssertEqual(cv2Hits.map(\.match), ["007"])

        let tabular = """
        Expiry date    CVV
        09/2031        842
        """
        let tabHits = SensitiveEntityScanner.matchTextEntities(
            in: tabular,
            enabledKinds: [.cardSecurityCode]
        )
        XCTAssertEqual(tabHits.map(\.match), ["842"])
    }

    func testRejectsFalsePositivesAndOpenCVReferences() {
        let negativeSamples = [
            "CVV 12",
            "CVV 1234",
            "CVV 2031",
            "CV2 1234",
            "CVV 163.5",
            "CVV 0.163",
            "CVV 163px",
            "CVV 163ms",
            "CVV 100%",
            "CVV: 163-456",
            "CVV: $163",
            "CVV2163",
            "CV2163",
            "Order 163",
            "HTTP 404 Not Found",
            "202",
            "import cv2\n123",
            "from cv2 import resize\n256",
            "cv2.waitKey(100)",
            "cv2.resize(img, (256, 256))",
            "Balance: 500\nCVV\n•••",
            "Code 500\nCV2\n***"
        ]

        for sample in negativeSamples {
            let hits = SensitiveEntityScanner.matchTextEntities(
                in: sample,
                enabledKinds: [.cardSecurityCode]
            )
            XCTAssertTrue(hits.isEmpty, "Unexpected false positive \(hits) for '\(sample)'")
        }

        // Disabled kind must not match
        let disabledHits = SensitiveEntityScanner.matchTextEntities(
            in: "CVV: 163\nCV2\n042",
            enabledKinds: [.creditCard]
        )
        XCTAssertTrue(disabledHits.isEmpty)
    }

    // MARK: - 2D Spatial OCR Layout Detector

    func test2DLayoutMatchesExactCardDetailsModalGeometryAndIgnoresBackgroundDigits() {
        // Exact Vision OCR geometry from a real dark-theme "Card details" modal screenshot (917 x 651).
        let lines: [CardSecurityCodeOCRLine] = [
            CardSecurityCodeOCRLine(text: "acti", pixelBox: CGRect(x: 0, y: 59, width: 53, height: 31)),
            CardSecurityCodeOCRLine(text: "Card details", pixelBox: CGRect(x: 77, y: 112, width: 180, height: 32)),
            CardSecurityCodeOCRLine(text: "202", pixelBox: CGRect(x: 0, y: 185, width: 43, height: 21)),
            CardSecurityCodeOCRLine(text: "Card number", pixelBox: CGRect(x: 77, y: 201, width: 141, height: 21)),
            CardSecurityCodeOCRLine(text: "202", pixelBox: CGRect(x: 0, y: 289, width: 41, height: 19)),
            CardSecurityCodeOCRLine(text: "Expiry date", pixelBox: CGRect(x: 77, y: 303, width: 123, height: 27)),
            CardSecurityCodeOCRLine(text: "09/2031", pixelBox: CGRect(x: 77, y: 339, width: 116, height: 30)),
            CardSecurityCodeOCRLine(text: "CVV", pixelBox: CGRect(x: 77, y: 407, width: 47, height: 23)),
            CardSecurityCodeOCRLine(text: "163", pixelBox: CGRect(x: 77, y: 445, width: 51, height: 25)),
            CardSecurityCodeOCRLine(text: "nfc", pixelBox: CGRect(x: 0, y: 459, width: 43, height: 29)),
            CardSecurityCodeOCRLine(text: "Done", pixelBox: CGRect(x: 425, y: 543, width: 65, height: 23)),
            CardSecurityCodeOCRLine(text: "口", pixelBox: CGRect(x: 795, y: 323, width: 23, height: 23))
        ]

        let matches = SensitiveEntityScanner.detectCardSecurityCodeRegions(
            lines: lines,
            imageWidth: 917,
            imageHeight: 651
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.digits, "163")
        XCTAssertEqual(matches.first?.pixelBox, CGRect(x: 77, y: 445, width: 51, height: 25))
    }

    func test2DLayoutHandlesMergedMultiColumnRowsAndSeparateKeyValueRows() {
        // Vision merged two columns on each row: "Expiry date   CVV" over "09/2031   163"
        let mergedLines: [CardSecurityCodeOCRLine] = [
            CardSecurityCodeOCRLine(text: "Expiry date   CVV", pixelBox: CGRect(x: 60, y: 200, width: 320, height: 22)),
            CardSecurityCodeOCRLine(text: "09/2031       163", pixelBox: CGRect(x: 60, y: 238, width: 320, height: 24))
        ]
        let mergedMatches = SensitiveEntityScanner.detectCardSecurityCodeRegions(
            lines: mergedLines,
            imageWidth: 600,
            imageHeight: 400,
            subBoxProvider: { lineIdx, range in
                let text = mergedLines[lineIdx].text
                let slice = String(text[range])
                if lineIdx == 0 && slice == "CVV" {
                    return CGRect(x: 330, y: 200, width: 50, height: 22)
                }
                if lineIdx == 1 && slice == "163" {
                    return CGRect(x: 330, y: 238, width: 50, height: 24)
                }
                return nil
            }
        )
        XCTAssertEqual(mergedMatches.count, 1)
        XCTAssertEqual(mergedMatches.first?.digits, "163")
        XCTAssertEqual(mergedMatches.first?.pixelBox, CGRect(x: 330, y: 238, width: 50, height: 24))

        // Separate observations on same row with wide spacing (`CV2` left, `042` right)
        let rowLines: [CardSecurityCodeOCRLine] = [
            CardSecurityCodeOCRLine(text: "CV2", pixelBox: CGRect(x: 40, y: 120, width: 48, height: 22)),
            CardSecurityCodeOCRLine(text: "042", pixelBox: CGRect(x: 420, y: 120, width: 48, height: 22))
        ]
        let rowMatches = SensitiveEntityScanner.detectCardSecurityCodeRegions(
            lines: rowLines,
            imageWidth: 520,
            imageHeight: 240
        )
        XCTAssertEqual(rowMatches.count, 1)
        XCTAssertEqual(rowMatches.first?.digits, "042")

        // Intervening text obstacle on same row must block distant unrelated 3-digit value
        let blockedRowLines: [CardSecurityCodeOCRLine] = [
            CardSecurityCodeOCRLine(text: "CVV", pixelBox: CGRect(x: 40, y: 120, width: 48, height: 22)),
            CardSecurityCodeOCRLine(text: "Status", pixelBox: CGRect(x: 200, y: 120, width: 80, height: 22)),
            CardSecurityCodeOCRLine(text: "404", pixelBox: CGRect(x: 340, y: 120, width: 48, height: 22))
        ]
        let blockedMatches = SensitiveEntityScanner.detectCardSecurityCodeRegions(
            lines: blockedRowLines,
            imageWidth: 520,
            imageHeight: 240
        )
        XCTAssertTrue(blockedMatches.isEmpty, "Intervening text must block distant right-side digits")
    }

    func test2DLayoutConservativeAboveFallbackAndMaskedSlotGuard() {
        // Card caption directly below digits with nothing underneath `CVV` -> matches `163`
        let captionBelowLines: [CardSecurityCodeOCRLine] = [
            CardSecurityCodeOCRLine(text: "163", pixelBox: CGRect(x: 100, y: 100, width: 52, height: 26)),
            CardSecurityCodeOCRLine(text: "CVV", pixelBox: CGRect(x: 100, y: 134, width: 44, height: 18))
        ]
        let aboveMatches = SensitiveEntityScanner.detectCardSecurityCodeRegions(
            lines: captionBelowLines,
            imageWidth: 400,
            imageHeight: 260
        )
        XCTAssertEqual(aboveMatches.map(\.digits), ["163"])

        // When `•••` occupies the slot below `CVV`, must NOT steal `500` from above!
        let maskedBelowLines: [CardSecurityCodeOCRLine] = [
            CardSecurityCodeOCRLine(text: "500", pixelBox: CGRect(x: 100, y: 80, width: 52, height: 24)),
            CardSecurityCodeOCRLine(text: "CVV", pixelBox: CGRect(x: 100, y: 114, width: 44, height: 20)),
            CardSecurityCodeOCRLine(text: "•••", pixelBox: CGRect(x: 100, y: 146, width: 44, height: 22))
        ]
        let maskedMatches = SensitiveEntityScanner.detectCardSecurityCodeRegions(
            lines: maskedBelowLines,
            imageWidth: 400,
            imageHeight: 260
        )
        XCTAssertTrue(maskedMatches.isEmpty, "Masked placeholder below CVV must prevent stealing digits above")
    }

    // MARK: - End-to-End Vision OCR Scan

    func testScanDarkThemeCardDetailsModalRedactsOnlyStackedCVVDigitsByDefault() throws {
        let darkBg = BSColor(red: 0.10, green: 0.10, blue: 0.10)
        let cardBg = BSColor(red: 0.14, green: 0.14, blue: 0.14)
        let labelColor = BSColor(red: 0.56, green: 0.56, blue: 0.56)
        let valueColor = BSColor(red: 0.94, green: 0.94, blue: 0.94)

        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 920,
            height: 640,
            background: darkBg,
            lines: [
                ("Card details", CGPoint(x: 78, y: 104), 34, valueColor),
                ("202", CGPoint(x: 4, y: 185), 22, labelColor),
                ("Card number", CGPoint(x: 78, y: 196), 24, labelColor),
                ("202", CGPoint(x: 4, y: 288), 22, labelColor),
                ("Expiry date", CGPoint(x: 78, y: 298), 24, labelColor),
                ("09/2031", CGPoint(x: 78, y: 336), 30, valueColor),
                ("CVV", CGPoint(x: 78, y: 404), 24, labelColor),
                ("163", CGPoint(x: 78, y: 442), 30, valueColor),
                ("Done", CGPoint(x: 425, y: 540), 26, valueColor)
            ],
            coloredRects: [
                (CGRect(x: 44, y: 60, width: 832, height: 530), cardBg)
            ]
        )

        let cvvLabelArea = CGRect(x: 65, y: 396, width: 80, height: 38)
        let cvvDigitsArea = CGRect(x: 65, y: 432, width: 95, height: 48)
        let expiryArea = CGRect(x: 65, y: 328, width: 150, height: 48)

        for language in ["en-US", "zh-Hans"] {
            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: AutoRedactionConfig(),
                primaryLanguage: language
            )
            let cvvRegions = regions.filter { $0.kind == .cardSecurityCode }
            XCTAssertEqual(
                cvvRegions.count,
                1,
                "[\(language)] Expected exactly one default-ON cardSecurityCode hit; got \(regions)"
            )
            let hitBox = try XCTUnwrap(cvvRegions.first?.imageBoundingBox)
            XCTAssertTrue(
                hitBox.intersects(cvvDigitsArea),
                "[\(language)] Redaction box \(hitBox) should cover '163' in \(cvvDigitsArea)"
            )
            XCTAssertFalse(
                hitBox.intersects(cvvLabelArea),
                "[\(language)] Redaction box \(hitBox) must NOT cover the 'CVV' label in \(cvvLabelArea)"
            )
            XCTAssertFalse(
                regions.contains { $0.imageBoundingBox.intersects(expiryArea) },
                "[\(language)] Expiry date should remain unredacted under default config"
            )
        }
    }

    func testScanCV2InlineAndStackedAndDeduplicatesWithBankAndCardDetails() throws {
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 820,
            height: 320,
            background: .white,
            lines: [
                ("CV2: 089", CGPoint(x: 50, y: 50), 32, .black),
                ("CV2", CGPoint(x: 50, y: 165), 26, .black),
                ("345", CGPoint(x: 50, y: 205), 32, .black)
            ]
        )

        // Default config AND combined with opt-in `.bankAndCardDetails` must produce exactly 2 clean
        // `.cardSecurityCode` digit-only regions (no duplicate boxes, no redacting the "CV2" labels).
        let combinedConfig = AutoRedactionConfig(
            enabledKinds: AutoRedactionConfig.defaultEnabledKinds.union([.bankAndCardDetails])
        )
        let regions = try SensitiveEntityScanner.scan(
            in: image,
            config: combinedConfig,
            primaryLanguage: "en-US"
        )

        XCTAssertEqual(regions.count, 2, "Expected 2 deduplicated digit boxes; got \(regions)")
        XCTAssertTrue(regions.allSatisfy { $0.kind == .cardSecurityCode })

        let inlineDigitsZone = CGRect(x: 110, y: 40, width: 120, height: 55)
        let inlineLabelLeftEdge: CGFloat = 105
        let stackedDigitsZone = CGRect(x: 40, y: 198, width: 100, height: 52)
        let stackedLabelZone = CGRect(x: 40, y: 158, width: 85, height: 34)

        let inlineHit = try XCTUnwrap(regions.first { $0.imageBoundingBox.intersects(inlineDigitsZone) })
        XCTAssertGreaterThan(
            inlineHit.imageBoundingBox.minX,
            inlineLabelLeftEdge,
            "Inline CV2 redaction box \(inlineHit.imageBoundingBox) must cover only '089', not 'CV2:'"
        )

        let stackedHit = try XCTUnwrap(regions.first { $0.imageBoundingBox.intersects(stackedDigitsZone) })
        XCTAssertFalse(
            stackedHit.imageBoundingBox.intersects(stackedLabelZone),
            "Stacked CV2 redaction box \(stackedHit.imageBoundingBox) must not cover 'CV2' label"
        )
    }

    // MARK: - OCRRedactionGateway Parity

    func testOCRRedactionGatewayRedactsInlineAndCrossLineCVVAndCV2PreservingLabels() {
        let raw = """
        Card details
        CVV
        163
        CV2: 042
        import cv2
        123
        """
        let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: raw, policy: .redactHighRisk)
        XCTAssertTrue(sanitized.hadSensitiveContent)
        XCTAssertEqual(sanitized.redactedCount, 2)
        XCTAssertTrue(sanitized.displayText.contains("CVV\n[REDACTED_CVV]"))
        XCTAssertTrue(sanitized.displayText.contains("CV2: [REDACTED_CVV]"))
        XCTAssertFalse(sanitized.displayText.contains("163"))
        XCTAssertFalse(sanitized.displayText.contains("042"))
        XCTAssertTrue(sanitized.displayText.contains("import cv2\n123"))

        // Cross-block sanitization must also redact `163` when `CVV` and `163` are separate blocks.
        let blocks: [OCRTextBlock] = [
            OCRTextBlock(
                text: "Card details",
                normalizedBoundingBox: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.05),
                imageBoundingBox: CGRect(x: 77, y: 112, width: 180, height: 32),
                confidence: 0.99
            ),
            OCRTextBlock(
                text: "CVV",
                normalizedBoundingBox: CGRect(x: 0.1, y: 0.4, width: 0.05, height: 0.04),
                imageBoundingBox: CGRect(x: 77, y: 407, width: 47, height: 23),
                confidence: 0.99
            ),
            OCRTextBlock(
                text: "163",
                normalizedBoundingBox: CGRect(x: 0.1, y: 0.3, width: 0.05, height: 0.04),
                imageBoundingBox: CGRect(x: 77, y: 445, width: 51, height: 25),
                confidence: 0.99
            )
        ]
        let (blockResult, safeBlocks) = OCRRedactionGateway.sanitizeBlocksForIndex(
            blocks: blocks,
            policy: .redactHighRisk
        )
        XCTAssertTrue(blockResult.hadSensitiveContent)
        XCTAssertFalse(blockResult.displayText.contains("163"))
        XCTAssertFalse(blockResult.searchableText.contains("163"))
        XCTAssertTrue(blockResult.displayText.contains("CVV"))
        XCTAssertFalse(safeBlocks.contains { $0.text == "163" })
        XCTAssertTrue(safeBlocks.contains { $0.text == "Card details" })
    }
}
