import AppKit
import XCTest
@testable import Jiest

@MainActor
final class PermissionOnboardingFlowTests: XCTestCase {
    private var defaultsSuiteName: String!
    private var isolatedDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "com.jiest.tests.permissionOnboarding.\(UUID().uuidString)"
        isolatedDefaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDown() {
        isolatedDefaults.removePersistentDomain(forName: defaultsSuiteName)
        isolatedDefaults = nil
        defaultsSuiteName = nil
        super.tearDown()
    }

    func testFirstLaunchOpensPermissionSheetWhenMissingAndPersistsFlag() async {
        let spyCapture = ConfigurablePermissionCaptureService(
            status: PermissionStatus(screenRecordingGranted: false, accessibilityGranted: true)
        )
        let spyEditor = SpyPermissionEditorWindowManager()
        let coordinator = makeCoordinator(capture: spyCapture, editor: spyEditor)

        await coordinator.checkPermissionsOnFirstLaunchIfNeeded()

        XCTAssertTrue(isolatedDefaults.bool(forKey: AppCoordinator.permissionOnboardingPromptedKey))
        XCTAssertEqual(spyEditor.calls.count, 1)
        XCTAssertEqual(spyEditor.calls.first?.screenRecording, true)
        XCTAssertEqual(spyEditor.calls.first?.accessibility, false)

        // Subsequent launch should not auto-open even if permissions remain missing.
        await coordinator.checkPermissionsOnFirstLaunchIfNeeded()
        XCTAssertEqual(spyEditor.calls.count, 1)
    }

    func testFirstLaunchSkipsPermissionSheetWhenAllGrantedAndPersistsFlag() async {
        let spyCapture = ConfigurablePermissionCaptureService(
            status: PermissionStatus(screenRecordingGranted: true, accessibilityGranted: true)
        )
        let spyEditor = SpyPermissionEditorWindowManager()
        let coordinator = makeCoordinator(capture: spyCapture, editor: spyEditor)

        await coordinator.checkPermissionsOnFirstLaunchIfNeeded()

        XCTAssertTrue(isolatedDefaults.bool(forKey: AppCoordinator.permissionOnboardingPromptedKey))
        XCTAssertTrue(spyEditor.calls.isEmpty)
    }

    func testManualShowPermissionCheckSheetOpensWithLiveStatus() async throws {
        let spyCapture = ConfigurablePermissionCaptureService(
            status: PermissionStatus(screenRecordingGranted: true, accessibilityGranted: false)
        )
        let spyEditor = SpyPermissionEditorWindowManager()
        let coordinator = makeCoordinator(capture: spyCapture, editor: spyEditor)

        coordinator.showPermissionCheckSheet()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(spyEditor.calls.count, 1)
        XCTAssertEqual(spyEditor.calls.first?.screenRecording, false)
        XCTAssertEqual(spyEditor.calls.first?.accessibility, true)
    }

    func testViewModelRefreshesImmediatelyOnAppBecomeActiveAndStopsWhenAllGranted() async throws {
        let spyCapture = ConfigurablePermissionCaptureService(
            status: PermissionStatus(screenRecordingGranted: false, accessibilityGranted: false)
        )
        let spyEditor = SpyPermissionEditorWindowManager()
        let coordinator = makeCoordinator(capture: spyCapture, editor: spyEditor)
        let vm = PermissionOnboardingViewModel(
            missingScreenRecording: true,
            missingAccessibility: true,
            preferencesStore: coordinator.preferencesStore,
            coordinator: coordinator
        )

        vm.startPolling()
        XCTAssertFalse(vm.allGranted)

        spyCapture.status = PermissionStatus(screenRecordingGranted: true, accessibilityGranted: true)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(vm.screenRecordingGranted)
        XCTAssertTrue(vm.accessibilityGranted)
        XCTAssertTrue(vm.allGranted)
    }

    func testViewModelTracksScreenRecordingFlowAndManualScrollingFallback() {
        let spyCapture = ConfigurablePermissionCaptureService(
            status: PermissionStatus(screenRecordingGranted: false, accessibilityGranted: false)
        )
        let spyEditor = SpyPermissionEditorWindowManager()
        let coordinator = makeCoordinator(capture: spyCapture, editor: spyEditor)
        let vm = PermissionOnboardingViewModel(
            missingScreenRecording: true,
            missingAccessibility: true,
            preferencesStore: coordinator.preferencesStore,
            coordinator: coordinator
        )

        XCTAssertFalse(vm.hasTriggeredScreenRecordingFlow)
        XCTAssertFalse(vm.manualScrollingModeEnabled)

        vm.openScreenRecordingSettings()
        XCTAssertTrue(vm.hasTriggeredScreenRecordingFlow)

        vm.enableManualScrollingFallback()
        XCTAssertTrue(vm.manualScrollingModeEnabled)
        XCTAssertTrue(coordinator.preferencesStore.preferences.manualScrollingMode)
    }

    // MARK: - Helpers

    private func makeCoordinator(
        capture: ConfigurablePermissionCaptureService,
        editor: SpyPermissionEditorWindowManager
    ) -> AppCoordinator {
        let store = PreferencesStore(
            userDefaults: isolatedDefaults,
            storageKey: "prefs.\(UUID().uuidString)"
        )
        let tools = ToolsModule.makeServices(preferencesStore: store)
        let baseCapture = CaptureModule.makeServices(preferencesStore: store)
        let captureServices = CaptureModuleServices(
            screenCapture: capture,
            scrollingCapture: baseCapture.scrollingCapture,
            screenUtilities: baseCapture.screenUtilities
        )
        let canvasServices = CanvasModule.makeServices(preferencesStore: store, tools: tools)
        let systemServices = SystemModule.makeServices(preferencesStore: store, tools: tools)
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
private final class ConfigurablePermissionCaptureService: ScreenCaptureServicing {
    var lastCapturedRect: CGRect?
    var status: PermissionStatus

    init(status: PermissionStatus) {
        self.status = status
    }

    func checkPermissions() async -> PermissionStatus { status }
    func requestScreenRecordingPermission() async -> Bool { status.screenRecordingGranted }
    func requestAccessibilityPermission(prompt: Bool) -> Bool {
        _ = prompt
        return status.accessibilityGranted
    }
    func availableDisplays() async throws -> [DisplayInfo] { [] }
    func availableWindows(excludingSelf: Bool) async throws -> [WindowInfo] { _ = excludingSelf; return [] }
    func captureFullscreen(displayID: CGDirectDisplayID?, options: CaptureOptions) async throws -> CaptureResult { _ = (displayID, options); throw JiestError.captureCancelled }
    func captureArea(rect: CGRect?, options: CaptureOptions) async throws -> CaptureResult { _ = (rect, options); throw JiestError.captureCancelled }
    func repeatLastArea(options: CaptureOptions) async throws -> CaptureResult { _ = options; throw JiestError.captureCancelled }
    func captureActiveWindow(options: CaptureOptions) async throws -> CaptureResult { _ = options; throw JiestError.captureCancelled }
    func captureAnyWindow(windowID: CGWindowID?, options: CaptureOptions) async throws -> CaptureResult { _ = (windowID, options); throw JiestError.captureCancelled }
    func captureDelayed(seconds: Int, target: DelayedCaptureTarget, options: CaptureOptions, onTick: (@Sendable (Int) -> Void)?) async throws -> CaptureResult {
        _ = (seconds, target, options, onTick)
        throw JiestError.captureCancelled
    }
}

@MainActor
private final class SpyPermissionEditorWindowManager: EditorWindowManaging {
    var activeSession: (any CanvasSessionControlling)?
    var activeSessionID: UUID? { nil }
    var calls: [(screenRecording: Bool, accessibility: Bool)] = []

    func configure(coordinator: any AppCoordinating) { _ = coordinator }
    func openEditor(for result: CaptureResult) { _ = result }
    func openEditor(for document: ScreenshotDocument) { _ = document }
    func bringEditorToFront() {}
    func setEditorHidden(_ hidden: Bool) { _ = hidden }
    func openPreferences(initialTab: PreferencesTab?) { _ = initialTab }
    func openUploadsWindow() {}
    func showQuickPreviewThumbnail(for result: CaptureResult) { _ = result }
    func dismissQuickPreviewThumbnail() {}
    func showHUDNotification(title: String, subtitle: String?, systemImage: String?, actionTitle: String?, onAction: (@MainActor () -> Void)?) { _ = (title, subtitle, systemImage, actionTitle, onAction) }
    func showPermissionSheet(missingScreenRecording: Bool, missingAccessibility: Bool) {
        calls.append((missingScreenRecording, missingAccessibility))
    }
}
