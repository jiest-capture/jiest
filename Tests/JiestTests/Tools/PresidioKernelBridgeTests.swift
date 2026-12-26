import CoreGraphics
import XCTest
@testable import Jiest

final class PresidioKernelBridgeTests: XCTestCase {
    func testVersionAndSupportedEntities() throws {
        XCTAssertTrue(PresidioKernelEngine.version.contains("presidio"))
        let entities = try PresidioKernelEngine.shared.supportedEntities()
        XCTAssertTrue(entities.contains("EMAIL_ADDRESS"))
        XCTAssertTrue(entities.contains("API_KEY"))
        XCTAssertTrue(entities.contains("CREDIT_CARD"))
        XCTAssertTrue(entities.contains("CN_RESIDENT_ID"))
        XCTAssertTrue(entities.contains("SG_NRIC_FIN"))
        XCTAssertTrue(entities.contains("PRIVATE_KEY"))
    }

    func testTextAnalysisNormalizationAndChecksumValidation() throws {
        let engine = try PresidioKernelEngine.shared
        // Full-width + zero-width obfuscated email, valid Luhn card vs invalid card, OpenAI key, SG NRIC
        let text = """
        联系：ａｌｉｃｅ\u{200b}＠ｅｘａｍｐｌｅ．ｃｏｍ
        Card: 4111-1111-1111-1111 vs invalid 4111-1111-1111-1112
        OPENAI_API_KEY=sk-proj-abc1234567890XYZdefghijklmnop
        NRIC: S1234567D
        """
        let req = PresidioAnalyzeRequest(text: text, returnDecisionProcess: true)
        let results = try engine.analyze(req)

        let types = Set(results.map(\.entityType))
        XCTAssertTrue(types.contains("EMAIL_ADDRESS"))
        XCTAssertTrue(types.contains("CREDIT_CARD"))
        XCTAssertTrue(types.contains("API_KEY"))
        XCTAssertTrue(types.contains("SG_NRIC_FIN"))

        let cards = results.filter { $0.entityType == "CREDIT_CARD" }
        XCTAssertEqual(cards.count, 1, "Invalid Luhn card must be rejected")
        XCTAssertEqual(cards.first?.score, 1.0)
        XCTAssertNotNil(cards.first?.analysisExplanation)
    }

    func testScanOCRBlocksProjectsRegionsAndFiltersEnabledKinds() throws {
        let engine = try PresidioKernelEngine.shared
        let blocks = [
            OCRTextBlock(
                text: "🔒 Email: alice@example.com | IP: 10.0.42.8",
                normalizedBoundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.05),
                imageBoundingBox: CGRect(x: 100, y: 80, width: 500, height: 28),
                confidence: 0.99
            ),
            OCRTextBlock(
                text: "-----BEGIN RSA PRIVATE KEY-----",
                normalizedBoundingBox: CGRect(x: 0.1, y: 0.7, width: 0.5, height: 0.05),
                imageBoundingBox: CGRect(x: 100, y: 120, width: 500, height: 28),
                confidence: 0.98
            ),
            OCRTextBlock(
                text: "MIIEpAIBAAKCAQEAtestbody12345",
                normalizedBoundingBox: CGRect(x: 0.1, y: 0.65, width: 0.5, height: 0.05),
                imageBoundingBox: CGRect(x: 100, y: 152, width: 500, height: 28),
                confidence: 0.98
            ),
            OCRTextBlock(
                text: "-----END RSA PRIVATE KEY-----",
                normalizedBoundingBox: CGRect(x: 0.1, y: 0.6, width: 0.5, height: 0.05),
                imageBoundingBox: CGRect(x: 100, y: 184, width: 500, height: 28),
                confidence: 0.98
            ),
        ]

        // Scan with email + privateKey enabled, ipv4 disabled
        let regions = try engine.scanOCRBlocks(
            blocks,
            enabledKinds: [.email, .privateKey]
        )

        XCTAssertTrue(regions.contains(where: { $0.kind == .email }))
        XCTAssertTrue(regions.allSatisfy { $0.matchedPreview == nil })
        XCTAssertFalse(regions.contains(where: { $0.kind == .ipv4 }), "Disabled kind should not be returned")

        let keyRegions = regions.filter { $0.kind == .privateKey }
        XCTAssertEqual(keyRegions.map(\.imageBoundingBox), [blocks[2].imageBoundingBox])
    }

    func testAnonymizeTextOperators() throws {
        let engine = try PresidioKernelEngine.shared
        let req = PresidioAnalyzeRequest(text: "Contact bob@example.com from 192.168.1.10")
        let result = try engine.anonymize(
            request: req,
            defaultOperator: .replace(newValue: nil),
            perEntityOperators: [
                "EMAIL_ADDRESS": .mask(maskingChar: "*", charsToMask: 3, fromEnd: false),
            ]
        )
        XCTAssertEqual(result.text, "Contact ***@example.com from <IP_ADDRESS>")
        XCTAssertEqual(result.items.count, 2)
    }

    func testConcurrentSwift6AccessSafety() async throws {
        let engine = try PresidioKernelEngine.shared
        try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<16 {
                group.addTask {
                    let req = PresidioAnalyzeRequest(
                        text: "Worker \(i): user\(i)@example.com key sk-proj-1234567890abcdefghijklmnop"
                    )
                    let hits = try engine.analyze(req)
                    return hits.count
                }
            }
            for try await count in group {
                XCTAssertGreaterThanOrEqual(count, 2)
            }
        }
    }

    func testAutoRedactionConfigRustToggleDefaultsAndCodable() throws {
        let defaultConfig = AutoRedactionConfig()
        XCTAssertFalse(defaultConfig.useRustPresidioKernel, "Rust Presidio toggle must default to OFF")

        var enabledConfig = AutoRedactionConfig(useRustPresidioKernel: true)
        enabledConfig.enabledKinds = [.email, .idCard]
        let encoded = try JSONEncoder().encode(enabledConfig)
        let decoded = try JSONDecoder().decode(AutoRedactionConfig.self, from: encoded)
        XCTAssertTrue(decoded.useRustPresidioKernel)
        XCTAssertEqual(decoded.enabledKinds, [.email, .idCard])

        // Legacy preferences JSON without `useRustPresidioKernel` must decode cleanly as `false`
        let legacyJSON = """
        {
            "autoRedactOnCapture": true,
            "enabledKinds": ["email", "apiKey"],
            "concealMode": "mosaic",
            "concealIntensity": 6,
            "kindSchema": 3
        }
        """
        let legacyDecoded = try JSONDecoder().decode(AutoRedactionConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(legacyDecoded.autoRedactOnCapture)
        XCTAssertFalse(legacyDecoded.useRustPresidioKernel)
    }

    func testSensitiveEntityScannerRustPresidioIntegrationAndCategorySwitches() {
        let obfuscatedText = "联系：ａｌｉｃｅ\u{200b}＠ｅｘａｍｐｌｅ．ｃｏｍ | 身份证：１１０１０５１９４９１２３１００２Ｘ"

        // With Rust Presidio OFF, obfuscated full-width/zero-width email is missed by pure ASCII regex
        let nativeHits = SensitiveEntityScanner.matchTextEntities(
            in: obfuscatedText,
            enabledKinds: [.email, .idCard],
            useRustPresidioKernel: false
        )
        XCTAssertFalse(nativeHits.contains(where: { $0.kind == .email }))

        // With Rust Presidio ON, both obfuscated email and checksum-validated CN ID are detected
        let rustHits = SensitiveEntityScanner.matchTextEntities(
            in: obfuscatedText,
            enabledKinds: [.email, .idCard],
            useRustPresidioKernel: true
        )
        XCTAssertTrue(rustHits.contains(where: { $0.kind == .email }))
        XCTAssertTrue(rustHits.contains(where: { $0.kind == .idCard }))

        // Category switches still gate Rust Presidio output individually
        let emailOnlyHits = SensitiveEntityScanner.matchTextEntities(
            in: obfuscatedText,
            enabledKinds: [.email],
            useRustPresidioKernel: true
        )
        XCTAssertTrue(emailOnlyHits.contains(where: { $0.kind == .email }))
        XCTAssertFalse(emailOnlyHits.contains(where: { $0.kind == .idCard }))
    }

    func testEveryMappedEntityHasOneSettingAndDisabledMeansNone() throws {
        let allEntities = Set(try PresidioKernelEngine.shared.supportedEntities())
        let allKinds = Set(SensitiveEntityKind.allCases)
        let mapped = PresidioEntityMapper.presidioEntityTypes(for: allKinds)
        // Generic browsing URLs are not signed or private links.
        XCTAssertEqual(Set(mapped), allEntities.subtracting(["URL"]))
        for kind in allKinds {
            let selected = PresidioEntityMapper.presidioEntityTypes(for: [kind])
            XCTAssertTrue(selected.allSatisfy { PresidioEntityMapper.sensitiveEntityKind(for: $0) == kind })
            let others = PresidioEntityMapper.presidioEntityTypes(for: allKinds.subtracting([kind]))
            XCTAssertTrue(Set(selected).isDisjoint(with: others))
        }
        XCTAssertNil(PresidioEntityMapper.request(enabledKinds: [], customKeywords: []))
        XCTAssertNil(PresidioEntityMapper.request(enabledKinds: [.face, .qrAndBarcode], customKeywords: [" "]))
        XCTAssertTrue(SensitiveEntityScanner.matchTextEntities(
            in: "Token: GardenWindow", enabledKinds: [], useRustPresidioKernel: true
        ).isEmpty)
    }

    func testEachCategoryScansOnlyItsOwnOCRLines() throws {
        let samples: [(SensitiveEntityKind, String)] = [
            (.apiKey, "Token: GardenWindow"),
            (.cloudAndDevSecrets, "ｎｐｍ＿１２３４５６７８９０１２３４５６７８９０１２３４"),
            (.idCard, "１１０１０５１９４９１２３１００２Ｘ"),
            (.passportAndGlobalIDs, "NRIC: S1234567D"),
            (.phone, "手机 １３８００１３８０００"),
            (.globalPhoneAndAddress, "+44 20 7946 0123"),
            (.address, "北京市朝阳区示范路18号"),
            (.globalPhoneAndAddress, "17 Sample Street"),
            (.httpSessionHeaders, "Cookie: demo=GardenWindow"),
            (.ipv6, "2001:db8::1")
        ]
        let blocks = samples.enumerated().map { index, sample in
            OCRTextBlock(
                text: sample.1, normalizedBoundingBox: .zero,
                imageBoundingBox: CGRect(x: 20, y: index * 32, width: 450, height: 22), confidence: 1
            )
        }
        let engine = try PresidioKernelEngine.shared
        for kind in Set(samples.map(\.0)) {
            let regions = try engine.scanOCRBlocks(blocks, enabledKinds: [kind])
            let expected = samples.indices.filter { samples[$0].0 == kind }.map { blocks[$0].imageBoundingBox.minY }
            XCTAssertEqual(regions.map(\.imageBoundingBox.minY).sorted(), expected, kind.rawValue)
            XCTAssertTrue(regions.allSatisfy { $0.kind == kind })
        }
    }

    func testProjectionUsesOriginalUTF16RangeAndFallsBackToWholeLine() throws {
        let engine = try PresidioKernelEngine.shared
        let email = "ａｌｉ\u{200D}ｃｅ＠ｅｘａｍｐｌｅ．ｔｅｓｔ"
        let text = "👩‍💻 Cafe\u{301} 邮箱：\(email)。"
        let box = CGRect(x: 100, y: 30, width: 420, height: 30)
        let lines = [PresidioOcrLineInput(text: text, rect: box)]
        let request = try XCTUnwrap(PresidioEntityMapper.request(enabledKinds: [.email], customKeywords: []))
        let subBox = CGRect(x: 238, y: 31, width: 248, height: 28)
        let hits = try engine.regions(in: lines, request: request) { index, range in
            XCTAssertEqual(index, 0)
            XCTAssertEqual(String(text[range]), email)
            return subBox
        }
        XCTAssertEqual(hits.map(\.imageBoundingBox), [subBox])
        for invalid in [CGRect.null, CGRect(x: 200, y: 30, width: 1, height: 3), subBox.offsetBy(dx: 600, dy: 0)] {
            let fallback = try engine.regions(in: lines, request: request) { _, _ in invalid }
            XCTAssertEqual(fallback.map(\.imageBoundingBox), [box])
        }
    }

    func testCustomKeywordsAndICUExpressionsRemainIndependent() {
        let hits = SensitiveEntityScanner.matchTextEntities(
            in: "Ticket ABC-123，项目Ｐｈｏｅ\u{200B}ｎｉｘ保密",
            enabledKinds: [], customRegexPatterns: [#"(?<=Ticket )ABC-\d+"#],
            customKeywords: ["Phoenix"], useRustPresidioKernel: true
        )
        XCTAssertEqual(hits.map(\.match), ["ABC-123", "Ｐｈｏｅ\u{200B}ｎｉｘ"])
    }

    func testMergeCannotDropTheUncoveredEndOfASensitiveValue() {
        let partial = SensitiveRegion(kind: .email, imageBoundingBox: CGRect(x: 45, y: 30, width: 175, height: 24))
        let whole = SensitiveRegion(kind: .email, imageBoundingBox: CGRect(x: 20, y: 30, width: 200, height: 24))
        let nextLine = SensitiveRegion(kind: .email, imageBoundingBox: CGRect(x: 20, y: 56, width: 220, height: 24))
        let merged = SensitiveEntityScanner.mergingKernelRegions([whole, whole, nextLine], into: [partial])
        XCTAssertEqual(merged.map(\.imageBoundingBox), [whole.imageBoundingBox, nextLine.imageBoundingBox])
        XCTAssertEqual(merged.first?.id, partial.id)
    }

    func testKernelErrorsDoNotEchoInputOrPoisonTheSharedHandle() throws {
        let engine = try PresidioKernelEngine.shared
        let value = "demo@example.test"
        XCTAssertThrowsError(try engine.analyze(.init(text: value, scoreThreshold: 1.1))) { error in
            XCTAssertFalse(error.localizedDescription.contains(value))
        }
        XCTAssertEqual(try engine.analyze(.init(text: value)).map(\.entityType), ["EMAIL_ADDRESS"])
    }
}
