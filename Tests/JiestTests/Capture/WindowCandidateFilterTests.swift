import CoreGraphics
import Foundation
import XCTest
@testable import Jiest

@MainActor
final class WindowCandidateFilterTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "com.jiest.tests.windowfilter.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
    }

    /// Regression test for the reported bug on macOS 26 Tahoe:
    /// On a Desktop Space coexisting with N non-maximized normal windows, `com.apple.dock` ("程序坞")
    /// owns a full-display window at `kCGWindowLayer = 20` above all `layer = 0` app windows.
    /// Filtering must strip Dock and all system shell containers so every normal window can be hovered and picked.
    func testDesktopWithNonMaximizedWindowsNeverSelectsFullDisplayDockOrSystemContainers() {
        let primary = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            backingScaleFactor: 2.0,
            isMain: true
        )

        // Exact front-to-back WindowServer ordering observed on macOS 26 Tahoe Desktop Space:
        let menubar = WindowInfo(
            windowID: 10,
            title: "Menubar",
            ownerName: "Window Server",
            ownerPID: 150,
            bundleIdentifier: nil,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 38),
            layer: 24
        )
        let statusItem = WindowInfo(
            windowID: 11,
            title: "",
            ownerName: "控制中心",
            ownerPID: 420,
            bundleIdentifier: "com.apple.controlcenter",
            frame: CGRect(x: 1380, y: 0, width: 34, height: 38),
            layer: 25
        )
        let notificationCanvas = WindowInfo(
            windowID: 12,
            title: "",
            ownerName: "通知中心",
            ownerPID: 430,
            bundleIdentifier: "com.apple.notificationcenterui",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            layer: 20
        )
        let fullScreenDock = WindowInfo(
            windowID: 13,
            title: "Dock",
            ownerName: "程序坞",
            ownerPID: 410,
            bundleIdentifier: "com.apple.dock",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            layer: 20
        )
        let stageManagerShield = WindowInfo(
            windowID: 14,
            title: "",
            ownerName: "WindowManager",
            ownerPID: 440,
            bundleIdentifier: "com.apple.WindowManager",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            layer: 18
        )
        let wallpaperAgent = WindowInfo(
            windowID: 15,
            title: "",
            ownerName: "墙纸",
            ownerPID: 450,
            bundleIdentifier: "com.apple.wallpaper.agent",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            layer: 0
        )

        // 3 overlapping non-maximized user windows on the Desktop:
        let chromeWin = WindowInfo(
            windowID: 201,
            title: "GitHub - jiest",
            ownerName: "Google Chrome",
            ownerPID: 5001,
            bundleIdentifier: "com.google.Chrome",
            frame: CGRect(x: 100, y: 90, width: 820, height: 600),
            layer: 0
        )
        let terminalWin = WindowInfo(
            windowID: 202,
            title: "zsh",
            ownerName: "Terminal",
            ownerPID: 5002,
            bundleIdentifier: "com.apple.Terminal",
            frame: CGRect(x: 560, y: 240, width: 760, height: 520),
            layer: 0
        )
        let finderWin = WindowInfo(
            windowID: 203,
            title: "Downloads",
            ownerName: "访达",
            ownerPID: 5003,
            bundleIdentifier: "com.apple.finder",
            frame: CGRect(x: 60, y: 420, width: 620, height: 460),
            layer: 0
        )

        let rawWindows = [
            menubar,
            statusItem,
            notificationCanvas,
            fullScreenDock,
            stageManagerShield,
            wallpaperAgent,
            chromeWin,
            terminalWin,
            finderWin
        ]

        let filtered = WindowCandidateFilter.filter(
            rawWindows,
            displays: [primary],
            excludingSelf: true,
            selfPID: 9999
        )

        XCTAssertEqual(filtered.map(\.windowID), [CGWindowID(201), 202, 203])

        // Verify WindowPickerOverlayCoordinator hover & overlap cycling across the desktop:
        let coordinator = WindowPickerOverlayCoordinator(
            displays: [],
            windows: rawWindows,
            primaryDisplayHeight: 982,
            initialMouseQuartz: CGPoint(x: 220, y: 180),
            selfPID: 9999
        )
        // Inside Chrome only
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 201)

        // Overlap region of Chrome (front) & Terminal (middle) -> selects frontmost Chrome
        coordinator.updateHover(at: CGPoint(x: 650, y: 350), promoteDisplayFocus: false)
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 201)

        // Tab cycles to underlying Terminal window at the same point
        coordinator.cycleOverlappingWindows()
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 202)

        // Moving into Terminal-only region selects Terminal
        coordinator.updateHover(at: CGPoint(x: 1100, y: 450), promoteDisplayFocus: false)
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 202)

        // Moving into Finder-only region selects Finder
        coordinator.updateHover(at: CGPoint(x: 120, y: 780), promoteDisplayFocus: false)
        XCTAssertEqual(coordinator.hoveredWindow?.windowID, 203)

        // Moving onto bare Desktop wallpaper selects nil (NEVER "程序坞")
        coordinator.updateHover(at: CGPoint(x: 1450, y: 920), promoteDisplayFocus: false)
        XCTAssertNil(coordinator.hoveredWindow)
    }

    func testPreservesOpenMenusPopoversFloatingPalettesAndMaximizedRegularApps() {
        let primary = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScaleFactor: 2.0,
            isMain: true
        )
        let secondaryAbove = DisplayInfo(
            displayID: 2,
            frame: CGRect(x: 1440, y: -540, width: 2560, height: 1440),
            backingScaleFactor: 2.0,
            isMain: false
        )

        // Secondary display status item at top edge y = -540 -> excluded
        let secondaryStatusIcon = WindowInfo(
            windowID: 301,
            title: "",
            ownerName: "SystemUIServer",
            ownerPID: 310,
            bundleIdentifier: "com.apple.systemuiserver",
            frame: CGRect(x: 3800, y: -540, width: 30, height: 24),
            layer: 25
        )
        // Third-party `.accessory` menu-bar dimmer overlay spanning entire secondary display at layer 3 -> excluded
        let dimmerOverlay = WindowInfo(
            windowID: 302,
            title: "",
            ownerName: "ScreenDimmer",
            ownerPID: 6100,
            bundleIdentifier: "com.example.screendimmer",
            frame: CGRect(x: 1440, y: -540, width: 2560, height: 1440),
            layer: 3
        )
        // Open Control Center popover (320 x 410) -> KEPT
        let controlCenterPopover = WindowInfo(
            windowID: 303,
            title: "Control Center",
            ownerName: "控制中心",
            ownerPID: 420,
            bundleIdentifier: "com.apple.controlcenter",
            frame: CGRect(x: 1100, y: 38, width: 320, height: 410),
            layer: 25
        )
        // Open Spotlight search bar (680 x 430) -> KEPT
        let spotlightSearch = WindowInfo(
            windowID: 304,
            title: "Spotlight",
            ownerName: "聚焦",
            ownerPID: 425,
            bundleIdentifier: "com.apple.Spotlight",
            frame: CGRect(x: 380, y: 180, width: 680, height: 430),
            layer: 23
        )
        // Open app context menu (layer 101) -> KEPT
        let contextMenu = WindowInfo(
            windowID: 305,
            title: "",
            ownerName: "Xcode",
            ownerPID: 7001,
            bundleIdentifier: "com.apple.dt.Xcode",
            frame: CGRect(x: 300, y: 260, width: 220, height: 280),
            layer: 101
        )
        // Floating inspector palette (layer 3) -> KEPT
        let floatingPalette = WindowInfo(
            windowID: 306,
            title: "Colors",
            ownerName: "Xcode",
            ownerPID: 7001,
            bundleIdentifier: "com.apple.dt.Xcode",
            frame: CGRect(x: 80, y: 120, width: 240, height: 320),
            layer: 3
        )
        // Maximized / Fullscreen regular app window on secondary display (layer 0, 100% display size) -> KEPT
        let fullscreenSafari = WindowInfo(
            windowID: 307,
            title: "Apple Developer Documentation",
            ownerName: "Safari",
            ownerPID: 7002,
            bundleIdentifier: "com.apple.Safari",
            frame: CGRect(x: 1440, y: -540, width: 2560, height: 1440),
            layer: 0
        )

        let filtered = WindowCandidateFilter.filter(
            [
                secondaryStatusIcon,
                dimmerOverlay,
                controlCenterPopover,
                spotlightSearch,
                contextMenu,
                floatingPalette,
                fullscreenSafari
            ],
            displays: [primary, secondaryAbove],
            excludingSelf: true,
            selfPID: 9999,
            isNonRegularProcess: { win in
                win.bundleIdentifier == "com.example.screendimmer"
            }
        )

        XCTAssertEqual(filtered.map(\.windowID), [CGWindowID(303), 304, 305, 306, 307])
    }

    func testMergeAndFilterDropsUnshareableCGWindowsAndRejectedTransparentSCWindows() {
        let display = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScaleFactor: 2.0,
            isMain: true
        )

        // Window 401 is in CGWindowList ONLY (omitted by SCShareableContent as unshareable ghost surface).
        let unshareableGhost = WindowInfo(
            windowID: 401,
            title: "",
            ownerName: "SomeDaemon",
            ownerPID: 8100,
            bundleIdentifier: "com.example.daemon",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            layer: 5
        )
        // Window 402 is in BOTH CGWindowList and SCShareableContent (frontmost normal window).
        let cgFrontApp = WindowInfo(
            windowID: 402,
            title: "",
            ownerName: "Notes",
            ownerPID: 8200,
            bundleIdentifier: "com.apple.Notes",
            frame: CGRect(x: 100, y: 100, width: 600, height: 450),
            layer: 0
        )
        let scFrontApp = WindowInfo(
            windowID: 402,
            title: "Release Checklist",
            ownerName: "Notes",
            ownerPID: 8200,
            bundleIdentifier: nil,
            frame: CGRect(x: 100, y: 100, width: 600, height: 450),
            layer: 0
        )
        // Window 403 is in SCShareableContent (which lacks alpha metadata) but was explicitly rejected
        // by CGWindowList because `kCGWindowAlpha == 0.0`!
        let scInvisibleOverlay = WindowInfo(
            windowID: 403,
            title: "Invisible Hit Shield",
            ownerName: "Helper",
            ownerPID: 8300,
            bundleIdentifier: "com.example.helper",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            layer: 0
        )
        // Window 404 is Dock full-screen window present in BOTH lists -> must still be filtered out!
        let dockWin = WindowInfo(
            windowID: 404,
            title: "Dock",
            ownerName: "程序坞",
            ownerPID: 410,
            bundleIdentifier: "com.apple.dock",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            layer: 20
        )

        let merged = WindowCandidateFilter.mergeAndFilter(
            cgWindows: [dockWin, unshareableGhost, cgFrontApp],
            rejectedCGWindowIDs: [403],
            scWindows: [scFrontApp, scInvisibleOverlay, dockWin],
            displays: [display],
            excludingSelf: true,
            selfPID: 9999
        )

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.windowID, 402)
        // Enriched title from ScreenCaptureKit + fallback bundleIdentifier from CGWindowList
        XCTAssertEqual(merged.first?.title, "Release Checklist")
        XCTAssertEqual(merged.first?.bundleIdentifier, "com.apple.Notes")
    }

    func testActiveWindowCaptureIgnoresDockWhenDesktopHasOnlyBackgroundWindows() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let backend = MockScreenCaptureBackend()
        let display = DisplayInfo(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            backingScaleFactor: 2.0,
            isMain: true
        )
        backend.displays = [display]
        // Simulate Finder frontmost with 0 open Finder windows while Dock + Notes window are on screen
        backend.frontmostPID = 5555

        let dockWin = WindowInfo(
            windowID: 501,
            title: "Dock",
            ownerName: "程序坞",
            ownerPID: 410,
            bundleIdentifier: "com.apple.dock",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            layer: 20
        )
        let notesWin = WindowInfo(
            windowID: 502,
            title: "Todo",
            ownerName: "Notes",
            ownerPID: 8000,
            bundleIdentifier: "com.apple.Notes",
            frame: CGRect(x: 180, y: 140, width: 520, height: 380),
            layer: 0
        )

        backend.windows = [dockWin, notesWin]
        let rawImg = CaptureTestFixtures.makeWindowWithShadowImage(bodyWidth: 200, bodyHeight: 140, shadowMargin: 20)
        backend.windowImages = [501: rawImg, 502: rawImg]

        let service = ScreenCaptureService(
            preferencesStore: store,
            backend: backend,
            userDefaults: defaults,
            presentInteractiveUI: false
        )

        let exposed = try await service.availableWindows(excludingSelf: true)
        XCTAssertEqual(exposed.map(\.windowID), [CGWindowID(502)])

        let captured = try await service.captureActiveWindow(options: CaptureOptions())
        XCTAssertEqual(backend.recordedWindowCaptures.last?.windowID, 502)
        XCTAssertEqual(captured.metadata.sourceAppName, "Notes")
    }
}
