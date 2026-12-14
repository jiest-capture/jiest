import AppKit
import Combine
import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class AppDelegateAndCoordinatorFixesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!
    private var previousLanguage: AppLanguage = .system

    override func setUp() async throws {
        try await super.setUp()
        previousLanguage = LocalizationManager.shared.preferredLanguage
        LocalizationManager.shared.apply(language: .english)
        suiteName = "com.jiest.tests.fixes.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        LocalizationManager.shared.apply(language: previousLanguage)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
        defaults = nil
        suiteName = nil
        tempDir = nil
        try await super.tearDown()
    }

    private func makeTestImage(width: Int = 40, height: Int = 40) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(BSColor.annotationGreen.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    func testColdLaunchBuffersAndFlushesFileAndDeeplinkURLs() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update { $0.enableDeeplinks = true }

        let tools = ToolsModule.makeServices(preferencesStore: store)
        let image = makeTestImage(width: 64, height: 48)
        let encoded = try tools.imageEncoding.encode(image, format: .png, quality: 1.0, scaleFactor: 2.0, downscaleTo1x: false)
        let sampleURL = tempDir.appendingPathComponent("cold-launch.png")
        try encoded.data.write(to: sampleURL)

        let spyEditor = SpyEditorWindowManager()
        let coordinator = makeTestCoordinator(store: store, tools: tools, editor: spyEditor)

        let delegate = AppDelegate()
        XCTAssertNil(delegate.coordinator)

        // Simulate macOS delivering open-file and deeplink URLs BEFORE applicationDidFinishLaunching
        let deeplinkURL = try XCTUnwrap(URL(string: "jiest://settings/scrolling/manual/enable"))
        delegate.handleOpenURLs([sampleURL, deeplinkURL])

        XCTAssertTrue(spyEditor.openedDocuments.isEmpty)
        XCTAssertFalse(store.preferences.manualScrollingMode)

        delegate.bootstrap(with: coordinator, isUnitTestHost: true)

        // File URL flushed synchronously into openEditor
        XCTAssertEqual(spyEditor.openedDocuments.count, 1)
        XCTAssertEqual(spyEditor.openedDocuments.first?.metadata.fileURL, sampleURL)

        // Deeplink flushed asynchronously via Task
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(store.preferences.manualScrollingMode)
    }

    func testAppendCaptureHidesAndRestoresEditorAndPermissionErrorsShowSheet() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let tools = ToolsModule.makeServices(preferencesStore: store)
        let spyEditor = SpyEditorWindowManager()
        let spyCapture = SpyCaptureService()
        let spyUtilities = SpyScreenUtilityService()

        let doc = ScreenshotDocument(baseImage: makeTestImage(), scaleFactor: 2.0)
        let canvas = CanvasModule.makeServices(preferencesStore: store, tools: tools)
        spyEditor.activeSession = canvas.sessionProvider.makeSession(
            for: doc,
            defaultStyle: AnnotationStyle(),
            measurementUnit: .pixels,
            snapToObjects: true,
            tools: tools
        )

        let coordinator = makeTestCoordinator(
            store: store,
            tools: tools,
            capture: spyCapture,
            utilities: spyUtilities,
            editor: spyEditor
        )
        coordinator.start(isUnitTestHost: true)

        // 1. Append capture hides editor before capture and restores after capture
        spyCapture.nextError = JiestError.screenRecordingPermissionDenied
        coordinator.appendCaptureToActiveEditor()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(spyEditor.hiddenTransitions, [true, false])
        XCTAssertEqual(spyEditor.permissionSheetCalls.count, 1)
        XCTAssertEqual(spyEditor.permissionSheetCalls.last?.screenRecording, true)

        // 2. Quick OCR catches screenRecordingPermissionDenied
        coordinator.performQuickOCR()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(spyEditor.permissionSheetCalls.count, 2)

        // 3. Color picker catches screenRecordingPermissionDenied
        spyUtilities.nextError = JiestError.screenRecordingPermissionDenied
        coordinator.startColorPicker()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(spyEditor.permissionSheetCalls.count, 3)

        // 4. Pixel ruler catches screenRecordingPermissionDenied
        coordinator.startPixelRuler()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(spyEditor.permissionSheetCalls.count, 4)
    }

    func testPerformOCRPrioritizesQRURLOverAdjacentCaptionText() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update { $0.appLanguage = .english }
        let spyEditor = SpyEditorWindowManager()
        let stubOCR = StubOCRWithQRAndCaption()
        let baseTools = ToolsModule.makeServices(preferencesStore: store)
        let customTools = ToolsModuleServices(
            ocr: stubOCR,
            imageProcessing: baseTools.imageProcessing,
            imageEncoding: baseTools.imageEncoding
        )

        let coordinator = makeTestCoordinator(store: store, tools: customTools, editor: spyEditor)
        coordinator.start(isUnitTestHost: true)

        coordinator.performOCR(on: makeTestImage(), region: nil)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(spyEditor.hudNotifications.last?.title, L10n.tr("hud.qr_copied_open_url", language: .english))
        XCTAssertEqual(spyEditor.hudNotifications.last?.subtitle, "https://example.com/docs")
        XCTAssertEqual(spyEditor.hudNotifications.last?.actionTitle, L10n.tr("hud.open_url", language: .english))
    }

    func testTextToolIconUsesLocaleIndependentSymbol() {
        XCTAssertEqual(ToolType.text.systemImageName, "t.square")
    }

    func testHandleCaptureCompletionAutoCopiesByDefaultSkipsWhenDisabledAndRespectsOverrides() throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update { $0.appLanguage = .english }
        XCTAssertTrue(store.preferences.afterCaptureActions.contains(.copy))

        let tools = ToolsModule.makeServices(preferencesStore: store)
        let spyEditor = SpyEditorWindowManager()
        let isolatedPasteboard = NSPasteboard.withUniqueName()
        defer { isolatedPasteboard.releaseGlobally() }
        let spyExport = SpyExportAndClipboardService(
            backing: ExportAndClipboardService(
                imageEncoding: tools.imageEncoding,
                imageProcessing: tools.imageProcessing,
                pasteboard: isolatedPasteboard
            )
        )
        let coordinator = makeTestCoordinator(
            store: store,
            tools: tools,
            editor: spyEditor,
            exportClipboard: spyExport
        )
        coordinator.start(isUnitTestHost: true)

        // 1a. Default ON with editor opening: defers clipboard copy until editor window closes
        let captureModes: [CaptureMode] = [
            .fullscreen,
            .area,
            .repeatArea,
            .activeWindow,
            .anyWindow,
            .scrollingDown,
            .scrollingUp,
            .delayed(seconds: 3, target: .area)
        ]
        for (index, mode) in captureModes.enumerated() {
            let width = 40 + index * 4
            let height = 30 + index * 2
            let metadata = CaptureMetadata(capturedAt: Date(), mode: mode, backingScaleFactor: 2.0)
            let result = CaptureResult(image: makeTestImage(width: width, height: height), scaleFactor: 2.0, metadata: metadata)
            coordinator.handleCaptureCompletion(result, mode: mode)

            XCTAssertEqual(spyExport.copiedImages.count, 0, "Mode \(mode) opens editor and should defer copy until editor closes")
        }

        // 1b. Silent capture (no editor opened): auto-copies immediately to clipboard
        store.update { $0.afterCaptureActions = [.copy] }
        for (index, mode) in captureModes.enumerated() {
            let width = 40 + index * 4
            let height = 30 + index * 2
            let metadata = CaptureMetadata(capturedAt: Date(), mode: mode, backingScaleFactor: 2.0)
            let result = CaptureResult(image: makeTestImage(width: width, height: height), scaleFactor: 2.0, metadata: metadata)
            coordinator.handleCaptureCompletion(result, mode: mode)

            XCTAssertEqual(spyExport.copiedImages.count, index + 1)
            XCTAssertEqual(spyExport.copiedImages.last?.width, width)
            XCTAssertEqual(spyExport.copiedImages.last?.height, height)
            XCTAssertEqual(spyEditor.hudNotifications.last?.title, L10n.tr("hud.copied_to_clipboard", language: .english))
            let clipboardPayload = try XCTUnwrap(spyExport.readImageFromClipboard())
            XCTAssertEqual(clipboardPayload.image.width, width)
            XCTAssertEqual(clipboardPayload.image.height, height)
        }

        // 2. Explicit URL overridePostActions without `.copy` skips clipboard copy even while default is ON
        let countBeforeOverride = spyExport.copiedImages.count
        let hudCountBeforeOverride = spyEditor.hudNotifications.count
        let pinOnlyResult = CaptureResult(
            image: makeTestImage(width: 48, height: 36),
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .fullscreen, backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(pinOnlyResult, mode: .fullscreen, overridePostActions: [.edit])
        XCTAssertEqual(spyExport.copiedImages.count, countBeforeOverride)
        XCTAssertEqual(spyEditor.hudNotifications.count, hudCountBeforeOverride)

        // 3. User disables auto-copy: normal capture does NOT copy to clipboard
        store.update { $0.afterCaptureActions.remove(.copy) }
        XCTAssertFalse(store.preferences.afterCaptureActions.contains(.copy))
        let disabledResult = CaptureResult(
            image: makeTestImage(width: 52, height: 42),
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .area, backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(disabledResult, mode: .area)
        XCTAssertEqual(spyExport.copiedImages.count, countBeforeOverride)
        XCTAssertEqual(spyEditor.hudNotifications.count, hudCountBeforeOverride)

        // 4. Explicit URL overridePostActions `[.copy]` still copies even when default auto-copy is OFF
        let explicitCopyResult = CaptureResult(
            image: makeTestImage(width: 72, height: 44),
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .delayed(seconds: 5, target: .area), backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(explicitCopyResult, mode: .delayed(seconds: 5, target: .area), overridePostActions: [.copy])
        XCTAssertEqual(spyExport.copiedImages.count, countBeforeOverride + 1)
        XCTAssertEqual(spyExport.copiedImages.last?.width, 72)
        XCTAssertEqual(spyExport.copiedImages.last?.height, 44)
        XCTAssertEqual(spyEditor.hudNotifications.last?.title, L10n.tr("hud.copied_to_clipboard", language: .english))
    }

    func testAreaPostActionRoutesEditorThumbnailOrNoneWhileKeepingClipboardAndOtherModesIntact() throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update { $0.appLanguage = .simplifiedChinese }
        let tools = ToolsModule.makeServices(preferencesStore: store)
        let spyEditor = SpyEditorWindowManager()
        let isolatedPasteboard = NSPasteboard.withUniqueName()
        defer { isolatedPasteboard.releaseGlobally() }
        let spyExport = SpyExportAndClipboardService(
            backing: ExportAndClipboardService(
                imageEncoding: tools.imageEncoding,
                imageProcessing: tools.imageProcessing,
                pasteboard: isolatedPasteboard
            )
        )
        let coordinator = makeTestCoordinator(
            store: store,
            tools: tools,
            editor: spyEditor,
            exportClipboard: spyExport
        )
        coordinator.start(isUnitTestHost: true)

        // 1. Default `.editor`: opens editor, no thumbnail, defers clipboard copy until editor closes
        XCTAssertEqual(store.preferences.areaPostAction, .editor)
        let shotEditor = CaptureResult(
            image: makeTestImage(width: 60, height: 40),
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .area, backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(shotEditor, mode: .area)
        XCTAssertEqual(spyEditor.openedDocuments.map(\.id), [shotEditor.id])
        XCTAssertTrue(spyEditor.shownThumbnails.isEmpty)
        XCTAssertEqual(spyExport.copiedImages.count, 0)

        // 2. `.thumbnail`: shows quick preview thumbnail, does not open editor, copies immediately
        store.update { $0.areaPostAction = .thumbnail }
        let shotThumb = CaptureResult(
            image: makeTestImage(width: 64, height: 44),
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .area, backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(shotThumb, mode: .area)
        XCTAssertEqual(spyEditor.openedDocuments.map(\.id), [shotEditor.id])
        XCTAssertEqual(spyEditor.shownThumbnails.map(\.id), [shotThumb.id])
        XCTAssertEqual(spyExport.copiedImages.count, 1)

        // 3. `.none` (不显示): shows neither editor nor thumbnail for `.area` and `.repeatArea`,
        //    while still auto-copying to clipboard and recording in session history
        store.update { $0.areaPostAction = AreaPostAction.none }
        let shotNoneArea = CaptureResult(
            image: makeTestImage(width: 68, height: 48),
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .area, backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(shotNoneArea, mode: .area)
        XCTAssertEqual(spyEditor.openedDocuments.map(\.id), [shotEditor.id])
        XCTAssertEqual(spyEditor.shownThumbnails.map(\.id), [shotThumb.id])
        XCTAssertEqual(spyExport.copiedImages.count, 2)
        XCTAssertEqual(coordinator.lastCaptureResult?.id, shotNoneArea.id)

        let shotNoneRepeat = CaptureResult(
            image: makeTestImage(width: 70, height: 50),
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .repeatArea, backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(shotNoneRepeat, mode: .repeatArea)
        XCTAssertEqual(spyEditor.openedDocuments.map(\.id), [shotEditor.id])
        XCTAssertEqual(spyEditor.shownThumbnails.map(\.id), [shotThumb.id])
        XCTAssertEqual(spyExport.copiedImages.count, 3)

        // 4. Non-area capture (e.g. `.fullscreen`) still opens editor when `afterCaptureActions` contains `.show`
        let shotFullscreen = CaptureResult(
            image: makeTestImage(width: 80, height: 60),
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .fullscreen, backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(shotFullscreen, mode: .fullscreen)
        XCTAssertEqual(spyEditor.openedDocuments.map(\.id), [shotEditor.id, shotFullscreen.id])
        XCTAssertEqual(spyEditor.shownThumbnails.map(\.id), [shotThumb.id])

        // 5. Explicit `overridePostActions: [.edit]` still opens editor even when `areaPostAction == .none`
        let shotForcedEdit = CaptureResult(
            image: makeTestImage(width: 84, height: 64),
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .area, backingScaleFactor: 2.0)
        )
        coordinator.handleCaptureCompletion(shotForcedEdit, mode: .area, overridePostActions: [.edit])
        XCTAssertEqual(spyEditor.openedDocuments.map(\.id), [shotEditor.id, shotFullscreen.id, shotForcedEdit.id])
    }

    func testLayeredQuickMarkupAndConcealAnnotationsAreEditableAndUndoableOverUntouchedBaseImage() throws {
        let store = PreferencesStore(userDefaults: defaults)
        let tools = ToolsModule.makeServices(preferencesStore: store)
        let canvas = CanvasModule.makeServices(preferencesStore: store, tools: tools)
        let baseImage = makeTestImage(width: 200, height: 120)

        let strokes: [AreaOverlayAnnotationStroke] = [
            AreaOverlayAnnotationStroke(tool: .mosaic, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 50, y: 30)),
            AreaOverlayAnnotationStroke(tool: .rectangle, start: CGPoint(x: 60, y: 10), end: CGPoint(x: 90, y: 40), colorHex: "#FF3B30"),
            AreaOverlayAnnotationStroke(tool: .arrow, start: CGPoint(x: 10, y: 50), end: CGPoint(x: 40, y: 55), colorHex: "#007AFF"),
            AreaOverlayAnnotationStroke(tool: .text, start: CGPoint(x: 50, y: 50), end: CGPoint(x: 50, y: 50), colorHex: "#34C759", text: "Note")
        ]
        let layered = AreaMarkupCompositor.makeAnnotations(
            from: strokes,
            imagePixelSize: CGSize(width: 200, height: 120),
            selectionPointSize: CGSize(width: 100, height: 60)
        )
        XCTAssertEqual(layered.count, 4)

        let capture = CaptureResult(
            image: baseImage,
            scaleFactor: 2.0,
            metadata: CaptureMetadata(capturedAt: Date(), mode: .area, backingScaleFactor: 2.0),
            initialAnnotations: layered
        )
        let doc = ScreenshotDocument(captureResult: capture)
        XCTAssertEqual(doc.annotations.count, 4)
        XCTAssertEqual(doc.baseImage.width, 200)

        let session = canvas.sessionProvider.makeSession(for: doc, defaultStyle: AnnotationStyle(), measurementUnit: .pixels, snapToObjects: true, tools: tools)
        XCTAssertTrue(session.canUndo, "Initial layered annotations should be undoable via Cmd+Z")

        // Select, move, delete individual conceal object, and undo deletion
        let mosaicID = try XCTUnwrap(session.document.annotations.first?.id)
        session.selectedAnnotationID = mosaicID
        session.deleteSelectedAnnotation()
        XCTAssertEqual(session.document.annotations.count, 3)
        session.undo()
        XCTAssertEqual(session.document.annotations.count, 4)
    }

    func testClosingEditorWindowRasterizesAnnotationsAndCopiesToClipboardOnce() throws {
        let store = PreferencesStore(userDefaults: defaults)
        let tools = ToolsModule.makeServices(preferencesStore: store)
        let canvas = CanvasModule.makeServices(preferencesStore: store, tools: tools)
        let spyEditor = SpyEditorWindowManager()
        let isolatedPasteboard = NSPasteboard.withUniqueName()
        defer { isolatedPasteboard.releaseGlobally() }
        let spyExport = SpyExportAndClipboardService(
            backing: ExportAndClipboardService(
                imageEncoding: tools.imageEncoding,
                imageProcessing: tools.imageProcessing,
                pasteboard: isolatedPasteboard
            )
        )
        let coordinator = makeTestCoordinator(
            store: store,
            tools: tools,
            editor: spyEditor,
            exportClipboard: spyExport
        )
        coordinator.start(isUnitTestHost: true)

        let baseImage = makeTestImage(width: 160, height: 100)
        let rectAnn = Annotation(
            kind: .rectangle(rect: CGRect(x: 20, y: 20, width: 60, height: 40)),
            style: AnnotationStyle(strokeColor: .annotationRed)
        )
        let doc = ScreenshotDocument(baseImage: baseImage, scaleFactor: 2.0, annotations: [rectAnn])
        let session = canvas.sessionProvider.makeSession(for: doc, defaultStyle: AnnotationStyle(), measurementUnit: .pixels, snapToObjects: true, tools: tools)
        let controller = EditorWindowController(
            session: session,
            preferencesStore: store,
            canvas: canvas,
            tools: tools,
            system: coordinator.systemServices,
            coordinator: coordinator
        )
        controller.presentWindow()
        XCTAssertEqual(spyExport.copiedImages.count, 0)

        controller.closeEditorWindow()
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertEqual(spyExport.copiedImages.count, 1)
        XCTAssertEqual(spyExport.copiedImages.first?.width, 160)
        XCTAssertEqual(spyExport.copiedImages.first?.height, 100)
    }

    // MARK: - Test Doubles

    private func makeTestCoordinator(
        store: PreferencesStore,
        tools: ToolsModuleServices,
        capture: (any ScreenCaptureServicing)? = nil,
        utilities: (any ScreenUtilityServicing)? = nil,
        editor: SpyEditorWindowManager,
        exportClipboard: (any ExportAndClipboardServicing)? = nil
    ) -> AppCoordinator {
        let baseCapture = CaptureModule.makeServices(preferencesStore: store)
        let captureServices = CaptureModuleServices(
            screenCapture: capture ?? baseCapture.screenCapture,
            scrollingCapture: baseCapture.scrollingCapture,
            screenUtilities: utilities ?? baseCapture.screenUtilities
        )
        let canvasServices = CanvasModule.makeServices(preferencesStore: store, tools: tools)
        let baseSystem = SystemModule.makeServices(preferencesStore: store, tools: tools)
        let systemServices = SystemModuleServices(
            hotkeys: baseSystem.hotkeys,
            exportClipboard: exportClipboard ?? baseSystem.exportClipboard,
            s3Upload: baseSystem.s3Upload,
            sessionHistory: baseSystem.sessionHistory,
            library: baseSystem.library,
            urlRouter: baseSystem.urlRouter,
            launchAtLogin: baseSystem.launchAtLogin
        )
        let baseUI = UIModule.makeServices(preferencesStore: store, canvas: canvasServices, tools: tools, system: systemServices)
        let uiServices = UIModuleServices(
            menuBar: baseUI.menuBar,
            editorWindows: editor,
            pinnedWindows: baseUI.pinnedWindows
        )
        return AppCoordinator(
            preferencesStore: store,
            captureServices: captureServices,
            canvasServices: canvasServices,
            toolsServices: tools,
            uiServices: uiServices,
            systemServices: systemServices
        )
    }
}

@MainActor
private final class SpyEditorWindowManager: EditorWindowManaging {
    var activeSession: (any CanvasSessionControlling)?
    var activeSessionID: UUID? { activeSession?.sessionID ?? openedDocuments.last?.id }

    var openedDocuments: [ScreenshotDocument] = []
    var shownThumbnails: [CaptureResult] = []
    var hiddenTransitions: [Bool] = []
    var permissionSheetCalls: [(screenRecording: Bool, accessibility: Bool)] = []
    var hudNotifications: [(title: String, subtitle: String?, actionTitle: String?)] = []

    func configure(coordinator: any AppCoordinating) { _ = coordinator }
    func openEditor(for result: CaptureResult) { openedDocuments.append(ScreenshotDocument(captureResult: result)) }
    func openEditor(for document: ScreenshotDocument) { openedDocuments.append(document) }
    func bringEditorToFront() {}
    func setEditorHidden(_ hidden: Bool) { hiddenTransitions.append(hidden) }
    func openPreferences(initialTab: PreferencesTab?) { _ = initialTab }
    func openUploadsWindow() {}
    func showQuickPreviewThumbnail(for result: CaptureResult) { shownThumbnails.append(result) }
    func dismissQuickPreviewThumbnail() {}

    func showHUDNotification(
        title: String,
        subtitle: String?,
        systemImage: String?,
        actionTitle: String?,
        onAction: (@MainActor () -> Void)?
    ) {
        _ = (systemImage, onAction)
        hudNotifications.append((title, subtitle, actionTitle))
    }

    func showPermissionSheet(missingScreenRecording: Bool, missingAccessibility: Bool) {
        permissionSheetCalls.append((missingScreenRecording, missingAccessibility))
    }
}

@MainActor
private final class SpyCaptureService: ScreenCaptureServicing {
    var lastCapturedRect: CGRect?
    var nextError: Error?

    func checkPermissions() async -> PermissionStatus { PermissionStatus(screenRecordingGranted: false, accessibilityGranted: false) }
    func requestScreenRecordingPermission() async -> Bool { false }
    func requestAccessibilityPermission(prompt: Bool) -> Bool { false }
    func availableDisplays() async throws -> [DisplayInfo] { [] }
    func availableWindows(excludingSelf: Bool) async throws -> [WindowInfo] { [] }
    func captureFullscreen(displayID: CGDirectDisplayID?, options: CaptureOptions) async throws -> CaptureResult { throw nextError ?? JiestError.captureCancelled }
    func captureArea(rect: CGRect?, options: CaptureOptions) async throws -> CaptureResult { throw nextError ?? JiestError.captureCancelled }
    func repeatLastArea(options: CaptureOptions) async throws -> CaptureResult { throw nextError ?? JiestError.captureCancelled }
    func captureActiveWindow(options: CaptureOptions) async throws -> CaptureResult { throw nextError ?? JiestError.captureCancelled }
    func captureAnyWindow(windowID: CGWindowID?, options: CaptureOptions) async throws -> CaptureResult { throw nextError ?? JiestError.captureCancelled }
    func captureDelayed(seconds: Int, target: DelayedCaptureTarget, options: CaptureOptions, onTick: (@Sendable (Int) -> Void)?) async throws -> CaptureResult { throw nextError ?? JiestError.captureCancelled }
}

@MainActor
private final class SpyScreenUtilityService: ScreenUtilityServicing {
    var nextError: Error?

    func startColorPicker(format: ColorCopyFormat) async throws -> ColorSample? { throw nextError ?? JiestError.captureCancelled }
    func startPixelRuler(unit: MeasurementUnit) async throws -> PixelMeasurement? { throw nextError ?? JiestError.captureCancelled }
    func sampleColor(at screenPoint: CGPoint) async throws -> BSColor { throw nextError ?? JiestError.captureCancelled }
}

private struct StubOCRWithQRAndCaption: OCRServicing {
    func recognizeText(
        in image: CGImage,
        regionOfInterest: CGRect?,
        primaryLanguage: String,
        removeLineBreaks: Bool,
        detectQRCodes: Bool
    ) async throws -> OCRResult {
        _ = (image, regionOfInterest, primaryLanguage, removeLineBreaks, detectQRCodes)
        return OCRResult(
            fullText: "Scan this QR code for docs",
            blocks: [],
            qrCodes: [
                QRCodePayload(
                    payload: "https://example.com/docs",
                    symbology: "VNBarcodeSymbologyQR",
                    imageBoundingBox: CGRect(x: 0, y: 0, width: 20, height: 20)
                )
            ],
            languages: ["en-US"]
        )
    }

    func detectQRCodes(in image: CGImage, regionOfInterest: CGRect?) async throws -> [QRCodePayload] { [] }
    func supportedLanguages() -> [String] { ["en-US"] }
}

@MainActor
private final class SpyExportAndClipboardService: ExportAndClipboardServicing {
    private let backing: ExportAndClipboardService
    var copiedImages: [(width: Int, height: Int, scaleFactor: CGFloat)] = []

    init(backing: ExportAndClipboardService) {
        self.backing = backing
    }

    func copyImageToClipboard(_ image: CGImage, scaleFactor: CGFloat, preferences: AppPreferences) throws {
        copiedImages.append((image.width, image.height, scaleFactor))
        try backing.copyImageToClipboard(image, scaleFactor: scaleFactor, preferences: preferences)
    }

    func copyTextToClipboard(_ text: String) {
        backing.copyTextToClipboard(text)
    }

    func copyBase64ToClipboard(_ image: CGImage, scaleFactor: CGFloat, preferences: AppPreferences) throws {
        try backing.copyBase64ToClipboard(image, scaleFactor: scaleFactor, preferences: preferences)
    }

    func readImageFromClipboard() -> (image: CGImage, scaleFactor: CGFloat)? {
        backing.readImageFromClipboard()
    }

    func saveImage(
        _ image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences,
        customURL: URL?
    ) throws -> URL {
        try backing.saveImage(image, metadata: metadata, preferences: preferences, customURL: customURL)
    }

    func presentSaveAsPanel(
        for image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    ) {
        backing.presentSaveAsPanel(for: image, metadata: metadata, preferences: preferences, completion: completion)
    }

    func makeFilePromiseProvider(
        for image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences
    ) -> NSFilePromiseProvider {
        backing.makeFilePromiseProvider(for: image, metadata: metadata, preferences: preferences)
    }

    func printImage(_ image: CGImage, scaleFactor: CGFloat) {
        backing.printImage(image, scaleFactor: scaleFactor)
    }

    func revealInFinder(_ url: URL) {
        backing.revealInFinder(url)
    }

    func presentShareSheet(for image: CGImage, fileURL: URL?, relativeTo view: NSView?) {
        backing.presentShareSheet(for: image, fileURL: fileURL, relativeTo: view)
    }
}
