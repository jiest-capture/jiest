import AppKit
import XCTest
@testable import Jiest

@MainActor
final class EditorClipboardSpy: ExportAndClipboardServicing {
    private(set) var copyAttempts = 0
    private(set) var copiedImages: [CGImage] = []
    private(set) var copiedText: [String] = []
    private var lastImage: (image: CGImage, scaleFactor: CGFloat)?
    var failNextCopy = false
    var saveResult: Result<URL, Error>?
    private(set) var saveAttempts = 0
    private(set) var saveAsWidths: [Int] = []
    private(set) var pendingSave: (@MainActor (Result<URL, Error>) -> Void)?

    func copyImageToClipboard(_ image: CGImage, scaleFactor: CGFloat, preferences: AppPreferences) throws {
        copyAttempts += 1
        if failNextCopy {
            failNextCopy = false
            throw JiestError.fileWriteFailed("Simulated clipboard write failure")
        }
        copiedImages.append(image)
        lastImage = (image, scaleFactor)
    }

    func copyTextToClipboard(_ text: String) {
        copiedText.append(text)
        lastImage = nil
    }

    func readImageFromClipboard() -> (image: CGImage, scaleFactor: CGFloat)? { lastImage }
    func copyBase64ToClipboard(_ image: CGImage, scaleFactor: CGFloat, preferences: AppPreferences) throws {
        XCTFail("Unexpected Base64 copy")
    }
    func saveImage(_ image: CGImage, metadata: CaptureMetadata, preferences: AppPreferences, customURL: URL?) throws -> URL {
        saveAttempts += 1
        guard let saveResult else {
            XCTFail("Unexpected save")
            throw JiestError.captureCancelled
        }
        return try saveResult.get()
    }
    func presentSaveAsPanel(for image: CGImage, metadata: CaptureMetadata, preferences: AppPreferences,
                            completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        XCTAssertNil(pendingSave)
        saveAsWidths.append(image.width)
        pendingSave = completion
    }
    func resolveSave(_ result: Result<URL, Error>) throws {
        let finish = try XCTUnwrap(pendingSave)
        pendingSave = nil
        finish(result)
    }
    func makeFilePromiseProvider(for image: CGImage, metadata: CaptureMetadata, preferences: AppPreferences) -> NSFilePromiseProvider {
        XCTFail("Unexpected drag")
        return NSFilePromiseProvider()
    }
    func printImage(_ image: CGImage, scaleFactor: CGFloat) { XCTFail("Unexpected print") }
    func revealInFinder(_ url: URL) { XCTFail("Unexpected Finder action") }
    func presentShareSheet(for image: CGImage, fileURL: URL?, relativeTo view: NSView?) { XCTFail("Unexpected share") }
}

@MainActor
final class EditorCloseFlowTests: XCTestCase {
    private let suite = "com.jiest.tests.editor.close.\(UUID().uuidString)"
    private var prefs: PreferencesStore!
    private var clipboard: EditorClipboardSpy!
    private var manager: EditorWindowManager!
    private var coordinator: AppCoordinator!
    private var library: CaptureLibrarySpy!

    override func setUp() async throws {
        prefs = PreferencesStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        clipboard = EditorClipboardSpy()
        library = CaptureLibrarySpy()
        let tools = ToolsModule.makeServices(preferencesStore: prefs)
        let base = SystemModule.makeServices(preferencesStore: prefs, tools: tools)
        let system = SystemModuleServices(
            hotkeys: base.hotkeys, exportClipboard: clipboard, s3Upload: base.s3Upload,
            sessionHistory: base.sessionHistory, library: library,
            urlRouter: base.urlRouter, launchAtLogin: base.launchAtLogin
        )
        let canvas = CanvasModule.makeServices(preferencesStore: prefs, tools: tools)
        let ui = UIModule.makeServices(preferencesStore: prefs, canvas: canvas, tools: tools, system: system)
        coordinator = AppCoordinator(
            preferencesStore: prefs, captureServices: CaptureModule.makeServices(preferencesStore: prefs),
            canvasServices: canvas, toolsServices: tools, uiServices: ui, systemServices: system
        )
        manager = try XCTUnwrap(ui.editorWindows as? EditorWindowManager)
        coordinator.start(isUnitTestHost: true)
    }

    override func tearDown() async throws {
        manager.editorControllers.forEach { $0.close() }
        prefs.backingUserDefaults.removePersistentDomain(forName: suite)
        manager = nil
        coordinator = nil
        library = nil
        clipboard = nil
        prefs = nil
    }

    private func open(_ width: Int, blocked: Bool = false, separate: Bool = false) throws -> EditorWindowController {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: 120, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        var document = ScreenshotDocument(baseImage: try XCTUnwrap(context.makeImage()), scaleFactor: 1)
        document.outputBlocked = blocked
        if separate {
            manager.openEditorInNewWindow(for: document)
        } else {
            manager.openEditor(for: document)
        }
        return try XCTUnwrap(manager.activeEditorController)
    }

    func testSingleTabCommitsTextAndRetriesBeforeClosing() throws {
        let controller = try open(420)
        let canvas = try XCTUnwrap(controller.canvasView as? CanvasContainerScrollView).canvasView
        canvas.beginInlineTextEditing(annotationID: nil, docOrigin: CGPoint(x: 40, y: 20),
                                      boxSize: CGSize(width: 160, height: 36), initialText: "final")
        clipboard.failNextCopy = true
        controller.menuCloseWindow(nil)
        XCTAssertEqual(clipboard.copyAttempts, 1)
        XCTAssertEqual(controller.session.document.annotations.count, 1)
        XCTAssertFalse(controller.isWindowClosed)
        XCTAssertTrue(controller.viewModel.finishAndCopyToClipboard())
        XCTAssertTrue(controller.isWindowClosed)
        XCTAssertTrue(manager.editorControllers.isEmpty)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertEqual(clipboard.copyAttempts, 2)
        XCTAssertEqual(clipboard.copiedImages.count, 1)
    }

    func testEscapeUnwindsThenClosesOnceEvenWithLegacyCopyEnabled() throws {
        prefs.update { $0.escHideCopyImage = true }
        let controller = try open(230)
        controller.viewModel.selectTool(.arrow)
        controller.performEscape()
        XCTAssertEqual(clipboard.copyAttempts, 0)
        XCTAssertFalse(controller.isWindowClosed)
        controller.performEscape()
        XCTAssertTrue(controller.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 1)
    }

    func testEscapeSaveAsCancelAndFailureKeepBothTabsAndClipboard() throws {
        prefs.update { $0.escHideSaveImage = true }
        let other = try open(240)
        let source = try open(250)
        clipboard.copyTextToClipboard("OCR")
        clipboard.saveResult = .failure(JiestError.fileWriteFailed("Folder unavailable"))

        source.performEscape()
        source.performEscape()
        source.menuCloseWindow(nil)
        XCTAssertFalse(other.closeEditorWindow(alsoClosing: [source]))
        XCTAssertEqual(clipboard.saveAttempts, 1)
        XCTAssertEqual(clipboard.saveAsWidths, [250])
        XCTAssertEqual(manager.editorControllers.count, 2)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        try clipboard.resolveSave(.failure(JiestError.captureCancelled))
        XCTAssertFalse(source.isWindowClosed)
        XCTAssertNil(source.session.document.lastSavedURL)
        source.performEscape()
        try clipboard.resolveSave(.failure(CocoaError(.fileWriteNoPermission)))
        XCTAssertEqual(manager.editorControllers.count, 2)
        XCTAssertNil(source.session.document.lastSavedURL)
        XCTAssertNil(other.session.document.lastSavedURL)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        XCTAssertEqual(clipboard.copiedText, ["OCR"])
    }

    func testEscapeSaveAsAfterTabSwitchPersistsAndClosesOnlyOriginal() async throws {
        prefs.update {
            $0.escHideSaveImage = true
            $0.saveEditableSidecar = true
        }
        let other = try open(240)
        other.session.addAnnotation(Annotation(kind: .arrow(start: .zero, end: CGPoint(x: 50, y: 50), controlPoint: nil)))
        let source = try open(250)
        let original = source.session.document
        let url = URL(fileURLWithPath: "/tmp/jiest-editor-original.png")
        clipboard.saveResult = .failure(JiestError.fileWriteFailed("Folder unavailable"))
        source.performEscape()
        XCTAssertFalse(source.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        other.window?.tabGroup?.selectedWindow = other.window
        other.onWindowDidBecomeKey?()
        XCTAssertTrue(manager.activeEditorController === other)
        try clipboard.resolveSave(.success(url))
        XCTAssertTrue(source.isWindowClosed)
        XCTAssertEqual(source.session.document.lastSavedURL, url)
        XCTAssertFalse(other.isWindowClosed)
        XCTAssertNil(other.session.document.lastSavedURL)
        XCTAssertTrue(other.session.document.isDirty)
        XCTAssertEqual(clipboard.copiedImages.map(\.width), [250])
        XCTAssertEqual(clipboard.copyAttempts, 1)
        for _ in 0..<100 where await library.sidecar == nil { try await Task.sleep(for: .milliseconds(10)) }
        let sidecar = await library.sidecar
        let sidecarURL = await library.sidecarURL
        let captureID = await library.captureID
        XCTAssertEqual(captureID, original.id)
        XCTAssertEqual(sidecarURL, url)
        XCTAssertTrue(try XCTUnwrap(sidecar).hasSameContent(as: original))
    }

    func testEscapeSaveAsPreservesNewEditsWhilePanelIsOpen() throws {
        prefs.update { $0.escHideSaveImage = true }
        let source = try open(250)
        clipboard.saveResult = .failure(JiestError.fileWriteFailed("Folder unavailable"))
        source.performEscape()
        source.session.addAnnotation(Annotation(kind: .arrow(start: .zero, end: CGPoint(x: 50, y: 50), controlPoint: nil)))
        try clipboard.resolveSave(.success(URL(fileURLWithPath: "/tmp/jiest-editor-earlier.png")))
        XCTAssertTrue(source.session.document.isDirty)
        XCTAssertNil(source.session.document.lastSavedURL)
        XCTAssertFalse(source.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)
    }

    func testExplicitSaveAsAfterTabSwitchOnlyMarksOriginalWithoutClosing() throws {
        let source = try open(250)
        source.menuSaveImageAs(nil)
        let other = try open(240)
        let url = URL(fileURLWithPath: "/tmp/jiest-editor-explicit.png")
        try clipboard.resolveSave(.success(url))
        XCTAssertEqual(source.session.document.lastSavedURL, url)
        XCTAssertNil(other.session.document.lastSavedURL)
        XCTAssertEqual(manager.editorControllers.count, 2)
        XCTAssertEqual(clipboard.copyAttempts, 0)
    }

    func testNewCaptureDoesNotReplaceEditorAwaitingEscapeSave() throws {
        prefs.update {
            $0.escHideSaveImage = true
            $0.editorWindowMode = .singleReuse
        }
        let source = try open(250)
        clipboard.saveResult = .failure(JiestError.fileWriteFailed("Folder unavailable"))
        source.performEscape()
        _ = try open(240)
        try clipboard.resolveSave(.failure(JiestError.captureCancelled))
        XCTAssertFalse(source.isWindowClosed)
        XCTAssertEqual(manager.editorControllers.count, 2)
        XCTAssertEqual(clipboard.copyAttempts, 0)
    }

    func testEscapeDirectSaveFailureAndCopyRetryDoNotDuplicateSave() throws {
        prefs.update { $0.escHideSaveImage = true }
        let source = try open(250)
        clipboard.saveResult = .failure(CocoaError(.fileWriteUnknown))
        source.performEscape()
        XCTAssertFalse(source.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        let url = URL(fileURLWithPath: "/tmp/jiest-editor-direct.png")
        clipboard.saveResult = .success(url)
        clipboard.failNextCopy = true
        source.performEscape()
        XCTAssertFalse(source.isWindowClosed)
        XCTAssertEqual(source.session.document.lastSavedURL, url)
        XCTAssertTrue(source.viewModel.finishAndCopyToClipboard())
        XCTAssertTrue(source.isWindowClosed)
        XCTAssertEqual(clipboard.saveAttempts, 2)
        XCTAssertEqual(clipboard.copiedImages.map(\.width), [250])
    }

    func testGroupCancelThenCloseAllCopiesOnlySelectedAndPreservesSeparateWindow() throws {
        let unrelated = try open(200, separate: true)
        let first = try open(210, separate: true)
        let second = try open(220)
        let third = try open(230)
        first.session.markSaved(at: URL(fileURLWithPath: "/tmp/jiest-saved-example.png"))
        let window = try XCTUnwrap(second.window)
        let button = try XCTUnwrap(window.standardWindowButton(.closeButton))
        XCTAssertEqual(button.action, #selector(EditorWindowController.closeFromTitlebar(_:)))
        XCTAssertEqual(second.tabControllers.count, 3)
        window.tabGroup?.selectedWindow = window
        second.presentTabClosePrompt = { _, summary, respond in
            XCTAssertEqual(summary.count, 3)
            XCTAssertEqual(summary.unsaved, 2)
            XCTAssertEqual(summary.currentIndex, 1)
            XCTAssertNotNil(summary.thumbnail)
            respond(.cancel)
        }
        button.performClick(nil)
        XCTAssertEqual(manager.editorControllers.count, 4)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        second.presentTabClosePrompt = { _, _, respond in respond(.all) }
        clipboard.failNextCopy = true
        button.performClick(nil)
        XCTAssertEqual(manager.editorControllers.count, 4)
        XCTAssertTrue(clipboard.copiedImages.isEmpty)
        button.performClick(nil)
        XCTAssertTrue(first.isWindowClosed && second.isWindowClosed && third.isWindowClosed)
        XCTAssertFalse(unrelated.isWindowClosed)
        XCTAssertEqual(manager.editorControllers.count, 1)
        XCTAssertEqual(clipboard.copiedImages.map(\.width), [220])
    }

    func testClosingBlockedDocumentClosesWithoutCopyingOrBlocking() throws {
        let first = try open(260)
        let session = first.session
        session.setOutputBlocked(true)
        let match = SensitiveRegion(kind: .email, imageBoundingBox: CGRect(x: 6, y: 8, width: 20, height: 10))
        session.addAnnotation(match.concealAnnotation(config: prefs.preferences.autoRedactionConfig, zIndex: 0))
        session.setOutputBlocked(false)
        session.undo()
        XCTAssertTrue(first.session.document.outputBlocked)
        XCTAssertFalse(first.viewModel.finishAndCopyToClipboard())
        XCTAssertFalse(first.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)

        first.menuCloseWindow(nil)
        XCTAssertTrue(first.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)
    }

    func testFinishAndCopyAfterUndoAutoRedactionOpensPopoverAndCopiesAfterConfirm() throws {
        let first = try open(260)
        let session = first.session
        session.setOutputBlocked(true)
        let match = SensitiveRegion(kind: .email, imageBoundingBox: CGRect(x: 6, y: 8, width: 20, height: 10))
        session.addAnnotation(match.concealAnnotation(config: prefs.preferences.autoRedactionConfig, zIndex: 0))
        session.setOutputBlocked(false)
        session.undo()

        XCTAssertTrue(session.document.outputBlocked)
        XCTAssertFalse(first.viewModel.finishAndCopyToClipboard())
        XCTAssertTrue(first.viewModel.isUnredactedCopyPopoverPresented)
        XCTAssertFalse(first.viewModel.hasAcknowledgedUnredactedRisk)
        XCTAssertFalse(first.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)

        XCTAssertFalse(first.viewModel.confirmUnredactedFinishAndCopy())
        XCTAssertTrue(first.viewModel.isUnredactedCopyPopoverPresented)
        XCTAssertTrue(session.document.outputBlocked)
        XCTAssertFalse(first.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)

        first.viewModel.hasAcknowledgedUnredactedRisk = true
        XCTAssertTrue(first.viewModel.confirmUnredactedFinishAndCopy())
        XCTAssertFalse(session.document.outputBlocked)
        XCTAssertFalse(first.viewModel.isUnredactedCopyPopoverPresented)
        XCTAssertFalse(first.viewModel.hasAcknowledgedUnredactedRisk)
        XCTAssertEqual(clipboard.copiedImages.map(\.width), [260])
        XCTAssertTrue(first.isWindowClosed)
    }

    func testEscapeDismissesUnredactedCopyPopoverWithoutClosingWindow() throws {
        let first = try open(260)
        let session = first.session
        session.setOutputBlocked(true)
        let match = SensitiveRegion(kind: .email, imageBoundingBox: CGRect(x: 6, y: 8, width: 20, height: 10))
        session.addAnnotation(match.concealAnnotation(config: prefs.preferences.autoRedactionConfig, zIndex: 0))
        session.setOutputBlocked(false)
        session.undo()

        XCTAssertFalse(first.viewModel.finishAndCopyToClipboard())
        XCTAssertTrue(first.viewModel.isUnredactedCopyPopoverPresented)
        first.viewModel.hasAcknowledgedUnredactedRisk = true

        first.performEscape()

        XCTAssertFalse(first.viewModel.isUnredactedCopyPopoverPresented)
        XCTAssertFalse(first.viewModel.hasAcknowledgedUnredactedRisk)
        XCTAssertFalse(first.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        XCTAssertTrue(session.document.outputBlocked)
    }

    func testCancelUnredactedCopyPopoverKeepsDocumentBlockedAndWindowOpen() throws {
        let first = try open(260)
        let session = first.session
        session.setOutputBlocked(true)
        let match = SensitiveRegion(kind: .email, imageBoundingBox: CGRect(x: 6, y: 8, width: 20, height: 10))
        session.addAnnotation(match.concealAnnotation(config: prefs.preferences.autoRedactionConfig, zIndex: 0))
        session.setOutputBlocked(false)
        session.undo()

        XCTAssertFalse(first.viewModel.finishAndCopyToClipboard())
        XCTAssertTrue(first.viewModel.isUnredactedCopyPopoverPresented)
        first.viewModel.hasAcknowledgedUnredactedRisk = true

        first.viewModel.cancelUnredactedCopyPopover()

        XCTAssertFalse(first.viewModel.isUnredactedCopyPopoverPresented)
        XCTAssertFalse(first.viewModel.hasAcknowledgedUnredactedRisk)
        XCTAssertTrue(session.document.outputBlocked)
        XCTAssertFalse(first.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)
    }

    func testRedoAutoRedactionDismissesUnredactedCopyPopover() throws {
        let first = try open(260)
        let session = first.session
        session.setOutputBlocked(true)
        let match = SensitiveRegion(kind: .email, imageBoundingBox: CGRect(x: 6, y: 8, width: 20, height: 10))
        session.addAnnotation(match.concealAnnotation(config: prefs.preferences.autoRedactionConfig, zIndex: 0))
        session.setOutputBlocked(false)
        session.undo()

        XCTAssertFalse(first.viewModel.finishAndCopyToClipboard())
        XCTAssertTrue(first.viewModel.isUnredactedCopyPopoverPresented)
        first.viewModel.hasAcknowledgedUnredactedRisk = true

        first.viewModel.redo()

        XCTAssertFalse(first.viewModel.isUnredactedCopyPopoverPresented)
        XCTAssertFalse(first.viewModel.hasAcknowledgedUnredactedRisk)
        XCTAssertFalse(session.document.outputBlocked)
        XCTAssertFalse(first.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)
    }

    func testEscapeClosesBlockedDocumentWithoutSavingOrCopying() throws {
        prefs.update { $0.escHideSaveImage = true }
        let blocked = try open(260, blocked: true)
        blocked.performEscape()
        XCTAssertTrue(blocked.isWindowClosed)
        XCTAssertEqual(clipboard.saveAttempts, 0)
        XCTAssertEqual(clipboard.copyAttempts, 0)
    }

    func testGroupCloseAllAllowsClosingWhenSiblingIsBlocked() throws {
        let blocked = try open(260, blocked: true)
        let current = try open(270)
        current.presentTabClosePrompt = { _, _, respond in respond(.all) }
        current.requestTitlebarClose()
        XCTAssertTrue(blocked.isWindowClosed)
        XCTAssertTrue(current.isWindowClosed)
        XCTAssertTrue(manager.editorControllers.isEmpty)
        XCTAssertEqual(clipboard.copiedImages.map(\.width), [270])
    }

    func testCurrentTabAndMenuOnlyCloseOneAtATime() throws {
        let first = try open(280)
        let second = try open(290)
        let third = try open(300)
        third.presentTabClosePrompt = { _, _, respond in respond(.current) }
        third.requestTitlebarClose()
        XCTAssertEqual(manager.editorControllers.count, 2)
        XCTAssertTrue(third.isWindowClosed)
        second.presentTabClosePrompt = { _, _, _ in XCTFail("Unexpected tab group prompt") }
        second.menuCloseWindow(nil)
        XCTAssertTrue(second.isWindowClosed)
        XCTAssertFalse(first.isWindowClosed)
        XCTAssertEqual(clipboard.copiedImages.map(\.width), [300, 290])
    }

    func testNativeCloseOnlyTargetsOneTabAndSingleRedButtonDoesNotPrompt() throws {
        let first = try open(330)
        let second = try open(340)
        second.presentTabClosePrompt = { _, _, _ in XCTFail("Unexpected tab group prompt") }
        second.window?.performClose(nil)
        XCTAssertTrue(second.isWindowClosed)
        XCTAssertFalse(first.isWindowClosed)
        let button = try XCTUnwrap(first.window?.standardWindowButton(.closeButton))
        first.presentTabClosePrompt = { _, _, _ in XCTFail("Unexpected tab group prompt") }
        button.performClick(nil)
        XCTAssertTrue(first.isWindowClosed)
        XCTAssertEqual(clipboard.copiedImages.map(\.width), [340, 330])
    }

    func testAddingTabWhileSheetIsOpenDoesNotCloseAnyTab() throws {
        _ = try open(350)
        let current = try open(360)
        var respond: (@MainActor (EditorTabClosePrompt.Choice) -> Void)?
        current.presentTabClosePrompt = { _, _, handler in respond = handler }
        current.requestTitlebarClose()
        _ = try open(370)
        try XCTUnwrap(respond)(.all)
        XCTAssertEqual(manager.editorControllers.count, 3)
        XCTAssertEqual(clipboard.copyAttempts, 0)
    }

    func testTabbedEditorCannotActivateOrInterceptClicksInTestHost() throws {
        let first = try open(415)
        let second = try open(416)
        XCTAssertEqual(NSApp.activationPolicy(), .prohibited)
        XCTAssertFalse(NSApp.isActive)
        XCTAssertEqual(second.tabControllers.count, 2)
        for controller in [first, second] {
            let window = try XCTUnwrap(controller.window)
            XCTAssertEqual(window.alphaValue, 0)
            XCTAssertTrue(window.ignoresMouseEvents)
            XCTAssertFalse(window.isKeyWindow)
        }
    }

    func testRedButtonSheetClosesCurrentAfterAppKitDetachesIt() async throws {
        let first = try open(415)
        let second = try open(416)
        let window = try XCTUnwrap(second.window)
        let button = try XCTUnwrap(window.standardWindowButton(.closeButton))
        button.performClick(nil)
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual(sheet.alphaValue, 0)
        XCTAssertTrue(sheet.ignoresMouseEvents)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        for _ in 0..<100 where !second.isWindowClosed {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(first.isWindowClosed)
        XCTAssertTrue(second.isWindowClosed)
        XCTAssertEqual(clipboard.copiedImages.map(\.width), [416])
    }

    func testNativeTabCloseVetoAndBackgroundReplacementDoNotOverwriteClipboard() throws {
        prefs.update { $0.editorWindowMode = .singleReuse }
        let old = try open(320)
        let current = try open(330)
        XCTAssertTrue(old.isWindowClosed)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        clipboard.failNextCopy = true
        let window = try XCTUnwrap(current.window)
        XCTAssertFalse(current.windowShouldClose(window))
        XCTAssertFalse(current.isWindowClosed)
        XCTAssertTrue(current.windowShouldClose(window))
        window.close()
        XCTAssertTrue(current.isWindowClosed)
        XCTAssertEqual(clipboard.copiedImages.map(\.width), [330])
    }

    func testNewCapturePreservesReviewEvenWhenReusingWindows() throws {
        prefs.update { $0.editorWindowMode = .singleReuse }
        let blocked = try open(390, blocked: true)
        _ = try open(400)
        XCTAssertFalse(blocked.isWindowClosed)
        XCTAssertEqual(manager.editorControllers.count, 2)
        XCTAssertEqual(clipboard.copyAttempts, 0)
    }

    func testCopyTextAndHideDoNotFinalizeUntilExplicitClose() throws {
        let editor = try open(410)
        clipboard.copyTextToClipboard("OCR")
        manager.setEditorHidden(true)
        manager.setEditorHidden(false)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        XCTAssertEqual(clipboard.copiedText, ["OCR"])
        XCTAssertFalse(editor.isWindowClosed)
        editor.menuCloseWindow(nil)
        XCTAssertEqual(clipboard.readImageFromClipboard()?.image.width, 410)
        XCTAssertEqual(clipboard.copyAttempts, 1)
    }
}
