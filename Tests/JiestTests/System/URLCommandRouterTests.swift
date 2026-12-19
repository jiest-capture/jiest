import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
private final class MockAppCoordinator: AppCoordinating {
    let preferencesStore: PreferencesStore
    let captureServices: CaptureModuleServices
    let canvasServices: CanvasModuleServices
    let toolsServices: ToolsModuleServices
    let uiServices: UIModuleServices
    let systemServices: SystemModuleServices
    var lastCaptureResult: CaptureResult?

    var triggeredCaptures: [(CaptureMode, PostCaptureActions?)] = []
    var broughtEditorToFront = false
    var openedClipboard = false
    var openedFileURLs: [URL?] = []
    var openedPreferencesTabs: [PreferencesTab?] = []
    var openedUploadsWindow = false
    var performedQuickOCR = false
    var appendedCapture = false

    init(preferencesStore: PreferencesStore) {
        self.preferencesStore = preferencesStore
        let tools = ToolsModule.makeServices(preferencesStore: preferencesStore)
        let capture = CaptureModule.makeServices(preferencesStore: preferencesStore)
        let canvas = CanvasModule.makeServices(preferencesStore: preferencesStore, tools: tools)
        let system = SystemModule.makeServices(preferencesStore: preferencesStore, tools: tools)
        let ui = UIModule.makeServices(preferencesStore: preferencesStore, canvas: canvas, tools: tools, system: system)
        self.toolsServices = tools
        self.captureServices = capture
        self.canvasServices = canvas
        self.systemServices = system
        self.uiServices = ui
    }

    func start(isUnitTestHost: Bool) { _ = isUnitTestHost }
    func triggerCapture(_ mode: CaptureMode, overridePostActions: PostCaptureActions?) {
        triggeredCaptures.append((mode, overridePostActions))
    }
    func triggerHotkey(_ action: HotkeyAction) { _ = action }
    func handleIncomingURL(_ url: URL) { _ = url }
    func openImageFile(_ url: URL?) { openedFileURLs.append(url) }
    func openFromClipboard() { openedClipboard = true }
    func bringEditorToFront() { broughtEditorToFront = true }
    func restorePreviousPic() {}
    func goToNextPic() {}
    func showPreferences(tab: PreferencesTab?) { openedPreferencesTabs.append(tab) }
    func showLibraryPopover() {}
    func showUploadsWindow() { openedUploadsWindow = true }
    func pinImage(_ image: CGImage, scaleFactor: CGFloat, title: String?) { _ = (image, scaleFactor, title) }
    func saveRenderedImage(_ image: CGImage, metadata: CaptureMetadata, customURL: URL?) throws -> URL {
        _ = (image, metadata, customURL)
        return URL(fileURLWithPath: "/tmp/mock.png")
    }
    func saveRenderedImageAs(
        _ image: CGImage, document: ScreenshotDocument, formatOverride: ImageExportFormat?,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    ) {
        completion(.failure(JiestError.captureCancelled))
    }
    func copyRenderedImage(_ image: CGImage, scaleFactor: CGFloat) throws { _ = (image, scaleFactor) }
    func copyRenderedImageAsBase64(_ image: CGImage, scaleFactor: CGFloat) throws { _ = (image, scaleFactor) }
    func uploadRenderedImage(_ image: CGImage, metadata: CaptureMetadata) { _ = (image, metadata) }
    func performQuickOCR() { performedQuickOCR = true }
    func performOCR(on image: CGImage, region: CGRect?) { _ = (image, region) }
    func startColorPicker() {}
    func startPixelRuler() {}
    func appendCaptureToActiveEditor() { appendedCapture = true }
}

@MainActor
final class URLCommandRouterTests: XCTestCase {
    private var router: URLCommandRouter!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var store: PreferencesStore!
    private var coordinator: MockAppCoordinator!
    private var tempDir: URL!

    override func setUp() async throws {
        router = URLCommandRouter()
        suiteName = "com.jiest.tests.urlrouter.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        store = PreferencesStore(userDefaults: defaults)
        coordinator = MockAppCoordinator(preferencesStore: store)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Jiest-URLTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testParseEveryRouteAndThenActionChaining() throws {
        let cases: [(String, URLCommand)] = [
            ("jiest://show", .show),
            ("JIEST://SHOW", .show),
            ("jiest://grab/fullscreen", .grabFullscreen(then: nil)),
            ("jiest://grab/fullscreen?then=copy,save,edit,pin,thumbnail,upload", .grabFullscreen(then: [.copy, .save, .edit, .pin, .thumbnail, .upload])),
            ("jiest://grab/area?then=thumbnail", .grabArea(then: [.thumbnail])),
            ("jiest://grab/repeat?then=copy,upload", .grabRepeat(then: [.copy, .upload])),
            ("jiest://grab/window", .grabActiveWindow(then: nil)),
            ("jiest://grab/window/active?then=pin", .grabActiveWindow(then: [.pin])),
            ("jiest://grab/window/any?then=save", .grabAnyWindow(then: [.save])),
            ("jiest://grab/scrolling", .grabScrollingDown(then: nil)),
            ("jiest://grab/scrolling/reverse?then=edit", .grabScrollingUp(then: [.edit])),
            ("jiest://grab/delayed", .grabDelayed(seconds: nil, then: nil)),
            ("jiest://grab/delayed=10?then=save,copy", .grabDelayed(seconds: 10, then: [.save, .copy])),
            ("jiest://grab/delayed=0", .grabDelayed(seconds: 1, then: nil)),
            ("jiest://grab/delayed=120", .grabDelayed(seconds: 60, then: nil)),
            ("jiest://grab/append", .grabAppend(then: nil)),
            ("jiest://ocr", .ocr),
            ("jiest://load/clipboard", .loadClipboard),
            ("jiest://load/file", .loadFile(path: nil)),
            ("jiest://load/file?path=/tmp/test.png", .loadFile(path: "/tmp/test.png")),
            ("jiest://settings", .settings(tab: nil)),
            ("jiest://settings?tab=hotkeys", .settings(tab: .hotkeys)),
            ("jiest://settings?tab=save-and-export", .settings(tab: .saveAndExport)),
            ("jiest://settings/scrolling/manual/enable", .setManualScrolling(enabled: true)),
            ("jiest://settings/scrolling/manual/disable", .setManualScrolling(enabled: false)),
            ("jiest://uploads", .uploads)
        ]

        for (raw, expected) in cases {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(router.parse(url: url), expected, "Failed route: \(raw)")
        }

        // Duplicate ?then= query keys must not trap and should merge cleanly.
        let dupURL = try XCTUnwrap(URL(string: "jiest://grab/fullscreen?then=copy&then=pin"))
        XCTAssertEqual(router.parse(url: dupURL), .grabFullscreen(then: [.copy, .pin]))

        // Invalid schemes & malformed routes return nil.
        let invalidURLs = [
            "https://grab/fullscreen",
            "otherapp://show",
            "jiest://unknown",
            "jiest://grab/delayed=abc",
            "jiest://grab/window/invalid",
            "jiest://settings/scrolling/manual/toggle"
        ]
        for raw in invalidURLs {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(router.parse(url: url), "Expected nil for invalid URL: \(raw)")
        }
    }

    func testPrivacySettingsDeeplinkOpensPrivacyTab() async throws {
        store.update { $0.enableDeeplinks = true }
        let url = try XCTUnwrap(URL(string: "jiest://settings?tab=privacy"))
        let handled = await router.handle(url: url, coordinator: coordinator)
        XCTAssertTrue(handled)
        XCTAssertEqual(coordinator.openedPreferencesTabs, [.privacy])
    }

    func testDeeplinkSecurityGateBlocksWhenDisabledAndDispatchesWhenEnabled() async throws {
        // Gate disabled by default
        XCTAssertFalse(store.preferences.enableDeeplinks)

        let showURL = try XCTUnwrap(URL(string: "jiest://show"))
        let blocked = await router.handle(url: showURL, coordinator: coordinator)
        XCTAssertFalse(blocked)
        XCTAssertFalse(coordinator.broughtEditorToFront)

        // Enable deeplinks
        store.update { $0.enableDeeplinks = true }

        let handledShow = await router.handle(url: showURL, coordinator: coordinator)
        XCTAssertTrue(handledShow)
        XCTAssertTrue(coordinator.broughtEditorToFront)

        let grabURL = try XCTUnwrap(URL(string: "jiest://grab/delayed=7?then=copy,pin"))
        let handledGrab = await router.handle(url: grabURL, coordinator: coordinator)
        XCTAssertTrue(handledGrab)
        XCTAssertEqual(coordinator.triggeredCaptures.count, 1)
        XCTAssertEqual(coordinator.triggeredCaptures[0].0, .delayed(seconds: 7, target: .area))
        XCTAssertEqual(coordinator.triggeredCaptures[0].1, [.copy, .pin])

        let ocrURL = try XCTUnwrap(URL(string: "jiest://ocr"))
        let ocrHandled = await router.handle(url: ocrURL, coordinator: coordinator)
        XCTAssertTrue(ocrHandled)
        XCTAssertTrue(coordinator.performedQuickOCR)

        let clipURL = try XCTUnwrap(URL(string: "jiest://load/clipboard"))
        let clipHandled = await router.handle(url: clipURL, coordinator: coordinator)
        XCTAssertTrue(clipHandled)
        XCTAssertTrue(coordinator.openedClipboard)

        let appendURL = try XCTUnwrap(URL(string: "jiest://grab/append"))
        let appendHandled = await router.handle(url: appendURL, coordinator: coordinator)
        XCTAssertTrue(appendHandled)
        XCTAssertTrue(coordinator.appendedCapture)

        let uploadsURL = try XCTUnwrap(URL(string: "jiest://uploads"))
        let uploadsHandled = await router.handle(url: uploadsURL, coordinator: coordinator)
        XCTAssertTrue(uploadsHandled)
        XCTAssertTrue(coordinator.openedUploadsWindow)

        let settingsURL = try XCTUnwrap(URL(string: "jiest://settings?tab=advanced"))
        let settingsHandled = await router.handle(url: settingsURL, coordinator: coordinator)
        XCTAssertTrue(settingsHandled)
        XCTAssertEqual(coordinator.openedPreferencesTabs, [.advanced])

        let enableManualURL = try XCTUnwrap(URL(string: "jiest://settings/scrolling/manual/enable"))
        let enableManualHandled = await router.handle(url: enableManualURL, coordinator: coordinator)
        XCTAssertTrue(enableManualHandled)
        XCTAssertTrue(store.preferences.manualScrollingMode)

        let disableManualURL = try XCTUnwrap(URL(string: "jiest://settings/scrolling/manual/disable"))
        let disableManualHandled = await router.handle(url: disableManualURL, coordinator: coordinator)
        XCTAssertTrue(disableManualHandled)
        XCTAssertFalse(store.preferences.manualScrollingMode)

        // load/file with missing path is rejected safely
        let missingPath = tempDir.appendingPathComponent("nonexistent.png").path
        let missingFileURL = try XCTUnwrap(URL(string: "jiest://load/file?path=\(missingPath)"))
        let missingHandled = await router.handle(url: missingFileURL, coordinator: coordinator)
        XCTAssertFalse(missingHandled)

        // load/file with existing readable file succeeds
        let realFile = tempDir.appendingPathComponent("real.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: realFile)
        let realFileRoute = try XCTUnwrap(URL(string: "jiest://load/file?path=\(realFile.path)"))
        let realFileHandled = await router.handle(url: realFileRoute, coordinator: coordinator)
        XCTAssertTrue(realFileHandled)
        XCTAssertEqual(coordinator.openedFileURLs.last??.path, realFile.path)
    }
}
