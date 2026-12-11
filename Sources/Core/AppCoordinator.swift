import AppKit
import Combine
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// Central orchestrator coordinating Capture, Canvas, Tools, UI, and System modules.
@MainActor
public final class AppCoordinator: ObservableObject, AppCoordinating {
    public let preferencesStore: PreferencesStore
    public let captureServices: CaptureModuleServices
    public let canvasServices: CanvasModuleServices
    public let toolsServices: ToolsModuleServices
    public let uiServices: UIModuleServices
    public let systemServices: SystemModuleServices

    @Published public private(set) var lastCaptureResult: CaptureResult?
    @Published public private(set) var activeScrollingState: ScrollingCaptureState = .idle

    private var cancellables: Set<AnyCancellable> = []
    private var isStarted = false
    private var isUnitTestHost = false
    private let filenameEngine = FilenameTemplateEngine()

    public init(
        preferencesStore: PreferencesStore,
        captureServices: CaptureModuleServices,
        canvasServices: CanvasModuleServices,
        toolsServices: ToolsModuleServices,
        uiServices: UIModuleServices,
        systemServices: SystemModuleServices
    ) {
        self.preferencesStore = preferencesStore
        self.captureServices = captureServices
        self.canvasServices = canvasServices
        self.toolsServices = toolsServices
        self.uiServices = uiServices
        self.systemServices = systemServices
    }

    public func start(isUnitTestHost: Bool = false) {
        guard !isStarted else { return }
        self.isStarted = true
        self.isUnitTestHost = isUnitTestHost

        LocalizationManager.shared.apply(language: preferencesStore.preferences.appLanguage)
        observeLanguageChanges()

        uiServices.editorWindows.configure(coordinator: self)
        uiServices.pinnedWindows.configure(coordinator: self)
        uiServices.captureStack.configure(coordinator: self)

        guard !isUnitTestHost else {
            BSLog.app.info("AppCoordinator started in unit-test host mode.")
            return
        }

        uiServices.menuBar.install(coordinator: self)
        uiServices.menuBar.updateVisibility(isHidden: preferencesStore.preferences.hideMenuBarIcon)

        registerHotkeys(preferencesStore.preferences.hotkeys)
        observePreferences()
        BSLog.app.info("AppCoordinator started.")
    }

    private func observeLanguageChanges() {
        preferencesStore.$preferences
            .map(\.appLanguage)
            .removeDuplicates()
            .dropFirst()
            .sink { language in
                LocalizationManager.shared.apply(language: language)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    LocalizationManager.shared.refreshSystemLanguage()
                    if !self.isUnitTestHost {
                        self.uiServices.menuBar.refreshMenu()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func observePreferences() {
        preferencesStore.$preferences
            .dropFirst()
            .sink { [weak self] prefs in
                guard let self else { return }
                LocalizationManager.shared.apply(language: prefs.appLanguage)
                self.uiServices.menuBar.updateVisibility(isHidden: prefs.hideMenuBarIcon)
                self.uiServices.menuBar.refreshMenu()
                self.registerHotkeys(prefs.hotkeys)
            }
            .store(in: &cancellables)
    }

    private func registerHotkeys(_ mapping: [HotkeyAction: KeyCombo]) {
        systemServices.hotkeys.registerHotkeys(mapping) { [weak self] action in
            self?.triggerHotkey(action)
        }
    }

    // MARK: - Hotkey & Command Dispatch

    public func triggerHotkey(_ action: HotkeyAction) {
        switch action {
        case .captureFullscreen:
            triggerCapture(.fullscreen, overridePostActions: nil)
        case .captureArea:
            triggerCapture(.area, overridePostActions: nil)
        case .captureActiveWindow:
            triggerCapture(.activeWindow, overridePostActions: nil)
        case .captureAnyWindow:
            triggerCapture(.anyWindow, overridePostActions: nil)
        case .captureScrollingDown:
            triggerCapture(.scrollingDown, overridePostActions: nil)
        case .captureScrollingUp:
            triggerCapture(.scrollingUp, overridePostActions: nil)
        case .repeatLastArea:
            triggerCapture(.repeatArea, overridePostActions: nil)
        case .captureDelayed:
            triggerCapture(.delayed(seconds: preferencesStore.preferences.defaultDelaySeconds, target: .area), overridePostActions: nil)
        case .instantOCR:
            performQuickOCR()
        case .loadFromClipboard:
            openFromClipboard()
        case .showApp:
            bringEditorToFront()
        case .toggleCaptureStack:
            toggleCaptureStackTransaction()
        }
    }

    public func triggerCapture(_ mode: CaptureMode, overridePostActions: PostCaptureActions? = nil) {
        switch mode {
        case .ocrArea:
            performQuickOCR()
            return
        case .colorPicker:
            startColorPicker()
            return
        case .pixelRuler:
            startPixelRuler()
            return
        case .clipboard:
            openFromClipboard()
            return
        case .file(let url):
            openImageFile(url)
            return
        case .appendCapture:
            appendCaptureToActiveEditor()
            return
        default:
            break
        }

        let options = CaptureOptions.from(
            preferences: preferencesStore.preferences,
            overridePostActions: overridePostActions
        )

        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.executeCapture(mode: mode, options: options)
                self.handleCaptureCompletion(
                    result,
                    mode: mode,
                    overridePostActions: overridePostActions
                )
            } catch JiestError.captureCancelled {
                BSLog.capture.debug("Capture cancelled by user.")
            } catch JiestError.screenRecordingPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: true, missingAccessibility: false)
            } catch JiestError.accessibilityPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: false, missingAccessibility: true)
            } catch {
                BSLog.capture.error("Capture failed: \(error.localizedDescription, privacy: .public)")
                self.notify(title: L10n.tr("hud.capture_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }
    }

    private func executeCapture(mode: CaptureMode, options: CaptureOptions) async throws -> CaptureResult {
        switch mode {
        case .fullscreen:
            return try await captureServices.screenCapture.captureFullscreen(displayID: nil, options: options)
        case .area:
            return try await captureServices.screenCapture.captureArea(rect: nil, options: options)
        case .repeatArea:
            return try await captureServices.screenCapture.repeatLastArea(options: options)
        case .activeWindow:
            return try await captureServices.screenCapture.captureActiveWindow(options: options)
        case .anyWindow:
            return try await captureServices.screenCapture.captureAnyWindow(windowID: nil, options: options)
        case .scrollingDown:
            var opts = options
            opts.scrollDirection = .down
            return try await captureServices.scrollingCapture.startScrollingCapture(
                direction: .down,
                in: nil,
                options: opts
            ) { [weak self] state in
                Task { @MainActor [weak self] in self?.activeScrollingState = state }
            }
        case .scrollingUp:
            var opts = options
            opts.scrollDirection = .up
            return try await captureServices.scrollingCapture.startScrollingCapture(
                direction: .up,
                in: nil,
                options: opts
            ) { [weak self] state in
                Task { @MainActor [weak self] in self?.activeScrollingState = state }
            }
        case .delayed(let seconds, let target):
            return try await captureServices.screenCapture.captureDelayed(
                seconds: seconds,
                target: target,
                options: options,
                onTick: nil
            )
        case .appendCapture, .ocrArea, .colorPicker, .pixelRuler, .clipboard, .file:
            throw JiestError.captureFailed(L10n.tr("error.capture_dedicated_handler", mode.displayName))
        }
    }

    public func handleCaptureCompletion(
        _ result: CaptureResult,
        mode: CaptureMode? = nil,
        overridePostActions: PostCaptureActions? = nil
    ) {
        lastCaptureResult = result
        let prefs = preferencesStore.preferences
        let effectiveMode = mode ?? result.metadata.mode
        let actions = overridePostActions ?? prefs.afterCaptureActions

        let doc = ScreenshotDocument(captureResult: result, defaultBackdrop: prefs.defaultBackdrop)
        systemServices.sessionHistory.record(doc)

        // When Capture Stack Staging Mode transaction is active, automatically push every capture onto the stack
        // without interrupting consecutive multi-shot captures across Area / Fullscreen / Window / Scrolling modes.
        if uiServices.captureStack.state.isRecording {
            uiServices.captureStack.pushCapture(doc)
            uiServices.menuBar.flashConfirmationIcon()
            if !isUnitTestHost {
                uiServices.menuBar.refreshMenu()
            }

            var savedURL: URL?
            if actions.contains(.copy) {
                try? copyRenderedImage(result.image, scaleFactor: result.scaleFactor)
            }
            if actions.contains(.save) {
                savedURL = try? saveRenderedImage(result.image, metadata: result.metadata, customURL: nil)
            }
            if overridePostActions?.contains(.edit) == true {
                uiServices.editorWindows.openEditor(for: doc)
            } else {
                notify(
                    title: L10n.tr("hud.stack_item_added", uiServices.captureStack.items.count),
                    subtitle: L10n.tr("hud.stack_item_added_subtitle"),
                    systemImage: "square.stack.3d.up.fill"
                )
            }

            let library = systemServices.library
            let recordedURL = savedURL
            Task {
                _ = try? await library.record(capture: result, savedURL: recordedURL)
            }
            return
        }

        var savedURL: URL?
        if actions.contains(.copy) {
            do {
                try copyRenderedImage(result.image, scaleFactor: result.scaleFactor)
                uiServices.menuBar.flashConfirmationIcon()
                notify(title: L10n.tr("hud.copied_to_clipboard"), subtitle: nil, systemImage: "doc.on.clipboard")
            } catch {
                notify(title: L10n.tr("hud.copy_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }

        if actions.contains(.save) {
            do {
                let url = try saveRenderedImage(result.image, metadata: result.metadata, customURL: nil)
                savedURL = url
                uiServices.menuBar.flashConfirmationIcon()
                notify(title: L10n.tr("hud.saved_screenshot"), subtitle: url.lastPathComponent, systemImage: "checkmark.circle")
            } catch {
                notify(title: L10n.tr("hud.save_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }

        if actions.contains(.upload) {
            uploadRenderedImage(result.image, metadata: result.metadata)
        }

        if actions.contains(.pin) {
            pinImage(result.image, scaleFactor: result.scaleFactor, title: result.metadata.sourceWindowTitle)
        }

        if actions.contains(.thumbnail) {
            uiServices.editorWindows.showQuickPreviewThumbnail(for: result)
        } else if actions.contains(.edit) {
            uiServices.editorWindows.openEditor(for: doc)
        } else if actions.contains(.show) {
            switch effectiveMode {
            case .area, .repeatArea:
                switch prefs.areaPostAction {
                case .editor:
                    uiServices.editorWindows.openEditor(for: doc)
                case .thumbnail:
                    uiServices.editorWindows.showQuickPreviewThumbnail(for: result)
                case .none:
                    break
                }
            default:
                uiServices.editorWindows.openEditor(for: doc)
            }
        }

        let library = systemServices.library
        let recordedURL = savedURL
        Task {
            _ = try? await library.record(capture: result, savedURL: recordedURL)
        }
    }

    public func handleIncomingURL(_ url: URL) {
        if url.isFileURL {
            openImageFile(url)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let handled = await self.systemServices.urlRouter.handle(url: url, coordinator: self)
            if !handled {
                BSLog.system.warning("URL command not executed: \(url.absoluteString, privacy: .public)")
            }
        }
    }

    public func openImageFile(_ url: URL?) {
        let targetURL: URL?
        if let url {
            targetURL = url
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.png, .jpeg, .gif, .webP, .heic, .tiff, .bmp, .image]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            targetURL = (panel.runModal() == .OK) ? panel.url : nil
        }

        guard let resolvedURL = targetURL else { return }
        do {
            let decoded = try toolsServices.imageEncoding.decodeImage(from: resolvedURL)
            let metadata = CaptureMetadata(
                capturedAt: Date(),
                mode: .file(resolvedURL),
                sourceWindowTitle: resolvedURL.lastPathComponent,
                backingScaleFactor: decoded.scaleFactor,
                fileURL: resolvedURL
            )
            let result = CaptureResult(image: decoded.image, scaleFactor: decoded.scaleFactor, metadata: metadata)
            lastCaptureResult = result
            let doc = ScreenshotDocument(captureResult: result, defaultBackdrop: preferencesStore.preferences.defaultBackdrop)
            systemServices.sessionHistory.record(doc)
            uiServices.editorWindows.openEditor(for: doc)
        } catch {
            notify(title: L10n.tr("hud.could_not_open_file"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
        }
    }

    public func openFromClipboard() {
        guard let payload = systemServices.exportClipboard.readImageFromClipboard() else {
            notify(title: L10n.tr("hud.clipboard_empty"), subtitle: L10n.tr("hud.clipboard_empty_subtitle"), systemImage: "clipboard")
            return
        }
        let metadata = CaptureMetadata(capturedAt: Date(), mode: .clipboard, backingScaleFactor: payload.scaleFactor)
        let result = CaptureResult(image: payload.image, scaleFactor: payload.scaleFactor, metadata: metadata)
        lastCaptureResult = result
        let doc = ScreenshotDocument(captureResult: result, defaultBackdrop: preferencesStore.preferences.defaultBackdrop)
        systemServices.sessionHistory.record(doc)
        uiServices.editorWindows.openEditor(for: doc)
    }

    public func bringEditorToFront() {
        if let editorManager = uiServices.editorWindows as? EditorWindowManager,
           let last = lastCaptureResult,
           editorManager.activeSession?.document.id != last.id,
           (editorManager.activeEditorController == nil || editorManager.activeEditorController?.isWindowClosed == true) {
            uiServices.editorWindows.openEditor(for: last)
        } else if uiServices.editorWindows.activeSession != nil {
            uiServices.editorWindows.bringEditorToFront()
        } else if let last = lastCaptureResult {
            uiServices.editorWindows.openEditor(for: last)
        } else {
            showPreferences(tab: .general)
        }
    }

    public func restorePreviousPic() {
        if let activeDoc = uiServices.editorWindows.activeSession?.document {
            systemServices.sessionHistory.updateCurrent(activeDoc)
        }
        guard let prev = systemServices.sessionHistory.restorePrevious() else {
            notify(title: L10n.tr("hud.no_previous_capture"), subtitle: nil, systemImage: "clock.arrow.circlepath")
            return
        }
        uiServices.editorWindows.openEditor(for: prev)
    }

    public func goToNextPic() {
        if let activeDoc = uiServices.editorWindows.activeSession?.document {
            systemServices.sessionHistory.updateCurrent(activeDoc)
        }
        guard let next = systemServices.sessionHistory.goToNext() else {
            notify(title: L10n.tr("hud.at_latest_capture"), subtitle: nil, systemImage: "clock.arrow.circlepath")
            return
        }
        uiServices.editorWindows.openEditor(for: next)
    }

    public func showPreferences(tab: PreferencesTab? = nil) {
        uiServices.editorWindows.openPreferences(initialTab: tab)
    }

    public func showLibraryPopover() {
        uiServices.menuBar.showLibraryPopover()
    }

    public func showUploadsWindow() {
        uiServices.editorWindows.openUploadsWindow()
    }

    public func pinImage(_ image: CGImage, scaleFactor: CGFloat, title: String?) {
        _ = uiServices.pinnedWindows.pinImage(image, scaleFactor: scaleFactor, initialFrame: nil, title: title)
    }

    public func saveRenderedImage(_ image: CGImage, metadata: CaptureMetadata, customURL: URL?) throws -> URL {
        try systemServices.exportClipboard.saveImage(
            image,
            metadata: metadata,
            preferences: preferencesStore.preferences,
            customURL: customURL
        )
    }

    public func saveRenderedImageAs(_ image: CGImage, metadata: CaptureMetadata) {
        systemServices.exportClipboard.presentSaveAsPanel(
            for: image,
            metadata: metadata,
            preferences: preferencesStore.preferences
        ) { [weak self] result in
            switch result {
            case .success(let url):
                self?.uiServices.editorWindows.activeSession?.markSaved(at: url)
                self?.uiServices.menuBar.flashConfirmationIcon()
                self?.notify(title: L10n.tr("hud.saved_screenshot"), subtitle: url.lastPathComponent, systemImage: "checkmark.circle")
            case .failure(JiestError.captureCancelled):
                break
            case .failure(let error):
                self?.notify(title: L10n.tr("hud.save_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }
    }

    public func copyRenderedImage(_ image: CGImage, scaleFactor: CGFloat) throws {
        try systemServices.exportClipboard.copyImageToClipboard(
            image,
            scaleFactor: scaleFactor,
            preferences: preferencesStore.preferences
        )
    }

    public func copyRenderedImageAsBase64(_ image: CGImage, scaleFactor: CGFloat) throws {
        try systemServices.exportClipboard.copyBase64ToClipboard(
            image,
            scaleFactor: scaleFactor,
            preferences: preferencesStore.preferences
        )
    }

    public func uploadRenderedImage(_ image: CGImage, metadata: CaptureMetadata) {
        let prefs = preferencesStore.preferences
        guard prefs.s3UploadConfig.isConfigured else {
            notify(
                title: L10n.tr("hud.cloud_upload_not_configured"),
                subtitle: L10n.tr("hud.cloud_upload_not_configured_subtitle"),
                systemImage: "icloud.slash"
            )
            return
        }

        let context = FilenameTemplateEngine.Context(
            date: metadata.capturedAt,
            metadata: metadata,
            pixelSize: CGSize(width: image.width, height: image.height)
        )
        let baseName = filenameEngine.renderBaseName(template: prefs.filenameTemplate, context: context)

        Task { [weak self] in
            guard let self else { return }
            do {
                let encoded = try self.toolsServices.imageEncoding.encode(
                    image,
                    format: prefs.saveFormat,
                    quality: prefs.lossyQuality,
                    scaleFactor: metadata.backingScaleFactor,
                    downscaleTo1x: prefs.downscaleRetinaTo1x
                )
                let filename = "\(baseName).\(encoded.resolvedFormat.fileExtension)"
                let record = try await self.systemServices.s3Upload.upload(
                    data: encoded.data,
                    filename: filename,
                    contentType: encoded.resolvedFormat.mimeType,
                    config: prefs.s3UploadConfig
                )
                self.systemServices.exportClipboard.copyTextToClipboard(record.publicURL.absoluteString)
                self.uiServices.menuBar.flashConfirmationIcon()
                self.notify(
                    title: L10n.tr("hud.uploaded_link_copied"),
                    subtitle: record.publicURL.absoluteString,
                    systemImage: "icloud.and.arrow.up"
                )
            } catch {
                self.notify(title: L10n.tr("hud.upload_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }
    }

    public func performQuickOCR() {
        let options = CaptureOptions.from(preferences: preferencesStore.preferences)
        Task { [weak self] in
            guard let self else { return }
            do {
                let captured = try await self.captureServices.screenCapture.captureArea(rect: nil, options: options)
                self.performOCR(on: captured.image, region: nil)
            } catch JiestError.captureCancelled {
                BSLog.capture.debug("Instant OCR cancelled.")
            } catch JiestError.screenRecordingPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: true, missingAccessibility: false)
            } catch JiestError.accessibilityPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: false, missingAccessibility: true)
            } catch {
                self.notify(title: L10n.tr("hud.ocr_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }
    }

    public func performOCR(on image: CGImage, region: CGRect?) {
        let prefs = preferencesStore.preferences
        Task { [weak self] in
            guard let self else { return }
            do {
                let ocrResult = try await self.toolsServices.ocr.recognizeText(
                    in: image,
                    regionOfInterest: region,
                    primaryLanguage: prefs.primaryOCRLanguage,
                    removeLineBreaks: prefs.ocrRemoveLineBreaks,
                    detectQRCodes: true
                )
                if let qr = ocrResult.qrCodes.first, (ocrResult.fullText.isEmpty || qr.url != nil) {
                    self.systemServices.exportClipboard.copyTextToClipboard(qr.payload)
                    let qrURL = qr.url
                    let openAction: (@MainActor () -> Void)? = qrURL.map { url in
                        { @MainActor in
                            NSWorkspace.shared.open(url)
                        }
                    }
                    self.uiServices.editorWindows.showHUDNotification(
                        title: qrURL != nil ? L10n.tr("hud.qr_copied_open_url") : L10n.tr("hud.qr_code_copied"),
                        subtitle: qr.payload,
                        systemImage: "qrcode",
                        actionTitle: qrURL != nil ? L10n.tr("hud.open_url") : nil,
                        onAction: openAction
                    )
                } else if !ocrResult.fullText.isEmpty {
                    self.systemServices.exportClipboard.copyTextToClipboard(ocrResult.fullText)
                    self.notify(
                        title: L10n.tr("hud.text_copied"),
                        subtitle: String(ocrResult.fullText.prefix(80)),
                        systemImage: "text.viewfinder"
                    )
                } else {
                    self.notify(title: L10n.tr("hud.no_text_or_qr"), subtitle: nil, systemImage: "text.viewfinder")
                }
            } catch {
                self.notify(title: L10n.tr("hud.ocr_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }
    }

    public func startColorPicker() {
        let format = preferencesStore.preferences.defaultColorFormat
        Task { [weak self] in
            guard let self else { return }
            do {
                if let sample = try await self.captureServices.screenUtilities.startColorPicker(format: format) {
                    self.systemServices.exportClipboard.copyTextToClipboard(sample.formattedValue)
                    self.notify(title: L10n.tr("hud.color_copied"), subtitle: sample.formattedValue, systemImage: "eyedropper")
                }
            } catch JiestError.captureCancelled {
                BSLog.capture.debug("Color picker cancelled.")
            } catch JiestError.screenRecordingPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: true, missingAccessibility: false)
            } catch JiestError.accessibilityPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: false, missingAccessibility: true)
            } catch {
                self.notify(title: L10n.tr("hud.color_picker_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }
    }

    public func startPixelRuler() {
        let unit = preferencesStore.preferences.measurementUnit
        Task { [weak self] in
            guard let self else { return }
            do {
                if let measurement = try await self.captureServices.screenUtilities.startPixelRuler(unit: unit) {
                    self.notify(title: L10n.tr("hud.measured"), subtitle: measurement.formattedPrimarySpan, systemImage: "ruler")
                }
            } catch JiestError.captureCancelled {
                BSLog.capture.debug("Pixel ruler cancelled.")
            } catch JiestError.screenRecordingPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: true, missingAccessibility: false)
            } catch JiestError.accessibilityPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: false, missingAccessibility: true)
            } catch {
                self.notify(title: L10n.tr("hud.ruler_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }
    }

    public func appendCaptureToActiveEditor() {
        guard let session = uiServices.editorWindows.activeSession else {
            triggerCapture(.area, overridePostActions: [.edit])
            return
        }
        let options = CaptureOptions.from(preferences: preferencesStore.preferences)
        Task { [weak self] in
            guard let self else { return }
            self.uiServices.editorWindows.setEditorHidden(true)
            defer { self.uiServices.editorWindows.setEditorHidden(false) }
            do {
                let captured = try await self.captureServices.screenCapture.captureArea(rect: nil, options: options)
                try session.insertImageOverlay(captured.image, at: nil)
                self.uiServices.editorWindows.bringEditorToFront()
            } catch JiestError.captureCancelled {
                BSLog.capture.debug("Append capture cancelled.")
            } catch JiestError.screenRecordingPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: true, missingAccessibility: false)
            } catch JiestError.accessibilityPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: false, missingAccessibility: true)
            } catch {
                self.notify(title: L10n.tr("hud.add_capture_failed"), subtitle: error.localizedDescription, systemImage: "exclamationmark.triangle")
            }
        }
    }

    // MARK: - Capture Stack Staging Mode (`堆栈暂存模式`)

    public func toggleCaptureStackTransaction() {
        let wasRecording = uiServices.captureStack.state.isRecording
        uiServices.captureStack.toggleTransaction()
        if !isUnitTestHost {
            uiServices.menuBar.refreshMenu()
        }

        if wasRecording {
            let count = uiServices.captureStack.items.count
            if count > 0 {
                notify(
                    title: L10n.tr("hud.stack_committed", count),
                    subtitle: L10n.tr("hud.stack_committed_subtitle"),
                    systemImage: "square.stack.3d.up.badge.automatic.fill"
                )
            } else {
                notify(
                    title: L10n.tr("hud.stack_ended_empty"),
                    subtitle: nil,
                    systemImage: "square.stack.3d.up.slash"
                )
            }
        } else {
            notify(
                title: L10n.tr("hud.stack_started"),
                subtitle: L10n.tr("hud.stack_started_subtitle"),
                systemImage: "square.stack.3d.up.fill"
            )
        }
    }

    public func startCaptureStackTransaction() {
        guard !uiServices.captureStack.state.isRecording else { return }
        uiServices.captureStack.startTransaction()
        if !isUnitTestHost {
            uiServices.menuBar.refreshMenu()
        }
        notify(
            title: L10n.tr("hud.stack_started"),
            subtitle: L10n.tr("hud.stack_started_subtitle"),
            systemImage: "square.stack.3d.up.fill"
        )
    }

    public func finishCaptureStackTransaction() {
        guard uiServices.captureStack.state.isRecording else { return }
        uiServices.captureStack.finishTransaction()
        if !isUnitTestHost {
            uiServices.menuBar.refreshMenu()
        }
        let count = uiServices.captureStack.items.count
        if count > 0 {
            notify(
                title: L10n.tr("hud.stack_committed", count),
                subtitle: L10n.tr("hud.stack_committed_subtitle"),
                systemImage: "square.stack.3d.up.badge.automatic.fill"
            )
        } else {
            notify(
                title: L10n.tr("hud.stack_ended_empty"),
                subtitle: nil,
                systemImage: "square.stack.3d.up.slash"
            )
        }
    }

    public func saveAllCaptureStackItems() {
        uiServices.captureStack.promptAndSaveAll()
    }

    public func closeCaptureStack() {
        uiServices.captureStack.closeFloatingWindowAndDestroyData()
        if !isUnitTestHost {
            uiServices.menuBar.refreshMenu()
        }
    }

    private func notify(title: String, subtitle: String?, systemImage: String?) {
        guard preferencesStore.preferences.confirmationStyle != .none else { return }
        uiServices.editorWindows.showHUDNotification(
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            actionTitle: nil,
            onAction: nil
        )
    }
}
