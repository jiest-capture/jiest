import AppKit
import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class StandaloneWindowMenuTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var preferencesStore: PreferencesStore!
    private var coordinator: AppCoordinator!

    override func setUp() async throws {
        suiteName = "com.jiest.tests.ui.menus.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        preferencesStore = PreferencesStore(userDefaults: defaults)
        coordinator = AppBootstrap.makeCoordinator(preferencesStore: preferencesStore)
        coordinator.start(isUnitTestHost: true)
        StandaloneWindowPolicy.shared.resetForTesting()
    }

    override func tearDown() async throws {
        StandaloneWindowPolicy.shared.resetForTesting()
        if let manager = coordinator.uiServices.editorWindows as? EditorWindowManager {
            manager.activeEditorController?.close()
            manager.preferencesController?.close()
            manager.uploadsController?.close()
            manager.permissionController?.close()
        }
        defaults.removePersistentDomain(forName: suiteName)
        coordinator = nil
        preferencesStore = nil
        defaults = nil
        suiteName = nil
    }

    // MARK: - 1. StandaloneWindowPolicy

    func testStandaloneWindowPolicyLifecycleAndZeroFlicker() {
        var transitions: [NSApplication.ActivationPolicy] = []
        let policy = StandaloneWindowPolicy(
            downgradeDelay: .zero,
            isUnitTestHost: { true }
        )
        policy.onPolicyChange = { transitions.append($0) }

        XCTAssertEqual(policy.desiredActivationPolicy, .accessory)
        XCTAssertEqual(policy.trackedWindowCount, 0)

        let windowA = makeHeadlessWindow(title: "Editor")
        let windowB = makeHeadlessWindow(title: "Preferences")

        policy.registerWindow(windowA, kind: .editor)
        XCTAssertEqual(policy.desiredActivationPolicy, .regular)
        XCTAssertEqual(policy.trackedWindowCount, 1)

        policy.registerWindow(windowB, kind: .preferences)
        XCTAssertEqual(policy.desiredActivationPolicy, .regular)
        XCTAssertEqual(policy.trackedWindowCount, 2)

        // Closing one while another remains keeps `.regular` (zero Dock flicker).
        policy.unregisterWindow(windowA, debounce: false)
        XCTAssertEqual(policy.desiredActivationPolicy, .regular)
        XCTAssertEqual(policy.trackedWindowCount, 1)

        // Closing the final window transitions back to `.accessory`.
        policy.unregisterWindow(windowB, debounce: false)
        XCTAssertEqual(policy.desiredActivationPolicy, .accessory)
        XCTAssertEqual(policy.trackedWindowCount, 0)

        XCTAssertEqual(transitions, [.regular, .accessory])
    }

    func testStandaloneWindowPolicyIgnoresDuplicateRegistration() {
        let policy = StandaloneWindowPolicy(
            downgradeDelay: .zero,
            isUnitTestHost: { true }
        )
        let windowA = makeHeadlessWindow(title: "Preferences")

        policy.registerWindow(windowA, kind: .preferences)
        policy.registerWindow(windowA, kind: .preferences)

        XCTAssertEqual(policy.desiredActivationPolicy, .regular)
        XCTAssertEqual(policy.trackedWindowCount, 1)

        policy.unregisterWindow(windowA, debounce: false)
        XCTAssertEqual(policy.desiredActivationPolicy, .accessory)
        XCTAssertEqual(policy.trackedWindowCount, 0)
    }

    func testPresentStandaloneWindowWaitsForRegularPromotionBeforeOrderingFrontFromForeignFullScreenSpace() async throws {
        let spaceCenter = NotificationCenter()
        var events: [String] = []
        var runningRegular = false
        var foreignFullScreen = true
        var windowVisible = false
        var windowOnActiveSpace = false

        let policy = StandaloneWindowPolicy(
            downgradeDelay: .zero,
            promotionSettleTimeout: .milliseconds(300),
            desktopPromotionSettleTimeout: .milliseconds(80),
            spaceAlignmentCheckDelays: [],
            spaceAlignmentGuardDuration: .milliseconds(500),
            isUnitTestHost: { false },
            systemPolicyApplier: { events.append("policy:\($0.rawValue)") },
            isRunningApplicationRegular: { runningRegular },
            isApplicationActive: { true },
            isFrontmostAppDesktopFallback: { true },
            activateApplication: { events.append("activate") },
            isForeignFullScreenSpaceActive: { _ in foreignFullScreen },
            isWindowVisible: { _ in windowVisible },
            isWindowOnActiveSpace: { _ in windowOnActiveSpace },
            isWindowFullScreen: { _ in false },
            orderWindowOut: { _ in
                windowVisible = false
                events.append("orderOut")
            },
            orderWindowFront: { _ in
                windowVisible = true
                events.append("orderFront")
            },
            spaceNotificationCenter: spaceCenter
        )

        let window = makeHeadlessWindow(title: "Preferences")
        policy.prepareForRegularPresentation()
        policy.presentStandaloneWindow(
            window,
            kind: .preferences,
            installMenu: { events.append("menu") },
            afterOrderFront: { events.append("afterFront") }
        )

        // Policy promoted synchronously, but window must NOT order front while still mid-promotion on foreign fullscreen Space.
        XCTAssertTrue(events.contains("policy:\(NSApplication.ActivationPolicy.regular.rawValue)"))
        XCTAssertFalse(events.contains("orderFront"))

        // Simulate WindowServer completing `.regular` promotion and sliding to Desktop 1.
        runningRegular = true
        foreignFullScreen = false
        windowOnActiveSpace = true
        spaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        try await waitUntil { events.contains("orderFront") && events.contains("afterFront") }

        let policyIdx = try XCTUnwrap(events.firstIndex(of: "policy:\(NSApplication.ActivationPolicy.regular.rawValue)"))
        let orderFrontIdx = try XCTUnwrap(events.firstIndex(of: "orderFront"))
        XCTAssertLessThan(policyIdx, orderFrontIdx)
        XCTAssertFalse(events.contains("orderOut"), "Already on active Desktop Space; should not re-home.")
    }

    func testPresentStandaloneWindowRehomesStrandedWindowWhenSpaceSlidesToDesktop() async throws {
        let spaceCenter = NotificationCenter()
        var events: [String] = []
        var foreignFullScreen = true
        var windowVisible = true
        var windowOnActiveSpace = true
        var sawMoveToActiveSpaceOnRehome = false

        let policy = StandaloneWindowPolicy(
            downgradeDelay: .zero,
            promotionSettleTimeout: .zero,
            desktopPromotionSettleTimeout: .zero,
            spaceAlignmentCheckDelays: [],
            spaceAlignmentGuardDuration: .milliseconds(800),
            isUnitTestHost: { false },
            systemPolicyApplier: { _ in },
            isRunningApplicationRegular: { true },
            isApplicationActive: { false },
            isFrontmostAppDesktopFallback: { true },
            activateApplication: { events.append("activate") },
            isForeignFullScreenSpaceActive: { _ in foreignFullScreen },
            isWindowVisible: { _ in windowVisible },
            isWindowOnActiveSpace: { _ in windowOnActiveSpace },
            isWindowFullScreen: { _ in false },
            orderWindowOut: { _ in
                windowVisible = false
                events.append("orderOut")
            },
            orderWindowFront: { win in
                windowVisible = true
                if win.collectionBehavior.contains(.moveToActiveSpace) {
                    sawMoveToActiveSpaceOnRehome = true
                }
                events.append("orderFront")
            },
            spaceNotificationCenter: spaceCenter
        )

        let window = makeHeadlessWindow(title: "Editor")
        window.collectionBehavior = [.fullScreenPrimary]
        policy.registerWindow(window, kind: .editor)

        policy.presentStandaloneWindow(
            window,
            kind: .editor,
            installMenu: { events.append("menu") },
            afterOrderFront: { events.append("afterFront") }
        )

        XCTAssertEqual(events.filter { $0 == "orderFront" }.count, 1)
        XCTAssertFalse(events.contains("orderOut"))

        // Simulate macOS sliding from foreign fullscreen Space -> Desktop 1 while leaving the window behind.
        foreignFullScreen = false
        windowOnActiveSpace = false
        spaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        XCTAssertEqual(events.filter { $0 == "orderOut" }.count, 1)
        XCTAssertEqual(events.filter { $0 == "orderFront" }.count, 2)
        XCTAssertTrue(sawMoveToActiveSpaceOnRehome)

        // Next RunLoop tick restores original collectionBehavior without `.moveToActiveSpace`.
        try await waitUntil { !window.collectionBehavior.contains(.moveToActiveSpace) }
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenPrimary))
    }

    func testPresentStandaloneWindowNeverRehomesNativeFullScreenWindow() async throws {
        let spaceCenter = NotificationCenter()
        var orderOutCount = 0

        let policy = StandaloneWindowPolicy(
            downgradeDelay: .zero,
            promotionSettleTimeout: .zero,
            desktopPromotionSettleTimeout: .zero,
            spaceAlignmentCheckDelays: [],
            spaceAlignmentGuardDuration: .milliseconds(400),
            isUnitTestHost: { false },
            systemPolicyApplier: { _ in },
            isRunningApplicationRegular: { true },
            isApplicationActive: { true },
            isFrontmostAppDesktopFallback: { true },
            activateApplication: {},
            isForeignFullScreenSpaceActive: { _ in false },
            isWindowVisible: { _ in true },
            isWindowOnActiveSpace: { _ in false },
            isWindowFullScreen: { _ in true },
            orderWindowOut: { _ in orderOutCount += 1 },
            orderWindowFront: { _ in },
            spaceNotificationCenter: spaceCenter
        )

        let window = makeHeadlessWindow(title: "FullScreen Editor")
        window.collectionBehavior = [.fullScreenPrimary]
        policy.registerWindow(window, kind: .editor)

        policy.presentStandaloneWindow(window, kind: .editor, installMenu: {})
        spaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(orderOutCount, 0)
        XCTAssertFalse(window.collectionBehavior.contains(.moveToActiveSpace))
    }

    func testReopeningClosedWindowOnDesktopTemporarilyUsesMoveToActiveSpace() async throws {
        var sawMoveToActiveSpace = false
        var orderOutCount = 0

        let policy = StandaloneWindowPolicy(
            downgradeDelay: .zero,
            promotionSettleTimeout: .zero,
            desktopPromotionSettleTimeout: .zero,
            spaceAlignmentCheckDelays: [],
            spaceAlignmentGuardDuration: .zero,
            isUnitTestHost: { false },
            systemPolicyApplier: { _ in },
            isRunningApplicationRegular: { true },
            isApplicationActive: { true },
            isFrontmostAppDesktopFallback: { true },
            activateApplication: {},
            isForeignFullScreenSpaceActive: { _ in false },
            isWindowVisible: { _ in false },
            isWindowOnActiveSpace: { _ in false },
            isWindowFullScreen: { _ in false },
            orderWindowOut: { _ in orderOutCount += 1 },
            orderWindowFront: { win in
                sawMoveToActiveSpace = win.collectionBehavior.contains(.moveToActiveSpace)
            }
        )

        let window = makeHeadlessWindow(title: "Reused Preferences")
        policy.registerWindow(window, kind: .preferences)
        policy.presentStandaloneWindow(window, kind: .preferences, installMenu: {})

        XCTAssertEqual(orderOutCount, 0)
        XCTAssertTrue(sawMoveToActiveSpace)
        try await waitUntil { !window.collectionBehavior.contains(.moveToActiveSpace) }
    }

    func testUnregisteringWindowBeforePromotionSettlesCancelsOrderingFront() async throws {
        var orderFrontCount = 0
        let policy = StandaloneWindowPolicy(
            downgradeDelay: .zero,
            promotionSettleTimeout: .milliseconds(120),
            desktopPromotionSettleTimeout: .milliseconds(120),
            spaceAlignmentCheckDelays: [],
            spaceAlignmentGuardDuration: .zero,
            isUnitTestHost: { false },
            systemPolicyApplier: { _ in },
            isRunningApplicationRegular: { false },
            isApplicationActive: { true },
            isFrontmostAppDesktopFallback: { true },
            activateApplication: {},
            isForeignFullScreenSpaceActive: { _ in true },
            isWindowVisible: { _ in false },
            isWindowOnActiveSpace: { _ in false },
            isWindowFullScreen: { _ in false },
            orderWindowOut: { _ in },
            orderWindowFront: { _ in orderFrontCount += 1 }
        )

        let window = makeHeadlessWindow(title: "Closing Preferences")
        policy.presentStandaloneWindow(window, kind: .preferences, installMenu: {})
        policy.unregisterWindow(window, debounce: false)

        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(orderFrontCount, 0)
        XCTAssertEqual(policy.appliedActivationPolicy, .accessory)
    }

    func testApplicationReopenOpensStandaloneWindowEvenWhenFlagTrueAndPreservesOpenPreferences() throws {
        let delegate = AppDelegate()
        delegate.bootstrap(with: coordinator, isUnitTestHost: true)
        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)

        // 1. Even if AppKit reports hasVisibleWindows=true (e.g. from a floating pinned/HUD panel),
        //    reopen still opens Preferences when zero standalone windows are open.
        XCTAssertNil(manager.preferencesController)
        let shouldRunDefault1 = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true)
        XCTAssertFalse(shouldRunDefault1)
        let prefsController = try XCTUnwrap(manager.preferencesController)
        XCTAssertTrue(prefsController.isOpenForReopen)

        // 2. When Preferences is already open on a non-general tab, reopening via Spotlight/Alfred
        //    focuses it directly without resetting the active tab or opening a different window.
        prefsController.viewModel.selectedTab = .hotkeys
        let shouldRunDefault2 = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true)
        XCTAssertFalse(shouldRunDefault2)
        XCTAssertEqual(prefsController.viewModel.selectedTab, .hotkeys)
        XCTAssertTrue(manager.editorControllers.isEmpty)

        // 3. After closing Preferences, reopening opens Preferences again (no last capture).
        prefsController.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: prefsController.window))
        XCTAssertFalse(prefsController.isOpenForReopen)
        let shouldRunDefault3 = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        XCTAssertFalse(shouldRunDefault3)
        XCTAssertTrue(prefsController.isOpenForReopen)
        XCTAssertEqual(prefsController.viewModel.selectedTab, .general)
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    // MARK: - 2. PreferencesMainMenuBuilder

    func testPreferencesMainMenuStructureViewTabsAndEditResponderChain() throws {
        let previousLanguage = LocalizationManager.shared.preferredLanguage
        defer { LocalizationManager.shared.apply(language: previousLanguage) }
        LocalizationManager.shared.apply(language: .english)

        coordinator.uiServices.editorWindows.openPreferences(initialTab: .general)
        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let prefsController = try XCTUnwrap(manager.preferencesController)

        let menu = PreferencesMainMenuBuilder.buildMainMenu(target: prefsController)
        XCTAssertEqual(menu.items.map(\.title), ["Jiest", "Edit", "View", "Window"])
        assertNoBareUnmodifiedSingleKeyEquivalents(in: menu, context: "PreferencesMainMenuBuilder")

        // Edit menu uses responder chain (target == nil)
        let editSubmenu = try XCTUnwrap(menu.item(withTitle: "Edit")?.submenu)
        for action in [Selector(("cut:")), Selector(("copy:")), Selector(("paste:")), Selector(("selectAll:"))] {
            let item = try XCTUnwrap(editSubmenu.items.first { $0.action == action })
            XCTAssertNil(item.target, "Edit item '\(item.title)' must route through responder chain.")
        }

        // View menu contains all PreferencesTab cases and validates active tab checkmark
        let viewSubmenu = try XCTUnwrap(menu.item(withTitle: "View")?.submenu)
        XCTAssertEqual(viewSubmenu.items.count, PreferencesTab.allCases.count)
        let rawValues = viewSubmenu.items.compactMap { $0.representedObject as? String }
        XCTAssertEqual(Set(rawValues), Set(PreferencesTab.allCases.map(\.rawValue)))

        for activeTab in PreferencesTab.allCases {
            prefsController.viewModel.selectedTab = activeTab
            for item in viewSubmenu.items {
                XCTAssertTrue(prefsController.validateMenuItem(item))
                let isActive = (item.representedObject as? String) == activeTab.rawValue
                XCTAssertEqual(item.state, isActive ? .on : .off)
            }
            XCTAssertEqual(viewSubmenu.items.filter { $0.state == .on }.count, 1)
        }
    }

    // MARK: - 3. EditorMainMenuBuilder

    func testEditorMainMenuIncludesWindowMenuWithoutBareKeys() throws {
        let previousLanguage = LocalizationManager.shared.preferredLanguage
        defer { LocalizationManager.shared.apply(language: previousLanguage) }
        LocalizationManager.shared.apply(language: .english)

        let img = makeTestImage(width: 320, height: 200)
        coordinator.uiServices.editorWindows.openEditor(for: CaptureResult(image: img, scaleFactor: 2.0))
        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let controller = try XCTUnwrap(manager.activeEditorController)

        let menu = EditorMainMenuBuilder.buildMainMenu(target: controller)
        let windowSubmenu = try XCTUnwrap(menu.items.first { $0.submenu?.title == "Window" }?.submenu)
        let titles = windowSubmenu.items.filter { !$0.isSeparatorItem }.map(\.title)

        for expected in [
            L10n.tr("main_menu.window.minimize"),
            L10n.tr("main_menu.window.zoom"),
            L10n.tr("main_menu.window.show_editor"),
            L10n.tr("main_menu.app.preferences"),
            L10n.tr("main_menu.window.library"),
            L10n.tr("main_menu.window.uploads"),
            L10n.tr("main_menu.window.permissions"),
            L10n.tr("main_menu.window.bring_all_to_front")
        ] {
            XCTAssertTrue(titles.contains(expected), "Missing '\(expected)' in Editor Window menu: \(titles)")
        }

        let minimizeItem = try XCTUnwrap(windowSubmenu.items.first { $0.title == L10n.tr("main_menu.window.minimize") })
        XCTAssertEqual(minimizeItem.keyEquivalent, "m")
        XCTAssertEqual(minimizeItem.keyEquivalentModifierMask, [.command])

        assertNoBareUnmodifiedSingleKeyEquivalents(in: menu, context: "EditorMainMenuBuilder")
    }

    // MARK: - 4. AppMainMenuBuilder

    func testAppMainMenuStructureAndShortcuts() throws {
        let previousLanguage = LocalizationManager.shared.preferredLanguage
        defer { LocalizationManager.shared.apply(language: previousLanguage) }
        LocalizationManager.shared.apply(language: .english)

        let menu = AppMainMenuBuilder.buildMainMenu(coordinator: coordinator)
        XCTAssertEqual(menu.items.map(\.title), ["Jiest", "Edit", "Window"])
        assertNoBareUnmodifiedSingleKeyEquivalents(in: menu, context: "AppMainMenuBuilder")
    }

    // MARK: - 5. Trilingual Localization (en / zh-Hans / zh-Hant)

    func testMainMenuBuildersLocalizeViewAndWindowTitles() throws {
        let previousLanguage = LocalizationManager.shared.preferredLanguage
        defer { LocalizationManager.shared.apply(language: previousLanguage) }

        let img = makeTestImage(width: 320, height: 200)
        coordinator.uiServices.editorWindows.openEditor(for: CaptureResult(image: img, scaleFactor: 2.0))
        coordinator.uiServices.editorWindows.openPreferences(initialTab: .general)
        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let editorController = try XCTUnwrap(manager.activeEditorController)
        let prefsController = try XCTUnwrap(manager.preferencesController)

        let cases: [(lang: AppLanguage, viewTitle: String, windowTitle: String)] = [
            (.english, "View", "Window"),
            (.simplifiedChinese, "显示", "窗口"),
            (.traditionalChinese, "顯示方式", "視窗")
        ]

        for c in cases {
            LocalizationManager.shared.apply(language: c.lang)

            let prefsMenu = PreferencesMainMenuBuilder.buildMainMenu(target: prefsController)
            XCTAssertNotNil(prefsMenu.items.first { $0.submenu?.title == c.viewTitle })
            XCTAssertNotNil(prefsMenu.items.first { $0.submenu?.title == c.windowTitle })

            let editorMenu = EditorMainMenuBuilder.buildMainMenu(target: editorController)
            XCTAssertNotNil(editorMenu.items.first { $0.submenu?.title == c.windowTitle })

            let appMenu = AppMainMenuBuilder.buildMainMenu(coordinator: coordinator)
            XCTAssertNotNil(appMenu.items.first { $0.submenu?.title == c.windowTitle })
        }
    }

    // MARK: - Helpers

    private func makeHeadlessWindow(title: String) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.title = title
        window.isReleasedWhenClosed = false
        return window
    }

    private func makeTestImage(width: Int, height: Int) -> CGImage {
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
        return ctx.makeImage()!
    }

    private func assertNoBareUnmodifiedSingleKeyEquivalents(
        in menu: NSMenu,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for item in menu.items {
            guard let submenu = item.submenu else { continue }
            for sub in submenu.items where !sub.keyEquivalent.isEmpty {
                XCTAssertFalse(
                    sub.keyEquivalentModifierMask.isEmpty,
                    "\(context): '\(sub.title)' in '\(submenu.title)' must not register bare keyEquivalent '\(sub.keyEquivalent)'.",
                    file: file,
                    line: line
                )
            }
        }
    }
}
