import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Jiest

@MainActor
final class ExportAndClipboardServiceTests: XCTestCase {
    private var tempDir: URL!
    private var isolatedPasteboard: NSPasteboard!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tools: ToolsModuleServices!
    private var service: ExportAndClipboardService!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Jiest-ExportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        isolatedPasteboard = NSPasteboard.withUniqueName()
        suiteName = "com.jiest.tests.export.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        let store = PreferencesStore(userDefaults: defaults)
        tools = ToolsModule.makeServices(preferencesStore: store)
        service = ExportAndClipboardService(
            imageEncoding: tools.imageEncoding,
            imageProcessing: tools.imageProcessing,
            pasteboard: isolatedPasteboard
        )
    }

    override func tearDown() async throws {
        isolatedPasteboard.releaseGlobally()
        defaults.removePersistentDomain(forName: suiteName)
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeTestImage(width: Int = 200, height: Int = 100) -> CGImage {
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
        ctx.setFillColor(BSColor.annotationBlue.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(BSColor.annotationRed.cgColor)
        ctx.fill(CGRect(x: 10, y: 10, width: width / 2, height: height / 2))
        return ctx.makeImage()!
    }

    func testSaveImageCreatesMissingFolderDeduplicatesAndTracksSaveCount() throws {
        let nestedDir = tempDir.appendingPathComponent("Nested/Screenshots", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: nestedDir.path))

        let fixedDate = Date(timeIntervalSince1970: 1_765_036_800) // Deterministic timestamp
        let metadata = CaptureMetadata(
            capturedAt: fixedDate,
            mode: .area,
            sourceAppName: "Xcode",
            backingScaleFactor: 2.0
        )
        var prefs = AppPreferences()
        prefs.saveFolderPath = nestedDir.path
        prefs.saveFormat = .png
        prefs.filenameTemplate = "SCR-%Q-%n-%w-%h-%t"
        prefs.downscaleRetinaTo1x = false

        let image = makeTestImage(width: 240, height: 120)

        let url1 = try service.saveImage(image, metadata: metadata, preferences: prefs, customURL: nil)
        let url2 = try service.saveImage(image, metadata: metadata, preferences: prefs, customURL: nil)
        let url3 = try service.saveImage(image, metadata: metadata, preferences: prefs, customURL: nil)

        XCTAssertTrue(FileManager.default.fileExists(atPath: url1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url3.path))

        XCTAssertTrue(url1.lastPathComponent.contains("-Xcode-240-120-"))
        XCTAssertEqual(url1.pathExtension, "png")
        XCTAssertTrue(url2.deletingPathExtension().lastPathComponent.hasSuffix("-1"))
        XCTAssertTrue(url3.deletingPathExtension().lastPathComponent.hasSuffix("-2"))
        XCTAssertEqual(service.saveCount, 3)

        // Downscale to 1x updates %w and %h to exported dimensions (120x60)
        prefs.downscaleRetinaTo1x = true
        let downscaledURL = try service.saveImage(image, metadata: metadata, preferences: prefs, customURL: nil)
        XCTAssertTrue(downscaledURL.lastPathComponent.contains("-120-60-"))
        let reopened = try service.openImageFromFile(downscaledURL)
        XCTAssertEqual(reopened.image.width, 120)
        XCTAssertEqual(reopened.image.height, 60)
    }

    func testSaveAsPreservesUserTypedExplicitExtensions() {
        let base = tempDir.appendingPathComponent("custom")

        let jpgTarget = ExportAndClipboardService.resolveSaveAsTarget(
            url: base.appendingPathExtension("jpg"),
            selectedFormat: .png
        )
        XCTAssertEqual(jpgTarget.url.pathExtension, "jpg")
        XCTAssertEqual(jpgTarget.format, .jpeg)

        let jpegTarget = ExportAndClipboardService.resolveSaveAsTarget(
            url: base.appendingPathExtension("jpeg"),
            selectedFormat: .png
        )
        XCTAssertEqual(jpegTarget.url.pathExtension, "jpeg")
        XCTAssertEqual(jpegTarget.format, .jpeg)

        let webpTarget = ExportAndClipboardService.resolveSaveAsTarget(
            url: base.appendingPathExtension("webp"),
            selectedFormat: .png
        )
        XCTAssertEqual(webpTarget.url.pathExtension, "webp")
        XCTAssertEqual(webpTarget.format, .webp)

        let heicTarget = ExportAndClipboardService.resolveSaveAsTarget(
            url: base.appendingPathExtension("heic"),
            selectedFormat: .png
        )
        XCTAssertEqual(heicTarget.url.pathExtension, "heic")
        XCTAssertEqual(heicTarget.format, .heic)

        let noExtTarget = ExportAndClipboardService.resolveSaveAsTarget(
            url: base,
            selectedFormat: .jpeg
        )
        XCTAssertEqual(noExtTarget.url.pathExtension, "jpg")
        XCTAssertEqual(noExtTarget.format, .jpeg)
    }

    func testDefaultTestPasteboardIsPrivateAndRespectsExplicitInjection() {
        let board = UIRuntimeEnvironment.pasteboard
        guard board.name != .general else { return XCTFail("Tests must isolate the system clipboard") }
        defer { board.clearContents() }
        let defaultService = ExportAndClipboardService(
            imageEncoding: tools.imageEncoding, imageProcessing: tools.imageProcessing
        )
        defaultService.copyTextToClipboard("Default")
        service.copyTextToClipboard("Injected")
        XCTAssertEqual(board.string(forType: .string), "Default")
        XCTAssertEqual(isolatedPasteboard.string(forType: .string), "Injected")
    }

    func testCopyImageWritesPNGAndTIFFWithAccurateDPIAndRespects1xDownscale() throws {
        let image = makeTestImage(width: 200, height: 100)
        var prefs = AppPreferences()
        prefs.downscaleRetinaTo1x = false

        try service.copyImageToClipboard(image, scaleFactor: 2.0, preferences: prefs)

        let pngData = try XCTUnwrap(isolatedPasteboard.data(forType: .png))
        let tiffData = try XCTUnwrap(isolatedPasteboard.data(forType: .tiff))
        XCTAssertFalse(pngData.isEmpty)
        XCTAssertFalse(tiffData.isEmpty)

        // Verify TIFF DPI is 144 DPI for 2x Retina
        let tiffSource = try XCTUnwrap(CGImageSourceCreateWithData(tiffData as CFData, nil))
        let tiffProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(tiffSource, 0, nil) as? [CFString: Any])
        let dpiWidth = tiffProps[kCGImagePropertyDPIWidth] as? Double ?? 0
        XCTAssertEqual(dpiWidth, 144.0, accuracy: 1.0)

        // Verify readImageFromClipboard restores full image & 2x scale
        let readBack = try XCTUnwrap(service.readImageFromClipboard())
        XCTAssertEqual(readBack.image.width, 200)
        XCTAssertEqual(readBack.image.height, 100)
        XCTAssertEqual(readBack.scaleFactor, 2.0, accuracy: 0.01)

        // Now copy with downscaleRetinaTo1x = true -> 100x50 @ 72 DPI
        prefs.downscaleRetinaTo1x = true
        try service.copyImageToClipboard(image, scaleFactor: 2.0, preferences: prefs)

        let downscaledTIFF = try XCTUnwrap(isolatedPasteboard.data(forType: .tiff))
        let downscaledSource = try XCTUnwrap(CGImageSourceCreateWithData(downscaledTIFF as CFData, nil))
        let downscaledProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(downscaledSource, 0, nil) as? [CFString: Any])
        XCTAssertEqual(downscaledProps[kCGImagePropertyDPIWidth] as? Double ?? 0, 72.0, accuracy: 1.0)

        let readDownscaled = try XCTUnwrap(service.readImageFromClipboard())
        XCTAssertEqual(readDownscaled.image.width, 100)
        XCTAssertEqual(readDownscaled.image.height, 50)
        XCTAssertEqual(readDownscaled.scaleFactor, 1.0, accuracy: 0.01)
    }

    func testCopyBase64AndTextAndReadFromClipboardFileURL() throws {
        let image = makeTestImage(width: 64, height: 48)
        var prefs = AppPreferences()
        prefs.saveFormat = .png

        try service.copyBase64ToClipboard(image, scaleFactor: 2.0, preferences: prefs)
        let uri = try XCTUnwrap(isolatedPasteboard.string(forType: .string))
        XCTAssertTrue(uri.hasPrefix("data:image/png;base64,"))

        let base64Body = String(uri.dropFirst("data:image/png;base64,".count))
        let rawData = try XCTUnwrap(Data(base64Encoded: base64Body))
        let decoded = try tools.imageEncoding.decodeImage(from: rawData)
        XCTAssertEqual(decoded.width, 64)
        XCTAssertEqual(decoded.height, 48)

        service.copyTextToClipboard("Hello Jiest")
        XCTAssertEqual(isolatedPasteboard.string(forType: .string), "Hello Jiest")

        // Put a real PNG file URL onto the isolated pasteboard and verify openImageFromClipboard reads it.
        let fileURL = tempDir.appendingPathComponent("from-finder.png")
        _ = try service.saveImage(image, metadata: CaptureMetadata(backingScaleFactor: 2.0), preferences: prefs, customURL: fileURL)
        isolatedPasteboard.clearContents()
        isolatedPasteboard.writeObjects([fileURL as NSURL])

        let fromURL = try XCTUnwrap(service.openImageFromClipboard())
        XCTAssertEqual(fromURL.image.width, 64)
        XCTAssertEqual(fromURL.image.height, 48)
    }

    func testFilePromiseProviderRetainsDelegateAndWritesValidImageFile() async throws {
        let image = makeTestImage(width: 160, height: 90)
        let metadata = CaptureMetadata(sourceAppName: "Safari", backingScaleFactor: 2.0)
        var prefs = AppPreferences()
        prefs.saveFormat = .png
        prefs.filenameTemplate = "Drop-%n-%w"

        let provider = service.makeFilePromiseProvider(for: image, metadata: metadata, preferences: prefs)
        XCTAssertEqual(provider.fileType, UTType.png.identifier)

        // Delegate must stay alive (not prematurely deallocated despite NSFilePromiseProvider.delegate being weak)
        let delegate = try XCTUnwrap(provider.delegate)
        let filename = delegate.filePromiseProvider(provider, fileNameForType: provider.fileType)
        XCTAssertEqual(filename, "Drop-Safari-160.png")

        let dropURL = tempDir.appendingPathComponent(filename)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.filePromiseProvider(provider, writePromiseTo: dropURL) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: dropURL.path))
        let loaded = try service.openImageFromFile(dropURL)
        XCTAssertEqual(loaded.image.width, 160)
        XCTAssertEqual(loaded.image.height, 90)
    }

    func testPrintOperationAndSharePickerFactories() {
        let landscape = makeTestImage(width: 400, height: 200)
        let landscapeOp = service.makePrintOperation(for: landscape, scaleFactor: 2.0)
        XCTAssertEqual(landscapeOp.printInfo.orientation, .landscape)
        XCTAssertEqual(landscapeOp.printInfo.horizontalPagination, .fit)
        XCTAssertEqual(landscapeOp.printInfo.verticalPagination, .fit)
        XCTAssertEqual(landscapeOp.jobTitle, L10n.tr("print.job_title"))
        XCTAssertTrue(landscapeOp.view is PrintableScreenshotView)

        let portrait = makeTestImage(width: 200, height: 400)
        let portraitOp = service.makePrintOperation(for: portrait, scaleFactor: 2.0)
        XCTAssertEqual(portraitOp.printInfo.orientation, .portrait)

        let picker = service.makeSharePicker(for: landscape, fileURL: nil)
        XCTAssertNotNil(picker)
    }

    func testSaveExplicitFormatsAndMoveToTrash() throws {
        let image = makeTestImage(width: 80, height: 60)
        let metadata = CaptureMetadata(backingScaleFactor: 2.0)
        let prefs = AppPreferences()

        let jpgURL = tempDir.appendingPathComponent("explicit.jpg")
        let savedJPG = try service.saveImage(image, metadata: metadata, preferences: prefs, customURL: jpgURL)
        XCTAssertEqual(savedJPG, jpgURL)
        let jpgBytes = try Data(contentsOf: savedJPG)
        // JPEG SOI magic bytes 0xFF 0xD8
        XCTAssertEqual(Array(jpgBytes.prefix(2)), [0xFF, 0xD8])

        let heicURL = tempDir.appendingPathComponent("explicit.heic")
        let savedHEIC = try service.saveImage(image, metadata: metadata, preferences: prefs, customURL: heicURL)
        XCTAssertEqual(savedHEIC, heicURL)
        let decodedHEIC = try service.openImageFromFile(savedHEIC)
        XCTAssertEqual(decodedHEIC.image.width, 80)
        XCTAssertEqual(decodedHEIC.image.height, 60)

        let trashedURL = try service.moveToTrash(savedJPG)
        XCTAssertFalse(FileManager.default.fileExists(atPath: savedJPG.path))
        if let trashedURL {
            try? FileManager.default.removeItem(at: trashedURL)
        }
    }
}
