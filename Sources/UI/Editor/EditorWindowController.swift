import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI

// MARK: - Custom Editor NSWindow (Shortcuts & Esc Handling)

@MainActor
final class EditorNSWindow: NSWindow {
    var onKeyDownHandler: (@MainActor (NSEvent) -> Bool)?
    var onCancelOperationHandler: (@MainActor () -> Void)?

    // NSWindow.performClose otherwise clicks the red button, including for a tab close.
    override func performClose(_ sender: Any?) {
        guard let controller = windowController as? EditorWindowController else {
            super.performClose(sender)
            return
        }
        controller.closeEditorWindow()
    }

    override func keyDown(with event: NSEvent) {
        if let handler = onKeyDownHandler, handler(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if let handler = onCancelOperationHandler {
            handler()
            return
        }
        super.cancelOperation(sender)
    }
}

// MARK: - Main Editor Window Controller (`SPEC §4` & `§14`)

@MainActor
final class EditorWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    static let minimumWindowSize = NSSize(width: 820, height: 480)
    static let mosaicGranularityDigitPresets: [Int] = [4, 8, 12, 16, 20, 24, 30, 38, 48]

    let viewModel: EditorViewModel
    let canvasView: NSView
    var onWindowClosed: (@MainActor () -> Void)?
    var onWindowDidBecomeKey: (@MainActor () -> Void)?
    private(set) var isWindowClosed: Bool = false
    private var isClosing = false
    private(set) var isSavingToClose = false
    private var hasOfferedInitialReview = false
    var presentTabClosePrompt: EditorTabClosePrompt.Presenter = EditorTabClosePrompt.present
    private var widthExpandedForBackdrop: CGFloat = 0

    var isOpenForReopen: Bool {
        if UIRuntimeEnvironment.isUnitTestHost {
            return !isWindowClosed
        }
        return !isWindowClosed && (window?.isVisible == true || window?.isMiniaturized == true)
    }

    var session: any CanvasSessionControlling { viewModel.session }

    init(
        session: any CanvasSessionControlling,
        preferencesStore: PreferencesStore,
        canvas: CanvasModuleServices,
        tools: ToolsModuleServices,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?,
        initialFrameOverride: NSRect? = nil
    ) {
        let vm = EditorViewModel(
            session: session,
            preferencesStore: preferencesStore,
            canvas: canvas,
            tools: tools,
            system: system,
            coordinator: coordinator
        )
        self.viewModel = vm
        self.canvasView = canvas.sessionProvider.makeCanvasView(for: session)

        let frame: NSRect
        if let overrideFrame = initialFrameOverride,
           overrideFrame.width >= 600,
           overrideFrame.height >= 420 {
            frame = overrideFrame
        } else {
            frame = Self.computeInitialFrame(
                for: session.document,
                largerWindow: preferencesStore.preferences.largerDefaultWindow
            )
        }
        let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let contentRect = NSWindow.contentRect(forFrameRect: frame, styleMask: styleMask)
        let window = EditorNSWindow(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: true
        )
        UIRuntimeEnvironment.isolateTestWindow(window)
        window.title = Self.windowTitle(for: session.document)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.minSize = Self.minimumWindowSize
        window.level = preferencesStore.preferences.mainWindowAlwaysOnTop ? .floating : .normal
        window.collectionBehavior = [.fullScreenPrimary]
        window.backgroundColor = NSColor.windowBackgroundColor

        super.init(window: window)
        window.delegate = self
        installCloseButtonAction()

        let rootView = EditorRootView(viewModel: vm, canvasView: canvasView)
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        window.contentViewController = hosting
        window.setFrame(frame, display: false)

        window.onKeyDownHandler = { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
        window.onCancelOperationHandler = { [weak self] in
            self?.performEscape()
        }

        vm.onAlwaysOnTopChanged = { [weak self] isOnTop in
            self?.window?.level = isOnTop ? .floating : .normal
        }
        vm.onLargerWindowChanged = { [weak self] isLarger in
            guard let self, let win = self.window else { return }
            let target = Self.computeInitialFrame(for: self.session.document, largerWindow: isLarger)
            win.setFrame(target, display: true, animate: !UIRuntimeEnvironment.isUnitTestHost)
            (self.canvasView as? CanvasContainerScrollView)?.scheduleInitialFitIfOversized()
            win.contentView?.layoutSubtreeIfNeeded()
        }
        vm.onCommitPendingInlineEdits = { [weak self] in
            (self?.canvasView as? CanvasContainerScrollView)?.canvasView.commitInlineTextEditing()
        }
        vm.onRequestCloseWindow = { [weak self] in
            self?.closeEditorWindow() ?? false
        }
        vm.onBackdropInspectorVisibilityChanged = { [weak self] isVisible in
            self?.adjustWindowForBackdropInspector(isVisible: isVisible)
        }

        if !UIRuntimeEnvironment.isUnitTestHost {
            EditorMainMenuBuilder.installMainMenu(target: self)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLanguageDidChange(_:)),
            name: .jiestLanguageDidChange,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(
            self,
            name: .jiestLanguageDidChange,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleLanguageDidChange(_ notification: Notification) {
        refreshLocalizedChrome()
    }

    func refreshLocalizedChrome() {
        window?.title = Self.windowTitle(for: session.document)
        if !UIRuntimeEnvironment.isUnitTestHost, window?.isKeyWindow == true {
            EditorMainMenuBuilder.installMainMenu(target: self)
        }
    }

    func presentWindow() {
        guard let window else { return }
        isWindowClosed = false
        isClosing = false
        installCloseButtonAction()
        window.title = Self.windowTitle(for: session.document)
        if let scrollView = canvasView as? CanvasContainerScrollView {
            scrollView.scheduleInitialFitIfOversized()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        if !UIRuntimeEnvironment.isUnitTestHost {
            StandaloneWindowPolicy.shared.presentStandaloneWindow(
                window,
                kind: .editor,
                installMenu: { [weak self] in
                    guard let self, !self.isWindowClosed else { return }
                    EditorMainMenuBuilder.installMainMenu(target: self)
                },
                afterOrderFront: { [weak self] in
                    guard let self, !self.isWindowClosed, let activeWin = self.window else { return }
                    activeWin.makeFirstResponder(self.canvasView)
                    if self.session.document.outputBlocked && !self.hasOfferedInitialReview {
                        self.hasOfferedInitialReview = true
                        DispatchQueue.main.async { [weak self] in
                            guard let self, !self.isWindowClosed, self.session.document.outputBlocked,
                                  !self.viewModel.isAutoRedactPopoverPresented else { return }
                            self.viewModel.presentAutoRedactPopover()
                        }
                    }

                    // Re-run initial fit after makeKeyAndOrderFront and on the next RunLoop tick so
                    // SwiftUI's NSHostingController toolbar/inspector layout and NSWindow screen clamping
                    // have settled to the final visible scroll viewport.
                    if let scrollView = self.canvasView as? CanvasContainerScrollView {
                        activeWin.contentView?.layoutSubtreeIfNeeded()
                        scrollView.scheduleInitialFitIfOversized()
                        activeWin.contentView?.layoutSubtreeIfNeeded()
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.isWindowClosed, let win = self.window,
                              let scrollView = self.canvasView as? CanvasContainerScrollView else { return }
                        win.contentView?.layoutSubtreeIfNeeded()
                        scrollView.scheduleInitialFitIfOversized()
                        win.contentView?.layoutSubtreeIfNeeded()
                    }
                }
            )
        }
    }

    private func installCloseButtonAction() {
        let button = window?.standardWindowButton(.closeButton)
        button?.target = self
        button?.action = #selector(closeFromTitlebar(_:))
    }

    @objc func closeFromTitlebar(_ sender: NSButton) {
        let host = sender.window ?? window
        let selected = host?.tabGroup?.selectedWindow?.windowController as? EditorWindowController
        (selected ?? self).requestTitlebarClose()
    }

    // AppKit invokes this for the tab's own close control.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        prepareToClose()
    }

    private func prepareToClose(alsoClosing others: [EditorWindowController] = []) -> Bool {
        guard !isWindowClosed, !isClosing, !isSavingToClose, window?.attachedSheet == nil else { return false }
        isClosing = true
        viewModel.onCommitPendingInlineEdits?()
        if session.document.outputBlocked {
            isClosing = false
            showPendingReview()
            return false
        }
        guard viewModel.copyImage() else {
            isClosing = false
            if session.document.outputBlocked {
                showPendingReview()
            } else {
                let expected = Set(others.map(ObjectIdentifier.init))
                showCloseRetry { [weak self] in
                    guard let self else { return }
                    let peers = self.tabControllers.filter { $0 !== self }
                    guard expected.isEmpty || Set(peers.map(ObjectIdentifier.init)) == expected else { return }
                    self.closeEditorWindow(alsoClosing: expected.isEmpty ? [] : peers)
                }
            }
            return false
        }
        return true
    }

    @discardableResult
    func closeEditorWindow(alsoClosing others: [EditorWindowController] = []) -> Bool {
        for other in others {
            guard !other.isSavingToClose else { return false }
            other.viewModel.onCommitPendingInlineEdits?()
            if other.session.document.outputBlocked {
                other.showPendingReview()
                return false
            }
        }
        guard prepareToClose(alsoClosing: others) else { return false }
        for other in others {
            other.close()
        }
        close()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard !isWindowClosed else { return }
        isWindowClosed = true
        if !UIRuntimeEnvironment.isUnitTestHost,
           let closingWindow = (notification.object as? NSWindow) ?? window {
            StandaloneWindowPolicy.shared.unregisterWindow(closingWindow)
        }
        viewModel.cancelSmartToolTasks()
        onWindowClosed?()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        installCloseButtonAction()
        onWindowDidBecomeKey?()
        if !UIRuntimeEnvironment.isUnitTestHost {
            if let keyWindow = (notification.object as? NSWindow) ?? window {
                StandaloneWindowPolicy.shared.registerWindow(keyWindow, kind: .editor)
            }
            EditorMainMenuBuilder.installMainMenu(target: self)
        }
    }

    // MARK: - Window Sizing & Title

    static func windowTitle(for document: ScreenshotDocument) -> String {
        if let url = document.lastSavedURL {
            return L10n.tr("app.editor_title_with_name", url.lastPathComponent)
        }
        if let title = document.metadata.sourceWindowTitle, !title.isEmpty {
            return L10n.tr("app.editor_title_with_name", title)
        }
        return L10n.tr("app.editor_title")
    }

    static func resolveTargetScreen(for document: ScreenshotDocument) -> NSScreen? {
        let screens = NSScreen.screens
        if let displayID = document.metadata.displayID,
           let matched = screens.first(where: {
               ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
           }) {
            return matched
        }
        let mouseLocation = NSEvent.mouseLocation
        if let mouseScreen = screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return mouseScreen
        }
        return NSScreen.main ?? screens.first
    }

    static func computeInitialFrame(for document: ScreenshotDocument, largerWindow: Bool) -> NSRect {
        let visible = Self.resolveTargetScreen(for: document)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let paddingX: CGFloat = largerWindow ? 180 : 120
        let paddingY: CGFloat = largerWindow ? 180 : 140
        let scaleBoost: CGFloat = largerWindow ? 1.25 : 1.0

        let minInitialW: CGFloat = largerWindow ? 1040 : 900
        let desiredW = max(minInitialW, document.pointSize.width * scaleBoost + paddingX)
        let desiredH = max(540, document.pointSize.height * scaleBoost + paddingY)

        let maxW = max(Self.minimumWindowSize.width, visible.width * (largerWindow ? 0.94 : 0.84))
        let maxH = visible.height * (largerWindow ? 0.92 : 0.84)

        let width = min(min(desiredW, maxW), visible.width)
        let height = min(desiredH, maxH)
        let x = visible.midX - width / 2
        let y = visible.midY - height / 2
        return NSRect(x: x, y: y, width: width, height: height)
    }

    /// Smoothly expands/restores window width when toggling the 278pt Backdrop inspector, clamped to screen bounds.
    func adjustWindowForBackdropInspector(isVisible: Bool) {
        guard let win = window, !isWindowClosed else { return }
        let visible = win.screen?.visibleFrame
            ?? Self.resolveTargetScreen(for: session.document)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let inspectorWidth = BSTheme.backdropInspectorWidth
        let currentFrame = win.frame
        let shouldAnimate = !UIRuntimeEnvironment.isUnitTestHost

        if isVisible {
            let comfortableMinWidth = max(
                Self.minimumWindowSize.width + inspectorWidth,
                min(session.document.pointSize.width + inspectorWidth + 80, visible.width)
            )
            if currentFrame.width < comfortableMinWidth {
                let desiredWidth = min(visible.width, max(currentFrame.width + inspectorWidth, comfortableMinWidth))
                let delta = max(0, desiredWidth - currentFrame.width)
                if delta > 1 {
                    widthExpandedForBackdrop = delta
                    let clampedX = max(visible.minX, min(currentFrame.origin.x, visible.maxX - desiredWidth))
                    let targetFrame = NSRect(
                        x: clampedX,
                        y: currentFrame.origin.y,
                        width: desiredWidth,
                        height: currentFrame.height
                    )
                    win.setFrame(targetFrame, display: true, animate: shouldAnimate)
                }
            }
        } else if widthExpandedForBackdrop > 0 {
            let restoredWidth = max(Self.minimumWindowSize.width, currentFrame.width - widthExpandedForBackdrop)
            widthExpandedForBackdrop = 0
            let targetFrame = NSRect(
                x: currentFrame.origin.x,
                y: currentFrame.origin.y,
                width: restoredWidth,
                height: currentFrame.height
            )
            win.setFrame(targetFrame, display: true, animate: shouldAnimate)
        }

        win.contentView?.layoutSubtreeIfNeeded()
        (canvasView as? CanvasContainerScrollView)?.scheduleInitialFitIfOversized()
        if shouldAnimate {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isWindowClosed, let activeWin = self.window else { return }
                activeWin.contentView?.layoutSubtreeIfNeeded()
                (self.canvasView as? CanvasContainerScrollView)?.scheduleInitialFitIfOversized()
            }
        }
    }

    // MARK: - Keyboard Dispatch (`SPEC §14.2`)

    private func isEditingTextField() -> Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder is NSTextView || responder is NSTextField {
            return true
        }
        return false
    }

    @discardableResult
    func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let keyCode = Int(event.keyCode)

        if keyCode == kVK_Escape {
            if viewModel.isCommandPalettePresented {
                viewModel.isCommandPalettePresented = false
                return true
            }
            if viewModel.isShortcutSheetPresented {
                viewModel.isShortcutSheetPresented = false
                return true
            }
            performEscape()
            return true
        }

        if keyCode == kVK_ANSI_K, flags.contains(.command) {
            viewModel.isCommandPalettePresented.toggle()
            return true
        }
        if keyCode == kVK_ANSI_Slash, flags == [.shift] {
            viewModel.isShortcutSheetPresented.toggle()
            return true
        }
        if keyCode == kVK_ANSI_C, flags.contains(.command), flags.contains(.option) {
            _ = session.copySelectedAnnotationStyle()
            return true
        }
        if keyCode == kVK_ANSI_V, flags.contains(.command), flags.contains(.option) {
            _ = session.pasteStyleToSelectedAnnotations()
            return true
        }

        // Do not hijack typing when focused inside a text input / inline text annotation editor
        if isEditingTextField() {
            return false
        }

        // Cmd+Enter: convert selected ruler to double-sided arrow
        if (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter), flags == [.command] {
            if viewModel.hasSelectedRuler {
                viewModel.convertSelectedRulerToDoubleArrow()
                return true
            }
        }

        // Enter: crop active selection
        if (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter), flags.isEmpty {
            if viewModel.activeSelectionRect != nil {
                viewModel.cropToSelection()
                return true
            }
        }

        // Delete / Backspace: delete selected annotation(s)
        if (keyCode == kVK_Delete || keyCode == kVK_ForwardDelete), flags.isEmpty {
            if viewModel.selectedAnnotation != nil || viewModel.selectedAnnotationCount > 0 {
                session.deleteSelectedAnnotation()
                return true
            }
        }

        // Arrow key nudging & selection resizing
        if let delta = arrowDelta(for: keyCode) {
            let step: CGFloat = flags.contains(.shift) ? 10 : 1
            if flags.contains(.command), viewModel.activeSelectionRect != nil {
                session.resizeSelection(dw: delta.dx * step, dh: delta.dy * step)
                return true
            }
            if flags.isEmpty || flags == [.shift] {
                if viewModel.activeSelectionRect != nil || viewModel.selectedAnnotation != nil || viewModel.selectedAnnotationCount > 0 {
                    session.nudgeSelectionOrAnnotation(dx: delta.dx * step, dy: delta.dy * step)
                    return true
                }
            }
        }

        // Tab / Shift+Tab: color helper sampling
        if keyCode == kVK_Tab {
            if flags == [.shift] {
                let pt = session.hoveredDocumentPoint ?? CGPoint(
                    x: session.document.baseImage.width / 2,
                    y: session.document.baseImage.height / 2
                )
                viewModel.copyDarkestTextColor(around: pt)
                return true
            }
            if flags.isEmpty {
                if let hovered = session.hoveredPixelColor {
                    viewModel.hoveredColor = hovered
                }
                viewModel.copyHoveredPixelColor()
                return true
            }
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased(),
              let firstChar = chars.first else {
            return false
        }

        // Single-key shortcuts (no Command / Control / Option)
        if flags.isEmpty {
            // Digits 1...9 adjust Conceal intensity / Mosaic granularity or Spotlight dimness when active
            if let digit = Int(String(firstChar)), (1...9).contains(digit) {
                let ctx = viewModel.subToolbarContextTool
                if ctx == .conceal {
                    if viewModel.style.concealMode == .mosaic {
                        viewModel.setMosaicGranularity(Self.mosaicGranularityDigitPresets[digit - 1])
                    } else {
                        viewModel.setConcealIntensity(digit)
                    }
                    return true
                }
                if ctx == .spotlight {
                    viewModel.setSpotlightDimness(digit)
                    return true
                }
            }

            if firstChar == "p" {
                viewModel.toggleMeasurementUnit()
                return true
            }
            if firstChar == "q", viewModel.activeSelectionRect != nil {
                session.zoomToSelectionTopLeft()
                return true
            }
            if firstChar == "w", viewModel.activeSelectionRect != nil {
                session.zoomToSelectionBottomRight()
                return true
            }
            if firstChar == "c", viewModel.activeSelectionRect != nil {
                viewModel.copyAverageSelectionColor()
                return true
            }

            if let tool = ToolType.fromShortcutKey(firstChar) {
                viewModel.selectTool(tool)
                return true
            }
        }

        return false
    }

    private func arrowDelta(for keyCode: Int) -> (dx: CGFloat, dy: CGFloat)? {
        switch keyCode {
        case kVK_LeftArrow: return (-1, 0)
        case kVK_RightArrow: return (1, 0)
        case kVK_UpArrow: return (0, -1)
        case kVK_DownArrow: return (0, 1)
        default: return nil
        }
    }

    func performEscape() {
        if isEditingTextField() {
            (canvasView as? CanvasContainerScrollView)?.canvasView.commitInlineTextEditing()
            window?.makeFirstResponder(canvasView)
            return
        }
        guard viewModel.handleEscapeKey() else { return }
        guard viewModel.preferencesStore.preferences.escHideSaveImage else {
            closeEditorWindow()
            return
        }
        guard !isWindowClosed, !isClosing, !isSavingToClose, window?.attachedSheet == nil else { return }
        viewModel.onCommitPendingInlineEdits?()
        let snapshot = session.document
        guard !snapshot.outputBlocked else {
            showPendingReview()
            return
        }
        isSavingToClose = true
        viewModel.saveImage { [weak self] result in
            guard let self else { return }
            self.isSavingToClose = false
            guard case .success = result, self.session.document.hasSameContent(as: snapshot) else { return }
            self.closeEditorWindow()
        }
    }

    // MARK: - Main Menu Bar Target Actions (`SPEC §14.1`)

    @objc func menuOpenPreferences(_ sender: Any?) { viewModel.coordinator?.showPreferences(tab: nil) }
    @objc func menuShowEditor(_ sender: Any?) { viewModel.coordinator?.bringEditorToFront() }
    @objc func menuShowLibrary(_ sender: Any?) { viewModel.coordinator?.showLibraryPopover() }
    @objc func menuShowUploads(_ sender: Any?) { viewModel.coordinator?.showUploadsWindow() }
    @objc func menuShowPermissions(_ sender: Any?) { viewModel.coordinator?.showPermissionCheckSheet() }
    @objc func menuCopyImage(_ sender: Any?) { viewModel.copyImage() }
    @objc func menuCopyBase64(_ sender: Any?) { viewModel.copyBase64() }
    @objc func menuSaveImage(_ sender: Any?) { viewModel.saveImage() }
    @objc func menuSaveImageAs(_ sender: Any?) { viewModel.saveImageAs() }
    @objc func menuUploadImage(_ sender: Any?) { viewModel.uploadImage() }
    @objc func menuPinImage(_ sender: Any?) { viewModel.pinCurrentImage() }
    @objc func menuPrintImage(_ sender: Any?) { viewModel.printCurrentImage() }
    @objc func menuShareImage(_ sender: Any?) { viewModel.shareCurrentImage(relativeTo: window?.contentView) }
    @objc func menuOpenFile(_ sender: Any?) { viewModel.coordinator?.openImageFile(nil) }
    @objc func menuOpenClipboard(_ sender: Any?) { viewModel.coordinator?.openFromClipboard() }
    @objc func menuOpenInNewWindow(_ sender: Any?) { viewModel.openCurrentDocumentInNewWindow() }
    @objc func menuRestorePrevious(_ sender: Any?) { viewModel.restorePreviousPic() }
    @objc func menuGoToNext(_ sender: Any?) { viewModel.goToNextPic() }
    @objc func menuCloseWindow(_ sender: Any?) { closeEditorWindow() }

    @objc func menuUndo(_ sender: Any?) { viewModel.undo() }
    @objc func menuRedo(_ sender: Any?) { viewModel.redo() }
    @objc func menuResetCrop(_ sender: Any?) { viewModel.resetCrop() }
    @objc func menuTrimUniformBorders(_ sender: Any?) { viewModel.trimUniformBorders() }
    @objc func menuExpandCanvas(_ sender: Any?) { viewModel.expandCanvas() }
    @objc func menuRotateCW(_ sender: Any?) { viewModel.rotateClockwise() }
    @objc func menuRotateCCW(_ sender: Any?) { viewModel.rotateCounterclockwise() }
    @objc func menuRasterize(_ sender: Any?) { viewModel.rasterize() }
    @objc func menuDeleteSelected(_ sender: Any?) { session.deleteSelectedAnnotation() }
    @objc func menuSelectAll(_ sender: Any?) { session.selectAllAnnotations() }

    @objc func menuSelectTool(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let tool = ToolType(rawValue: raw) else { return }
        if tool == .conceal {
            viewModel.selectBlurEraseTool()
        } else {
            viewModel.selectTool(tool)
        }
    }

    @objc func menuSelectMosaicTool(_ sender: Any?) {
        viewModel.selectMosaicTool()
    }

    @objc func menuAddCapture(_ sender: Any?) { viewModel.addCapture() }
    @objc func menuToggleSnap(_ sender: Any?) { viewModel.toggleSnapToObjects() }
    @objc func menuRandomizeHandDrawn(_ sender: Any?) { viewModel.randomizeHandDrawn() }
    @objc func menuToggleBackdrop(_ sender: Any?) { viewModel.toggleBackdropInspector() }
    @objc func menuConvertRulerToArrow(_ sender: Any?) { viewModel.convertSelectedRulerToDoubleArrow() }

    @objc func menuSmartCut(_ sender: Any?) {
        if isEditingTextField() {
            NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: sender)
            return
        }
        if session.copySelectedAnnotations() {
            session.deleteSelectedAnnotation()
            viewModel.syncFromSession()
        }
    }

    @objc func menuSmartCopy(_ sender: Any?) {
        if isEditingTextField() {
            NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: sender)
            return
        }
        if session.copySelectedAnnotations() {
            return
        }
        viewModel.copyImage()
    }

    @objc func menuSmartPaste(_ sender: Any?) {
        if isEditingTextField() {
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
            return
        }
        if session.pasteFromClipboardOrInternal() {
            viewModel.syncFromSession()
        }
    }

    @objc func menuZoomIn(_ sender: Any?) { viewModel.zoomIn() }
    @objc func menuZoomOut(_ sender: Any?) { viewModel.zoomOut() }
    @objc func menuZoomToFit(_ sender: Any?) { viewModel.zoomToFit() }
    @objc func menuZoomToActual(_ sender: Any?) { viewModel.zoomToActualSize() }
    @objc func menuZoomToSelection(_ sender: Any?) { viewModel.zoomToSelection() }
    @objc func menuZoomSelectionTopLeft(_ sender: Any?) { session.zoomToSelectionTopLeft() }
    @objc func menuZoomSelectionBottomRight(_ sender: Any?) { session.zoomToSelectionBottomRight() }
    @objc func menuToggleFullScreen(_ sender: Any?) { window?.toggleFullScreen(sender) }
    @objc func menuToggleAlwaysOnTop(_ sender: Any?) { viewModel.toggleAlwaysOnTop() }
    @objc func menuToggleLargerWindow(_ sender: Any?) { viewModel.toggleLargerWindow() }

    // MARK: - NSMenuItemValidation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(menuUndo(_:)):
            return viewModel.canUndo
        case #selector(menuRedo(_:)):
            return viewModel.canRedo
        case #selector(menuResetCrop(_:)):
            return viewModel.hasCrop
        case #selector(menuRestorePrevious(_:)):
            return viewModel.canRestorePrevious
        case #selector(menuGoToNext(_:)):
            return viewModel.canGoToNext
        case #selector(menuZoomToSelection(_:)),
             #selector(menuZoomSelectionTopLeft(_:)),
             #selector(menuZoomSelectionBottomRight(_:)):
            return viewModel.activeSelectionRect != nil
        case #selector(menuDeleteSelected(_:)):
            return viewModel.selectedAnnotation != nil || viewModel.selectedAnnotationCount > 0
        case #selector(menuConvertRulerToArrow(_:)):
            return viewModel.hasSelectedRuler
        case #selector(menuToggleSnap(_:)):
            menuItem.state = viewModel.snapToObjects ? .on : .off
            return true
        case #selector(menuToggleAlwaysOnTop(_:)):
            menuItem.state = viewModel.alwaysOnTop ? .on : .off
            return true
        case #selector(menuToggleLargerWindow(_:)):
            menuItem.state = viewModel.largerWindow ? .on : .off
            return true
        case #selector(menuToggleBackdrop(_:)):
            menuItem.state = viewModel.isBackdropInspectorVisible ? .on : .off
            return true
        case #selector(menuSelectMosaicTool(_:)):
            menuItem.state = viewModel.isMosaicToolSelected ? .on : .off
            return true
        case #selector(menuSelectTool(_:)):
            if let raw = menuItem.representedObject as? String,
               let tool = ToolType(rawValue: raw) {
                if tool == .conceal {
                    menuItem.state = viewModel.isBlurEraseToolSelected ? .on : .off
                } else {
                    menuItem.state = (viewModel.activeTool == tool) ? .on : .off
                }
            }
            return true
        default:
            return true
        }
    }
}

// MARK: - Complete Jiest macOS Main Menu Bar (`SPEC §14.1`)

@MainActor
enum EditorMainMenuBuilder {
    static func buildMainMenu(target: EditorWindowController) -> NSMenu {
        let mainMenu = NSMenu(title: "MainMenu")

        // App Menu
        let appTitle = L10n.tr("app.name")
        let appItem = NSMenuItem(title: appTitle, action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: appTitle)
        appMenu.addItem(withTitle: L10n.tr("main_menu.app.about"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(makeItem(L10n.tr("main_menu.app.preferences"), action: #selector(EditorWindowController.menuOpenPreferences(_:)), key: ",", mods: [.command], target: target))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.tr("main_menu.app.hide"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: L10n.tr("main_menu.app.hide_others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: L10n.tr("main_menu.app.show_all"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.tr("main_menu.app.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File Menu
        let fileTitle = L10n.tr("main_menu.file")
        let fileItem = NSMenuItem(title: fileTitle, action: nil, keyEquivalent: "")
        let fileMenu = NSMenu(title: fileTitle)
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.copy_image"), action: #selector(EditorWindowController.menuCopyImage(_:)), key: "c", mods: [.command, .shift], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.copy_base64"), action: #selector(EditorWindowController.menuCopyBase64(_:)), key: "c", mods: [.command, .option], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.save_image"), action: #selector(EditorWindowController.menuSaveImage(_:)), key: "s", mods: [.command], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.save_image_as"), action: #selector(EditorWindowController.menuSaveImageAs(_:)), key: "s", mods: [.command, .shift], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.upload_image"), action: #selector(EditorWindowController.menuUploadImage(_:)), key: "e", mods: [.command], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.pin_to_screen"), action: #selector(EditorWindowController.menuPinImage(_:)), key: "p", mods: [.command], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.print"), action: #selector(EditorWindowController.menuPrintImage(_:)), key: "p", mods: [.command, .shift], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.share"), action: #selector(EditorWindowController.menuShareImage(_:)), key: "", mods: [], target: target))
        fileMenu.addItem(.separator())
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.open_in_new_window"), action: #selector(EditorWindowController.menuOpenInNewWindow(_:)), key: "n", mods: [.command], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.open_file"), action: #selector(EditorWindowController.menuOpenFile(_:)), key: "o", mods: [.command, .shift], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.open_clipboard"), action: #selector(EditorWindowController.menuOpenClipboard(_:)), key: "v", mods: [.command, .shift], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.restore_previous"), action: #selector(EditorWindowController.menuRestorePrevious(_:)), key: "[", mods: [.command], target: target))
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.go_next"), action: #selector(EditorWindowController.menuGoToNext(_:)), key: "]", mods: [.command], target: target))
        fileMenu.addItem(.separator())
        fileMenu.addItem(makeItem(L10n.tr("main_menu.file.close"), action: #selector(EditorWindowController.menuCloseWindow(_:)), key: "w", mods: [.command], target: target))
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit Menu
        let editTitle = L10n.tr("main_menu.edit")
        let editItem = NSMenuItem(title: editTitle, action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: editTitle)
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.undo"), action: #selector(EditorWindowController.menuUndo(_:)), key: "z", mods: [.command], target: target))
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.redo"), action: #selector(EditorWindowController.menuRedo(_:)), key: "z", mods: [.command, .shift], target: target))
        editMenu.addItem(.separator())
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.reset_crop"), action: #selector(EditorWindowController.menuResetCrop(_:)), key: "", mods: [], target: target))
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.trim_uniform_borders"), action: #selector(EditorWindowController.menuTrimUniformBorders(_:)), key: "", mods: [], target: target))
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.expand_canvas"), action: #selector(EditorWindowController.menuExpandCanvas(_:)), key: "", mods: [], target: target))
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.rotate_cw"), action: #selector(EditorWindowController.menuRotateCW(_:)), key: "]", mods: [.command, .shift], target: target))
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.rotate_ccw"), action: #selector(EditorWindowController.menuRotateCCW(_:)), key: "[", mods: [.command, .shift], target: target))
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.rasterize"), action: #selector(EditorWindowController.menuRasterize(_:)), key: "r", mods: [.command, .shift], target: target))
        editMenu.addItem(.separator())
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.cut"), action: #selector(EditorWindowController.menuSmartCut(_:)), key: "x", mods: [.command], target: target))
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.copy"), action: #selector(EditorWindowController.menuSmartCopy(_:)), key: "c", mods: [.command], target: target))
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.paste"), action: #selector(EditorWindowController.menuSmartPaste(_:)), key: "v", mods: [.command], target: target))
        let pasteMatchStyle = NSMenuItem(
            title: L10n.tr("main_menu.edit.paste_match_style"),
            action: #selector(NSTextView.pasteAsPlainText(_:)),
            keyEquivalent: "v"
        )
        pasteMatchStyle.keyEquivalentModifierMask = [.command, .option, .shift]
        editMenu.addItem(pasteMatchStyle)
        // Bare Backspace is handled in keyDown when not editing text so NSTextView/NSTextField never lose Backspace.
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.delete"), action: #selector(EditorWindowController.menuDeleteSelected(_:)), key: "", mods: [], target: target))
        editMenu.addItem(makeItem(L10n.tr("main_menu.edit.select_all"), action: #selector(EditorWindowController.menuSelectAll(_:)), key: "a", mods: [.command], target: target))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // Draw Menu (no bare single-key keyEquivalents so typing in NSTextView / NSTextField is never hijacked)
        let drawTitle = L10n.tr("main_menu.draw")
        let drawItem = NSMenuItem(title: drawTitle, action: nil, keyEquivalent: "")
        let drawMenu = NSMenu(title: drawTitle)
        let drawTools: [ToolType] = [
            .arrow, .text, .rectangle, .freehand, .highlighter,
            .conceal, .spotlight, .counter, .oval, .line, .magnifier
        ]
        for tool in drawTools {
            let hint = tool.shortcutKey.map { " (\(String($0).uppercased()))" } ?? ""
            let item = makeItem(
                "\(tool.displayName)\(hint)",
                action: #selector(EditorWindowController.menuSelectTool(_:)),
                key: "",
                mods: [],
                target: target
            )
            item.representedObject = tool.rawValue
            drawMenu.addItem(item)

            if tool == .conceal {
                drawMenu.addItem(
                    makeItem(
                        L10n.tr("tool.mosaic"),
                        action: #selector(EditorWindowController.menuSelectMosaicTool(_:)),
                        key: "",
                        mods: [],
                        target: target
                    )
                )
            }
        }
        drawMenu.addItem(makeItem(L10n.tr("main_menu.draw.add_capture"), action: #selector(EditorWindowController.menuAddCapture(_:)), key: "", mods: [], target: target))
        drawMenu.addItem(makeItem(L10n.tr("main_menu.draw.backdrop_inspector"), action: #selector(EditorWindowController.menuToggleBackdrop(_:)), key: "", mods: [], target: target))
        drawMenu.addItem(.separator())
        drawMenu.addItem(makeItem(L10n.tr("main_menu.draw.snap_to_objects"), action: #selector(EditorWindowController.menuToggleSnap(_:)), key: "", mods: [], target: target))
        drawMenu.addItem(makeItem(L10n.tr("main_menu.draw.randomize_hand_drawn"), action: #selector(EditorWindowController.menuRandomizeHandDrawn(_:)), key: "r", mods: [.command], target: target))
        drawMenu.addItem(makeItem(L10n.tr("main_menu.draw.convert_ruler_to_arrow"), action: #selector(EditorWindowController.menuConvertRulerToArrow(_:)), key: "\r", mods: [.command], target: target))
        drawItem.submenu = drawMenu
        mainMenu.addItem(drawItem)

        // Zoom & Window Menu (no bare q/w keyEquivalents so text input is never hijacked)
        let zoomTitle = L10n.tr("main_menu.zoom")
        let zoomItem = NSMenuItem(title: zoomTitle, action: nil, keyEquivalent: "")
        let zoomMenu = NSMenu(title: zoomTitle)
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.in"), action: #selector(EditorWindowController.menuZoomIn(_:)), key: "+", mods: [.command], target: target))
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.out"), action: #selector(EditorWindowController.menuZoomOut(_:)), key: "-", mods: [.command], target: target))
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.fit"), action: #selector(EditorWindowController.menuZoomToFit(_:)), key: "1", mods: [.command], target: target))
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.actual"), action: #selector(EditorWindowController.menuZoomToActual(_:)), key: "0", mods: [.command], target: target))
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.selection"), action: #selector(EditorWindowController.menuZoomToSelection(_:)), key: "2", mods: [.command], target: target))
        zoomMenu.addItem(.separator())
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.selection_top_left"), action: #selector(EditorWindowController.menuZoomSelectionTopLeft(_:)), key: "", mods: [], target: target))
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.selection_bottom_right"), action: #selector(EditorWindowController.menuZoomSelectionBottomRight(_:)), key: "", mods: [], target: target))
        zoomMenu.addItem(.separator())
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.always_on_top"), action: #selector(EditorWindowController.menuToggleAlwaysOnTop(_:)), key: "", mods: [], target: target))
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.larger_window"), action: #selector(EditorWindowController.menuToggleLargerWindow(_:)), key: "", mods: [], target: target))
        zoomMenu.addItem(makeItem(L10n.tr("main_menu.zoom.toggle_full_screen"), action: #selector(EditorWindowController.menuToggleFullScreen(_:)), key: "f", mods: [.command, .control], target: target))
        zoomItem.submenu = zoomMenu
        mainMenu.addItem(zoomItem)

        // Window Menu
        let windowTitle = L10n.tr("main_menu.window")
        let windowItem = NSMenuItem(title: windowTitle, action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: windowTitle)
        let minimizeItem = NSMenuItem(title: L10n.tr("main_menu.window.minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        minimizeItem.keyEquivalentModifierMask = [.command]
        windowMenu.addItem(minimizeItem)
        windowMenu.addItem(withTitle: L10n.tr("main_menu.window.zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(makeItem(L10n.tr("main_menu.window.show_editor"), action: #selector(EditorWindowController.menuShowEditor(_:)), key: "", mods: [], target: target))
        windowMenu.addItem(makeItem(L10n.tr("main_menu.app.preferences"), action: #selector(EditorWindowController.menuOpenPreferences(_:)), key: "", mods: [], target: target))
        windowMenu.addItem(makeItem(L10n.tr("main_menu.window.library"), action: #selector(EditorWindowController.menuShowLibrary(_:)), key: "", mods: [], target: target))
        windowMenu.addItem(makeItem(L10n.tr("main_menu.window.uploads"), action: #selector(EditorWindowController.menuShowUploads(_:)), key: "", mods: [], target: target))
        windowMenu.addItem(makeItem(L10n.tr("main_menu.window.permissions"), action: #selector(EditorWindowController.menuShowPermissions(_:)), key: "", mods: [], target: target))
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: L10n.tr("main_menu.window.bring_all_to_front"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        return mainMenu
    }

    static func installMainMenu(target: EditorWindowController) {
        let mainMenu = buildMainMenu(target: target)
        NSApp.mainMenu = mainMenu
        let windowTitle = L10n.tr("main_menu.window")
        if let windowMenu = mainMenu.items.first(where: { $0.submenu?.title == windowTitle })?.submenu {
            NSApp.windowsMenu = windowMenu
        }
    }

    private static func makeItem(
        _ title: String,
        action: Selector,
        key: String,
        mods: NSEvent.ModifierFlags,
        target: AnyObject
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = mods
        item.target = target
        return item
    }
}
