import CoreGraphics
import Foundation
import XCTest
@testable import Jiest

final class LibrarySQLiteStoreTests: XCTestCase {
    private var sandbox: TestLibrarySandbox!

    override func setUp() async throws {
        sandbox = try TestLibrarySandbox(prefix: "SQLiteStoreTests")
    }

    override func tearDown() async throws {
        sandbox.cleanup()
    }

    // MARK: - Dual-Track FTS5 (CJK Trigram + Western/Code Unicode61 + Short-CJK Fallback)

    func testDualTrackFTS5SearchCJKAndCodeTokens() async {
        let store = LibrarySQLiteStore(databaseURL: sandbox.databaseURL)
        let path1 = sandbox.capturesDirectory.appendingPathComponent("XcodeError.png").path
        let path2 = sandbox.capturesDirectory.appendingPathComponent("ReceiptCN.png").path

        await store.upsert(
            LibrarySQLiteStore.StoredRecord(
                id: UUID(),
                filePath: path1,
                capturedAt: Date(),
                pixelWidth: 1440,
                pixelHeight: 900,
                scaleFactor: 2.0,
                modeRaw: "area",
                sourceAppName: "Xcode",
                sourceBundleID: "com.apple.dt.Xcode",
                isFavorite: false,
                tags: [],
                hasEditableSidecar: false,
                ocrText: "Fatal error in LibrarySQLiteStore: connection_timeout_ms exceeded",
                autoTags: ["code", "error"],
                ocrStatus: .indexed,
                ocrGeneration: 1
            )
        )

        await store.upsert(
            LibrarySQLiteStore.StoredRecord(
                id: UUID(),
                filePath: path2,
                capturedAt: Date(),
                pixelWidth: 800,
                pixelHeight: 1200,
                scaleFactor: 2.0,
                modeRaw: "area",
                sourceAppName: "WeChat",
                sourceBundleID: "com.tencent.xinWeChat",
                isFavorite: true,
                tags: ["finance"],
                hasEditableSidecar: false,
                ocrText: "增值税电子普通发票 合计金额 ¥256.00 报销凭证",
                autoTags: ["chat", "receipt"],
                ocrStatus: .indexed,
                ocrGeneration: 1
            )
        )

        // 1. CamelCase / snake_case code token search
        let codeHits = await store.searchRanked(query: "SQLite")
        XCTAssertTrue(codeHits.contains(where: { $0.filePath == path1 }))

        let snakeHits = await store.searchRanked(query: "timeout")
        XCTAssertTrue(snakeHits.contains(where: { $0.filePath == path1 }))

        // 2. 3+ char CJK trigram substring search (without spaces!)
        let cjkTriHits = await store.searchRanked(query: "普通发票")
        XCTAssertTrue(cjkTriHits.contains(where: { $0.filePath == path2 }))

        // 3. 2-char short CJK fallback search
        let cjkShortHits = await store.searchRanked(query: "报销")
        XCTAssertTrue(cjkShortHits.contains(where: { $0.filePath == path2 }))
        XCTAssertNotNil(cjkShortHits.first(where: { $0.filePath == path2 })?.snippet)
    }

    // MARK: - CAS Generation Guard Against Stale OCR Writes

    func testCASGenerationGuardRejectsStaleWrite() async {
        let store = LibrarySQLiteStore(databaseURL: sandbox.databaseURL)
        let path = sandbox.capturesDirectory.appendingPathComponent("EditedShot.png").path

        await store.upsert(
            LibrarySQLiteStore.StoredRecord(
                id: UUID(),
                filePath: path,
                capturedAt: Date(),
                pixelWidth: 100,
                pixelHeight: 100,
                scaleFactor: 2.0,
                modeRaw: "area",
                sourceAppName: nil,
                sourceBundleID: nil,
                isFavorite: false,
                tags: [],
                hasEditableSidecar: false,
                ocrText: nil,
                ocrStatus: .pending,
                ocrGeneration: 1
            )
        )

        let nextGen = await store.bumpGenerationAndMarkPending(for: path)
        XCTAssertEqual(nextGen, 2)

        // Stale generation 1 write MUST be rejected
        let staleApplied = await store.updateOCRAtomic(
            for: path,
            expectedGeneration: 1,
            ocrText: "Stale text from old image",
            status: .indexed,
            autoTags: [],
            visualLabels: nil,
            layoutBlob: nil
        )
        XCTAssertFalse(staleApplied)

        // Current generation 2 write MUST succeed
        let freshApplied = await store.updateOCRAtomic(
            for: path,
            expectedGeneration: 2,
            ocrText: "Fresh text from edited image",
            status: .indexed,
            autoTags: ["doc"],
            visualLabels: "document",
            layoutBlob: nil
        )
        XCTAssertTrue(freshApplied)

        let record = await store.fetchRecord(forPath: path)
        XCTAssertEqual(record?.ocrText, "Fresh text from edited image")
        XCTAssertEqual(record?.ocrStatus, .indexed)
        XCTAssertEqual(record?.autoTags, ["doc"])
    }

    // MARK: - Privacy Redaction Gateway

    func testOCRRedactionGatewayRedactsSecretsAndSkipsPasswordManagers() {
        XCTAssertTrue(
            OCRRedactionGateway.shouldSkipIndexing(
                bundleID: "com.1password.1password",
                sourceAppName: "1Password",
                userExcludedBundleIDs: []
            )
        )
        XCTAssertTrue(
            OCRRedactionGateway.shouldSkipIndexing(
                bundleID: "com.company.internal.vault",
                sourceAppName: "Vault",
                userExcludedBundleIDs: ["com.company.internal.vault"]
            )
        )
        XCTAssertFalse(
            OCRRedactionGateway.shouldSkipIndexing(
                bundleID: "com.apple.dt.Xcode",
                sourceAppName: "Xcode",
                userExcludedBundleIDs: []
            )
        )

        let raw = "API Key: sk-proj-1234567890abcdefghijklmnop email: alice@example.com phone: 13800138000"
        let redacted = OCRRedactionGateway.sanitizeForIndex(rawText: raw, policy: .redactHighRisk)
        XCTAssertTrue(redacted.hadSensitiveContent)
        XCTAssertGreaterThanOrEqual(redacted.redactedCount, 3)
        XCTAssertFalse(redacted.shouldSkipEntirely)
        XCTAssertFalse(redacted.displayText.contains("sk-proj-1234567890"))
        XCTAssertFalse(redacted.displayText.contains("alice@example.com"))
        XCTAssertFalse(redacted.displayText.contains("13800138000"))

        let skipped = OCRRedactionGateway.sanitizeForIndex(rawText: raw, policy: .skipSensitiveCaptures)
        XCTAssertTrue(skipped.shouldSkipEntirely)
        XCTAssertTrue(skipped.searchableText.isEmpty)
    }

    // MARK: - SQ8 Quantization, Compact OCR Boxes & Structured Query Parser

    func testSQ8VectorRoundTripAndCosineSimilarity() throws {
        let v1: [Float] = [0.8, 0.2, -0.5, 0.1, 0.9, -0.3, 0.4, 0.6]
        let v2: [Float] = [0.78, 0.22, -0.48, 0.12, 0.88, -0.29, 0.39, 0.62]
        let v3: [Float] = [-0.8, -0.2, 0.5, -0.1, -0.9, 0.3, -0.4, -0.6]

        let q1 = try XCTUnwrap(SQ8Vector.quantize(v1))
        let q2 = try XCTUnwrap(SQ8Vector.quantize(v2))
        let q3 = try XCTUnwrap(SQ8Vector.quantize(v3))

        let decoded1 = try XCTUnwrap(SQ8Vector.fromData(q1.toData()))
        XCTAssertEqual(decoded1, q1)

        let simSame = SQ8Vector.cosineSimilarity(q1, q2)
        let simOpposite = SQ8Vector.cosineSimilarity(q1, q3)
        XCTAssertGreaterThan(simSame, 0.98)
        XCTAssertLessThan(simOpposite, -0.98)
    }

    func testSearchQueryParserAndStats() async {
        let parsed = SearchQueryParser.parse("app:Xcode type:code is:fav after:7d timeout error")
        XCTAssertEqual(parsed.sourceAppFilter, "Xcode")
        XCTAssertEqual(parsed.tagFilter, "code")
        XCTAssertTrue(parsed.favoritesOnly)
        XCTAssertNotNil(parsed.afterDate)
        XCTAssertEqual(parsed.textTerms, "timeout error")

        let store = LibrarySQLiteStore(databaseURL: sandbox.databaseURL)
        let path = sandbox.capturesDirectory.appendingPathComponent("StatsShot.png").path
        await store.upsert(
            LibrarySQLiteStore.StoredRecord(
                id: UUID(),
                filePath: path,
                capturedAt: Date(),
                pixelWidth: 200,
                pixelHeight: 200,
                scaleFactor: 2.0,
                modeRaw: "area",
                sourceAppName: "Safari",
                sourceBundleID: "com.apple.Safari",
                isFavorite: false,
                tags: [],
                hasEditableSidecar: false,
                ocrText: "hello world",
                ocrStatus: .indexed,
                ocrGeneration: 1
            )
        )
        let stats = await store.fetchStats()
        XCTAssertEqual(stats.totalRecords, 1)
        XCTAssertEqual(stats.indexedCount, 1)

        let deleted = await store.deleteMissingPaths(inDirectory: sandbox.capturesDirectory.path, existingPaths: [])
        XCTAssertEqual(deleted, 1)
        let statsAfterGC = await store.fetchStats()
        XCTAssertEqual(statsAfterGC.totalRecords, 0)
    }

    // MARK: - Phase 0 & Phase 1 Upgraded Tests

    func testVectorIndexShardTopKAndSwapRemove() throws {
        var shard = VectorIndexShard(modelName: "test-model", dimension: 4)
        let vA = try XCTUnwrap(SQ8Vector.quantize([1.0, 0.0, 0.0, 0.0]))
        let vB = try XCTUnwrap(SQ8Vector.quantize([0.9, 0.1, 0.0, 0.0]))
        let vC = try XCTUnwrap(SQ8Vector.quantize([0.0, 1.0, 0.0, 0.0]))

        shard.upsert(filePath: "/tmp/a.png", vector: vA)
        shard.upsert(filePath: "/tmp/b.png", vector: vB)
        shard.upsert(filePath: "/tmp/c.png", vector: vC)
        XCTAssertEqual(shard.count, 3)

        let hits = shard.topK(query: [1.0, 0.0, 0.0, 0.0], limit: 2, minSimilarity: 0.5)
        XCTAssertEqual(hits.map(\.filePath), ["/tmp/a.png", "/tmp/b.png"])

        // Swap-remove first element and verify remaining elements stay queryable
        shard.remove(filePath: "/tmp/a.png")
        XCTAssertEqual(shard.count, 2)
        let afterRemove = shard.topK(query: [1.0, 0.0, 0.0, 0.0], limit: 5, minSimilarity: 0.5)
        XCTAssertEqual(afterRemove.map(\.filePath), ["/tmp/b.png"])
    }

    func testRedactionDotBoundaryLocalizedAppsAndBlockSanitization() {
        // Reject overly broad top-level segment "com"
        XCTAssertFalse(
            OCRRedactionGateway.shouldSkipIndexing(
                bundleID: "com.apple.dt.Xcode",
                sourceAppName: "Xcode",
                userExcludedBundleIDs: ["com"]
            )
        )
        // Match localized Chinese macOS Keychain app name
        XCTAssertTrue(
            OCRRedactionGateway.shouldSkipIndexing(
                bundleID: nil,
                sourceAppName: "钥匙串访问",
                userExcludedBundleIDs: []
            )
        )
        // Redact DB connection string & public IPv4 while keeping 127.0.0.1
        let raw = "postgres://admin:s3cr3t@db.prod.local:5432/app host=192.168.1.42 local=127.0.0.1"
        let res = OCRRedactionGateway.sanitizeForIndex(rawText: raw, policy: .redactHighRisk)
        XCTAssertFalse(res.displayText.contains("s3cr3t"))
        XCTAssertFalse(res.displayText.contains("192.168.1.42"))
        XCTAssertTrue(res.displayText.contains("127.0.0.1"))

        let sensitiveBlock = OCRTextBlock(
            text: "alice@example.com",
            normalizedBoundingBox: .zero,
            imageBoundingBox: CGRect(x: 0, y: 0, width: 100, height: 20),
            confidence: 0.99
        )
        let safeBlock = OCRTextBlock(
            text: "Public heading",
            normalizedBoundingBox: .zero,
            imageBoundingBox: CGRect(x: 0, y: 30, width: 100, height: 20),
            confidence: 0.99
        )
        let sanitizedBlocksResult = OCRRedactionGateway.sanitizeBlocksForIndex(
            blocks: [sensitiveBlock, safeBlock],
            policy: .redactHighRisk
        )
        XCTAssertEqual(sanitizedBlocksResult.safeBlocks.count, 1)
        XCTAssertEqual(sanitizedBlocksResult.safeBlocks[0].text, "Public heading")
        XCTAssertFalse(sanitizedBlocksResult.result.displayText.contains("alice@example.com"))
    }

    func testRequireSafeSidecarBaseImageThrowsWhenRedactionUnrendered() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let baseImg = try XCTUnwrap(ctx.makeImage())
        let concealAnnotation = Annotation(
            kind: .conceal(
                rect: CGRect(x: 0, y: 0, width: 16, height: 16),
                mode: .mosaic,
                shape: .rectangle,
                textBoxes: nil
            )
        )
        let doc = ScreenshotDocument(
            baseImage: baseImg,
            scaleFactor: 2.0,
            annotations: [concealAnnotation],
            metadata: CaptureMetadata(mode: .area)
        )

        XCTAssertThrowsError(
            try OCRRedactionGateway.requireSafeSidecarBaseImage(for: doc, renderedImage: nil)
        )
        let safe = try OCRRedactionGateway.requireSafeSidecarBaseImage(for: doc, renderedImage: baseImg)
        XCTAssertTrue(safe.strippedRedactionAnnotations)
        XCTAssertThrowsError(try OCRRedactionGateway.selectSafeSidecarBaseImage(for: doc, renderedImage: nil))
        var pending = ScreenshotDocument(baseImage: baseImg)
        pending.outputBlocked = true
        XCTAssertThrowsError(try OCRRedactionGateway.requireSafeSidecarBaseImage(for: pending, renderedImage: baseImg))
    }

    func testSearchQueryParserQuotedNegationAndCJKSynonyms() {
        let parsed = SearchQueryParser.parse(#"app:"Visual Studio Code" -app:Slack tag:error -tag:chat has:qr before:2026-06-01 "connection refused""#)
        XCTAssertEqual(parsed.sourceAppFilter, "Visual Studio Code")
        XCTAssertEqual(parsed.excludedApps, ["Slack"])
        XCTAssertEqual(parsed.tagFilter, "error")
        XCTAssertEqual(parsed.excludedTags, ["chat"])
        XCTAssertEqual(parsed.hasQR, true)
        XCTAssertNotNil(parsed.beforeDate)
        XCTAssertEqual(parsed.textTerms, "connection refused")

        let syns = SearchQueryParser.expandSynonyms(for: "微信报错日志")
        XCTAssertTrue(syns.contains("error"))
    }

    func testAutoTagClassifierSuppressesFalsePositivesAndAddsRichTags() {
        let proseTags = AutoTagClassifier.classify(
            ocrText: "We booked first class seats and paid the import tax for room 404.",
            sourceAppName: "Notes",
            sourceBundleID: "com.apple.Notes",
            visualLabels: [],
            hasQRCodes: false,
            pixelWidth: 800,
            pixelHeight: 600
        )
        XCTAssertFalse(proseTags.contains("code"))
        XCTAssertFalse(proseTags.contains("error"))
        XCTAssertTrue(proseTags.contains("doc"))

        let codeErrorTags = AutoTagClassifier.classify(
            ocrText: "public func connect() -> Bool {\n let ok = true\n}\nHTTP/1.1 404 Not Found\nFatal error: nil",
            sourceAppName: "Xcode",
            sourceBundleID: "com.apple.dt.Xcode",
            visualLabels: [],
            hasQRCodes: false,
            pixelWidth: 1440,
            pixelHeight: 900
        )
        XCTAssertTrue(codeErrorTags.contains("code"))
        XCTAssertTrue(codeErrorTags.contains("error"))
    }

    func testSQLiteV3DisplayTextSeparationLightFetchAndPathLookup() async {
        let store = LibrarySQLiteStore(databaseURL: sandbox.databaseURL)
        let path = sandbox.capturesDirectory.appendingPathComponent("RedactedDoc.png").path
        let dummyBlob = Data([1, 2, 3, 4, 5, 6])

        await store.upsert(
            LibrarySQLiteStore.StoredRecord(
                id: UUID(),
                filePath: path,
                capturedAt: Date(),
                pixelWidth: 500,
                pixelHeight: 500,
                scaleFactor: 2.0,
                modeRaw: "area",
                sourceAppName: "Safari",
                sourceBundleID: "com.apple.Safari",
                isFavorite: false,
                tags: [],
                hasEditableSidecar: false,
                ocrText: "clean searchable text",
                ocrLayoutBlob: dummyBlob,
                ocrStatus: .indexed,
                ocrGeneration: 1,
                ocrDisplayText: "clean [EMAIL_REDACTED] text"
            )
        )

        let fullRec = await store.fetchRecord(forPath: path)
        XCTAssertEqual(fullRec?.ocrText, "clean searchable text")
        XCTAssertEqual(fullRec?.ocrDisplayText, "clean [EMAIL_REDACTED] text")
        XCTAssertEqual(fullRec?.ocrLayoutBlob, dummyBlob)

        let lightMap = await store.fetchLightRecordsByPath()
        XCTAssertNil(lightMap[path]?.ocrLayoutBlob)
        XCTAssertEqual(lightMap[path]?.ocrDisplayText, "clean [EMAIL_REDACTED] text")

        let directMap = await store.fetchRecords(forPaths: [path])
        XCTAssertEqual(directMap.count, 1)
        XCTAssertEqual(directMap[path]?.filePath, path)
    }

    func testSQLiteSentinelSnippetsAndMixedShortLongCJK() async {
        let store = LibrarySQLiteStore(databaseURL: sandbox.databaseURL)
        let pathMatch = sandbox.capturesDirectory.appendingPathComponent("MatchBoth.png").path
        let pathOnlyLong = sandbox.capturesDirectory.appendingPathComponent("OnlyLong.png").path

        await store.upsert(
            LibrarySQLiteStore.StoredRecord(
                id: UUID(),
                filePath: pathMatch,
                capturedAt: Date(),
                pixelWidth: 400,
                pixelHeight: 400,
                scaleFactor: 2.0,
                modeRaw: "area",
                sourceAppName: "WeChat",
                sourceBundleID: "com.tencent.xinWeChat",
                isFavorite: false,
                tags: [],
                hasEditableSidecar: false,
                ocrText: "增值税电子普通发票 报销单据",
                ocrStatus: .indexed,
                ocrGeneration: 1
            )
        )
        await store.upsert(
            LibrarySQLiteStore.StoredRecord(
                id: UUID(),
                filePath: pathOnlyLong,
                capturedAt: Date(),
                pixelWidth: 400,
                pixelHeight: 400,
                scaleFactor: 2.0,
                modeRaw: "area",
                sourceAppName: "Safari",
                sourceBundleID: "com.apple.Safari",
                isFavorite: false,
                tags: [],
                hasEditableSidecar: false,
                ocrText: "增值税电子普通发票 存档副本",
                ocrStatus: .indexed,
                ocrGeneration: 1
            )
        )

        // Mixed long (4-char) + short (2-char) CJK MUST enforce AND semantics
        let hits = await store.searchRanked(query: "普通发票 报销")
        XCTAssertEqual(hits.map(\.filePath), [pathMatch])
        if let snip = hits.first?.snippet {
            XCTAssertTrue(snip.contains("\u{001E}") && snip.contains("\u{001F}"))
        }
    }

    func testSQLiteDeleteMissingPathsReturningDeletedBTreeRange() async {
        let store = LibrarySQLiteStore(databaseURL: sandbox.databaseURL)
        let keepPath = sandbox.capturesDirectory.appendingPathComponent("keep.png").path
        let orphanPath = sandbox.capturesDirectory.appendingPathComponent("orphan.png").path

        for path in [keepPath, orphanPath] {
            await store.upsert(
                LibrarySQLiteStore.StoredRecord(
                    id: UUID(),
                    filePath: path,
                    capturedAt: Date(),
                    pixelWidth: 100,
                    pixelHeight: 100,
                    scaleFactor: 2.0,
                    modeRaw: "area",
                    sourceAppName: nil,
                    sourceBundleID: nil,
                    isFavorite: false,
                    tags: [],
                    hasEditableSidecar: false,
                    ocrText: "test",
                    ocrStatus: .indexed,
                    ocrGeneration: 1
                )
            )
        }

        let deleted = await store.deleteMissingPathsReturningDeleted(
            inDirectory: sandbox.capturesDirectory.path,
            existingPaths: [keepPath]
        )
        XCTAssertEqual(deleted, [orphanPath])
    }
}
