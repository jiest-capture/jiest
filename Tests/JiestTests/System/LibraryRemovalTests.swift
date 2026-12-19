import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class LibraryRemovalTests: XCTestCase {
    private var sandbox: TestLibrarySandbox!
    private var store: PreferencesStore!
    private var tools: ToolsModuleServices!
    private var library: CaptureLibraryService!
    private var suite: String!
    private let arrow = Annotation(kind: .arrow(
        start: CGPoint(x: 3, y: 6), end: CGPoint(x: 29, y: 19), controlPoint: nil
    ))

    override func setUp() async throws {
        sandbox = try TestLibrarySandbox(prefix: "Jiest-Removal")
        suite = "com.jiest.tests.removal.\(UUID().uuidString)"
        store = PreferencesStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        store.update { $0.saveFolderPath = sandbox.capturesDirectory.path }
        tools = ToolsModule.makeServices(preferencesStore: store)
        let trash = sandbox.rootDirectory.appendingPathComponent("TestTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        library = CaptureLibraryService(
            imageEncoding: tools.imageEncoding,
            databaseURL: sandbox.databaseURL,
            sidecarsDirectoryURL: sandbox.sidecarsDirectory,
            isSpotlightEnabledProvider: { false },
            trashHandler: { url in
                if url.lastPathComponent == "denied.png" { throw CocoaError(.fileWriteNoPermission) }
                let destination = trash.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: destination)
                return destination
            }
        )
    }

    override func tearDown() async throws {
        store.backingUserDefaults.removePersistentDomain(forName: suite)
        library = nil
        sandbox.cleanup()
    }

    private func makeEntry(_ name: String, date: Date = Date(), managed: Bool = true) async throws -> CaptureHistoryEntry {
        let url = sandbox.capturesDirectory.appendingPathComponent(name)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let image = try XCTUnwrap(context.makeImage())
        let data = try tools.imageEncoding.encode(image, format: .png, quality: 1, scaleFactor: 1, downscaleTo1x: false)
        try data.data.write(to: url, options: .atomic)
        if managed {
            let result = CaptureResult(image: image, metadata: CaptureMetadata(capturedAt: date), initialAnnotations: [arrow])
            _ = try await library.record(capture: result, savedURL: url)
            try await library.saveEditableSidecar(for: ScreenshotDocument(captureResult: result), imageURL: url)
        }
        let entries = await library.listEntries(in: sandbox.capturesDirectory, searchQuery: nil, limit: nil)
        return try XCTUnwrap(entries.first { $0.fileURL.lastPathComponent == name })
    }

    private func viewModel() -> LibraryPopoverViewModel {
        let services = SystemModule.makeServices(preferencesStore: store, tools: tools)
        let system = SystemModuleServices(
            hotkeys: services.hotkeys,
            exportClipboard: services.exportClipboard,
            s3Upload: services.s3Upload,
            sessionHistory: services.sessionHistory,
            library: library,
            urlRouter: services.urlRouter,
            launchAtLogin: services.launchAtLogin
        )
        return LibraryPopoverViewModel(
            preferencesStore: store,
            canvas: CanvasModule.makeServices(preferencesStore: store, tools: tools),
            tools: tools, system: system, coordinator: nil
        )
    }

    func testExternalPhotoCannotBeTrashedAndRemovalSurvivesRescan() async throws {
        let photo = try await makeEntry("photo.png", managed: false)
        XCTAssertFalse(photo.canMoveToTrash)
        do {
            try await library.deleteEntry(photo, deleteFileFromDisk: true)
            XCTFail("A folder scan must not grant permission to trash unrelated files")
        } catch LibraryRemovalError.external {}
        let receipt = try await library.removeEntry(photo, action: .removeFromLibrary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.fileURL.path))
        let reopened = sandbox.makeLibraryService(imageEncoding: tools.imageEncoding)
        let hidden = await reopened.listEntries(in: sandbox.capturesDirectory, searchQuery: nil, limit: nil)
        XCTAssertTrue(hidden.isEmpty)
        try await reopened.undoRemoval(receipt)
        let visible = await reopened.listEntries(in: sandbox.capturesDirectory, searchQuery: nil, limit: nil)
        XCTAssertEqual(visible.map(\.fileURL), [photo.fileURL])
        XCTAssertFalse(try XCTUnwrap(visible.first).canMoveToTrash)
    }

    func testTrashFailureLeavesFileIndexAndEditableArrowIntact() async throws {
        let entry = try await makeEntry("denied.png")
        let before = try Data(contentsOf: entry.fileURL)
        do {
            try await library.deleteEntry(entry, deleteFileFromDisk: true)
            XCTFail("Expected injected trash failure")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteNoPermission)
        }
        XCTAssertEqual(try Data(contentsOf: entry.fileURL), before)
        let fresh = sandbox.makeLibraryService(imageEncoding: tools.imageEncoding)
        let records = await fresh.fetchEntries(forPaths: [entry.fileURL.path])
        XCTAssertEqual(records.map(\.id), [entry.id])
        let document = try await fresh.loadEditableDocument(for: entry)
        XCTAssertEqual(document.annotations, [arrow])
    }

    func testMixedSelectionProtectsExternalFilesAndSearchCancelsConfirmation() async throws {
        let managed = try await makeEntry("saved.png")
        let external = try await makeEntry("desktop.png", managed: false)
        let vm = viewModel()
        vm.entries = [managed, external]
        vm.selectedEntryIDs = [managed.id, external.id]
        vm.requestRemoval(.moveToTrash)
        XCTAssertNil(vm.pendingRemoval)
        vm.requestRemoval(.removeFromLibrary)
        XCTAssertEqual(vm.pendingRemoval?.entries.count, 2)
        vm.searchQuery = "desktop"
        XCTAssertNil(vm.pendingRemoval)
        XCTAssertTrue(vm.selectedEntryIDs.isEmpty)
        await vm.confirmRemoval()
        let remaining = await library.listEntries(in: sandbox.capturesDirectory, searchQuery: nil, limit: nil)
        XCTAssertEqual(remaining.count, 2)
    }

    func testRemovingManagedFileKeepsEditableBackupAndUndoRestoresFavorite() async throws {
        let entry = try await makeEntry("favorite.png")
        let favorite = await library.toggleFavorite(for: entry.id)
        XCTAssertTrue(favorite)
        let receipt = try await library.removeEntry(entry, action: .removeFromLibrary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.fileURL.path))
        let hidden = await library.fetchEntries(forPaths: [entry.fileURL.path])
        XCTAssertTrue(hidden.isEmpty)
        try await library.undoRemoval(receipt)
        let records = await library.fetchEntries(forPaths: [entry.fileURL.path])
        let restored = try XCTUnwrap(records.first)
        XCTAssertTrue(restored.isFavorite)
        XCTAssertTrue(restored.canMoveToTrash)
        let document = try await library.loadEditableDocument(for: restored)
        XCTAssertEqual(document.annotations, [arrow])
    }

    func testUndoRestoresEditableFileAndDoesNotOverwriteNewFile() async throws {
        let entry = try await makeEntry("editable.png")
        let original = try Data(contentsOf: entry.fileURL)
        let receipt = try await library.removeEntry(entry, action: .moveToTrash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: entry.fileURL.path))
        let after = await library.fetchEntries(forPaths: [entry.fileURL.path])
        XCTAssertTrue(after.isEmpty)

        let replacement = try await makeEntry("editable.png", managed: false)
        XCTAssertFalse(replacement.canMoveToTrash)
        let freshDoc = try await library.loadEditableDocument(for: replacement)
        XCTAssertTrue(freshDoc.annotations.isEmpty)
        do {
            try await library.undoRemoval(receipt)
            XCTFail("A new file must not be overwritten")
        } catch LibraryRemovalError.conflict {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacement.fileURL.path))
        try FileManager.default.moveItem(at: replacement.fileURL, to: sandbox.rootDirectory.appendingPathComponent("other.png"))
        try await library.undoRemoval(receipt)
        XCTAssertEqual(try Data(contentsOf: entry.fileURL), original)
        let fresh = sandbox.makeLibraryService(imageEncoding: tools.imageEncoding)
        let records = await fresh.listEntries(in: sandbox.capturesDirectory, searchQuery: nil, limit: nil)
        let restored = try XCTUnwrap(records.first)
        XCTAssertTrue(restored.canMoveToTrash)
        XCTAssertEqual(restored.id, entry.id)
        let doc = try await fresh.loadEditableDocument(for: restored)
        XCTAssertEqual(doc.annotations, [arrow])
    }

    func testReplacedFileBetweenConfirmationAndMoveIsProtected() async throws {
        let shown = try await makeEntry("same.png")
        let vm = viewModel()
        vm.entries = [shown]
        vm.requestRemoval(.moveToTrash, entry: shown)
        XCTAssertNotNil(vm.pendingRemoval)
        _ = try await makeEntry("same.png", managed: false)
        await vm.confirmRemoval()
        XCTAssertEqual(vm.removalFeedback?.failures.count, 1)
        XCTAssertTrue(vm.pendingUndo.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shown.fileURL.path))
    }

    func testFilterClearsSelectionAndPartialBatchOnlyMovesVisibleConfirmedFiles() async throws {
        let old = try await makeEntry("older.png", date: Date(timeIntervalSince1970: 1))
        let good = try await makeEntry("good.png")
        let denied = try await makeEntry("denied.png")
        let vm = viewModel()
        vm.entries = [old, good, denied]
        vm.toggleSelection(old.id)
        vm.requestRemoval(.moveToTrash)
        vm.libraryGroup = .today
        XCTAssertTrue(vm.selectedEntryIDs.isEmpty)
        XCTAssertNil(vm.pendingRemoval)
        vm.selectedEntryIDs = [old.id, good.id, denied.id]
        vm.requestRemoval(.moveToTrash)
        XCTAssertEqual(vm.pendingRemoval?.entries.map(\.id), [good.id, denied.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: good.fileURL.path))
        await vm.confirmRemoval()
        XCTAssertEqual(vm.pendingUndo.map { $0.entry.id }, [good.id])
        XCTAssertEqual(vm.removalFeedback?.failures.count, 1)
        XCTAssertTrue(vm.removalFeedback?.failures.first?.contains("denied.png") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: denied.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: good.fileURL.path))
        await vm.undoRemoval()
        XCTAssertTrue(FileManager.default.fileExists(atPath: good.fileURL.path))
        XCTAssertTrue(vm.pendingUndo.isEmpty)
    }
}

extension LibraryRemovalTests {
    private func whiteImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 256, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 256, height: 240))
        return try XCTUnwrap(context.makeImage())
    }

    private func png(_ image: CGImage) throws -> Data {
        try tools.imageEncoding.encode(image, format: .png, quality: 1, scaleFactor: 1, downscaleTo1x: false).data
    }

    private func manifestURL() throws -> URL {
        let directories = try FileManager.default.contentsOfDirectory(at: sandbox.sidecarsDirectory, includingPropertiesForKeys: nil)
        return try XCTUnwrap(directories.first).appendingPathComponent("document.jiest.json")
    }

    private func writeLegacyManifest(annotations: [Annotation]) throws {
        let url = try manifestURL()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["schemaVersion"] = 1
        json.removeValue(forKey: "savedFileIdentity")
        json["annotations"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(annotations))
        try JSONSerialization.data(withJSONObject: json).write(to: url, options: .atomic)
    }

    private func render(_ document: ScreenshotDocument) throws -> CGImage {
        let renderer = CanvasModule.makeServices(preferencesStore: store, tools: tools).renderer
        return try renderer.renderDocument(document, includeBackdrop: true, downscaleTo1x: false)
    }

    private func pixels(_ image: CGImage) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(context.data), count: image.width * image.height * 4)
    }

    func testRedactedSidecarNeverReplaysTextImagesOrBakedTransforms() async throws {
        let secret = "13912345678"
        let base = try whiteImage()
        let text = Annotation(kind: .text(origin: CGPoint(x: 20, y: 35), boxSize: nil, content: secret))
        let overlay = Annotation(kind: .imageOverlay(
            rect: CGRect(x: 20, y: 90, width: 36, height: 36),
            pngData: try png(base), isSemiTransparent: false, cornerRadius: 0
        ), zIndex: 1)
        let conceal = Annotation(kind: .conceal(
            rect: CGRect(x: 0, y: 0, width: 220, height: 140), mode: .mosaic, shape: .rectangle, textBoxes: nil
        ), zIndex: 2)
        let document = ScreenshotDocument(
            baseImage: base, scaleFactor: 1, cropRect: CGRect(x: 2, y: 4, width: 224, height: 220),
            rotation: .deg90, extendedCanvas: ExtendedCanvasInsets(top: 7, left: 5),
            annotations: [text, overlay, conceal], backdrop: BackdropConfig(isEnabled: true),
            metadata: CaptureMetadata(sourceWindowTitle: secret), nextCounterValue: 5
        )
        let rendered = try render(document)
        let url = sandbox.capturesDirectory.appendingPathComponent("redacted.png")
        try png(rendered).write(to: url, options: .atomic)
        let entry = try await library.record(capture: CaptureResult(image: rendered, scaleFactor: 1), savedURL: url)
        try await library.saveEditableSidecar(for: document, imageURL: url, renderedImage: rendered)
        let manifest = try String(contentsOf: manifestURL(), encoding: .utf8)
        XCTAssertFalse(manifest.contains(secret))
        XCTAssertFalse(manifest.contains("pngData"))
        let fresh = sandbox.makeLibraryService(imageEncoding: tools.imageEncoding)
        let restored = try await fresh.loadEditableDocument(for: entry)
        XCTAssertTrue(restored.annotations.isEmpty)
        XCTAssertNil(restored.cropRect)
        XCTAssertEqual(restored.rotation, .deg0)
        XCTAssertEqual(restored.extendedCanvas, .zero)
        XCTAssertEqual(restored.backdrop, BackdropConfig())
        XCTAssertEqual(restored.nextCounterValue, 1)
        let output = try render(restored)
        XCTAssertEqual(output.width, rendered.width)
        XCTAssertEqual(output.height, rendered.height)
        XCTAssertEqual(try pixels(output), try pixels(rendered))

        try writeLegacyManifest(annotations: [text, overlay])
        let legacy = try await fresh.loadEditableDocument(for: entry)
        XCTAssertTrue(legacy.annotations.isEmpty)
        XCTAssertEqual(try pixels(render(legacy)), try pixels(rendered))
    }

    func testLegacySidecarRestoresOnlyLayersMatchingExport() async throws {
        let doc = ScreenshotDocument(baseImage: try whiteImage(), scaleFactor: 1, annotations: [arrow])
        let rendered = try render(doc)
        let url = sandbox.capturesDirectory.appendingPathComponent("legacy.png")
        try png(rendered).write(to: url, options: .atomic)
        let entry = try await library.record(capture: CaptureResult(image: rendered, scaleFactor: 1), savedURL: url)
        try await library.saveEditableSidecar(for: doc, imageURL: url, renderedImage: rendered)
        try writeLegacyManifest(annotations: [arrow])
        let fresh = sandbox.makeLibraryService(imageEncoding: tools.imageEncoding)
        let verified = try await fresh.loadEditableDocument(for: entry)
        XCTAssertEqual(verified.annotations, [arrow])
        try writeLegacyManifest(annotations: [Annotation(kind: .text(origin: .zero, boxSize: nil, content: "secret"))])
        let mismatched = try await fresh.loadEditableDocument(for: entry)
        XCTAssertTrue(mismatched.annotations.isEmpty)
        XCTAssertEqual(try pixels(render(mismatched)), try pixels(rendered))
    }

    func testOverwriteDropsOldOCRVectorsSidecarAndThumbnail() async throws {
        let entry = try await makeEntry("overwrite.png")
        let url = entry.fileURL
        let token = "ApricotSecret"
        await library.indexOCR(for: url, text: token, sourceApp: "OldApp", bundleID: nil)
        let sql = LibrarySQLiteStore(databaseURL: sandbox.databaseURL)
        await sql.upsertVector(filePath: url.path, kind: "text", modelName: "test", vectorData: Data([1, 2]))
        let oldRecord = await sql.fetchRecord(forPath: url.path)
        XCTAssertEqual(oldRecord?.ocrText, token)
        let previousHits = await sql.searchRanked(query: token)
        XCTAssertFalse(previousHits.isEmpty)
        let vm = viewModel()
        vm.entries = [entry]
        for _ in 0..<100 {
            if vm.cachedThumbnailImage(for: entry) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let thumbnail = try XCTUnwrap(vm.cachedThumbnailImage(for: entry))
        let image = try whiteImage()
        try png(image).write(to: url, options: .atomic)
        XCTAssertNil(vm.cachedThumbnailImage(for: entry))
        XCTAssertNil(vm.makeFilePromisePayload(for: entry))
        do {
            _ = try await library.loadCapture(for: entry)
            XCTFail("A replaced file must not be exported through its previous entry")
        } catch LibraryRemovalError.changed {}
        let freshEntry = try await library.record(capture: CaptureResult(image: image), savedURL: url)
        XCTAssertNotEqual(entry.id, freshEntry.id)
        XCTAssertNil(freshEntry.ocrPreviewText)
        XCTAssertFalse(freshEntry.hasEditableSidecar)
        vm.entries = [freshEntry]
        for _ in 0..<100 {
            if vm.cachedThumbnailImage(for: freshEntry) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let replacement = try XCTUnwrap(vm.cachedThumbnailImage(for: freshEntry))
        XCTAssertFalse(thumbnail === replacement)
        let record = await sql.fetchRecord(forPath: url.path)
        XCTAssertNil(record?.ocrText)
        XCTAssertNil(record?.ocrDisplayText)
        XCTAssertNil(record?.sourceAppName)
        XCTAssertEqual(record?.id, freshEntry.id)
        XCTAssertGreaterThan(try XCTUnwrap(record?.ocrGeneration), try XCTUnwrap(oldRecord?.ocrGeneration))
        let hits = await sql.searchRanked(query: token)
        XCTAssertTrue(hits.isEmpty)
        let vector = await sql.fetchVector(filePath: url.path, kind: "text")
        XCTAssertNil(vector)
        let fresh = sandbox.makeLibraryService(imageEncoding: tools.imageEncoding)
        let entries = await fresh.fetchEntries(forPaths: [url.path])
        XCTAssertNil(try XCTUnwrap(entries.first).ocrPreviewText)
        XCTAssertFalse(try XCTUnwrap(entries.first).hasEditableSidecar)
        let doc = try await fresh.loadEditableDocument(for: freshEntry)
        XCTAssertTrue(doc.annotations.isEmpty)
    }

    func testNewlyIndexedExternalFileKeepsOCRBoundToItsIdentity() async throws {
        let old = try await makeEntry("photo.png", managed: false)
        let token = "ApricotSecret"
        await library.indexOCR(for: old.fileURL, text: token, sourceApp: nil, bundleID: nil)
        let indexed = await library.listEntries(in: sandbox.capturesDirectory, searchQuery: token, limit: nil)
        XCTAssertEqual(indexed.first?.ocrPreviewText, token)
        _ = try await makeEntry("photo.png", managed: false)
        let fresh = sandbox.makeLibraryService(imageEncoding: tools.imageEncoding)
        let results = await fresh.listEntries(in: sandbox.capturesDirectory, searchQuery: token, limit: nil)
        XCTAssertTrue(results.isEmpty)
    }

    func testExternalOverwriteCannotMatchPriorOCRSearch() async throws {
        let old = try await makeEntry("external.png")
        let token = "ApricotSecret"
        await library.indexOCR(for: old.fileURL, text: token, sourceApp: "OldApp", bundleID: nil)
        try png(whiteImage()).write(to: old.fileURL, options: .atomic)
        let results = await library.listEntries(in: sandbox.capturesDirectory, searchQuery: token, limit: nil)
        XCTAssertTrue(results.isEmpty)
        let fresh = sandbox.makeLibraryService(imageEncoding: tools.imageEncoding)
        let entries = await fresh.listEntries(in: sandbox.capturesDirectory, searchQuery: nil, limit: nil)
        let current = try XCTUnwrap(entries.first)
        XCTAssertNotEqual(current.id, old.id)
        XCTAssertNil(current.ocrPreviewText)
        XCTAssertFalse(current.hasEditableSidecar)
        XCTAssertFalse(current.canMoveToTrash)
        let sql = LibrarySQLiteStore(databaseURL: sandbox.databaseURL)
        let matches = await sql.searchRanked(query: token)
        XCTAssertTrue(matches.isEmpty)
    }
}
