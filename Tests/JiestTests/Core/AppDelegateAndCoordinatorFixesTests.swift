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
        exportClipboard: (any ExportAndClipboardServicing)? = nil,
        renderer: (any CanvasRendering)? = nil,
        pins: (any PinnedWindowManaging)? = nil,
        redactionRulesVault: RedactionRulesVault? = nil
    ) -> AppCoordinator {
        let baseCapture = CaptureModule.makeServices(preferencesStore: store)
        let captureServices = CaptureModuleServices(
            screenCapture: capture ?? baseCapture.screenCapture,
            scrollingCapture: baseCapture.scrollingCapture,
            screenUtilities: utilities ?? baseCapture.screenUtilities
        )
        let baseCanvas = CanvasModule.makeServices(preferencesStore: store, tools: tools)
        let canvasServices = CanvasModuleServices(
            renderer: renderer ?? baseCanvas.renderer, sessionProvider: baseCanvas.sessionProvider
        )
        let baseSystem = SystemModule.makeServices(preferencesStore: store, tools: tools)
        let systemServices = SystemModuleServices(
            hotkeys: baseSystem.hotkeys,
            exportClipboard: exportClipboard ?? baseSystem.exportClipboard,
            s3Upload: baseSystem.s3Upload,
            sessionHistory: baseSystem.sessionHistory,
            library: CaptureLibrarySpy(unsavedDirectory: tempDir),
            urlRouter: baseSystem.urlRouter,
            launchAtLogin: baseSystem.launchAtLogin,
            automationRuleEngine: AutomationRuleEngine(rulesFileURL: tempDir.appendingPathComponent("rules.json")),
            redactionRulesVault: redactionRulesVault ?? baseSystem.redactionRulesVault
        )
        let baseUI = UIModule.makeServices(preferencesStore: store, canvas: canvasServices, tools: tools, system: systemServices)
        let uiServices = UIModuleServices(
            menuBar: baseUI.menuBar,
            editorWindows: editor,
            pinnedWindows: pins ?? baseUI.pinnedWindows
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
    var hudAction: (@MainActor () -> Void)?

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
        hudAction = onAction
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
    var savedURLs: [URL] = []
    var copiedText: [String] = []

    init(backing: ExportAndClipboardService) {
        self.backing = backing
    }

    func copyImageToClipboard(_ image: CGImage, scaleFactor: CGFloat, preferences: AppPreferences) throws {
        copiedImages.append((image.width, image.height, scaleFactor))
        try backing.copyImageToClipboard(image, scaleFactor: scaleFactor, preferences: preferences)
    }

    func copyTextToClipboard(_ text: String) {
        copiedText.append(text)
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
        let url = try backing.saveImage(image, metadata: metadata, preferences: preferences, customURL: customURL)
        savedURLs.append(url)
        return url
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

@MainActor
private final class PrivacyScannerSpy: OCRServicing {
    var failure: JiestError?
    var regions: [SensitiveRegion] = []
    var inspected: [CGImage] = []
    var recognized: [CGImage] = []
    var receivedPatterns: [[String]] = []
    var receivedKeywords: [[String]] = []
    var receivedPresidioFlags: [Bool] = []

    func detectSensitiveRegions(
        in image: CGImage, config: AutoRedactionConfig, primaryLanguage: String
    ) async throws -> [SensitiveRegion] {
        try await detectSensitiveRegions(
            in: image, config: config, primaryLanguage: primaryLanguage, customRegexPatterns: [], customKeywords: []
        )
    }

    func detectSensitiveRegions(
        in image: CGImage, config: AutoRedactionConfig, primaryLanguage: String,
        customRegexPatterns: [String], customKeywords: [String]
    ) async throws -> [SensitiveRegion] {
        inspected.append(image)
        receivedPatterns.append(customRegexPatterns)
        receivedKeywords.append(customKeywords)
        receivedPresidioFlags.append(config.useRustPresidioKernel)
        if let failure { throw failure }
        return regions
    }

    func recognizeText(
        in image: CGImage, regionOfInterest: CGRect?, primaryLanguage: String,
        removeLineBreaks: Bool, detectQRCodes: Bool
    ) async throws -> OCRResult {
        recognized.append(image)
        return OCRResult(fullText: "recognized", blocks: [], qrCodes: [], languages: ["en-US"])
    }

    func detectQRCodes(in image: CGImage, regionOfInterest: CGRect?) async throws -> [QRCodePayload] { [] }
    nonisolated func supportedLanguages() -> [String] { ["en-US"] }
}

@MainActor
private final class CapturePinsSpy: PinnedWindowManaging {
    var pinnedWindowIDs: [UUID] = []
    var lastPinnedImage: CGImage?
    var arePinnedWindowsVisible: Bool { !pinnedWindowIDs.isEmpty }
    func configure(coordinator: any AppCoordinating) {}
    func pinImage(_ image: CGImage, scaleFactor: CGFloat, initialFrame: CGRect?, title: String?) -> UUID {
        let id = UUID()
        lastPinnedImage = image
        pinnedWindowIDs.append(id)
        return id
    }
    func closePinnedWindow(id: UUID) { pinnedWindowIDs.removeAll { $0 == id } }
    func closeAllPinnedWindows() { pinnedWindowIDs.removeAll() }
    func togglePinnedWindowsVisibility() {}
}

private struct BrokenCaptureRenderer: CanvasRendering {
    func renderDocument(_ document: ScreenshotDocument, includeBackdrop: Bool, downscaleTo1x: Bool) throws -> CGImage {
        throw JiestError.imageProcessingFailed("Injected failure")
    }
    func renderAnnotations(on baseImage: CGImage, annotations: [Annotation], scaleFactor: CGFloat) throws -> CGImage {
        throw JiestError.imageProcessingFailed("Injected failure")
    }
    func renderBackdrop(around image: CGImage, backdrop: BackdropConfig, scaleFactor: CGFloat) throws -> CGImage {
        throw JiestError.imageProcessingFailed("Injected failure")
    }
    func renderThumbnail(for image: CGImage, maxPixelDimension: Int) -> CGImage? { nil }
    func computeExtendedCanvasInsets(for document: ScreenshotDocument) -> ExtendedCanvasInsets { .zero }
}

extension AppDelegateAndCoordinatorFixesTests {
    private func toolsWithScanner(_ scanner: PrivacyScannerSpy, store: PreferencesStore) -> ToolsModuleServices {
        let tools = ToolsModule.makeServices(preferencesStore: store)
        return ToolsModuleServices(ocr: scanner, imageProcessing: tools.imageProcessing, imageEncoding: tools.imageEncoding)
    }

    private func waitForResult(timeout: Duration = .seconds(1), line: UInt = #line, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for result", line: line)
    }

    func testAreaToolbarPerformsOnlyTheSelectedActionEvenWithAutomation() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update {
            $0.saveFolderPath = tempDir.path
            $0.saveEditableSidecar = false
            $0.afterCaptureActions = [.copy, .save, .pin, .show]
        }
        let scanner = PrivacyScannerSpy()
        let tools = toolsWithScanner(scanner, store: store)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let output = SpyExportAndClipboardService(backing: ExportAndClipboardService(
            imageEncoding: tools.imageEncoding, imageProcessing: tools.imageProcessing, pasteboard: pasteboard
        ))
        let pins = CapturePinsSpy()
        let editor = SpyEditorWindowManager()
        let coordinator = makeTestCoordinator(store: store, tools: tools, editor: editor, exportClipboard: output, pins: pins)
        coordinator.start(isUnitTestHost: true)
        coordinator.systemServices.automationRuleEngine.saveRules([
            CaptureAutomationRule(name: "Extra actions", actions: [.copyToClipboard, .pinToScreen])
        ])
        let base = makeTestImage(width: 240, height: 160)
        for action in AreaQuickAction.allCases {
            let result = try ScreenCaptureService.areaResult(
                image: base, selection: CGRect(x: 80, y: 70, width: 120, height: 80),
                metadata: CaptureMetadata(mode: .area, backingScaleFactor: 2), shape: .rectangle, lasso: [],
                strokes: [.init(tool: .arrow, start: CGPoint(x: 20, y: 30), end: CGPoint(x: 90, y: 60))],
                action: action
            )
            let history = coordinator.systemServices.sessionHistory
            let previousCount = history.allDocuments().count
            let before = [output.copiedImages.count, output.savedURLs.count, pins.pinnedWindowIDs.count,
                          output.copiedText.count, editor.openedDocuments.count]
            coordinator.handleCaptureCompletion(result)
            if action == .ocr { try await waitForResult { !output.copiedText.isEmpty } }
            let after = [output.copiedImages.count, output.savedURLs.count, pins.pinnedWindowIDs.count,
                         output.copiedText.count, editor.openedDocuments.count]
            let expected = [AreaQuickAction.copy, .save, .pin, .ocr, .edit].map { action == $0 ? 1 : 0 }
            XCTAssertEqual(zip(after, before).map(-), expected, action.rawValue)
            XCTAssertEqual(history.allDocuments().count, previousCount + ([.ocr, .cancel].contains(action) ? 0 : 1))
            XCTAssertTrue(editor.shownThumbnails.isEmpty)
        }
        XCTAssertEqual(output.copiedText, ["recognized"])
        XCTAssertFalse(try XCTUnwrap(scanner.recognized.first) === base)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(output.savedURLs.first).path))
        let doc = try XCTUnwrap(editor.openedDocuments.first)
        XCTAssertTrue(doc.baseImage === base)
        let arrow = try XCTUnwrap(doc.annotations.first)
        let session = coordinator.canvasServices.sessionProvider.makeSession(
            for: doc, defaultStyle: .init(), measurementUnit: .pixels, snapToObjects: false, tools: tools
        )
        session.selectedAnnotationID = arrow.id
        session.nudgeSelectionOrAnnotation(dx: 10, dy: 0)
        XCTAssertNotEqual(session.document.annotations.first?.kind, arrow.kind)
        XCTAssertTrue(session.document.baseImage === base)
    }

    func testTimedOutScrollOnlyOpensCompleteFramesForReview() throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update {
            $0.afterCaptureActions = [.save, .copy, .pin, .thumbnail]
            $0.confirmationStyle = .none
        }
        let tools = ToolsModule.makeServices(preferencesStore: store)
        let clipboard = EditorClipboardSpy()
        let pins = CapturePinsSpy()
        let editor = SpyEditorWindowManager()
        let coordinator = makeTestCoordinator(
            store: store, tools: tools, editor: editor, exportClipboard: clipboard, pins: pins
        )
        coordinator.start(isUnitTestHost: true)
        coordinator.systemServices.automationRuleEngine.saveRules([
            CaptureAutomationRule(name: "Share", actions: [.copyToClipboard, .pinToScreen])
        ])
        var result = CaptureResult(image: makeTestImage(), metadata: CaptureMetadata(
            mode: .scrollingDown, isScrollingCapture: true
        ))
        result.scrollingTimedOut = true
        for needsReview in [false, true] {
            store.update { $0.autoRedactionConfig.autoRedactOnCapture = needsReview }
            coordinator.handleCaptureCompletion(result, overridePostActions: [.pin, .copy, .save])
            let doc = try XCTUnwrap(editor.openedDocuments.last)
            XCTAssertTrue(doc.baseImage === result.image)
            XCTAssertTrue(doc.isDirty)
            XCTAssertEqual(doc.outputBlocked, needsReview)
            XCTAssertEqual(editor.hudNotifications.last?.title, L10n.tr("scrolling.timeout_partial"))
        }
        XCTAssertEqual(editor.openedDocuments.count, 2)
        XCTAssertTrue(editor.shownThumbnails.isEmpty)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        XCTAssertTrue(pins.pinnedWindowIDs.isEmpty)
        XCTAssertNil(coordinator.lastCaptureResult)
    }

    func testCustomRedactionInputsReachCapturePreviewAndEditorAndRescanOpenPopover() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let keywords = ["Project, Orion", "内部"]
        store.update {
            $0.autoRedactionConfig.autoRedactOnCapture = true
            $0.autoRedactionConfig.useRustPresidioKernel = true
        }
        let vault = RedactionRulesVault(
            vaultFileURL: tempDir.appendingPathComponent("custom-redaction.vault"),
            keyStore: InMemoryRedactionKeyStore()
        )
        var initialRules: [CustomRedactionRule] = [
            .init(name: "Ticket", pattern: #"  Order-\d+  "#),
            .init(name: "Disabled", pattern: "(", isEnabled: false),
            .init(name: "Blank", pattern: "  ")
        ]
        _ = await vault.saveEditedPayload(
            RedactionRulesPayload(customRedactionRules: initialRules, customSensitiveKeywords: keywords),
            preferencesStore: store
        )
        let scanner = PrivacyScannerSpy()
        scanner.regions = [.init(kind: .apiKey, imageBoundingBox: CGRect(x: 5, y: 6, width: 18, height: 12))]
        let tools = toolsWithScanner(scanner, store: store)
        let clipboard = EditorClipboardSpy()
        let coordinator = makeTestCoordinator(
            store: store, tools: tools, editor: SpyEditorWindowManager(), exportClipboard: clipboard,
            redactionRulesVault: vault
        )
        coordinator.start(isUnitTestHost: true)
        let image = makeTestImage()
        coordinator.handleCaptureCompletion(CaptureResult(image: image, quickAction: .copy))
        try await waitForResult { clipboard.copyAttempts == 1 }

        let preview = QuickPreviewWindowController(
            result: CaptureResult(image: image), preferencesStore: store,
            system: coordinator.systemServices, coordinator: coordinator
        )
        defer { preview.dismiss() }
        preview.performQuickRedact()
        try await waitForResult { preview.captureResult?.image !== image }
        XCTAssertNotNil(preview.captureResult)

        let canvas = coordinator.canvasServices
        let session = canvas.sessionProvider.makeSession(
            for: ScreenshotDocument(baseImage: image, scaleFactor: 1),
            defaultStyle: .init(), measurementUnit: .pixels, snapToObjects: false, tools: tools
        )
        let vm = EditorViewModel(session: session, preferencesStore: store, canvas: canvas, tools: tools,
                                 system: coordinator.systemServices, coordinator: coordinator)
        vm.presentAutoRedactPopover()
        try await waitForResult { !vm.isScanningRedaction }
        let patterns = [#"(?i)Order-\d+"#]
        XCTAssertEqual(scanner.receivedPatterns, Array(repeating: patterns, count: 3))
        XCTAssertEqual(scanner.receivedKeywords, Array(repeating: keywords, count: 3))
        XCTAssertEqual(scanner.receivedPresidioFlags, [true, true, true])
        XCTAssertEqual(vm.selectedRedactionRegions.first?.kind, .apiKey)

        _ = await vault.saveEditedPayload(
            RedactionRulesPayload(customRedactionRules: initialRules, customSensitiveKeywords: ["New"]),
            preferencesStore: store
        )
        try await waitForResult { scanner.inspected.count == 4 && !vm.isScanningRedaction }
        XCTAssertEqual(scanner.receivedPatterns.last, patterns)
        XCTAssertEqual(scanner.receivedKeywords.last, ["New"])

        initialRules[0].isCaseInsensitive = false
        _ = await vault.saveEditedPayload(
            RedactionRulesPayload(customRedactionRules: initialRules, customSensitiveKeywords: ["New"]),
            preferencesStore: store
        )
        try await waitForResult { scanner.inspected.count == 5 && !vm.isScanningRedaction }
        XCTAssertEqual(scanner.receivedPatterns.last, [#"Order-\d+"#])
        XCTAssertEqual(scanner.receivedKeywords.last, ["New"])

        store.update { $0.autoRedactionConfig.useRustPresidioKernel = false }
        try await waitForResult { scanner.inspected.count == 6 && !vm.isScanningRedaction }
        XCTAssertEqual(scanner.receivedPresidioFlags.last, false)

        vm.toggleAutoRedactPopover()
        _ = await vault.saveEditedPayload(
            RedactionRulesPayload(customRedactionRules: initialRules, customSensitiveKeywords: []),
            preferencesStore: store
        )
        try await waitForResult { vm.selectedRedactionRegions.isEmpty && !vm.isScanningRedaction }
        XCTAssertEqual(scanner.inspected.count, 6)
    }

    private func assertUndoableMasks(
        in doc: ScreenshotDocument, original: CaptureResult, count: Int, coordinator: AppCoordinator
    ) {
        XCTAssertEqual(doc.id, original.id)
        XCTAssertTrue(doc.baseImage === original.image)
        XCTAssertFalse(doc.outputBlocked)
        let added = doc.annotations.dropFirst(original.initialAnnotations.count)
        XCTAssertEqual(added.count, count)
        for annotation in added {
            guard case .conceal = annotation.kind else { return XCTFail("Missing conceal annotation") }
        }
        let session = coordinator.canvasServices.sessionProvider.makeSession(
            for: doc, defaultStyle: .init(), measurementUnit: .pixels,
            snapToObjects: false, tools: coordinator.toolsServices
        )
        XCTAssertTrue(session.canUndo)
        session.undo()
        XCTAssertEqual(session.document.annotations, original.initialAnnotations)
        XCTAssertTrue(session.document.outputBlocked)
        XCTAssertTrue(session.canRedo)
        session.redo()
        XCTAssertEqual(session.document.annotations, doc.annotations)
        XCTAssertFalse(session.document.outputBlocked)
    }

    func testCustomMatchesAreBurnedIntoCapturePixelsAndUndoableWhenReopened() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update {
            $0.primaryOCRLanguage = "en-US"
            $0.autoRedactionConfig = AutoRedactionConfig(autoRedactOnCapture: true, enabledKinds: [])
        }
        let vault = RedactionRulesVault(
            vaultFileURL: tempDir.appendingPathComponent("burned-masks.vault"),
            keyStore: InMemoryRedactionKeyStore()
        )
        _ = await vault.saveEditedPayload(
            RedactionRulesPayload(
                customRedactionRules: [.init(name: "Project", pattern: "proj[a-z]+")],
                customSensitiveKeywords: ["secret"]
            ),
            preferencesStore: store
        )
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 640, height: 300, lines: [
                ("PROJECT", CGPoint(x: 40, y: 35), 40, .black),
                ("SECRET", CGPoint(x: 40, y: 125), 40, .black),
                ("PUBLIC", CGPoint(x: 40, y: 215), 40, .black)
            ]
        )
        let clipboard = EditorClipboardSpy()
        let editor = SpyEditorWindowManager()
        let coordinator = makeTestCoordinator(
            store: store, tools: ToolsModule.makeServices(preferencesStore: store),
            editor: editor, exportClipboard: clipboard,
            redactionRulesVault: vault
        )
        coordinator.start(isUnitTestHost: true)
        let original = CaptureResult(image: image, initialAnnotations: [
            Annotation(kind: .rectangle(rect: CGRect(x: 410, y: 90, width: 150, height: 65))),
            Annotation(kind: .conceal(rect: CGRect(x: 440, y: 200, width: 66, height: 32),
                                      mode: .mosaic, shape: .rectangle, textBoxes: nil), zIndex: 1)
        ])
        coordinator.handleCaptureCompletion(original, overridePostActions: [.copy, .thumbnail])
        try await waitForResult(timeout: .seconds(5)) { clipboard.copyAttempts > 0 }
        let copy = try XCTUnwrap(clipboard.copiedImages.first)
        XCTAssertTrue(copy === coordinator.lastCaptureResult?.image)
        XCTAssertTrue(editor.openedDocuments.isEmpty)
        XCTAssertEqual(editor.hudNotifications.map(\.title), [L10n.tr("hud.copied_to_clipboard")])
        func change(at y: CGFloat) -> Double {
            ToolsTestFixtures.meanAbsoluteError(
                between: copy, and: image, in: CGRect(x: 30, y: y, width: 240, height: 55)
            )
        }
        XCTAssertGreaterThan(change(at: 35), 5)
        XCTAssertGreaterThan(change(at: 125), 5)
        XCTAssertLessThan(change(at: 215), 1)
        coordinator.bringEditorToFront()
        let reopened = try XCTUnwrap(editor.openedDocuments.last)
        assertUndoableMasks(in: reopened, original: original, count: 2, coordinator: coordinator)

        let preview = QuickPreviewWindowController(
            result: try XCTUnwrap(editor.shownThumbnails.first), preferencesStore: store,
            system: coordinator.systemServices, coordinator: coordinator
        )
        preview.performEdit()
        XCTAssertEqual(editor.openedDocuments.count, 2)
        XCTAssertTrue(try XCTUnwrap(editor.openedDocuments.last).hasSameContent(as: reopened))
    }

    func testInvalidCustomPatternBlocksCaptureBeforeOCRAndOffersRetry() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update {
            $0.autoRedactionConfig.autoRedactOnCapture = true
            $0.afterCaptureActions = [.copy, .pin]
        }
        let vault = RedactionRulesVault(
            vaultFileURL: tempDir.appendingPathComponent("invalid-pattern.vault"),
            keyStore: InMemoryRedactionKeyStore()
        )
        _ = await vault.saveEditedPayload(
            RedactionRulesPayload(customRedactionRules: [.init(name: "Imported", pattern: "(")]),
            preferencesStore: store
        )
        let scanner = PrivacyScannerSpy()
        let clipboard = EditorClipboardSpy()
        let pins = CapturePinsSpy()
        let editor = SpyEditorWindowManager()
        let coordinator = makeTestCoordinator(
            store: store, tools: toolsWithScanner(scanner, store: store),
            editor: editor, exportClipboard: clipboard, pins: pins,
            redactionRulesVault: vault
        )
        coordinator.start(isUnitTestHost: true)
        coordinator.handleCaptureCompletion(CaptureResult(image: makeTestImage()))
        try await waitForResult { editor.hudAction != nil }
        XCTAssertEqual(editor.hudNotifications.last?.title, L10n.tr("redact.output_failed"))
        XCTAssertEqual(editor.hudNotifications.last?.actionTitle, L10n.tr("hud.retry"))
        XCTAssertTrue(scanner.inspected.isEmpty)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        XCTAssertTrue(pins.pinnedWindowIDs.isEmpty)
        XCTAssertNil(coordinator.lastCaptureResult)
    }

    func testLockedRedactionVaultBlocksCaptureAndUnlocksOnRetryAction() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update {
            $0.autoRedactionConfig.autoRedactOnCapture = true
            $0.afterCaptureActions = [.copy, .pin]
        }

        let keyStore = InMemoryRedactionKeyStore()
        let vaultURL = tempDir.appendingPathComponent("locked-fail-closed.vault")
        let seededVault = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)
        _ = await seededVault.saveEditedPayload(
            RedactionRulesPayload(
                customRedactionRules: [.init(name: "SecretCode", pattern: #"SEC-\d+"#)],
                customSensitiveKeywords: ["ConfidentialWord"]
            ),
            preferencesStore: store
        )

        // Cold restart with locked vault (simulates cancelled startup Touch ID).
        let lockedVault = RedactionRulesVault(vaultFileURL: vaultURL, keyStore: keyStore)
        XCTAssertEqual(lockedVault.runtimeState, .locked(hasLegacyPlaintext: false))

        let scanner = PrivacyScannerSpy()
        scanner.regions = [.init(kind: .apiKey, imageBoundingBox: CGRect(x: 5, y: 6, width: 18, height: 12))]
        let clipboard = EditorClipboardSpy()
        let pins = CapturePinsSpy()
        let editor = SpyEditorWindowManager()
        let coordinator = makeTestCoordinator(
            store: store, tools: toolsWithScanner(scanner, store: store),
            editor: editor, exportClipboard: clipboard, pins: pins,
            redactionRulesVault: lockedVault
        )
        coordinator.start(isUnitTestHost: true)

        // Menu bar exposes Unlock Redaction Rules while locked.
        let menuBar = try XCTUnwrap(coordinator.uiServices.menuBar as? MenuBarManager)
        menuBar.refreshMenu()
        XCTAssertTrue(menuBar.currentMenu.items.contains { $0.title == L10n.tr("menubar.unlock_redaction_rules") })

        // Capture must fail closed without copying, pinning, or calling OCR scanner.
        coordinator.handleCaptureCompletion(CaptureResult(image: makeTestImage()))
        try await waitForResult { editor.hudAction != nil }
        XCTAssertEqual(editor.hudNotifications.last?.title, L10n.tr("redact.vault_locked_blocked"))
        XCTAssertEqual(editor.hudNotifications.last?.actionTitle, L10n.tr("hud.redaction_vault.unlock_and_retry"))
        XCTAssertTrue(scanner.inspected.isEmpty)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        XCTAssertTrue(pins.pinnedWindowIDs.isEmpty)
        XCTAssertNil(coordinator.lastCaptureResult)

        // Clicking HUD "Unlock & Retry" unlocks the vault and automatically completes redacted capture output.
        let retryAction = try XCTUnwrap(editor.hudAction)
        retryAction()
        try await waitForResult(timeout: .seconds(2)) { clipboard.copyAttempts == 1 && pins.pinnedWindowIDs.count == 1 }
        XCTAssertEqual(scanner.receivedPatterns, [[#"(?i)SEC-\d+"#]])
        XCTAssertEqual(scanner.receivedKeywords, [["ConfidentialWord"]])

        menuBar.refreshMenu()
        XCTAssertFalse(menuBar.currentMenu.items.contains { $0.title == L10n.tr("menubar.unlock_redaction_rules") })
    }

    func testAutomationBlocksOutputsOnFailureAndSilentlyRedactsBeforeRetryingActions() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let scanner = PrivacyScannerSpy()
        scanner.failure = .ocrFailed("Failed to inspect")
        let tools = toolsWithScanner(scanner, store: store)
        let clipboard = EditorClipboardSpy()
        let pins = CapturePinsSpy()
        let editor = SpyEditorWindowManager()
        let coordinator = makeTestCoordinator(store: store, tools: tools, editor: editor, exportClipboard: clipboard, pins: pins)
        coordinator.start(isUnitTestHost: true)
        coordinator.systemServices.automationRuleEngine.saveRules([
            CaptureAutomationRule(name: "Check after copy", actions: [.copyToClipboard, .autoRedact, .pinToScreen])
        ])
        let result = CaptureResult(image: makeTestImage(), metadata: CaptureMetadata(mode: .area))
        coordinator.handleCaptureCompletion(result, overridePostActions: [])
        try await waitForResult { editor.hudAction != nil }
        XCTAssertNil(coordinator.lastCaptureResult)
        XCTAssertTrue(editor.openedDocuments.isEmpty)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        XCTAssertTrue(pins.pinnedWindowIDs.isEmpty)
        XCTAssertTrue(coordinator.systemServices.sessionHistory.allDocuments().isEmpty)

        scanner.failure = nil
        scanner.regions = [.init(kind: .email, imageBoundingBox: CGRect(x: 10, y: 10, width: 18, height: 12))]
        try XCTUnwrap(editor.hudAction)()
        try await waitForResult { clipboard.copyAttempts == 1 }
        let rendered = try XCTUnwrap(coordinator.lastCaptureResult?.image)
        XCTAssertFalse(rendered === result.image)
        XCTAssertTrue(clipboard.copiedImages.first === rendered)
        XCTAssertTrue(pins.lastPinnedImage === rendered)
        XCTAssertEqual(pins.pinnedWindowIDs.count, 1)
        XCTAssertEqual(scanner.inspected.count, 2)
        XCTAssertEqual(editor.hudNotifications.map(\.title), [L10n.tr("redact.output_failed")])
        XCTAssertTrue(editor.openedDocuments.isEmpty)
    }

    func testCaptureAndPreviewWithoutMatchesKeepPixelsAndStaySilent() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update { $0.autoRedactionConfig.autoRedactOnCapture = true }
        let scanner = PrivacyScannerSpy()
        let editor = SpyEditorWindowManager()
        let coordinator = makeTestCoordinator(
            store: store, tools: toolsWithScanner(scanner, store: store), editor: editor
        )
        coordinator.start(isUnitTestHost: true)
        let result = CaptureResult(image: makeTestImage())
        coordinator.handleCaptureCompletion(result, overridePostActions: [.thumbnail])
        try await waitForResult { !editor.shownThumbnails.isEmpty }
        let thumbnail = try XCTUnwrap(editor.shownThumbnails.first)
        XCTAssertTrue(thumbnail.image === result.image)
        XCTAssertEqual(scanner.inspected.count, 1)
        let preview = QuickPreviewWindowController(
            result: thumbnail, preferencesStore: store, system: coordinator.systemServices, coordinator: coordinator
        )
        defer { preview.dismiss() }
        preview.performQuickRedact()
        try await waitForResult { scanner.inspected.count == 2 }
        XCTAssertTrue(preview.captureResult?.image === result.image)
        XCTAssertTrue(editor.hudNotifications.isEmpty)
        XCTAssertTrue(editor.openedDocuments.isEmpty)
    }

    func testPreviewRedactionFailureTransfersToBlockedEditorAndSuccessPreservesUndo() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let scanner = PrivacyScannerSpy()
        let tools = toolsWithScanner(scanner, store: store)
        let clipboard = EditorClipboardSpy()
        let editor = SpyEditorWindowManager()
        let coordinator = makeTestCoordinator(store: store, tools: tools, editor: editor, exportClipboard: clipboard)
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 300, height: 100, lines: [("SECRET", CGPoint(x: 20, y: 20), 30, .black)]
        )
        let original = CaptureResult(image: image, initialAnnotations: [
            Annotation(kind: .rectangle(rect: CGRect(x: 190, y: 10, width: 50, height: 30)))
        ])
        let system = coordinator.systemServices
        coordinator.handleCaptureCompletion(original, overridePostActions: [.thumbnail])
        let result = try XCTUnwrap(editor.shownThumbnails.first)
        let failed = QuickPreviewWindowController(result: result, preferencesStore: store, system: system, coordinator: coordinator)
        scanner.failure = .ocrFailed("failed")
        failed.performQuickRedact()
        try await waitForResult { !editor.openedDocuments.isEmpty }
        XCTAssertTrue(try XCTUnwrap(editor.openedDocuments.last).outputBlocked)
        XCTAssertNil(failed.captureResult)
        let preview = QuickPreviewWindowController(result: result, preferencesStore: store, system: system, coordinator: coordinator)
        scanner.failure = nil
        let target = CGRect(x: 16, y: 15, width: 145, height: 42)
        scanner.regions = [.init(kind: .apiKey, imageBoundingBox: target)]
        editor.hudNotifications.removeAll()
        preview.performQuickRedact()
        try await waitForResult { preview.captureResult?.image !== result.image }
        let rendered = try XCTUnwrap(preview.captureResult?.image)
        XCTAssertGreaterThan(ToolsTestFixtures.meanAbsoluteError(between: rendered, and: image, in: target), 5)
        XCTAssertTrue(editor.hudNotifications.isEmpty)
        XCTAssertEqual(editor.openedDocuments.count, 1)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        preview.performEdit()
        XCTAssertEqual(editor.openedDocuments.count, 2)
        assertUndoableMasks(in: try XCTUnwrap(editor.openedDocuments.last), original: original,
                            count: 1, coordinator: coordinator)
    }

    func testRenderFailureBlocksCaptureAndStackFiles() throws {
        let store = PreferencesStore(userDefaults: defaults)
        let tools = ToolsModule.makeServices(preferencesStore: store)
        let editor = SpyEditorWindowManager()
        let clipboard = EditorClipboardSpy()
        let coordinator = makeTestCoordinator(store: store, tools: tools, editor: editor,
                                              exportClipboard: clipboard, renderer: BrokenCaptureRenderer())
        coordinator.start(isUnitTestHost: true)
        let mask = SensitiveRegion(kind: .email, imageBoundingBox: CGRect(x: 2, y: 3, width: 26, height: 8))
        let result = CaptureResult(image: makeTestImage(), initialAnnotations: [
            mask.concealAnnotation(config: store.preferences.autoRedactionConfig, zIndex: 0)
        ], quickAction: .copy)
        coordinator.handleCaptureCompletion(result)
        XCTAssertNotNil(editor.hudAction)
        XCTAssertNil(coordinator.lastCaptureResult)
        XCTAssertEqual(clipboard.copyAttempts, 0)
        let stack = CaptureStackWindowManager(preferencesStore: store, canvas: coordinator.canvasServices,
                                              tools: tools, system: coordinator.systemServices)
        defer { stack.closeFloatingWindowAndDestroyData() }
        stack.pushCapture(ScreenshotDocument(captureResult: result))
        stack.finishTransaction()
        XCTAssertThrowsError(try stack.materializeDragFiles())
        XCTAssertThrowsError(try stack.saveAll(to: tempDir))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).contains { $0.hasSuffix(".png") })
    }

    func testCroppedScanUsesVisiblePixelsAndUndoRestoresPrivacyBlock() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        store.update { $0.autoRedactionConfig.concealMode = .mosaic }
        let scanner = PrivacyScannerSpy()
        let tools = toolsWithScanner(scanner, store: store)
        let clipboard = EditorClipboardSpy()
        let pins = CapturePinsSpy()
        let coordinator = makeTestCoordinator(store: store, tools: tools, editor: SpyEditorWindowManager(),
                                              exportClipboard: clipboard, pins: pins)
        let context = try XCTUnwrap(CGContext(data: nil, width: 300, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(BSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 100))
        context.setFillColor(BSColor.black.cgColor)
        context.fill(CGRect(x: 180, y: 49, width: 1, height: 1))
        let canvas = coordinator.canvasServices
        let session = canvas.sessionProvider.makeSession(
            for: ScreenshotDocument(baseImage: try XCTUnwrap(context.makeImage()), scaleFactor: 1),
            defaultStyle: .init(), measurementUnit: .pixels, snapToObjects: false, tools: tools
        )
        let vm = EditorViewModel(session: session, preferencesStore: store, canvas: canvas, tools: tools,
                                 system: coordinator.systemServices, coordinator: coordinator)
        func red(_ image: CGImage, _ x: Int, _ y: Int) throws -> Double {
            try XCTUnwrap(tools.imageProcessing.samplePixelColor(at: CGPoint(x: x, y: y), in: image)).red
        }
        session.applyCrop(CGRect(x: 100, y: 0, width: 200, height: 100))
        let target = CGRect(x: 80, y: 40, width: 30, height: 20)
        scanner.regions = [.init(kind: .email, imageBoundingBox: target)]
        vm.scanSensitiveRegions()
        XCTAssertThrowsError(try vm.renderCurrentImage())
        try await waitForResult { !vm.isScanningRedaction }
        let scanned = try XCTUnwrap(scanner.inspected.first)
        XCTAssertEqual(scanned.width, 200)
        XCTAssertLessThan(try red(scanned, 80, 50), 0.1)
        XCTAssertEqual(vm.selectedRedactionRegions.first?.imageBoundingBox, target)
        XCTAssertFalse(vm.copyImage())
        XCTAssertNil(vm.makeDragOutPayload())
        XCTAssertNil(vm.saveImage(to: tempDir))
        vm.runOCR()
        vm.pinCurrentImage()
        XCTAssertTrue(pins.pinnedWindowIDs.isEmpty)
        XCTAssertTrue(scanner.recognized.isEmpty)
        vm.applySelectedRedactions()
        XCTAssertGreaterThan(try red(vm.renderCurrentImage(), 80, 50), 0.8)
        let mask = try XCTUnwrap(session.document.annotations.first)
        session.undo()
        XCTAssertTrue(session.document.outputBlocked)
        XCTAssertFalse(vm.copyImage())
        XCTAssertEqual(clipboard.copyAttempts, 0)
        session.redo()
        session.toggleAnnotationHidden(id: mask.id)
        XCTAssertThrowsError(try vm.renderCurrentImage())
        session.undo()
        session.selectedAnnotationID = mask.id
        session.nudgeSelectionOrAnnotation(dx: 20, dy: 0)
        XCTAssertThrowsError(try vm.renderCurrentImage())
        session.undo()
        session.rotateClockwise()
        let rotated = try vm.renderCurrentImage()
        XCTAssertEqual(rotated.width, 100)
        XCTAssertEqual(rotated.height, 200)
        XCTAssertGreaterThan(try red(rotated, 49, 80), 0.8)
        session.deleteAnnotation(id: mask.id)
        XCTAssertTrue(session.document.outputBlocked)
        scanner.regions = [.init(kind: .email, imageBoundingBox: CGRect(x: 40, y: 80, width: 20, height: 30))]
        vm.scanSensitiveRegions()
        try await waitForResult { !vm.isScanningRedaction }
        XCTAssertLessThan(try red(XCTUnwrap(scanner.inspected.last), 49, 80), 0.1)
        vm.applySelectedRedactions()
        XCTAssertTrue(vm.copyImage())
        XCTAssertGreaterThan(try red(XCTUnwrap(clipboard.copiedImages.first), 49, 80), 0.8)
    }
}
