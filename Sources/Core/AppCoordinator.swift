import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO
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
    @Published public private(set) var isScreenRecording: Bool = false

    private var cancellables: Set<AnyCancellable> = []
    public static let permissionOnboardingPromptedKey = "com.jiest.onboarding.permissionPrompted.v1"

    private var isStarted = false
    private var isUnitTestHost = false
    private let filenameEngine = FilenameTemplateEngine()

    private let screenRecorder = ScreenRecordingService()
    private let recordingHUD = RecordingControlHUDController()
    private var recordingLimitTask: Task<Void, Never>?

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

        JiestIntentBridge.shared.coordinator = self
        systemServices.localIPC.start(coordinator: self)

        uiServices.menuBar.install(coordinator: self)
        uiServices.menuBar.updateVisibility(isHidden: preferencesStore.preferences.hideMenuBarIcon)

        registerHotkeys(preferencesStore.preferences.hotkeys)
        observePreferences()

        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.systemServices.cloudUploadRouter.loadRepoCredential()
            await self.uiServices.pinnedWindows.restorePersistedPinnedWindows()
            self.uiServices.menuBar.refreshMenu()
            await self.checkPermissionsOnFirstLaunchIfNeeded()
        }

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
        case .toggleRecording:
            if isScreenRecording {
                stopScreenRecording()
            } else {
                startScreenRecording(format: preferencesStore.preferences.recordingConfig.format, fullscreen: false)
            }
        case .disableAllClickThrough:
            disableAllClickThrough()
        case .openLibrary:
            showLibraryPopover()
        case .togglePinnedVisibility:
            uiServices.pinnedWindows.togglePinnedWindowsVisibility()
        case .pinClipboard:
            pinFromClipboard()
        case .toggleRecordingPause:
            toggleScreenRecordingPause()
        case .stopRecording:
            stopScreenRecording()
        }
    }

    public func disableAllClickThrough() {
        uiServices.pinnedWindows.disableAllClickThrough()
        if !isUnitTestHost {
            uiServices.menuBar.refreshMenu()
        }
    }

    public func pinFromClipboard() {
        guard let payload = systemServices.exportClipboard.readImageFromClipboard() else {
            notifyInfo(
                title: L10n.tr("hud.clipboard_empty"),
                subtitle: L10n.tr("hud.clipboard_empty_subtitle"),
                systemImage: "clipboard"
            )
            return
        }
        pinImage(payload.image, scaleFactor: payload.scaleFactor, title: L10n.tr("capture_mode.clipboard"))
    }

    public func prepareForTermination() {
        systemServices.hotkeys.unregisterAll()
        systemServices.localIPC.stop()
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        if isScreenRecording {
            isScreenRecording = false
            recordingHUD.dismiss()
            let recorder = screenRecorder
            Task {
                await recorder.cancelRecording()
            }
        }
        HelperProcessSupervisor.shared.terminateHelper()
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
                self.notifyError(
                    title: L10n.tr("hud.capture_failed"),
                    subtitle: error.localizedDescription,
                    actionTitle: L10n.tr("hud.retry"),
                    onAction: { [weak self] in
                        self?.triggerCapture(mode, overridePostActions: overridePostActions)
                    }
                )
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
        case .scrollingRight:
            var opts = options
            opts.scrollDirection = .right
            return try await captureServices.scrollingCapture.startScrollingCapture(
                direction: .right,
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
        let shouldAutoRedact = preferencesStore.preferences.autoRedactionConfig.autoRedactOnCapture
        let pixelSize = CGSize(width: result.image.width, height: result.image.height)
        let matchedRules = systemServices.automationRuleEngine.matchingRules(
            for: result.metadata,
            pixelSize: pixelSize
        )

        if !shouldAutoRedact && matchedRules.isEmpty {
            finalizeCaptureCompletion(result, mode: mode, overridePostActions: overridePostActions)
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                var workingImage = result.image
                var layeredAnnotations = result.initialAnnotations
                let ruleAlreadyRedacts = matchedRules.contains { $0.actions.contains(.autoRedact) }
                if shouldAutoRedact && !ruleAlreadyRedacts {
                    let currentPrefs = self.preferencesStore.preferences
                    let customPatterns = currentPrefs.customRedactionRules
                        .filter { $0.isEnabled }
                        .map { $0.pattern }
                    if let regions = try? await self.toolsServices.ocr.detectSensitiveRegions(
                        in: workingImage,
                        config: currentPrefs.autoRedactionConfig,
                        primaryLanguage: currentPrefs.primaryOCRLanguage,
                        customRegexPatterns: customPatterns,
                        customKeywords: []
                    ), !regions.isEmpty {
                        let config = currentPrefs.autoRedactionConfig
                        var concealStyle = AnnotationStyle()
                        concealStyle.concealMode = config.concealMode
                        concealStyle.concealIntensity = config.concealIntensity
                        if config.concealMode == .mosaic {
                            concealStyle.mosaicGranularity = min(max(config.concealIntensity * 5, 4), 48)
                        }
                        let baseZ = layeredAnnotations.count
                        let concealAnnotations = regions.enumerated().map { idx, region in
                            Annotation(
                                kind: .conceal(
                                    rect: region.imageBoundingBox,
                                    mode: config.concealMode,
                                    shape: .rectangle,
                                    textBoxes: nil
                                ),
                                style: concealStyle,
                                zIndex: baseZ + idx
                            )
                        }
                        layeredAnnotations.append(contentsOf: concealAnnotations)
                    }
                }
                if !matchedRules.isEmpty {
                    workingImage = await self.systemServices.automationRuleEngine.execute(
                        rules: matchedRules,
                        image: workingImage,
                        scaleFactor: result.scaleFactor,
                        metadata: result.metadata,
                        coordinator: self
                    )
                }
                let finalResult = CaptureResult(
                    id: result.id,
                    image: workingImage,
                    scaleFactor: result.scaleFactor,
                    metadata: result.metadata,
                    initialAnnotations: layeredAnnotations
                )
                self.finalizeCaptureCompletion(finalResult, mode: mode, overridePostActions: overridePostActions)
            }
        }
    }

    private func finalizeCaptureCompletion(
        _ result: CaptureResult,
        mode: CaptureMode?,
        overridePostActions: PostCaptureActions?
    ) {
        lastCaptureResult = result
        let prefs = preferencesStore.preferences
        let effectiveMode = result.metadata.mode
        let actions = overridePostActions ?? prefs.afterCaptureActions

        let doc = ScreenshotDocument(captureResult: result, defaultBackdrop: prefs.defaultBackdrop)
        systemServices.sessionHistory.record(doc)

        // Flatten layered annotations only for immediate pixel outputs (save/upload/pin/thumbnail/library/silent copy).
        // `doc` retains the original untouched `baseImage` + editable `annotations` for interactive editing.
        let flattenedImage: CGImage = {
            guard !doc.annotations.isEmpty else { return result.image }
            return (try? canvasServices.renderer.renderDocument(doc, includeBackdrop: false, downscaleTo1x: false))
                ?? result.image
        }()
        let flattenedCaptureResult = CaptureResult(
            id: result.id,
            image: flattenedImage,
            scaleFactor: result.scaleFactor,
            metadata: result.metadata,
            initialAnnotations: []
        )

        if uiServices.captureStack.state.isRecording {
            uiServices.captureStack.pushCapture(doc)
            uiServices.menuBar.flashConfirmationIcon()
            if !isUnitTestHost {
                uiServices.menuBar.refreshMenu()
            }

            let stackOpensEditor = !actions.contains(.thumbnail) && overridePostActions?.contains(.edit) == true
            var savedURL: URL?
            if actions.contains(.copy) && !stackOpensEditor {
                do {
                    try copyRenderedImage(flattenedImage, scaleFactor: result.scaleFactor)
                } catch {
                    BSLog.system.error("Stack capture copy failed: \(error.localizedDescription, privacy: .public)")
                    notifyError(title: L10n.tr("hud.copy_failed"), subtitle: error.localizedDescription)
                }
            }
            if actions.contains(.save) {
                do {
                    savedURL = try saveRenderedImage(flattenedImage, metadata: result.metadata, customURL: nil)
                } catch {
                    BSLog.system.error("Stack capture save failed: \(error.localizedDescription, privacy: .public)")
                    notifyError(title: L10n.tr("hud.save_failed"), subtitle: error.localizedDescription)
                }
            }
            if actions.contains(.upload) {
                uploadRenderedImage(flattenedImage, metadata: result.metadata)
            }
            if actions.contains(.pin) {
                pinImage(flattenedImage, scaleFactor: result.scaleFactor, title: result.metadata.sourceWindowTitle)
            }
            if actions.contains(.thumbnail) {
                uiServices.editorWindows.showQuickPreviewThumbnail(for: flattenedCaptureResult)
            } else if stackOpensEditor {
                uiServices.editorWindows.openEditor(for: doc)
            } else {
                notifyInfo(
                    title: L10n.tr("hud.stack_item_added", uiServices.captureStack.items.count),
                    subtitle: L10n.tr("hud.stack_item_added_subtitle"),
                    systemImage: "square.stack.3d.up.fill"
                )
            }

            persistSidecarAndRecordLibrary(doc: doc, capture: flattenedCaptureResult, savedURL: savedURL)
            return
        }

        let willOpenEditor: Bool
        if actions.contains(.thumbnail) {
            willOpenEditor = false
        } else if actions.contains(.edit) {
            willOpenEditor = true
        } else if actions.contains(.show) {
            switch effectiveMode {
            case .area, .repeatArea:
                willOpenEditor = (prefs.areaPostAction == .editor)
            default:
                willOpenEditor = true
            }
        } else {
            willOpenEditor = false
        }

        // When opening the editor window, defer rasterizing & copying to clipboard until the editor closes.
        var didCopy = false
        var copyError: Error?
        if actions.contains(.copy) && !willOpenEditor {
            do {
                try copyRenderedImage(flattenedImage, scaleFactor: result.scaleFactor)
                didCopy = true
            } catch {
                copyError = error
            }
        }

        var savedURL: URL?
        var saveError: Error?
        if actions.contains(.save) {
            do {
                savedURL = try saveRenderedImage(flattenedImage, metadata: result.metadata, customURL: nil)
            } catch {
                saveError = error
            }
        }

        if didCopy || savedURL != nil {
            uiServices.menuBar.flashConfirmationIcon()
        }

        // Emit a single merged HUD when both Copy and Save succeed instead of overwriting the first toast.
        if didCopy, let url = savedURL {
            notifyInfo(
                title: "\(L10n.tr("hud.copied_to_clipboard")) · \(L10n.tr("hud.saved_screenshot"))",
                subtitle: url.lastPathComponent,
                systemImage: "checkmark.circle.fill"
            )
        } else if didCopy {
            notifyInfo(title: L10n.tr("hud.copied_to_clipboard"), subtitle: nil, systemImage: "doc.on.clipboard")
        } else if let url = savedURL {
            notifyInfo(title: L10n.tr("hud.saved_screenshot"), subtitle: url.lastPathComponent, systemImage: "checkmark.circle")
        }

        if let copyError {
            notifyError(title: L10n.tr("hud.copy_failed"), subtitle: copyError.localizedDescription)
        }
        if let saveError {
            notifyError(title: L10n.tr("hud.save_failed"), subtitle: saveError.localizedDescription)
        }

        if actions.contains(.upload) {
            uploadRenderedImage(flattenedImage, metadata: result.metadata)
        }

        if actions.contains(.pin) {
            pinImage(flattenedImage, scaleFactor: result.scaleFactor, title: result.metadata.sourceWindowTitle)
        }

        if actions.contains(.thumbnail) {
            uiServices.editorWindows.showQuickPreviewThumbnail(for: flattenedCaptureResult)
        } else if actions.contains(.edit) {
            uiServices.editorWindows.openEditor(for: doc)
        } else if actions.contains(.show) {
            switch effectiveMode {
            case .area, .repeatArea:
                switch prefs.areaPostAction {
                case .editor:
                    uiServices.editorWindows.openEditor(for: doc)
                case .thumbnail:
                    uiServices.editorWindows.showQuickPreviewThumbnail(for: flattenedCaptureResult)
                case .none:
                    break
                }
            default:
                uiServices.editorWindows.openEditor(for: doc)
            }
        }

        persistSidecarAndRecordLibrary(doc: doc, capture: flattenedCaptureResult, savedURL: savedURL)
    }

    private func persistSidecarAndRecordLibrary(
        doc: ScreenshotDocument,
        capture: CaptureResult,
        savedURL: URL?
    ) {
        let library = systemServices.library
        let shouldSaveSidecar = preferencesStore.preferences.saveEditableSidecar
        let rendered = capture.image
        Task { [weak self] in
            do {
                _ = try await library.record(capture: capture, savedURL: savedURL)
            } catch {
                BSLog.system.error("Failed to record capture in library: \(error.localizedDescription, privacy: .public)")
                await MainActor.run { [weak self] in
                    self?.notifyError(
                        title: L10n.tr("hud.library_record_failed"),
                        subtitle: error.localizedDescription
                    )
                }
            }
            if shouldSaveSidecar, let savedURL {
                do {
                    try await library.saveEditableSidecar(for: doc, imageURL: savedURL, renderedImage: rendered)
                } catch {
                    BSLog.system.error("Failed to save editable sidecar: \(error.localizedDescription, privacy: .public)")
                    await MainActor.run { [weak self] in
                        self?.notifyError(
                            title: L10n.tr("hud.sidecar_save_failed"),
                            subtitle: error.localizedDescription
                        )
                    }
                }
            }
        }
    }

    // MARK: - Native Screen Recording (MP4 / GIF)

    public func startWindowScreenRecording(format: RecordingFormat) {
        guard !isScreenRecording else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let options = CaptureOptions.from(preferences: self.preferencesStore.preferences)
                let window = try await self.captureServices.screenCapture.pickWindow(options: options)
                self.startScreenRecording(format: format, fullscreen: false, lockedWindow: window)
            } catch JiestError.captureCancelled {
                return
            } catch {
                self.notifyError(title: L10n.tr("hud.recording_start_failed"), subtitle: error.localizedDescription)
            }
        }
    }

    public func startScreenRecording(format: RecordingFormat, fullscreen: Bool) {
        startScreenRecording(format: format, fullscreen: fullscreen, lockedWindow: nil)
    }

    public func startScreenRecording(format: RecordingFormat, fullscreen: Bool, lockedWindow: WindowInfo?) {
        guard !isScreenRecording else { return }

        var config = preferencesStore.preferences.recordingConfig
        config.format = format

        let folderURL = URL(
            fileURLWithPath: (preferencesStore.preferences.saveFolderPath as NSString).expandingTildeInPath,
            isDirectory: true
        )
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let outputURL = folderURL.appendingPathComponent("Jiest-Recording-\(timestamp).\(format.fileExtension)")

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let region: CGRect?
                if let lockedWindow {
                    region = RecordingRegionGeometry.appKitRecordingRegion(
                        fromQuartzCaptureRect: lockedWindow.frame,
                        primaryDisplayHeight: CaptureCoordinateConverter.currentPrimaryDisplayHeight()
                    )
                } else if fullscreen {
                    region = nil
                } else {
                    var options = CaptureOptions.from(preferences: self.preferencesStore.preferences)
                    options.inlineWindowCapturePolicy = .disabled
                    let areaCapture = try await self.captureServices.screenCapture.captureArea(rect: nil, options: options)
                    // captureRect is Quartz global. The recording border is an NSWindow, and the recorder
                    // matches NSScreen frames, so both need AppKit global coordinates.
                    if let quartzRect = areaCapture.metadata.captureRect {
                        let appKitRect = RecordingRegionGeometry.appKitRecordingRegion(
                            fromQuartzCaptureRect: quartzRect,
                            primaryDisplayHeight: CaptureCoordinateConverter.currentPrimaryDisplayHeight()
                        )
                        region = RecordingRegionGeometry.clippedAppKitRecordingRegion(
                            appKitRegion: appKitRect,
                            displayFrames: NSScreen.screens.map(\.frame)
                        )
                    } else {
                        region = nil
                    }
                }

                self.isScreenRecording = true
                if !self.isUnitTestHost {
                    self.uiServices.menuBar.refreshMenu()
                }

                let maxDuration = format == .gif ? min(config.maxDurationSeconds, 60) : config.maxDurationSeconds
                self.recordingHUD.onStop = { [weak self] in
                    self?.stopScreenRecording()
                }
                self.recordingHUD.onCancel = { [weak self] in
                    self?.cancelScreenRecording()
                }
                self.recordingHUD.onTogglePause = { [weak self] in
                    self?.toggleScreenRecordingPause()
                }
                self.recordingHUD.show(format: format, region: region, maxDurationSeconds: maxDuration)

                try await self.screenRecorder.startRecording(
                    region: region,
                    config: config,
                    outputURL: outputURL,
                    lockedWindowID: lockedWindow?.windowID
                ) { [weak self] state in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .recording(_, let frames, let elapsed) = state {
                            self.recordingHUD.update(elapsedSeconds: elapsed, frameCount: frames)
                        }
                    }
                }

                self.recordingLimitTask?.cancel()
                self.recordingLimitTask = Task { @MainActor [weak self] in
                    var activeElapsed: TimeInterval = 0
                    let tickInterval: TimeInterval = 0.25
                    while let self, !Task.isCancelled, self.isScreenRecording {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled, self.isScreenRecording else { return }
                        let paused = await self.screenRecorder.isPaused()
                        if !paused {
                            activeElapsed += tickInterval
                            if activeElapsed >= Double(maxDuration) {
                                self.stopScreenRecording()
                                return
                            }
                        }
                    }
                }
            } catch JiestError.captureCancelled {
                self.isScreenRecording = false
                self.recordingHUD.dismiss()
                if !self.isUnitTestHost {
                    self.uiServices.menuBar.refreshMenu()
                }
            } catch JiestError.screenRecordingPermissionDenied {
                self.isScreenRecording = false
                self.recordingHUD.dismiss()
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: true, missingAccessibility: false)
            } catch {
                self.isScreenRecording = false
                self.recordingHUD.dismiss()
                if !self.isUnitTestHost {
                    self.uiServices.menuBar.refreshMenu()
                }
                self.notifyError(title: L10n.tr("hud.recording_start_failed"), subtitle: error.localizedDescription)
            }
        }
    }

    public func stopScreenRecording() {
        guard isScreenRecording else { return }
        recordingLimitTask?.cancel()
        recordingLimitTask = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.recordingHUD.dismiss()
            do {
                let url = try await self.screenRecorder.stopRecording()
                self.isScreenRecording = false
                self.uiServices.menuBar.flashConfirmationIcon()
                if !self.isUnitTestHost {
                    self.uiServices.menuBar.refreshMenu()
                }
                self.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("hud.recording_saved"),
                    subtitle: url.lastPathComponent,
                    systemImage: "checkmark.circle.fill",
                    actionTitle: L10n.tr("preferences.save.reveal_in_finder"),
                    onAction: { [weak self] in
                        self?.systemServices.exportClipboard.revealInFinder(url)
                    }
                )
            } catch {
                self.isScreenRecording = false
                if !self.isUnitTestHost {
                    self.uiServices.menuBar.refreshMenu()
                }
                self.notifyError(title: L10n.tr("hud.recording_save_failed"), subtitle: error.localizedDescription)
            }
        }
    }

    private func cancelScreenRecording() {
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.screenRecorder.cancelRecording()
            self.isScreenRecording = false
            self.recordingHUD.dismiss()
            if !self.isUnitTestHost {
                self.uiServices.menuBar.refreshMenu()
            }
            self.notifyInfo(title: L10n.tr("hud.recording_cancelled"), subtitle: nil, systemImage: "xmark.circle")
        }
    }

    public func toggleScreenRecordingPause() {
        guard isScreenRecording else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let paused = await self.screenRecorder.isPaused()
            if paused {
                await self.screenRecorder.resumeRecording()
                self.recordingHUD.setPaused(false)
            } else {
                await self.screenRecorder.pauseRecording()
                self.recordingHUD.setPaused(true)
            }
        }
    }

    // MARK: - Library OCR Index Rebuild

    public func rebuildLibraryOCRIndex(
        incremental: Bool,
        progress: (@MainActor (Int, Int) -> Void)?
    ) async {
        let prefs = preferencesStore.preferences
        let folderURL = URL(
            fileURLWithPath: (prefs.saveFolderPath as NSString).expandingTildeInPath,
            isDirectory: true
        )
        let indexed = await systemServices.library.rebuildOCRIndex(
            in: folderURL,
            primaryLanguage: prefs.primaryOCRLanguage,
            incremental: incremental,
            progress: { done, total in
                Task { @MainActor in
                    progress?(done, total)
                }
            }
        )
        notifyInfo(
            title: L10n.tr("hud.ocr_rebuild_complete"),
            subtitle: L10n.tr("hud.ocr_rebuild_indexed_count", indexed),
            systemImage: "checkmark.circle.fill"
        )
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
                if self.preferencesStore.preferences.enableDeeplinks {
                    self.notifyError(
                        title: L10n.tr("hud.url_command_failed"),
                        subtitle: url.absoluteString,
                        actionTitle: L10n.tr("hud.open_preferences"),
                        onAction: { [weak self] in
                            self?.showPreferences(tab: .advanced)
                        }
                    )
                }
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
        let standardizedURL = resolvedURL.standardizedFileURL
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
            let defaultBackdrop = preferencesStore.preferences.defaultBackdrop
            let fallbackDoc = ScreenshotDocument(captureResult: result, defaultBackdrop: defaultBackdrop)
            systemServices.sessionHistory.record(fallbackDoc)
            uiServices.editorWindows.openEditor(for: fallbackDoc)

            let library = systemServices.library
            let fallbackEntry = CaptureHistoryEntry(
                fileURL: standardizedURL,
                pixelWidth: decoded.image.width,
                pixelHeight: decoded.image.height,
                scaleFactor: decoded.scaleFactor,
                mode: .file(standardizedURL)
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                let indexedEntries = await library.fetchEntries(forPaths: [standardizedURL.path])
                let entry = indexedEntries.first ?? fallbackEntry
                do {
                    let restoredDoc = try await library.loadEditableDocument(for: entry)
                    let hasSidecarEdits = entry.hasEditableSidecar
                        || !restoredDoc.annotations.isEmpty
                        || restoredDoc.cropRect != nil
                        || restoredDoc.rotation != .deg0
                        || restoredDoc.extendedCanvas != .zero
                        || restoredDoc.backdrop != defaultBackdrop
                    if hasSidecarEdits {
                        self.systemServices.sessionHistory.updateCurrent(restoredDoc)
                        self.uiServices.editorWindows.openEditor(for: restoredDoc)
                    }
                } catch {
                    BSLog.system.debug("Editable sidecar restore skipped for \(standardizedURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            notifyError(title: L10n.tr("hud.could_not_open_file"), subtitle: error.localizedDescription)
        }
    }

    public func openFromClipboard() {
        guard let payload = systemServices.exportClipboard.readImageFromClipboard() else {
            notifyInfo(title: L10n.tr("hud.clipboard_empty"), subtitle: L10n.tr("hud.clipboard_empty_subtitle"), systemImage: "clipboard")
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
            notifyInfo(title: L10n.tr("hud.no_previous_capture"), subtitle: nil, systemImage: "clock.arrow.circlepath")
            return
        }
        uiServices.editorWindows.openEditor(for: prev)
    }

    public func goToNextPic() {
        if let activeDoc = uiServices.editorWindows.activeSession?.document {
            systemServices.sessionHistory.updateCurrent(activeDoc)
        }
        guard let next = systemServices.sessionHistory.goToNext() else {
            notifyInfo(title: L10n.tr("hud.at_latest_capture"), subtitle: nil, systemImage: "clock.arrow.circlepath")
            return
        }
        uiServices.editorWindows.openEditor(for: next)
    }

    public func showPreferences(tab: PreferencesTab? = nil) {
        uiServices.editorWindows.openPreferences(initialTab: tab)
    }

    public func checkPermissionsOnFirstLaunchIfNeeded() async {
        let defaults = preferencesStore.backingUserDefaults
        guard !defaults.bool(forKey: Self.permissionOnboardingPromptedKey) else { return }
        defaults.set(true, forKey: Self.permissionOnboardingPromptedKey)
        let status = await captureServices.screenCapture.checkPermissions()
        guard !status.screenRecordingGranted || !status.accessibilityGranted else { return }
        uiServices.editorWindows.showPermissionSheet(
            missingScreenRecording: !status.screenRecordingGranted,
            missingAccessibility: !status.accessibilityGranted
        )
    }

    public func showPermissionCheckSheet() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.preferencesStore.backingUserDefaults.set(true, forKey: Self.permissionOnboardingPromptedKey)
            let status = await self.captureServices.screenCapture.checkPermissions()
            self.uiServices.editorWindows.showPermissionSheet(
                missingScreenRecording: !status.screenRecordingGranted,
                missingAccessibility: !status.accessibilityGranted
            )
        }
    }

    public func showLibraryPopover() {
        showLibraryPopover(initialQuery: nil)
    }

    public func showLibraryPopover(initialQuery: String?) {
        uiServices.menuBar.showLibraryPopover(initialQuery: initialQuery)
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

    public func saveDocument(
        _ document: ScreenshotDocument,
        renderedImage: CGImage,
        customURL: URL?,
        formatOverride: ImageExportFormat?,
        destinationFolderURL: URL? = nil
    ) throws -> URL {
        var effectivePrefs = preferencesStore.preferences
        if let destinationFolderURL {
            effectivePrefs.saveFolderPath = destinationFolderURL.path
        }
        let effectiveFormat = formatOverride ?? effectivePrefs.saveFormat
        effectivePrefs.saveFormat = effectiveFormat

        let savedURL: URL
        if effectiveFormat == .pdf {
            let pdfData = try canvasServices.renderer.renderVectorPDF(
                document,
                includeBackdrop: document.backdrop.isEnabled,
                downscaleTo1x: false
            )
            let targetURL: URL
            if let customURL {
                targetURL = customURL
            } else {
                let folderURL = URL(
                    fileURLWithPath: (effectivePrefs.saveFolderPath as NSString).expandingTildeInPath,
                    isDirectory: true
                )
                try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
                let ctx = FilenameTemplateEngine.Context(
                    date: document.metadata.capturedAt,
                    metadata: document.metadata,
                    pixelSize: document.pixelSize
                )
                targetURL = filenameEngine.makeUniqueFileURL(
                    in: folderURL,
                    template: effectivePrefs.filenameTemplate,
                    fileExtension: "pdf",
                    context: ctx
                )
            }
            try pdfData.write(to: targetURL, options: .atomic)
            savedURL = targetURL
        } else {
            savedURL = try systemServices.exportClipboard.saveImage(
                renderedImage,
                metadata: document.metadata,
                preferences: effectivePrefs,
                customURL: customURL
            )
        }

        let capture = CaptureResult(
            id: document.id,
            image: renderedImage,
            scaleFactor: document.scaleFactor,
            metadata: document.metadata
        )
        persistSidecarAndRecordLibrary(doc: document, capture: capture, savedURL: savedURL)
        return savedURL
    }

    public func saveRenderedImageAs(_ image: CGImage, metadata: CaptureMetadata) {
        systemServices.exportClipboard.presentSaveAsPanel(
            for: image,
            metadata: metadata,
            preferences: preferencesStore.preferences
        ) { [weak self] result in
            switch result {
            case .success(let url):
                if let activeDoc = self?.uiServices.editorWindows.activeSession?.document {
                    let capture = CaptureResult(id: activeDoc.id, image: image, scaleFactor: activeDoc.scaleFactor, metadata: metadata)
                    self?.persistSidecarAndRecordLibrary(doc: activeDoc, capture: capture, savedURL: url)
                }
                self?.uiServices.editorWindows.activeSession?.markSaved(at: url)
                self?.uiServices.menuBar.flashConfirmationIcon()
                self?.notifyInfo(title: L10n.tr("hud.saved_screenshot"), subtitle: url.lastPathComponent, systemImage: "checkmark.circle")
            case .failure(JiestError.captureCancelled):
                break
            case .failure(let error):
                self?.notifyError(title: L10n.tr("hud.save_failed"), subtitle: error.localizedDescription)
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
        var cloudConfig = prefs.cloudUploadConfig
        if (cloudConfig.activeProvider == .s3Compatible || cloudConfig.activeProvider == .cloudflareR2),
           !cloudConfig.s3Config.isConfigured,
           prefs.s3UploadConfig.isConfigured {
            cloudConfig.s3Config = prefs.s3UploadConfig
        }

        let isProviderConfigured: Bool
        switch cloudConfig.activeProvider {
        case .s3Compatible, .cloudflareR2:
            isProviderConfigured = cloudConfig.s3Config.isConfigured
        case .githubRepo:
            isProviderConfigured = !cloudConfig.githubConfig.owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !cloudConfig.githubConfig.repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .customWebhook:
            let trimmedURL = cloudConfig.webhookConfig.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if let components = URLComponents(string: trimmedURL),
               let scheme = components.scheme?.lowercased(),
               (scheme == "http" || scheme == "https"),
               let host = components.host, !host.isEmpty {
                isProviderConfigured = true
            } else {
                isProviderConfigured = false
            }
        }

        guard isProviderConfigured else {
            notifyError(
                title: L10n.tr("hud.cloud_upload_not_configured"),
                subtitle: L10n.tr("hud.cloud_upload_not_configured_subtitle"),
                systemImage: "icloud.slash",
                actionTitle: L10n.tr("hud.open_preferences"),
                onAction: { [weak self] in
                    self?.showPreferences(tab: .saveAndExport)
                }
            )
            return
        }

        let effectiveConfig = cloudConfig
        let shouldDownscale = prefs.downscaleRetinaPolicy.appliesToUpload

        Task { [weak self] in
            guard let self else { return }
            if effectiveConfig.activeProvider == .githubRepo {
                let hasToken = await self.systemServices.cloudUploadRouter.hasRepoCredential()
                guard hasToken else {
                    self.notifyError(
                        title: L10n.tr("hud.cloud_upload_not_configured"),
                        subtitle: L10n.tr("hud.cloud_upload_not_configured_subtitle"),
                        systemImage: "icloud.slash",
                        actionTitle: L10n.tr("hud.open_preferences"),
                        onAction: { [weak self] in
                            self?.showPreferences(tab: .saveAndExport)
                        }
                    )
                    return
                }
            }
            do {
                let encoded = try self.toolsServices.imageEncoding.encode(
                    image,
                    format: prefs.saveFormat,
                    quality: prefs.lossyQuality,
                    scaleFactor: metadata.backingScaleFactor,
                    downscaleTo1x: shouldDownscale
                )
                let encodedPixelSize = Self.encodedImagePixelSize(
                    from: encoded.data,
                    fallbackImage: image,
                    scaleFactor: metadata.backingScaleFactor,
                    downscaledTo1x: shouldDownscale
                )
                let context = FilenameTemplateEngine.Context(
                    date: metadata.capturedAt,
                    metadata: metadata,
                    pixelSize: encodedPixelSize
                )
                let baseName = self.filenameEngine.renderBaseName(template: prefs.filenameTemplate, context: context)
                let filename = "\(baseName).\(encoded.resolvedFormat.fileExtension)"
                let outcome = try await self.systemServices.cloudUploadRouter.upload(
                    data: encoded.data,
                    filename: filename,
                    contentType: encoded.resolvedFormat.mimeType,
                    config: effectiveConfig
                )
                self.systemServices.exportClipboard.copyTextToClipboard(outcome.formattedClipboardText)
                self.uiServices.menuBar.flashConfirmationIcon()
                self.notifyInfo(
                    title: L10n.tr("hud.uploaded_link_copied"),
                    subtitle: outcome.record.publicURL.absoluteString,
                    systemImage: "icloud.and.arrow.up"
                )
            } catch {
                self.notifyError(
                    title: L10n.tr("hud.upload_failed"),
                    subtitle: error.localizedDescription,
                    actionTitle: L10n.tr("hud.retry"),
                    onAction: { [weak self] in
                        self?.uploadRenderedImage(image, metadata: metadata)
                    }
                )
            }
        }
    }

    public func performQuickOCR() {
        var options = CaptureOptions.from(preferences: preferencesStore.preferences)
        options.inlineWindowCapturePolicy = .contentOnly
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
                self.notifyError(title: L10n.tr("hud.ocr_failed"), subtitle: error.localizedDescription)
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
                    let recognized = ocrResult.fullText
                    self.systemServices.exportClipboard.copyTextToClipboard(recognized)
                    self.uiServices.editorWindows.showHUDNotification(
                        title: L10n.tr("hud.text_copied"),
                        subtitle: String(recognized.prefix(80)),
                        systemImage: "text.viewfinder",
                        actionTitle: L10n.tr("hud.translate"),
                        onAction: {
                            Task { @MainActor in
                                if let translated = await SelectionTranslator.translateToPreferredChinese(recognized) {
                                    self.systemServices.exportClipboard.copyTextToClipboard(translated)
                                    self.notifyInfo(title: L10n.tr("hud.translated"), subtitle: String(translated.prefix(80)), systemImage: "character.book.closed")
                                } else {
                                    self.notifyInfo(title: L10n.tr("hud.translate_unavailable"), subtitle: nil, systemImage: "character.book.closed")
                                }
                            }
                        }
                    )
                } else {
                    self.notifyInfo(title: L10n.tr("hud.no_text_or_qr"), subtitle: nil, systemImage: "text.viewfinder")
                }
            } catch {
                self.notifyError(title: L10n.tr("hud.ocr_failed"), subtitle: error.localizedDescription)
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
                    self.notifyInfo(title: L10n.tr("hud.color_copied"), subtitle: sample.formattedValue, systemImage: "eyedropper")
                }
            } catch JiestError.captureCancelled {
                BSLog.capture.debug("Color picker cancelled.")
            } catch JiestError.screenRecordingPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: true, missingAccessibility: false)
            } catch JiestError.accessibilityPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: false, missingAccessibility: true)
            } catch {
                self.notifyError(title: L10n.tr("hud.color_picker_failed"), subtitle: error.localizedDescription)
            }
        }
    }

    public func startPixelRuler() {
        let unit = preferencesStore.preferences.measurementUnit
        Task { [weak self] in
            guard let self else { return }
            do {
                if let measurement = try await self.captureServices.screenUtilities.startPixelRuler(unit: unit) {
                    self.notifyInfo(title: L10n.tr("hud.measured"), subtitle: measurement.formattedPrimarySpan, systemImage: "ruler")
                }
            } catch JiestError.captureCancelled {
                BSLog.capture.debug("Pixel ruler cancelled.")
            } catch JiestError.screenRecordingPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: true, missingAccessibility: false)
            } catch JiestError.accessibilityPermissionDenied {
                self.uiServices.editorWindows.showPermissionSheet(missingScreenRecording: false, missingAccessibility: true)
            } catch {
                self.notifyError(title: L10n.tr("hud.ruler_failed"), subtitle: error.localizedDescription)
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
                self.notifyError(title: L10n.tr("hud.add_capture_failed"), subtitle: error.localizedDescription)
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
                notifyInfo(
                    title: L10n.tr("hud.stack_committed", count),
                    subtitle: L10n.tr("hud.stack_committed_subtitle"),
                    systemImage: "square.stack.3d.up.badge.automatic.fill"
                )
            } else {
                notifyInfo(
                    title: L10n.tr("hud.stack_ended_empty"),
                    subtitle: nil,
                    systemImage: "square.stack.3d.up.slash"
                )
            }
        } else {
            notifyInfo(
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
        notifyInfo(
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
            notifyInfo(
                title: L10n.tr("hud.stack_committed", count),
                subtitle: L10n.tr("hud.stack_committed_subtitle"),
                systemImage: "square.stack.3d.up.badge.automatic.fill"
            )
        } else {
            notifyInfo(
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

    private static func encodedImagePixelSize(
        from data: Data,
        fallbackImage: CGImage,
        scaleFactor: CGFloat,
        downscaledTo1x: Bool
    ) -> CGSize {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let pixelWidth = props[kCGImagePropertyPixelWidth] as? CGFloat,
           let pixelHeight = props[kCGImagePropertyPixelHeight] as? CGFloat,
           pixelWidth > 0, pixelHeight > 0 {
            return CGSize(width: pixelWidth, height: pixelHeight)
        }
        if downscaledTo1x, scaleFactor > 1.0 {
            let width = max(1, Int((CGFloat(fallbackImage.width) / scaleFactor).rounded()))
            let height = max(1, Int((CGFloat(fallbackImage.height) / scaleFactor).rounded()))
            return CGSize(width: width, height: height)
        }
        return CGSize(width: fallbackImage.width, height: fallbackImage.height)
    }

    private func notifyInfo(
        title: String,
        subtitle: String?,
        systemImage: String?,
        actionTitle: String? = nil,
        onAction: (@MainActor () -> Void)? = nil
    ) {
        guard preferencesStore.preferences.confirmationStyle != .none else { return }
        uiServices.editorWindows.showHUDNotification(
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            actionTitle: actionTitle,
            onAction: onAction
        )
    }

    private func notifyError(
        title: String,
        subtitle: String?,
        systemImage: String = "exclamationmark.triangle",
        actionTitle: String? = nil,
        onAction: (@MainActor () -> Void)? = nil
    ) {
        uiServices.editorWindows.showHUDNotification(
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            actionTitle: actionTitle,
            onAction: onAction
        )
    }
}
