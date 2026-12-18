import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class UIModuleAndEditorTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var preferencesStore: PreferencesStore!
    private var coordinator: AppCoordinator!

    override func setUp() async throws {
        suiteName = "com.jiest.tests.ui.editor.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        preferencesStore = PreferencesStore(userDefaults: defaults)
        coordinator = AppBootstrap.makeCoordinator(preferencesStore: preferencesStore)
        coordinator.start(isUnitTestHost: true)
    }

    override func tearDown() async throws {
        coordinator.uiServices.pinnedWindows.closeAllPinnedWindows()
        coordinator.uiServices.editorWindows.dismissQuickPreviewThumbnail()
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

    private func makeTestImage(width: Int = 200, height: Int = 120, color: BSColor = .annotationBlue) -> CGImage {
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

    // MARK: - Editor Window Creation & Headless Lifecycle

    func testEditorWindowCreationAndSessionLifecycle() throws {
        let img = makeTestImage(width: 400, height: 240)
        let result = CaptureResult(
            image: img,
            scaleFactor: 2.0,
            metadata: CaptureMetadata(mode: .area, sourceWindowTitle: "Test Capture", backingScaleFactor: 2.0)
        )

        coordinator.uiServices.editorWindows.openEditor(for: result)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        XCTAssertEqual(manager.activeSessionID, result.id)
        let controller = try XCTUnwrap(manager.activeEditorController)
        XCTAssertNotNil(controller.window)
        XCTAssertEqual(controller.window?.title, L10n.tr("app.editor_title_with_name", "Test Capture"))
        XCTAssertEqual(controller.window?.level, .normal)

        // Toggle Always on Top updates NSWindow.level live
        controller.viewModel.toggleAlwaysOnTop()
        XCTAssertTrue(preferencesStore.preferences.mainWindowAlwaysOnTop)
        XCTAssertEqual(controller.window?.level, .floating)

        // Larger window sizing produces larger frame than default
        let normalFrame = EditorWindowController.computeInitialFrame(for: controller.session.document, largerWindow: false)
        let largerFrame = EditorWindowController.computeInitialFrame(for: controller.session.document, largerWindow: true)
        XCTAssertGreaterThanOrEqual(largerFrame.width, normalFrame.width)
        XCTAssertGreaterThanOrEqual(largerFrame.height, normalFrame.height)
    }

    // MARK: - Sub-Toolbar, Style Mutations, Contrast Checker & Resize Logic

    func testEditorViewModelToolsStyleContrastAndResize() throws {
        let img = makeTestImage(width: 400, height: 200)
        let doc = ScreenshotDocument(baseImage: img, scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let vm = try XCTUnwrap(manager.activeEditorController?.viewModel)

        // Default select tool hides sub-toolbar; selecting arrow shows it
        XCTAssertEqual(vm.activeTool, .select)
        XCTAssertFalse(vm.shouldShowSubToolbar)

        vm.selectTool(.arrow)
        XCTAssertTrue(vm.shouldShowSubToolbar)
        XCTAssertEqual(vm.subToolbarContextTool, .arrow)

        // Update style propagates to session + preferences
        vm.updateStyle {
            $0.arrowType = .double
            $0.isHandDrawn = true
            $0.sizeLevel = 5.0
            $0.strokeColor = .annotationGreen
        }
        XCTAssertEqual(vm.session.currentStyle.arrowType, .double)
        XCTAssertTrue(vm.session.currentStyle.isHandDrawn)
        XCTAssertEqual(vm.session.currentStyle.sizeLevel, 5.0)
        XCTAssertEqual(preferencesStore.preferences.defaultAnnotationStyle.strokeColor, .annotationGreen)

        // Conceal intensity and Spotlight dimness clamping (1...9)
        vm.selectTool(.conceal)
        vm.setConcealIntensity(8)
        XCTAssertEqual(vm.style.concealIntensity, 8)
        vm.setConcealIntensity(99)
        XCTAssertEqual(vm.style.concealIntensity, 9)

        vm.selectTool(.spotlight)
        vm.setSpotlightDimness(3)
        XCTAssertEqual(vm.style.spotlightDimness, 3)
        vm.setSpotlightDimness(0)
        XCTAssertEqual(vm.style.spotlightDimness, 1)

        // Measurement unit toggle PX <-> PT
        XCTAssertEqual(vm.measurementUnit, .pixels)
        XCTAssertEqual(vm.formattedSizeString, "400×200 px")
        vm.toggleMeasurementUnit()
        XCTAssertEqual(vm.measurementUnit, .points)
        XCTAssertEqual(vm.formattedSizeString, "200×100 pt")

        // Linked aspect ratio resize width/height updates
        vm.lockAspectRatio = true
        vm.updateResizeWidth("200")
        XCTAssertEqual(vm.resizeHeightText, "100")
        vm.updateResizeHeight("300")
        XCTAssertEqual(vm.resizeWidthText, "600")

        // Color Helper & WCAG 2.1 / APCA Contrast Checker
        vm.contrastForeground = .black
        vm.contrastBackground = .white
        XCTAssertEqual(vm.contrastResult.wcagRatio, 21.0, accuracy: 0.05)
        XCTAssertTrue(vm.contrastResult.passesAAA)
        XCTAssertEqual(vm.contrastStandard, .wcag21)
        vm.toggleContrastStandard()
        XCTAssertEqual(vm.contrastStandard, .apca)
        XCTAssertEqual(preferencesStore.preferences.defaultContrastStandard, .apca)
        vm.swapContrastColors()
        XCTAssertEqual(vm.contrastForeground, .white)
        XCTAssertEqual(vm.contrastBackground, .black)

        // Color format change
        vm.setColorFormat(.oklch)
        XCTAssertEqual(preferencesStore.preferences.defaultColorFormat, .oklch)
        XCTAssertTrue(vm.formattedHoveredColor.hasPrefix("oklch("))
    }

    // MARK: - Backdrop Inspector State Updates

    func testBackdropInspectorStateUpdatesAndReset() throws {
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 320, height: 180), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let vm = try XCTUnwrap(manager.activeEditorController?.viewModel)

        XCTAssertFalse(vm.isBackdropInspectorVisible)
        vm.toggleBackdropInspector()
        XCTAssertTrue(vm.isBackdropInspectorVisible)
        XCTAssertTrue(vm.backdrop.isEnabled)
        XCTAssertTrue(vm.session.document.backdrop.isEnabled)

        // Update all 5 sliders, mode, gradient, aspect ratio
        vm.updateBackdrop {
            $0.mode = .colormix
            $0.gradientType = .diagonal
            $0.gradientFrom = .annotationBlue
            $0.gradientTo = .annotationPink
            $0.padding = 16
            $0.shadow = 14
            $0.inset = 8
            $0.outerRadius = 18
            $0.innerRadius = 10
            $0.aspectRatio = .ratio16x9
        }

        let live = vm.session.document.backdrop
        XCTAssertEqual(live.mode, .colormix)
        XCTAssertEqual(live.gradientType, .diagonal)
        XCTAssertEqual(live.padding, 16)
        XCTAssertEqual(live.shadow, 14)
        XCTAssertEqual(live.inset, 8)
        XCTAssertEqual(live.outerRadius, 18)
        XCTAssertEqual(live.innerRadius, 10)
        XCTAssertEqual(live.aspectRatio, .ratio16x9)

        // Reverse gradient swaps from/to
        vm.reverseBackdropGradient()
        XCTAssertEqual(vm.backdrop.gradientFrom, .annotationPink)
        XCTAssertEqual(vm.backdrop.gradientTo, .annotationBlue)

        // Switch to image mode + blur (aligned with Canvas BackdropRenderer built-in preset IDs)
        vm.updateBackdrop {
            $0.mode = .image
            $0.wallpaperPresetID = "sonoma"
            $0.imageBlur = 5.0
        }
        XCTAssertEqual(vm.session.document.backdrop.mode, .image)
        XCTAssertEqual(vm.session.document.backdrop.wallpaperPresetID, "sonoma")
        XCTAssertEqual(vm.session.document.backdrop.imageBlur, 5.0)

        // Remove backdrop disables and closes inspector
        vm.removeBackdrop()
        XCTAssertFalse(vm.session.document.backdrop.isEnabled)
        XCTAssertFalse(vm.isBackdropInspectorVisible)
    }

    // MARK: - Escape Key Unwind Order

    func testEscapeKeyUnwindOrderBeforeClosing() throws {
        let doc = ScreenshotDocument(baseImage: makeTestImage(), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let vm = try XCTUnwrap(manager.activeEditorController?.viewModel)

        vm.selectTool(.rectangle)
        vm.session.activeSelectionRect = CGRect(x: 10, y: 10, width: 50, height: 50)
        vm.toggleBackdropInspector()

        // 1st Esc: dismisses backdrop inspector
        XCTAssertFalse(vm.handleEscapeKey())
        XCTAssertFalse(vm.isBackdropInspectorVisible)

        // 2nd Esc: clears active selection
        XCTAssertFalse(vm.handleEscapeKey())
        XCTAssertNil(vm.session.activeSelectionRect)

        // 3rd Esc: exits active drawing tool back to select
        XCTAssertFalse(vm.handleEscapeKey())
        XCTAssertEqual(vm.activeTool, .select)

        // 4th Esc: idle -> signals window to close/hide
        XCTAssertTrue(vm.handleEscapeKey())
    }

    // MARK: - Menu Bar, Library Popover, Quick Preview, Uploads, HUD & Permission Sheet

    func testMenuBarLiveShortcutsAndSecondaryWindowsHeadless() throws {
        let comboArea = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        let comboOCR = KeyCombo(keyCode: UInt32(kVK_ANSI_O), modifiers: [.command, .option, .control])
        preferencesStore.update {
            $0.hotkeys[.captureArea] = comboArea
            $0.hotkeys[.instantOCR] = comboOCR
        }

        let menuManager = try XCTUnwrap(coordinator.uiServices.menuBar as? MenuBarManager)
        menuManager.install(coordinator: coordinator)
        let menu = menuManager.buildMenu()

        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains(L10n.tr("menubar.capture_fullscreen")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.capture_area")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.repeat_area")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.capture_active_window")))
        XCTAssertFalse(titles.contains(L10n.tr("menubar.capture_any_window")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.scrolling_capture")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.reverse_scrolling_capture")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.ocr_text")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.screen_color_picker")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.screen_pixel_ruler")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.load_from_clipboard")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.open_file")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.show_editor")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.recent_library")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.uploads")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.preferences")))
        XCTAssertTrue(titles.contains(L10n.tr("menubar.quit")))

        let areaItem = try XCTUnwrap(menu.items.first { $0.title == L10n.tr("menubar.capture_area") })
        XCTAssertEqual(areaItem.keyEquivalent, "4")
        XCTAssertEqual(areaItem.keyEquivalentModifierMask, [.command, .shift])

        let ocrItem = try XCTUnwrap(menu.items.first { $0.title == L10n.tr("menubar.ocr_text") })
        XCTAssertEqual(ocrItem.keyEquivalent, "o")
        XCTAssertEqual(ocrItem.keyEquivalentModifierMask, [.command, .option, .control])

        // Library Popover ViewModel layout persistence & expand/collapse
        let libVM = LibraryPopoverViewModel(
            preferencesStore: preferencesStore,
            canvas: coordinator.canvasServices,
            tools: coordinator.toolsServices,
            system: coordinator.systemServices,
            coordinator: coordinator
        )
        XCTAssertFalse(libVM.isExpanded)
        XCTAssertEqual(libVM.popoverSize.width, BSTheme.popoverWidthCompact)
        libVM.toggleExpanded()
        XCTAssertTrue(libVM.isExpanded)
        XCTAssertEqual(libVM.popoverSize.width, BSTheme.popoverWidthExpanded)
        libVM.layoutMode = .largeTiles
        XCTAssertEqual(preferencesStore.preferences.libraryLayoutMode, .largeTiles)

        // Quick Preview, Uploads, HUD, Permission sheet create cleanly in headless test host
        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let sampleCapture = CaptureResult(image: makeTestImage(), scaleFactor: 2.0)
        manager.showQuickPreviewThumbnail(for: sampleCapture)
        XCTAssertNotNil(manager.quickPreviewController)
        manager.dismissQuickPreviewThumbnail()
        XCTAssertNil(manager.quickPreviewController)

        manager.openUploadsWindow()
        XCTAssertNotNil(manager.uploadsController)

        manager.showHUDNotification(title: "Copied #FF3B30", subtitle: "HEX", systemImage: "eyedropper", actionTitle: nil, onAction: nil)
        XCTAssertEqual(manager.hudController.lastTitle, "Copied #FF3B30")

        manager.showPermissionSheet(missingScreenRecording: true, missingAccessibility: true)
        XCTAssertNotNil(manager.permissionController)
        XCTAssertFalse(manager.permissionController?.viewModel.screenRecordingGranted ?? true)
        XCTAssertFalse(manager.permissionController?.viewModel.accessibilityGranted ?? true)
    }

    // MARK: - Verifier P0/P1 Regression Tests (#31)

    func testWindowFramesDoNotCollapseUnderNSHostingController() throws {
        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let pinManager = try XCTUnwrap(coordinator.uiServices.pinnedWindows as? PinnedWindowManager)

        // Editor window preserves full computed frame (min >= 860x480, never collapsed to 720x420)
        let editorImg = makeTestImage(width: 1840, height: 1280)
        manager.openEditor(for: CaptureResult(image: editorImg, scaleFactor: 2.0))
        let editorFrame = try XCTUnwrap(manager.activeEditorController?.window?.frame)
        XCTAssertGreaterThanOrEqual(editorFrame.width, 860)
        XCTAssertGreaterThanOrEqual(editorFrame.height, 480)

        // Pinned window preserves requested 520x340 frame (never collapsed to 211x54)
        let pinID = pinManager.pinImage(
            makeTestImage(width: 1040, height: 680),
            scaleFactor: 2.0,
            initialFrame: CGRect(x: 120, y: 120, width: 520, height: 340),
            title: "Pinned Size Check"
        )
        let pinFrame = try XCTUnwrap(pinManager.windowController(for: pinID)?.window?.frame)
        XCTAssertEqual(pinFrame.width, 520, accuracy: 1.0)
        XCTAssertEqual(pinFrame.height, 340, accuracy: 1.0)

        // Quick Preview panel preserves 368x248 frame (never collapsed to 223x90)
        manager.showQuickPreviewThumbnail(for: CaptureResult(image: makeTestImage(width: 400, height: 240), scaleFactor: 2.0))
        let previewFrame = try XCTUnwrap(manager.quickPreviewController?.window?.frame)
        XCTAssertEqual(previewFrame.width, 368, accuracy: 1.0)
        XCTAssertEqual(previewFrame.height, 252, accuracy: 1.0)

        // Uploads window preserves full 620x420 content size (not shrunk by titlebar!)
        manager.openUploadsWindow()
        let uploadsWindow = try XCTUnwrap(manager.uploadsController?.window)
        let uploadsContentSize = try XCTUnwrap(uploadsWindow.contentView?.bounds.size)
        XCTAssertEqual(uploadsContentSize.width, UploadsWindowController.defaultContentSize.width, accuracy: 1.0)
        XCTAssertEqual(uploadsContentSize.height, UploadsWindowController.defaultContentSize.height, accuracy: 1.0)
        XCTAssertGreaterThan(uploadsWindow.frame.height, uploadsContentSize.height)

        // Preferences window preserves full 680x580 content size with zero titlebar top clipping
        manager.openPreferences(initialTab: .general)
        let prefsWindow = try XCTUnwrap(manager.preferencesController?.window)
        let prefsContentSize = try XCTUnwrap(prefsWindow.contentView?.bounds.size)
        XCTAssertEqual(prefsContentSize.width, PreferencesWindowController.defaultContentSize.width, accuracy: 1.0)
        XCTAssertEqual(prefsContentSize.height, PreferencesWindowController.defaultContentSize.height, accuracy: 1.0)
        XCTAssertGreaterThan(prefsWindow.frame.height, prefsContentSize.height)

        // Permission onboarding window preserves full 480x420 content size (not shrunk by titlebar!)
        manager.showPermissionSheet(missingScreenRecording: true, missingAccessibility: true)
        let permWindow = try XCTUnwrap(manager.permissionController?.window)
        let permContentSize = try XCTUnwrap(permWindow.contentView?.bounds.size)
        XCTAssertEqual(permContentSize.width, PermissionOnboardingWindowController.defaultContentSize.width, accuracy: 1.0)
        XCTAssertEqual(permContentSize.height, PermissionOnboardingWindowController.defaultContentSize.height, accuracy: 1.0)
        XCTAssertGreaterThan(permWindow.frame.height, permContentSize.height)
    }

    func testRetina1xDownscaleOccursOnlyOnceOnSaveExport() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jiest-ui-1x-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        preferencesStore.update {
            $0.saveFolderPath = tempDir.path
            $0.saveFormat = .png
            $0.downscaleRetinaTo1x = true
        }

        // 400x200 physical pixels at 2x Retina -> expected 1x output is 200x100 (NOT double-downscaled 100x50!)
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 400, height: 200), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let vm = try XCTUnwrap(manager.activeEditorController?.viewModel)

        let rendered = try vm.renderCurrentImage()
        XCTAssertEqual(rendered.width, 400)
        XCTAssertEqual(rendered.height, 200)

        vm.saveImage()
        let savedURL = try XCTUnwrap(vm.session.document.lastSavedURL)
        let decoded = try coordinator.toolsServices.imageEncoding.decodeImage(from: savedURL)
        XCTAssertEqual(decoded.image.width, 200)
        XCTAssertEqual(decoded.image.height, 100)
    }

    func testMainMenuHasNoBareSingleKeyEquivalentsAndValidatesItems() throws {
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 300, height: 200), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let controller = try XCTUnwrap(manager.activeEditorController)
        let mainMenu = EditorMainMenuBuilder.buildMainMenu(target: controller)

        // Verify NO item in Edit, Draw, or Zoom registers a bare unmodified single-letter or Backspace keyEquivalent
        for topItem in mainMenu.items {
            guard let submenu = topItem.submenu else { continue }
            for item in submenu.items where !item.keyEquivalent.isEmpty {
                XCTAssertFalse(
                    item.keyEquivalentModifierMask.isEmpty,
                    "Menu item '\(item.title)' in '\(submenu.title)' must not register bare unmodified keyEquivalent '\(item.keyEquivalent)'"
                )
            }
        }

        // Verify Paste and Match Style exists with Opt+Cmd+Shift+V
        let editMenu = try XCTUnwrap(mainMenu.items.first { $0.submenu?.title == L10n.tr("main_menu.edit") }?.submenu)
        let pasteMatch = try XCTUnwrap(editMenu.items.first { $0.title == L10n.tr("main_menu.edit.paste_match_style") })
        XCTAssertEqual(pasteMatch.keyEquivalent, "v")
        XCTAssertEqual(pasteMatch.keyEquivalentModifierMask, [.command, .option, .shift])

        // Verify NSMenuItemValidation for enabled states & checkmarks
        let undoItem = try XCTUnwrap(editMenu.items.first { $0.title == L10n.tr("main_menu.edit.undo") })
        XCTAssertFalse(controller.validateMenuItem(undoItem))

        let drawMenu = try XCTUnwrap(mainMenu.items.first { $0.submenu?.title == L10n.tr("main_menu.draw") }?.submenu)
        let snapItem = try XCTUnwrap(drawMenu.items.first { $0.title == L10n.tr("main_menu.draw.snap_to_objects") })
        XCTAssertTrue(controller.validateMenuItem(snapItem))
        XCTAssertEqual(snapItem.state, .on)
        controller.viewModel.toggleSnapToObjects()
        XCTAssertTrue(controller.validateMenuItem(snapItem))
        XCTAssertEqual(snapItem.state, .off)
    }

    func testBackdropNonDestructiveAutoCropDefaultDisabledLivePrefsAndEditorHidden() throws {
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 300, height: 200), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let vm = try XCTUnwrap(manager.activeEditorController?.viewModel)

        // Auto-crop toggles backdrop.autoCrop non-destructively without double-cropping document.cropRect
        vm.applyAutoCropForBackdrop()
        XCTAssertTrue(vm.session.document.backdrop.autoCrop)
        XCTAssertNil(vm.session.document.cropRect)

        // Updating backdrop never leaves defaultBackdrop.isEnabled = true for subsequent captures
        XCTAssertFalse(preferencesStore.preferences.defaultBackdrop.isEnabled)

        vm.removeBackdrop()
        XCTAssertFalse(vm.session.document.backdrop.isEnabled)
        XCTAssertFalse(preferencesStore.preferences.defaultBackdrop.isEnabled)

        // setEditorHidden toggles hidden state cleanly for Add Capture
        manager.setEditorHidden(true)
        XCTAssertTrue(manager.isEditorTemporarilyHidden)
        manager.setEditorHidden(false)
        XCTAssertFalse(manager.isEditorTemporarilyHidden)

        // Live PreferencesStore sync updates session measurementUnit & snapToObjects
        preferencesStore.update {
            $0.measurementUnit = .points
            $0.snapToObjects = false
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(vm.session.measurementUnit, .points)
        XCTAssertFalse(vm.session.snapToObjects)
    }

    // MARK: - Annotation Controls (Arrow, Rectangle, Oval, Mosaic, Text)

    func testMosaicToolSwitchingGranularityAndDrawMenuValidation() throws {
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 400, height: 240), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let controller = try XCTUnwrap(manager.activeEditorController)
        let vm = controller.viewModel

        // Window minWidth comfortably fits added Mosaic tool button + full top/sub toolbars unclipped
        XCTAssertGreaterThanOrEqual(controller.window?.minSize.width ?? 0, 820)

        // Clicking Mosaic activates .conceal + .mosaic and highlights Mosaic (not Blur/Erase)
        vm.selectMosaicTool()
        XCTAssertEqual(vm.activeTool, .conceal)
        XCTAssertEqual(vm.style.concealMode, .mosaic)
        XCTAssertTrue(vm.isMosaicToolSelected)
        XCTAssertFalse(vm.isBlurEraseToolSelected)
        XCTAssertEqual(vm.subToolbarTitle, L10n.tr("tool.mosaic"))

        // Clicking Blur / Erase restores non-mosaic mode (.blur by default)
        vm.selectBlurEraseTool()
        XCTAssertEqual(vm.activeTool, .conceal)
        XCTAssertEqual(vm.style.concealMode, .blur)
        XCTAssertTrue(vm.isBlurEraseToolSelected)
        XCTAssertFalse(vm.isMosaicToolSelected)

        // Switching to .erase, hopping to Mosaic, then back to Blur / Erase restores last non-mosaic mode (.erase)
        vm.updateStyle { $0.concealMode = .erase }
        vm.selectMosaicTool()
        XCTAssertEqual(vm.style.concealMode, .mosaic)
        vm.selectBlurEraseTool()
        XCTAssertEqual(vm.style.concealMode, .erase)

        // Draw menu includes localized Mosaic & Blur / Erase with accurate checkmarks and no bare single-key equivalent
        let mainMenu = EditorMainMenuBuilder.buildMainMenu(target: controller)
        let drawMenu = try XCTUnwrap(mainMenu.items.first { $0.submenu?.title == L10n.tr("main_menu.draw") }?.submenu)
        let mosaicMenuItem = try XCTUnwrap(drawMenu.items.first { $0.title == L10n.tr("tool.mosaic") })
        let blurMenuItem = try XCTUnwrap(drawMenu.items.first { $0.title.hasPrefix(ToolType.conceal.displayName) })
        XCTAssertTrue(mosaicMenuItem.keyEquivalent.isEmpty)

        XCTAssertTrue(controller.validateMenuItem(mosaicMenuItem))
        XCTAssertEqual(mosaicMenuItem.state, .off)
        XCTAssertTrue(controller.validateMenuItem(blurMenuItem))
        XCTAssertEqual(blurMenuItem.state, .on)

        controller.menuSelectMosaicTool(mosaicMenuItem)
        XCTAssertTrue(controller.validateMenuItem(mosaicMenuItem))
        XCTAssertEqual(mosaicMenuItem.state, .on)
        XCTAssertTrue(controller.validateMenuItem(blurMenuItem))
        XCTAssertEqual(blurMenuItem.state, .off)

        // Updating mosaicGranularity (6 -> 32) mutates the selected mosaic annotation cleanly
        var initialMosaicStyle = AnnotationStyle(concealMode: .mosaic, concealShape: .rectangle, mosaicGranularity: 6)
        initialMosaicStyle.mosaicGranularity = 6
        let mosaicAnnotation = Annotation(
            kind: .conceal(
                rect: CGRect(x: 40, y: 40, width: 120, height: 80),
                mode: .mosaic,
                shape: .rectangle,
                textBoxes: nil
            ),
            style: initialMosaicStyle
        )
        vm.session.addAnnotation(mosaicAnnotation)
        vm.session.selectedAnnotationID = mosaicAnnotation.id
        vm.syncFromSession()

        XCTAssertEqual(vm.subToolbarContextTool, .conceal)
        XCTAssertEqual(vm.style.concealMode, .mosaic)
        XCTAssertEqual(vm.style.mosaicGranularity, 6)

        vm.setMosaicGranularity(32)
        XCTAssertEqual(vm.style.mosaicGranularity, 32)
        let updatedMosaic = try XCTUnwrap(vm.session.document.annotations.first { $0.id == mosaicAnnotation.id })
        XCTAssertEqual(updatedMosaic.style.mosaicGranularity, 32)
        if case .conceal(_, let mode, _, _) = updatedMosaic.kind {
            XCTAssertEqual(mode, .mosaic)
        } else {
            XCTFail("Expected conceal annotation kind")
        }

        // Clamping bounds (4...48)
        vm.setMosaicGranularity(1)
        XCTAssertEqual(vm.style.mosaicGranularity, 4)
        vm.setMosaicGranularity(96)
        XCTAssertEqual(vm.style.mosaicGranularity, 48)
    }

    func testArrowColorOpacityAndReverseDirectionControls() throws {
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 400, height: 240), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let vm = try XCTUnwrap(manager.activeEditorController?.viewModel)

        let start = CGPoint(x: 30, y: 50)
        let end = CGPoint(x: 220, y: 150)
        let arrow = Annotation(
            kind: .arrow(start: start, end: end, controlPoint: nil),
            style: AnnotationStyle(strokeColor: .annotationRed, opacity: 1.0)
        )
        vm.session.addAnnotation(arrow)
        vm.session.selectedAnnotationID = arrow.id
        vm.syncFromSession()

        XCTAssertEqual(vm.subToolbarContextTool, .arrow)
        XCTAssertTrue(vm.hasSelectedArrow)

        // Updating opacity then selecting solid swatch preserves opacity
        vm.setOpacity(0.45)
        vm.setStrokeColor(.annotationBlue)
        vm.setBorderWidth(10)

        XCTAssertEqual(vm.style.opacity, 0.45, accuracy: 0.001)
        XCTAssertEqual(vm.style.strokeColor.hexString, BSColor.annotationBlue.hexString)
        XCTAssertEqual(vm.style.customBorderWidth, 10)
        XCTAssertEqual(vm.style.resolvedStrokeWidth, 10)

        let styledArrow = try XCTUnwrap(vm.session.document.annotations.first { $0.id == arrow.id })
        XCTAssertEqual(styledArrow.style.strokeColor.hexString, BSColor.annotationBlue.hexString)
        XCTAssertEqual(styledArrow.style.opacity, 0.45, accuracy: 0.001)
        XCTAssertEqual(styledArrow.style.customBorderWidth, 10)

        // Reverse direction swaps start (tail) and end (tip)
        let reversed = vm.reverseSelectedArrowDirection()
        XCTAssertTrue(reversed)
        let flippedArrow = try XCTUnwrap(vm.session.document.annotations.first { $0.id == arrow.id })
        if case .arrow(let flippedStart, let flippedEnd, _) = flippedArrow.kind {
            XCTAssertEqual(flippedStart, end)
            XCTAssertEqual(flippedEnd, start)
        } else {
            XCTFail("Expected arrow annotation kind")
        }
    }

    func testRectangleAndOvalColorCustomBorderWidthAndOpacityControls() throws {
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 400, height: 240), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let vm = try XCTUnwrap(manager.activeEditorController?.viewModel)

        // Rectangle: color + custom borderWidth (12 px) + opacity (0.6)
        let rectAnnotation = Annotation(
            kind: .rectangle(rect: CGRect(x: 20, y: 20, width: 120, height: 80)),
            style: AnnotationStyle(strokeColor: .annotationRed, opacity: 1.0)
        )
        vm.session.addAnnotation(rectAnnotation)
        vm.session.selectedAnnotationID = rectAnnotation.id
        vm.syncFromSession()

        XCTAssertEqual(vm.subToolbarContextTool, .rectangle)
        vm.setOpacity(0.6)
        vm.setStrokeColor(.annotationPurple)
        vm.setBorderWidth(12)

        let updatedRect = try XCTUnwrap(vm.session.document.annotations.first { $0.id == rectAnnotation.id })
        XCTAssertEqual(updatedRect.style.strokeColor.hexString, BSColor.annotationPurple.hexString)
        XCTAssertEqual(updatedRect.style.customBorderWidth, 12)
        XCTAssertEqual(updatedRect.style.resolvedStrokeWidth, 12)
        XCTAssertEqual(updatedRect.style.opacity, 0.6, accuracy: 0.001)

        // Oval: color + custom borderWidth (12 px) + opacity (0.6)
        let ovalAnnotation = Annotation(
            kind: .oval(rect: CGRect(x: 180, y: 40, width: 100, height: 100)),
            style: AnnotationStyle(strokeColor: .annotationYellow, opacity: 1.0)
        )
        vm.session.addAnnotation(ovalAnnotation)
        vm.session.selectedAnnotationID = ovalAnnotation.id
        vm.syncFromSession()

        XCTAssertEqual(vm.subToolbarContextTool, .oval)
        vm.setOpacity(0.6)
        vm.setStrokeColor(.annotationGreen)
        vm.setBorderWidth(12)

        let updatedOval = try XCTUnwrap(vm.session.document.annotations.first { $0.id == ovalAnnotation.id })
        XCTAssertEqual(updatedOval.style.strokeColor.hexString, BSColor.annotationGreen.hexString)
        XCTAssertEqual(updatedOval.style.customBorderWidth, 12)
        XCTAssertEqual(updatedOval.style.resolvedStrokeWidth, 12)
        XCTAssertEqual(updatedOval.style.opacity, 0.6, accuracy: 0.001)
    }

    func testTextAnnotationColorCustomFontSizeOpacityAndSelectionSync() throws {
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 400, height: 240), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let vm = try XCTUnwrap(manager.activeEditorController?.viewModel)

        let initialTextStyle = AnnotationStyle(
            strokeColor: .annotationOrange,
            opacity: 0.85,
            customFontSize: 18
        )
        let textAnnotation = Annotation(
            kind: .text(origin: CGPoint(x: 40, y: 60), boxSize: CGSize(width: 180, height: 48), content: "Hello"),
            style: initialTextStyle
        )
        vm.session.addAnnotation(textAnnotation)
        vm.session.selectedAnnotationID = textAnnotation.id
        vm.syncFromSession()

        // Selecting an existing text annotation syncs sub-toolbar style immediately
        XCTAssertEqual(vm.subToolbarContextTool, .text)
        XCTAssertEqual(vm.style.strokeColor.hexString, BSColor.annotationOrange.hexString)
        XCTAssertEqual(vm.style.resolvedFontSize, 18)
        XCTAssertEqual(vm.style.opacity, 0.85, accuracy: 0.001)

        // Mutating color + custom fontSize (36 pt) + opacity (0.5) updates both style and selected text annotation
        vm.setOpacity(0.5)
        vm.setStrokeColor(.annotationPink)
        vm.setFontSize(36)

        XCTAssertEqual(vm.style.strokeColor.hexString, BSColor.annotationPink.hexString)
        XCTAssertEqual(vm.style.customFontSize, 36)
        XCTAssertEqual(vm.style.resolvedFontSize, 36)
        XCTAssertEqual(vm.style.opacity, 0.5, accuracy: 0.001)

        let updatedText = try XCTUnwrap(vm.session.document.annotations.first { $0.id == textAnnotation.id })
        XCTAssertEqual(updatedText.style.strokeColor.hexString, BSColor.annotationPink.hexString)
        XCTAssertEqual(updatedText.style.customFontSize, 36)
        XCTAssertEqual(updatedText.style.resolvedFontSize, 36)
        XCTAssertEqual(updatedText.style.opacity, 0.5, accuracy: 0.001)
    }

    func testSubToolbarStyleChangesRequireSingleUndoAndClearStaleConcealTextBoxes() throws {
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 400, height: 240), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let controller = try XCTUnwrap(manager.activeEditorController)
        let vm = controller.viewModel

        // 1. Arrow style mutation: single Cmd+Z immediately reverts (no double undo snapshot!)
        let arrow = Annotation(
            kind: .arrow(start: CGPoint(x: 20, y: 20), end: CGPoint(x: 160, y: 120), controlPoint: nil),
            style: AnnotationStyle(strokeColor: .annotationRed, opacity: 1.0, customBorderWidth: 6)
        )
        vm.session.addAnnotation(arrow)
        vm.session.selectedAnnotationID = arrow.id
        vm.syncFromSession()

        vm.setOpacity(0.45)
        XCTAssertEqual(vm.session.document.annotations.first(where: { $0.id == arrow.id })?.style.opacity ?? 0, 0.45, accuracy: 0.001)
        vm.session.undo()
        vm.syncFromSession()
        XCTAssertEqual(vm.session.document.annotations.first(where: { $0.id == arrow.id })?.style.opacity ?? 0, 1.0, accuracy: 0.001)

        vm.setBorderWidth(14)
        XCTAssertEqual(vm.session.document.annotations.first(where: { $0.id == arrow.id })?.style.customBorderWidth, 14)
        vm.session.undo()
        vm.syncFromSession()
        XCTAssertEqual(vm.session.document.annotations.first(where: { $0.id == arrow.id })?.style.customBorderWidth, 6)

        // 2. Conceal intensity & Spotlight dimness: single undo reverts cleanly
        let blurAnn = Annotation(
            kind: .conceal(rect: CGRect(x: 20, y: 20, width: 100, height: 60), mode: .blur, shape: .rectangle, textBoxes: nil),
            style: AnnotationStyle(concealMode: .blur, concealShape: .rectangle, concealIntensity: 5)
        )
        vm.session.addAnnotation(blurAnn)
        vm.session.selectedAnnotationID = blurAnn.id
        vm.syncFromSession()

        vm.setConcealIntensity(8)
        XCTAssertEqual(vm.session.document.annotations.first(where: { $0.id == blurAnn.id })?.style.concealIntensity, 8)
        vm.session.undo()
        vm.syncFromSession()
        XCTAssertEqual(vm.session.document.annotations.first(where: { $0.id == blurAnn.id })?.style.concealIntensity, 5)

        let spotAnn = Annotation(
            kind: .spotlight(rect: CGRect(x: 30, y: 30, width: 80, height: 80), shape: .rectangle),
            style: AnnotationStyle(spotlightShape: .rectangle, spotlightDimness: 5)
        )
        vm.session.addAnnotation(spotAnn)
        vm.session.selectedAnnotationID = spotAnn.id
        vm.syncFromSession()

        vm.setSpotlightDimness(2)
        XCTAssertEqual(vm.session.document.annotations.first(where: { $0.id == spotAnn.id })?.style.spotlightDimness, 2)
        vm.session.undo()
        vm.syncFromSession()
        XCTAssertEqual(vm.session.document.annotations.first(where: { $0.id == spotAnn.id })?.style.spotlightDimness, 5)

        // 3. Switching .blurText (with cached textBoxes) -> .eraseText clears stale textBoxes & single undo restores
        let cachedBoxes = [CGRect(x: 44, y: 48, width: 60, height: 18)]
        let blurTextAnn = Annotation(
            kind: .conceal(rect: CGRect(x: 40, y: 40, width: 120, height: 60), mode: .blurText, shape: .rectangle, textBoxes: cachedBoxes),
            style: AnnotationStyle(concealMode: .blurText, concealShape: .rectangle)
        )
        vm.session.addAnnotation(blurTextAnn)
        vm.session.selectedAnnotationID = blurTextAnn.id
        vm.syncFromSession()

        vm.updateStyle { $0.concealMode = .eraseText }
        let switched = try XCTUnwrap(vm.session.document.annotations.first { $0.id == blurTextAnn.id })
        if case .conceal(_, let mode, _, let boxes) = switched.kind {
            XCTAssertEqual(mode, .eraseText)
            XCTAssertNil(boxes, "Changing conceal mode must clear stale cached textBoxes")
        } else {
            XCTFail("Expected conceal annotation kind")
        }

        vm.session.undo()
        vm.syncFromSession()
        let undone = try XCTUnwrap(vm.session.document.annotations.first { $0.id == blurTextAnn.id })
        if case .conceal(_, let mode, _, let boxes) = undone.kind {
            XCTAssertEqual(mode, .blurText)
            XCTAssertEqual(boxes, cachedBoxes)
        } else {
            XCTFail("Expected conceal annotation kind after single undo")
        }

        // 4. Digit keys 1...9 in Mosaic mode match InteractiveCanvasView granularity presets
        XCTAssertEqual(EditorWindowController.mosaicGranularityDigitPresets, [4, 8, 12, 16, 20, 24, 30, 38, 48])
        vm.selectMosaicTool()
        let keyCodes: [UInt16] = [
            UInt16(kVK_ANSI_1), UInt16(kVK_ANSI_2), UInt16(kVK_ANSI_3),
            UInt16(kVK_ANSI_4), UInt16(kVK_ANSI_5), UInt16(kVK_ANSI_6),
            UInt16(kVK_ANSI_7), UInt16(kVK_ANSI_8), UInt16(kVK_ANSI_9)
        ]
        for (idx, expected) in EditorWindowController.mosaicGranularityDigitPresets.enumerated() {
            let char = "\(idx + 1)"
            if let keyEvent = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: controller.window?.windowNumber ?? 0,
                context: nil,
                characters: char,
                charactersIgnoringModifiers: char,
                isARepeat: false,
                keyCode: keyCodes[idx]
            ) {
                XCTAssertTrue(controller.handleKeyDown(keyEvent))
                XCTAssertEqual(vm.style.mosaicGranularity, expected)
            } else {
                XCTFail("Failed to synthesize keyDown event for digit \(char)")
            }
        }
    }

    // MARK: - Live Editor Localization & Menu Refresh (en / zh-Hans / zh-Hant)

    func testEditorWindowTitleMainMenuAndViewModelLiveLanguageSwitch() throws {
        let previousLanguage = LocalizationManager.shared.preferredLanguage
        defer {
            LocalizationManager.shared.apply(language: previousLanguage)
        }

        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 400, height: 240), scaleFactor: 2.0)
        coordinator.uiServices.editorWindows.openEditor(for: doc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let controller = try XCTUnwrap(manager.activeEditorController)
        let vm = controller.viewModel
        vm.contrastForeground = .black
        vm.contrastBackground = .white
        vm.selectMosaicTool()

        let expectations: [(
            lang: AppLanguage,
            windowTitle: String,
            fileMenu: String,
            editMenu: String,
            drawMenu: String,
            zoomMenu: String,
            mosaic: String,
            blurPrefix: String,
            undo: String,
            snap: String,
            imageDesc: String,
            selectionDesc: String,
            apcaPreferred: String,
            copiedPrefix: String
        )] = [
            (
                .english,
                "Jiest Editor",
                "File", "Edit", "Draw", "Zoom",
                "Mosaic", "Blur / Erase", "Undo", "Snap to Objects",
                "Image", "Selection", "Preferred body text", "Copied "
            ),
            (
                .simplifiedChinese,
                "Jiest 编辑器",
                "文件", "编辑", "标注", "缩放",
                "马赛克", "模糊 / 擦除", "撤销", "吸附到对象",
                "图像", "选区", "最佳正文对比度", "已复制 "
            ),
            (
                .traditionalChinese,
                "Jiest 編輯器",
                "檔案", "編輯", "繪圖", "縮放",
                "馬賽克", "模糊 / 擦除", "還原", "對齊物件",
                "圖片", "選取區", "最佳內文對比度", "已複製 "
            )
        ]

        for exp in expectations {
            LocalizationManager.shared.apply(language: exp.lang)

            // EditorWindowController updates window title live via .jiestLanguageDidChange
            XCTAssertEqual(controller.window?.title, exp.windowTitle, "Window title mismatch for \(exp.lang)")

            // EditorMainMenuBuilder localizes all menus & items cleanly
            let menu = EditorMainMenuBuilder.buildMainMenu(target: controller)
            XCTAssertNotNil(menu.items.first { $0.submenu?.title == exp.fileMenu })
            let editMenu = try XCTUnwrap(menu.items.first { $0.submenu?.title == exp.editMenu }?.submenu)
            XCTAssertNotNil(editMenu.items.first { $0.title == exp.undo })
            let drawMenu = try XCTUnwrap(menu.items.first { $0.submenu?.title == exp.drawMenu }?.submenu)
            XCTAssertNotNil(drawMenu.items.first { $0.title == exp.mosaic })
            XCTAssertNotNil(drawMenu.items.first { $0.title.hasPrefix(exp.blurPrefix) })
            XCTAssertNotNil(drawMenu.items.first { $0.title == exp.snap })
            XCTAssertNotNil(menu.items.first { $0.submenu?.title == exp.zoomMenu })

            // ViewModel localized computed labels & HUD notifications
            XCTAssertEqual(vm.subToolbarTitle, exp.mosaic)
            vm.activeSelectionRect = nil
            XCTAssertEqual(vm.sizeDescription, exp.imageDesc)
            vm.activeSelectionRect = CGRect(x: 10, y: 10, width: 80, height: 60)
            XCTAssertEqual(vm.sizeDescription, exp.selectionDesc)
            XCTAssertEqual(vm.apcaReadabilityLabel, exp.apcaPreferred)

            vm.copyHoveredPixelColor()
            XCTAssertTrue(
                manager.hudController.lastTitle?.hasPrefix(exp.copiedPrefix) ?? false,
                "Expected HUD title prefix '\(exp.copiedPrefix)' for \(exp.lang), got '\(manager.hudController.lastTitle ?? "nil")'"
            )
        }
    }

    func testOpenEditorWithSmallerPreviousFrameAutoFitsOversizedWindowCapture() throws {
        let smallImage = makeTestImage(width: 400, height: 300, color: .black)
        let smallDoc = ScreenshotDocument(
            baseImage: smallImage,
            scaleFactor: 2.0,
            metadata: CaptureMetadata(
                mode: .activeWindow,
                sourceWindowTitle: "Small Window",
                backingScaleFactor: 2.0
            )
        )
        coordinator.uiServices.editorWindows.openEditor(for: smallDoc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let previousController = try XCTUnwrap(manager.activeEditorController)
        previousController.window?.setFrame(NSRect(x: 100, y: 100, width: 820, height: 500), display: true)

        let bigImage = makeTestImage(width: 2800, height: 1800, color: .black)
        let bigDoc = ScreenshotDocument(
            baseImage: bigImage,
            scaleFactor: 2.0,
            metadata: CaptureMetadata(
                mode: .activeWindow,
                sourceWindowTitle: "Big Window",
                backingScaleFactor: 2.0
            )
        )
        coordinator.uiServices.editorWindows.openEditor(for: bigDoc)

        let controller = try XCTUnwrap(manager.activeEditorController)
        let scrollView = try XCTUnwrap(controller.canvasView as? CanvasContainerScrollView)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertLessThan(controller.session.zoomLevel, 1.0)
        XCTAssertLessThanOrEqual(scrollView.canvasView.frame.width, scrollView.contentView.bounds.width + 0.01)
        XCTAssertLessThanOrEqual(scrollView.canvasView.frame.height, scrollView.contentView.bounds.height + 0.01)
        XCTAssertEqual(controller.viewModel.zoomLevel, controller.session.zoomLevel, accuracy: 1e-3)
    }

    func testWindowResizeAfterInitialFitDoesNotOverrideZoom() throws {
        let bigImage = makeTestImage(width: 3200, height: 2200, color: .black)
        let bigDoc = ScreenshotDocument(
            baseImage: bigImage,
            scaleFactor: 2.0,
            metadata: CaptureMetadata(
                mode: .anyWindow,
                sourceWindowTitle: "Large Any Window",
                backingScaleFactor: 2.0
            )
        )
        coordinator.uiServices.editorWindows.openEditor(for: bigDoc)

        let manager = try XCTUnwrap(coordinator.uiServices.editorWindows as? EditorWindowManager)
        let controller = try XCTUnwrap(manager.activeEditorController)
        let initialFittedZoom = controller.session.zoomLevel
        XCTAssertLessThan(initialFittedZoom, 1.0)

        controller.session.zoomLevel = 1.25
        controller.window?.setFrame(NSRect(x: 50, y: 50, width: 1100, height: 760), display: true)
        controller.window?.contentView?.layoutSubtreeIfNeeded()

        XCTAssertEqual(controller.session.zoomLevel, 1.25, accuracy: 1e-4)
    }
}
