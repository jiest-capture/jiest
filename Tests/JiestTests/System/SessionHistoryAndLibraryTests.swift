import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Jiest

@MainActor
final class SessionHistoryAndLibraryTests: XCTestCase {
    private var tempDir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tools: ToolsModuleServices!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Jiest-HistoryLibTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        suiteName = "com.jiest.tests.historylib.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        let store = PreferencesStore(userDefaults: defaults)
        tools = ToolsModule.makeServices(preferencesStore: store)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeTestImage(width: Int, height: Int, color: BSColor = .annotationBlue) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func writeImageFile(
        to url: URL,
        utType: UTType,
        width: Int,
        height: Int,
        dpi: Double = 144.0,
        creationDate: Date? = nil
    ) throws {
        let image = makeTestImage(width: width, height: height)
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, utType.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        try (data as Data).write(to: url, options: .atomic)
        if let creationDate {
            try FileManager.default.setAttributes(
                [.creationDate: creationDate, .modificationDate: creationDate],
                ofItemAtPath: url.path
            )
        }
    }

    // MARK: - SessionHistoryService Tests

    func testSessionHistoryPreservesNonDestructiveCropRotationBackdropAndAnnotations() {
        let history = SessionHistoryService(maxEntries: 10)
        XCTAssertEqual(history.count, 0)
        XCTAssertFalse(history.canRestorePrevious)
        XCTAssertFalse(history.canGoToNext)
        XCTAssertNil(history.restorePrevious())

        let arrow = Annotation(
            kind: .arrow(start: CGPoint(x: 10, y: 10), end: CGPoint(x: 90, y: 40), controlPoint: CGPoint(x: 50, y: 5)),
            style: AnnotationStyle(strokeColor: .annotationRed, sizeLevel: 3.0, arrowType: .double)
        )
        let text = Annotation(
            kind: .text(origin: CGPoint(x: 20, y: 50), boxSize: CGSize(width: 100, height: 30), content: "Editable Note")
        )
        let backdrop = BackdropConfig(
            isEnabled: true,
            mode: .colormix,
            gradientType: .diagonal,
            padding: 16.0,
            shadow: 18.0,
            aspectRatio: .ratio16x9
        )

        var doc1 = ScreenshotDocument(
            baseImage: makeTestImage(width: 200, height: 120),
            scaleFactor: 2.0,
            cropRect: CGRect(x: 10, y: 10, width: 150, height: 90),
            rotation: .deg90,
            extendedCanvas: ExtendedCanvasInsets(top: 20, left: 10, bottom: 20, right: 10),
            annotations: [arrow],
            backdrop: backdrop
        )
        let doc2 = ScreenshotDocument(
            baseImage: makeTestImage(width: 160, height: 100, color: .annotationGreen),
            scaleFactor: 2.0
        )

        history.record(doc1)
        // Edit doc1 in-place before capturing doc2
        doc1.annotations.append(text)
        doc1.isDirty = true
        history.updateCurrent(doc1)

        history.record(doc2)
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history.currentIndex, 1)
        XCTAssertTrue(history.canRestorePrevious)
        XCTAssertFalse(history.canGoToNext)

        // Step backward -> full editable state of doc1 is preserved!
        let restored = history.restorePrevious()
        XCTAssertEqual(restored?.id, doc1.id)
        XCTAssertEqual(restored?.cropRect, CGRect(x: 10, y: 10, width: 150, height: 90))
        XCTAssertEqual(restored?.rotation, .deg90)
        XCTAssertEqual(restored?.extendedCanvas, ExtendedCanvasInsets(top: 20, left: 10, bottom: 20, right: 10))
        XCTAssertEqual(restored?.backdrop, backdrop)
        XCTAssertEqual(restored?.annotations, [arrow, text])
        XCTAssertEqual(restored?.isDirty, true)
        XCTAssertFalse(history.canRestorePrevious)
        XCTAssertTrue(history.canGoToNext)

        // Step forward -> doc2
        let forward = history.goToNext()
        XCTAssertEqual(forward?.id, doc2.id)
        XCTAssertFalse(history.canGoToNext)

        // Branch truncation: step back to doc1, then record doc3 -> doc2 is discarded
        _ = history.restorePrevious()
        let doc3 = ScreenshotDocument(baseImage: makeTestImage(width: 80, height: 80, color: .annotationRed))
        history.record(doc3)
        XCTAssertEqual(history.allDocuments().map(\.id), [doc1.id, doc3.id])
        XCTAssertEqual(history.currentIndex, 1)
        XCTAssertFalse(history.canGoToNext)
    }

    func testSessionHistoryRingBufferEntryLimitAndMemoryBudget() {
        // Entry cap = 3
        let countCapped = SessionHistoryService(maxEntries: 3)
        var ids: [UUID] = []
        for i in 0..<5 {
            let doc = ScreenshotDocument(baseImage: makeTestImage(width: 20 + i, height: 20))
            ids.append(doc.id)
            countCapped.record(doc)
        }
        XCTAssertEqual(countCapped.count, 3)
        XCTAssertEqual(countCapped.allDocuments().map(\.id), Array(ids.suffix(3)))
        XCTAssertEqual(countCapped.currentIndex, 2)

        // Memory budget cap: each 100x100 RGBA image is 40,000 bytes; 90,000 byte budget holds at most 2 docs.
        let memCapped = SessionHistoryService(maxEntries: 20, maxMemoryBytes: 90_000)
        let d1 = ScreenshotDocument(baseImage: makeTestImage(width: 100, height: 100))
        let d2 = ScreenshotDocument(baseImage: makeTestImage(width: 100, height: 100))
        let d3 = ScreenshotDocument(baseImage: makeTestImage(width: 100, height: 100))
        memCapped.record(d1)
        memCapped.record(d2)
        XCTAssertEqual(memCapped.count, 2)

        memCapped.record(d3)
        XCTAssertEqual(memCapped.count, 2)
        XCTAssertEqual(memCapped.allDocuments().map(\.id), [d2.id, d3.id])
        XCTAssertLessThanOrEqual(memCapped.estimatedMemoryBytes, 90_000)
    }

    // MARK: - CaptureLibraryService Tests

    func testCaptureLibraryScansFormatsFiltersLoadsAndDeletes() async throws {
        let sandbox = try TestLibrarySandbox(prefix: "SessionHistoryLibrary")
        defer { sandbox.cleanup() }
        let library = sandbox.makeLibraryService(imageEncoding: tools.imageEncoding)

        let t1 = Date(timeIntervalSince1970: 1_765_000_100)
        let t2 = Date(timeIntervalSince1970: 1_765_000_200)
        let t3 = Date(timeIntervalSince1970: 1_765_000_300)
        let t4 = Date(timeIntervalSince1970: 1_765_000_400)
        let t5 = Date(timeIntervalSince1970: 1_765_000_500)

        let pngURL = tempDir.appendingPathComponent("Alpha-Dashboard.png")
        let jpgURL = tempDir.appendingPathComponent("Beta-Receipt.jpg")
        let gifURL = tempDir.appendingPathComponent("Gamma-Compare.gif")
        let heicURL = tempDir.appendingPathComponent("Delta-Mobile.heic")
        let webpURL = tempDir.appendingPathComponent("Epsilon-Banner.webp")
        let ignoredTxtURL = tempDir.appendingPathComponent("notes.txt")
        let hiddenPNGURL = tempDir.appendingPathComponent(".hidden-shot.png")

        try writeImageFile(to: pngURL, utType: .png, width: 200, height: 100, dpi: 144.0, creationDate: t1)
        try writeImageFile(to: jpgURL, utType: .jpeg, width: 120, height: 80, dpi: 72.0, creationDate: t2)
        try writeImageFile(to: gifURL, utType: .gif, width: 64, height: 64, dpi: 72.0, creationDate: t3)
        try writeImageFile(to: heicURL, utType: .heic, width: 150, height: 90, dpi: 144.0, creationDate: t4)
        let validWebP = try XCTUnwrap(Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA="))
        try validWebP.write(to: webpURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.creationDate: t5, .modificationDate: t5],
            ofItemAtPath: webpURL.path
        )
        try Data("ignore me".utf8).write(to: ignoredTxtURL)
        try writeImageFile(to: hiddenPNGURL, utType: .png, width: 40, height: 40, dpi: 72.0, creationDate: t5)

        let entries = await library.listEntries(in: tempDir, searchQuery: nil, limit: nil)
        XCTAssertEqual(entries.count, 5)

        // Newest-first sort order across all 5 supported formats (WebP, HEIC, GIF, JPEG, PNG)
        XCTAssertEqual(entries.map { $0.fileURL.lastPathComponent }, [
            "Epsilon-Banner.webp",
            "Delta-Mobile.heic",
            "Gamma-Compare.gif",
            "Beta-Receipt.jpg",
            "Alpha-Dashboard.png"
        ])

        let webpEntry = try XCTUnwrap(entries.first { $0.fileURL.lastPathComponent == "Epsilon-Banner.webp" })
        XCTAssertEqual(webpEntry.pixelWidth, 1)
        XCTAssertEqual(webpEntry.pixelHeight, 1)

        // Dimensions & DPI scale extracted cleanly without full decode
        let pngEntry = try XCTUnwrap(entries.first { $0.fileURL.lastPathComponent == "Alpha-Dashboard.png" })
        XCTAssertEqual(pngEntry.pixelWidth, 200)
        XCTAssertEqual(pngEntry.pixelHeight, 100)
        XCTAssertEqual(pngEntry.scaleFactor, 2.0, accuracy: 0.01)

        // File size metadata extracted
        let pngFileMeta = await library.fileMetadata(for: pngURL)
        XCTAssertGreaterThan(pngFileMeta?.fileSizeBytes ?? 0, 0)
        XCTAssertEqual(pngFileMeta?.pixelWidth, 200)

        // Case-insensitive filename search
        let searchByName = await library.listEntries(in: tempDir, searchQuery: "rEcEiPt", limit: nil)
        XCTAssertEqual(searchByName.count, 1)
        XCTAssertEqual(searchByName.first?.fileURL.lastPathComponent, "Beta-Receipt.jpg")

        // Search by OCR preview text
        await library.updateOCRPreview(for: pngURL, text: "Quarterly Revenue Summary")
        let searchByOCR = await library.listEntries(in: tempDir, searchQuery: "revenue", limit: nil)
        XCTAssertEqual(searchByOCR.count, 1)
        XCTAssertEqual(searchByOCR.first?.fileURL.lastPathComponent, "Alpha-Dashboard.png")

        // Limit support
        let topTwo = await library.listEntries(in: tempDir, searchQuery: nil, limit: 2)
        XCTAssertEqual(topTwo.count, 2)

        // Reload capture from entry
        let reloaded = try await library.loadCapture(for: pngEntry)
        XCTAssertEqual(reloaded.image.width, 200)
        XCTAssertEqual(reloaded.image.height, 100)
        XCTAssertEqual(reloaded.scaleFactor, 2.0, accuracy: 0.01)

        // Scanned files from other apps can be hidden without touching the originals.
        try await library.deleteEntry(pngEntry, deleteFileFromDisk: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pngURL.path))
        let afterDelete = await library.listEntries(in: tempDir, searchQuery: nil, limit: nil)
        XCTAssertEqual(afterDelete.count, 4)
    }
}
