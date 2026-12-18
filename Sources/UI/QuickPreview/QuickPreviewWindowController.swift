import AppKit
import ApplicationServices
@preconcurrency import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Quick Preview Observable State

@MainActor
private final class QuickPreviewState: ObservableObject {
    @Published var isPinnedOpen: Bool = false
    @Published var isHovered: Bool = false
    @Published var remainingFraction: Double = 1.0
    @Published var isRecordingMode: Bool = false
    @Published var previewImage: NSImage?
    @Published var headerLabel: String = ""
    @Published var recordingFormat: RecordingFormat? = nil
    @Published var recordingDuration: TimeInterval = 0
    @Published var isTrimPanelExpanded: Bool = false
    @Published var trimStartFraction: Double = 0.0
    @Published var trimEndFraction: Double = 1.0
    @Published var isProcessingMedia: Bool = false
    @Published var processingStatusText: String? = nil
}

// MARK: - Key-Capable Non-Activating Preview Panel

@MainActor
private final class QuickPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Recording File Promise Delegate

private final class RecordingFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private let sourceURL: URL

    init(sourceURL: URL) {
        self.sourceURL = sourceURL
        super.init()
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        sourceURL.lastPathComponent
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            try FileManager.default.copyItem(at: sourceURL, to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}

// MARK: - Quick Preview Thumbnail Panel (`SPEC §9` + Wave 1 Recording Preview & Global Key Monitor)

@MainActor
final class QuickPreviewWindowController: NSWindowController {
    private static let basePanelSize = NSSize(width: 368, height: 252)
    private static let trimExpandedPanelSize = NSSize(width: 368, height: 334)

    private(set) var captureResult: CaptureResult?
    private(set) var recordingFileURL: URL?
    private(set) var recordingDuration: TimeInterval = 0
    private(set) var recordingFormat: RecordingFormat?

    private let preferencesStore: PreferencesStore
    private let system: SystemModuleServices
    private weak var coordinator: (any AppCoordinating)?
    var onDismiss: (@MainActor () -> Void)?

    private let state = QuickPreviewState()
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var countdownTask: Task<Void, Never>?
    private var mediaTask: Task<Void, Never>?
    private var recordingPromiseDelegate: RecordingFilePromiseDelegate?
    var stackSlot: Int = 0
    private var autoDismissDuration: Double {
        let seconds = preferencesStore.preferences.quickPreviewAutoDismissSeconds
        return seconds > 0 ? seconds : 12
    }
    private var remainingSeconds: Double = 12.0

    init(
        result: CaptureResult,
        preferencesStore: PreferencesStore,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?
    ) {
        self.captureResult = result
        self.preferencesStore = preferencesStore
        self.system = system
        self.coordinator = coordinator

        let panel = Self.makePanel(size: Self.basePanelSize)
        super.init(window: panel)

        configureScreenshotState(result)
        installHostingController(on: panel)
    }

    init(
        recordingURL: URL,
        duration: TimeInterval,
        format: RecordingFormat,
        preferencesStore: PreferencesStore,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?
    ) {
        self.captureResult = nil
        self.recordingFileURL = recordingURL
        self.recordingDuration = max(0, duration)
        self.recordingFormat = format
        self.preferencesStore = preferencesStore
        self.system = system
        self.coordinator = coordinator

        let panel = Self.makePanel(size: Self.basePanelSize)
        super.init(window: panel)

        configureRecordingState(fileURL: recordingURL, duration: duration, format: format)
        installHostingController(on: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @discardableResult
    static func presentRecording(
        fileURL: URL,
        duration: TimeInterval,
        format: RecordingFormat,
        preferencesStore: PreferencesStore,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?,
        onDismiss: (@MainActor () -> Void)? = nil
    ) -> QuickPreviewWindowController {
        let controller = QuickPreviewWindowController(
            recordingURL: fileURL,
            duration: duration,
            format: format,
            preferencesStore: preferencesStore,
            system: system,
            coordinator: coordinator
        )
        controller.onDismiss = onDismiss
        controller.present()
        return controller
    }

    func presentRecording(
        fileURL: URL,
        duration: TimeInterval,
        format: RecordingFormat
    ) {
        captureResult = nil
        recordingFileURL = fileURL
        recordingDuration = max(0, duration)
        recordingFormat = format
        configureRecordingState(fileURL: fileURL, duration: duration, format: format)
        resizePanelPreservingBottomRight(to: Self.basePanelSize)
        present()
    }

    func present() {
        if stackSlot > 0, let window {
            var frame = window.frame
            frame.origin.y += CGFloat(stackSlot) * 36
            window.setFrame(frame, display: false)
        }
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        remainingSeconds = autoDismissDuration
        state.remainingFraction = 1.0
        window?.orderFrontRegardless()
        installMonitors()
        startCountdownIfNeeded()
    }

    func dismiss() {
        removeMonitors()
        countdownTask?.cancel()
        countdownTask = nil
        mediaTask?.cancel()
        mediaTask = nil
        window?.orderOut(nil)
        onDismiss?()
    }

    func togglePinnedOpen() {
        state.isPinnedOpen.toggle()
        if state.isPinnedOpen {
            countdownTask?.cancel()
            countdownTask = nil
            state.remainingFraction = 1.0
        } else {
            remainingSeconds = autoDismissDuration
            state.remainingFraction = 1.0
            startCountdownIfNeeded()
        }
    }

    // MARK: - Panel Setup & State Configuration

    private static func makePanel(size: NSSize) -> QuickPreviewPanel {
        let frame = bottomRightCornerFrame(size: size)
        let panel = QuickPreviewPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        return panel
    }

    private func installHostingController(on panel: QuickPreviewPanel) {
        let rootView = QuickPreviewCardView(
            state: state,
            closingMode: preferencesStore.preferences.thumbnailClosingMode,
            makeDragPayload: { [weak self] in
                self?.makeFilePromisePayload()
            },
            onThumbnailClick: { [weak self] in
                self?.handleThumbnailClick()
            },
            onHoverChanged: { [weak self] hovering in
                self?.state.isHovered = hovering
            },
            onTogglePinOpen: { [weak self] in
                self?.togglePinnedOpen()
            },
            onCopy: { [weak self] in self?.performCopy() },
            onSave: { [weak self] in self?.performSave() },
            onEdit: { [weak self] in self?.performEdit() },
            onOCR: { [weak self] in self?.performOCR() },
            onPin: { [weak self] in self?.performPin() },
            onUpload: { [weak self] in self?.performUpload() },
            onRevealInFinder: { [weak self] in self?.performRevealRecordingInFinder() },
            onTrashRecording: { [weak self] in self?.performTrashRecording() },
            onToggleTrimPanel: { [weak self] in self?.toggleTrimPanel() },
            onApplyTrim: { [weak self] in self?.performApplyTrim() },
            onConvertToGIF: { [weak self] in self?.performConvertMP4ToGIF() },
            onRedact: { [weak self] in self?.performQuickRedact() },
            onBeautify: { [weak self] in self?.performQuickBeautify() },
            onClose: { [weak self] in self?.dismiss() }
        )

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        panel.setFrame(Self.bottomRightCornerFrame(size: Self.basePanelSize), display: true)
    }

    private func configureScreenshotState(_ result: CaptureResult) {
        state.isRecordingMode = false
        state.recordingFormat = nil
        state.recordingDuration = 0
        state.isTrimPanelExpanded = false
        state.isProcessingMedia = false
        state.processingStatusText = nil
        state.headerLabel = "\(result.image.width)×\(result.image.height) px"
        state.previewImage = NSImage(
            cgImage: result.image,
            size: NSSize(width: result.image.width, height: result.image.height)
        )
    }

    private func configureRecordingState(fileURL: URL, duration: TimeInterval, format: RecordingFormat) {
        state.isRecordingMode = true
        state.recordingFormat = format
        state.recordingDuration = max(0, duration)
        state.isTrimPanelExpanded = false
        state.trimStartFraction = 0.0
        state.trimEndFraction = 1.0
        state.isProcessingMedia = false
        state.processingStatusText = nil
        state.headerLabel = Self.formatRecordingHeader(format: format, duration: duration, fileURL: fileURL)
        state.previewImage = nil
        loadRecordingThumbnailAndMetadata(fileURL: fileURL, format: format)
    }

    private func loadRecordingThumbnailAndMetadata(fileURL: URL, format: RecordingFormat) {
        mediaTask?.cancel()
        mediaTask = Task { @MainActor [weak self] in
            let loaded = await Self.extractRecordingPreview(fileURL: fileURL, format: format)
            guard let self, !Task.isCancelled, self.recordingFileURL == fileURL else { return }
            if let cgImage = loaded.thumbnail {
                self.state.previewImage = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            }
            if let actualDuration = loaded.duration, actualDuration > 0 {
                self.recordingDuration = actualDuration
                self.state.recordingDuration = actualDuration
                self.state.headerLabel = Self.formatRecordingHeader(
                    format: format,
                    duration: actualDuration,
                    fileURL: fileURL
                )
            }
        }
    }

    nonisolated private static func extractRecordingPreview(
        fileURL: URL,
        format: RecordingFormat
    ) async -> (thumbnail: CGImage?, duration: TimeInterval?) {
        switch format {
        case .gif:
            let cgImage: CGImage? = {
                guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, nil)
            }()
            return (cgImage, nil)
        case .mp4:
            let asset = AVURLAsset(url: fileURL)
            let loadedDuration = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) }
            let validDuration = (loadedDuration?.isFinite == true && (loadedDuration ?? 0) > 0) ? loadedDuration : nil
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 720, height: 480)
            let cgImage = try? await generator.image(at: .zero).image
            return (cgImage, validDuration)
        }
    }

    private func resizePanelPreservingBottomRight(to targetSize: NSSize) {
        guard let win = window else { return }
        let current = win.frame
        let nextFrame = NSRect(
            x: current.maxX - targetSize.width,
            y: current.minY,
            width: targetSize.width,
            height: targetSize.height
        )
        win.setFrame(nextFrame, display: true, animate: !UIRuntimeEnvironment.isUnitTestHost)
    }

    // MARK: - Event Monitors (Local + Conditional Global Keyboard Support)

    private func installMonitors() {
        removeMonitors()

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let win = self.window, win.isVisible else { return event }
            if win.firstResponder is NSTextView {
                return event
            }
            let keyCode = Int(event.keyCode)
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            return self.handleKeyPress(keyCode: keyCode, flags: flags, chars: chars, isGlobal: false) ? nil : event
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = Int(event.keyCode)
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            Task { @MainActor [weak self] in
                guard let self,
                      let win = self.window,
                      win.isVisible,
                      !NSApp.isActive,
                      !self.state.isProcessingMedia else { return }
                guard !Self.hasExternalTextInputFocus() else { return }
                _ = self.handleKeyPress(keyCode: keyCode, flags: flags, chars: chars, isGlobal: true)
            }
        }

        guard preferencesStore.preferences.thumbnailClosingMode == .automatically else { return }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.state.isPinnedOpen, !self.state.isProcessingMedia, let win = self.window else { return }
                if !win.frame.contains(NSEvent.mouseLocation) {
                    self.dismiss()
                }
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, !self.state.isPinnedOpen, !self.state.isProcessingMedia, let win = self.window else { return event }
            if event.window !== win {
                self.dismiss()
            }
            return event
        }
    }

    private func handleKeyPress(
        keyCode: Int,
        flags: NSEvent.ModifierFlags,
        chars: String,
        isGlobal: Bool
    ) -> Bool {
        guard !state.isProcessingMedia else { return false }

        if keyCode == kVK_Escape && flags.isEmpty {
            dismiss()
            return true
        }
        if flags == .command && chars == "c" {
            performCopy()
            return true
        }
        if flags == .command && chars == "s" {
            if state.isRecordingMode {
                performRevealRecordingInFinder()
            } else {
                performSave()
            }
            return true
        }
        if flags.isEmpty && chars == "p" && !state.isRecordingMode {
            performPin()
            return true
        }
        if !isGlobal && flags.isEmpty && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter || keyCode == kVK_Space) {
            handleThumbnailClick()
            return true
        }
        return false
    }

    /// Checks whether the frontmost external app currently holds text-input focus via Accessibility.
    private static func hasExternalTextInputFocus() -> Bool {
        if HelperProcessSupervisor.shared.isHelperAvailable {
            guard let resp = HelperProcessSupervisor.shared.sendSync(.isExternalTextInputFocused, timeoutSeconds: 0.4),
                  resp.ok,
                  case .bool(let focused) = resp.payload else {
                return false
            }
            return focused
        }
        guard AXIsProcessTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard result == .success, let focusedObj = focusedRef else {
            return false
        }
        let focusedElement = unsafeDowncast(focusedObj, to: AXUIElement.self)

        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElement, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String {
            let textInputRoles: Set<String> = [
                kAXTextFieldRole as String,
                kAXTextAreaRole as String,
                "AXSearchField",
                kAXComboBoxRole as String
            ]
            if textInputRoles.contains(role) {
                return true
            }
        }

        var editableRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElement, "AXEditable" as CFString, &editableRef) == .success,
           let editable = editableRef as? Bool,
           editable {
            return true
        }

        return false
    }

    private func startCountdownIfNeeded() {
        countdownTask?.cancel()
        countdownTask = nil
        guard preferencesStore.preferences.thumbnailClosingMode == .automatically,
              !state.isPinnedOpen else { return }

        let stepSeconds: Double = 0.1
        countdownTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                if self.state.isPinnedOpen {
                    return
                }
                if self.state.isHovered || self.state.isProcessingMedia {
                    continue
                }
                self.remainingSeconds = max(0, self.remainingSeconds - stepSeconds)
                self.state.remainingFraction = max(0, min(1, self.remainingSeconds / self.autoDismissDuration))
                if self.remainingSeconds <= 0.001 {
                    self.dismiss()
                    return
                }
            }
        }
    }

    private func removeMonitors() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
    }

    private func makeFilePromisePayload() -> (provider: NSFilePromiseProvider, previewImage: NSImage?)? {
        if state.isRecordingMode, let fileURL = recordingFileURL, let format = recordingFormat {
            let delegate = RecordingFilePromiseDelegate(sourceURL: fileURL)
            recordingPromiseDelegate = delegate
            let fileType: UTType = (format == .gif) ? .gif : .mpeg4Movie
            let provider = NSFilePromiseProvider(fileType: fileType.identifier, delegate: delegate)
            return (provider, state.previewImage)
        }

        guard let captureResult else { return nil }
        let provider = system.exportClipboard.makeFilePromiseProvider(
            for: captureResult.image,
            metadata: captureResult.metadata,
            preferences: preferencesStore.preferences
        )
        let preview = NSImage(
            cgImage: captureResult.image,
            size: NSSize(width: captureResult.image.width, height: captureResult.image.height)
        )
        return (provider, preview)
    }

    private func handleThumbnailClick() {
        if state.isRecordingMode {
            if let fileURL = recordingFileURL {
                NSWorkspace.shared.open(fileURL)
            }
        } else {
            performEdit()
        }
    }

    private func replaceScreenshot(_ image: CGImage) {
        guard var captureResult else { return }
        captureResult = CaptureResult(
            id: captureResult.id,
            image: image,
            scaleFactor: captureResult.scaleFactor,
            metadata: captureResult.metadata
        )
        self.captureResult = captureResult
        configureScreenshotState(captureResult)
    }

    private func performQuickRedact() {
        guard let image = captureResult?.image, !state.isRecordingMode else { return }
        let prefs = preferencesStore.preferences
        let config = prefs.autoRedactionConfig
        let language = prefs.primaryOCRLanguage
        let customPatterns = prefs.customRedactionRules
            .filter { $0.isEnabled }
            .map { $0.pattern }
        state.isProcessingMedia = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.state.isProcessingMedia = false }
            do {
                let regions: [SensitiveRegion]
                if let ocr = self.coordinator?.toolsServices.ocr {
                    regions = try await ocr.detectSensitiveRegions(
                        in: image,
                        config: config,
                        primaryLanguage: language,
                        customRegexPatterns: customPatterns,
                        customKeywords: []
                    )
                } else {
                    regions = try await Task.detached {
                        try SensitiveEntityScanner.scan(
                            in: image,
                            config: config,
                            primaryLanguage: language,
                            customRegexPatterns: customPatterns
                        )
                    }.value
                }
                guard !regions.isEmpty else {
                    self.coordinator?.uiServices.editorWindows.showHUDNotification(
                        title: L10n.tr("redact.hud.none_found"),
                        subtitle: nil,
                        systemImage: "checkmark.shield",
                        actionTitle: nil,
                        onAction: nil
                    )
                    return
                }
                let boxes = regions.map { $0.imageBoundingBox }
                let redactedImage: CGImage
                if let imageProcessing = self.coordinator?.toolsServices.imageProcessing {
                    redactedImage = try imageProcessing.applyTextConceal(
                        to: image,
                        textBoxes: boxes,
                        mode: config.concealMode,
                        intensity: config.concealIntensity
                    )
                } else {
                    let height = CGFloat(image.height)
                    let rects = boxes.map { box in
                        CGRect(x: box.minX, y: height - box.maxY, width: box.width, height: box.height)
                    }
                    redactedImage = AreaMarkupCompositor.mosaicRects(on: image, pixelRects: rects)
                }
                self.replaceScreenshot(redactedImage)
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("redact.hud.applied_count", regions.count),
                    subtitle: nil,
                    systemImage: "eye.slash.fill",
                    actionTitle: nil,
                    onAction: nil
                )
            } catch {
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("redact.hud.failed"),
                    subtitle: error.localizedDescription,
                    systemImage: "exclamationmark.triangle",
                    actionTitle: nil,
                    onAction: nil
                )
            }
        }
    }

    private func performQuickBeautify() {
        guard let captureResult, !state.isRecordingMode else { return }
        var backdrop = preferencesStore.preferences.backdropPresets.first?.backdrop ?? preferencesStore.preferences.defaultBackdrop
        backdrop.isEnabled = true
        do {
            let rendered = try coordinator?.canvasServices.renderer.renderBackdrop(
                around: captureResult.image,
                backdrop: backdrop,
                scaleFactor: captureResult.scaleFactor
            )
            if let rendered {
                replaceScreenshot(rendered)
            }
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.copy_failed"),
                subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    // MARK: - Screenshot Quick Actions

    private func performCopy() {
        if state.isRecordingMode {
            performCopyRecordingFile()
            return
        }
        guard let captureResult else { return }
        do {
            try coordinator?.copyRenderedImage(captureResult.image, scaleFactor: captureResult.scaleFactor)
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.copied_to_clipboard"),
                subtitle: nil,
                systemImage: "doc.on.clipboard",
                actionTitle: nil,
                onAction: nil
            )
            if preferencesStore.preferences.thumbnailClosingMode == .automatically && !state.isPinnedOpen {
                dismiss()
            }
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.copy_failed"),
                subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    private func performSave() {
        guard let captureResult else { return }
        do {
            let url = try coordinator?.saveRenderedImage(
                captureResult.image,
                metadata: captureResult.metadata,
                customURL: nil
            )
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.saved"),
                subtitle: url?.lastPathComponent,
                systemImage: "checkmark.circle",
                actionTitle: nil,
                onAction: nil
            )
            if preferencesStore.preferences.thumbnailClosingMode == .automatically && !state.isPinnedOpen {
                dismiss()
            }
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.save_failed"),
                subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    private func performEdit() {
        guard let captureResult else { return }
        dismiss()
        coordinator?.uiServices.editorWindows.openEditor(for: captureResult)
    }

    private func performOCR() {
        guard let captureResult else { return }
        coordinator?.performOCR(on: captureResult.image, region: nil)
    }

    private func performPin() {
        guard let captureResult else { return }
        dismiss()
        coordinator?.pinImage(
            captureResult.image,
            scaleFactor: captureResult.scaleFactor,
            title: captureResult.metadata.sourceWindowTitle
        )
    }

    private func performUpload() {
        guard let captureResult else { return }
        coordinator?.uploadRenderedImage(captureResult.image, metadata: captureResult.metadata)
    }

    // MARK: - Recording Quick Actions (Copy, Reveal, Trash, Trim, MP4 -> GIF)

    private func performCopyRecordingFile() {
        guard let fileURL = recordingFileURL else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([fileURL as NSURL])
        coordinator?.uiServices.menuBar.flashConfirmationIcon()
        coordinator?.uiServices.editorWindows.showHUDNotification(
            title: L10n.tr("quick_preview.recording.copied_file"),
            subtitle: fileURL.lastPathComponent,
            systemImage: "doc.on.clipboard",
            actionTitle: nil,
            onAction: nil
        )
        if preferencesStore.preferences.thumbnailClosingMode == .automatically && !state.isPinnedOpen {
            dismiss()
        }
    }

    private func performRevealRecordingInFinder() {
        guard let fileURL = recordingFileURL else { return }
        system.exportClipboard.revealInFinder(fileURL)
    }

    private func performTrashRecording() {
        guard let fileURL = recordingFileURL else { return }
        do {
            try FileManager.default.trashItem(at: fileURL, resultingItemURL: nil)
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("quick_preview.recording.trashed"),
                subtitle: fileURL.lastPathComponent,
                systemImage: "trash",
                actionTitle: nil,
                onAction: nil
            )
            dismiss()
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("quick_preview.recording.trash_failed"),
                subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    private func toggleTrimPanel() {
        guard state.recordingFormat == .mp4, state.recordingDuration > 0.4 else { return }
        state.isTrimPanelExpanded.toggle()
        if state.isTrimPanelExpanded && !state.isPinnedOpen {
            togglePinnedOpen()
        }
        let targetSize = state.isTrimPanelExpanded ? Self.trimExpandedPanelSize : Self.basePanelSize
        resizePanelPreservingBottomRight(to: targetSize)
    }

    private func performApplyTrim() {
        guard let sourceURL = recordingFileURL,
              recordingFormat == .mp4,
              !state.isProcessingMedia else { return }
        let total = max(state.recordingDuration, 0.4)
        let startSec = max(0, min(total - 0.2, state.trimStartFraction * total))
        let endSec = max(startSec + 0.2, min(total, state.trimEndFraction * total))

        state.isProcessingMedia = true
        state.processingStatusText = L10n.tr("quick_preview.recording.trimming")

        mediaTask?.cancel()
        mediaTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let trimmedURL = try await Self.exportTrimmedMP4(
                    sourceURL: sourceURL,
                    startSeconds: startSec,
                    endSeconds: endSec
                )
                guard !Task.isCancelled else { return }
                let newDuration = endSec - startSec
                self.recordingFileURL = trimmedURL
                self.recordingDuration = newDuration
                self.recordingFormat = .mp4
                self.configureRecordingState(fileURL: trimmedURL, duration: newDuration, format: .mp4)
                self.resizePanelPreservingBottomRight(to: Self.basePanelSize)
                self.coordinator?.uiServices.menuBar.flashConfirmationIcon()
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("quick_preview.recording.trim_done"),
                    subtitle: trimmedURL.lastPathComponent,
                    systemImage: "scissors",
                    actionTitle: L10n.tr("quick_preview.recording.reveal"),
                    onAction: { [weak self] in
                        self?.system.exportClipboard.revealInFinder(trimmedURL)
                    }
                )
            } catch {
                self.state.isProcessingMedia = false
                self.state.processingStatusText = nil
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("quick_preview.recording.trim_failed"),
                    subtitle: error.localizedDescription,
                    systemImage: "exclamationmark.triangle",
                    actionTitle: nil,
                    onAction: nil
                )
            }
        }
    }

    private func performConvertMP4ToGIF() {
        guard let sourceURL = recordingFileURL,
              recordingFormat == .mp4,
              !state.isProcessingMedia else { return }
        let total = max(state.recordingDuration, 0.4)
        let startSec = state.isTrimPanelExpanded ? max(0, state.trimStartFraction * total) : 0
        let endSec = state.isTrimPanelExpanded ? max(startSec + 0.2, state.trimEndFraction * total) : total

        state.isProcessingMedia = true
        state.processingStatusText = L10n.tr("quick_preview.recording.converting_gif")

        mediaTask?.cancel()
        mediaTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let gifURL = try await Self.convertMP4ToGIF(
                    sourceURL: sourceURL,
                    startSeconds: startSec,
                    endSeconds: endSec
                )
                guard !Task.isCancelled else { return }
                let newDuration = max(0.2, min(60.0, endSec - startSec))
                self.recordingFileURL = gifURL
                self.recordingDuration = newDuration
                self.recordingFormat = .gif
                self.configureRecordingState(fileURL: gifURL, duration: newDuration, format: .gif)
                self.resizePanelPreservingBottomRight(to: Self.basePanelSize)
                self.coordinator?.uiServices.menuBar.flashConfirmationIcon()
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("quick_preview.recording.gif_done"),
                    subtitle: gifURL.lastPathComponent,
                    systemImage: "sparkles",
                    actionTitle: L10n.tr("quick_preview.recording.reveal"),
                    onAction: { [weak self] in
                        self?.system.exportClipboard.revealInFinder(gifURL)
                    }
                )
            } catch {
                self.state.isProcessingMedia = false
                self.state.processingStatusText = nil
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("quick_preview.recording.gif_failed"),
                    subtitle: error.localizedDescription,
                    systemImage: "exclamationmark.triangle",
                    actionTitle: nil,
                    onAction: nil
                )
            }
        }
    }

    // MARK: - Media Export Workers (Swift 6 Safe Off-Main)

    nonisolated private static func exportTrimmedMP4(
        sourceURL: URL,
        startSeconds: Double,
        endSeconds: Double
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        let outputURL = uniqueSiblingURL(for: sourceURL, suffix: "-trimmed", ext: "mp4")
        try? FileManager.default.removeItem(at: outputURL)

        let canPassthrough = await AVAssetExportSession.compatibility(
            ofExportPreset: AVAssetExportPresetPassthrough,
            with: asset,
            outputFileType: .mp4
        )
        let preset = canPassthrough ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw JiestError.recordingFailed("Failed to initialize AVAssetExportSession.")
        }

        let start = CMTime(seconds: startSeconds, preferredTimescale: 600)
        let duration = CMTime(seconds: max(0.2, endSeconds - startSeconds), preferredTimescale: 600)
        session.timeRange = CMTimeRange(start: start, duration: duration)
        session.shouldOptimizeForNetworkUse = true

        if #available(macOS 15.0, *) {
            try await session.export(to: outputURL, as: .mp4)
        } else {
            session.outputURL = outputURL
            session.outputFileType = .mp4
            await session.export()
            if let error = session.error {
                throw error
            }
            guard session.status == .completed else {
                throw JiestError.recordingFailed("Trim export did not complete.")
            }
        }
        return outputURL
    }

    nonisolated private static func convertMP4ToGIF(
        sourceURL: URL,
        startSeconds: Double,
        endSeconds: Double
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        let assetDuration = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? endSeconds
        let clampedStart = max(0, min(startSeconds, max(0, assetDuration - 0.2)))
        let clampedEnd = max(clampedStart + 0.2, min(endSeconds, assetDuration))
        let clipDuration = min(60.0, clampedEnd - clampedStart)
        let fps: Double = 12.0
        let frameDelay = 1.0 / fps
        let frameCount = max(1, Int((clipDuration * fps).rounded()))

        let outputURL = uniqueSiblingURL(for: sourceURL, suffix: "", ext: "gif")
        try? FileManager.default.removeItem(at: outputURL)

        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            UTType.gif.identifier as CFString,
            frameCount,
            nil
        ) else {
            throw JiestError.recordingFailed("Failed to create GIF destination.")
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)

        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: frameDelay,
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay
            ]
        ]

        var writtenFrames = 0
        for index in 0..<frameCount {
            try Task.checkCancellation()
            let t = clampedStart + Double(index) * frameDelay
            let cmTime = CMTime(seconds: t, preferredTimescale: 600)
            if let cgImage = try? await generator.image(at: cmTime).image {
                CGImageDestinationAddImage(destination, cgImage, frameProperties as CFDictionary)
                writtenFrames += 1
            }
        }

        guard writtenFrames > 0, CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: outputURL)
            throw JiestError.recordingFailed("Failed to finalize GIF output.")
        }
        return outputURL
    }

    nonisolated private static func uniqueSiblingURL(for sourceURL: URL, suffix: String, ext: String) -> URL {
        let directory = sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        var candidate = directory.appendingPathComponent("\(stem)\(suffix).\(ext)")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(stem)\(suffix)-\(counter).\(ext)")
            counter += 1
        }
        return candidate
    }

    private static func formatRecordingHeader(format: RecordingFormat, duration: TimeInterval, fileURL: URL) -> String {
        let badge = format == .gif ? "GIF" : "MP4"
        let timeStr = formatTime(duration)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let bytes = attrs[.size] as? Int64, bytes > 0 {
            let sizeStr = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return "\(badge) · \(timeStr) · \(sizeStr)"
        }
        return "\(badge) · \(timeStr)"
    }

    fileprivate static func formatTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        let mins = Int(clamped) / 60
        let secs = clamped - Double(mins * 60)
        if mins > 0 {
            return String(format: "%02d:%04.1f", mins, secs)
        }
        return String(format: "%.1fs", secs)
    }

    private static func bottomRightCornerFrame(size: NSSize) -> NSRect {
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 20
        return NSRect(
            x: visible.maxX - size.width - margin,
            y: visible.minY + margin,
            width: size.width,
            height: size.height
        )
    }
}

// MARK: - SwiftUI Quick Preview Card

private struct QuickPreviewCardView: View {
    @ObservedObject var state: QuickPreviewState
    @ObservedObject private var localization = LocalizationManager.shared
    let closingMode: ThumbnailClosingMode
    let makeDragPayload: @MainActor () -> (provider: NSFilePromiseProvider, previewImage: NSImage?)?
    let onThumbnailClick: @MainActor () -> Void
    let onHoverChanged: (Bool) -> Void
    let onTogglePinOpen: @MainActor () -> Void
    let onCopy: @MainActor () -> Void
    let onSave: @MainActor () -> Void
    let onEdit: @MainActor () -> Void
    let onOCR: @MainActor () -> Void
    let onPin: @MainActor () -> Void
    let onUpload: @MainActor () -> Void
    let onRevealInFinder: @MainActor () -> Void
    let onTrashRecording: @MainActor () -> Void
    let onToggleTrimPanel: @MainActor () -> Void
    let onApplyTrim: @MainActor () -> Void
    let onConvertToGIF: @MainActor () -> Void
    let onRedact: @MainActor () -> Void
    let onBeautify: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Capsule()
                    .fill(Color.primary.opacity(0.25))
                    .frame(width: 28, height: 3.5)
                Spacer()
                Text(state.headerLabel)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button(action: onTogglePinOpen) {
                    Image(systemName: state.isPinnedOpen ? "pin.fill" : (closingMode == .automatically ? "clock" : "pin.circle"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(state.isPinnedOpen ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.tr(state.isPinnedOpen ? "quick_preview.tooltip.unlock_auto_dismiss" : "quick_preview.tooltip.keep_open"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.18))

                if let previewImage = state.previewImage {
                    Image(nsImage: previewImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(4)
                } else {
                    Image(systemName: state.recordingFormat == .gif ? "photo.stack" : "film")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                }

                if state.isRecordingMode && !state.isProcessingMedia {
                    VStack {
                        HStack {
                            Label(
                                state.recordingFormat == .gif ? "GIF" : "MP4",
                                systemImage: state.recordingFormat == .gif ? "sparkles" : "video.fill"
                            )
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(Color.black.opacity(0.65), in: Capsule())
                            Spacer()
                        }
                        .padding(8)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }

                if state.isProcessingMedia {
                    VStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        if let text = state.processingStatusText {
                            Text(text)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    DragOutOverlayRepresentable(
                        tooltip: L10n.tr(state.isRecordingMode ? "quick_preview.recording.drag_tooltip" : "quick_preview.drag_tooltip"),
                        providerFactory: makeDragPayload,
                        onClick: onThumbnailClick
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 8)

            if state.isRecordingMode && state.isTrimPanelExpanded && state.recordingFormat == .mp4 {
                trimTimelinePanel
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
            }

            if state.isRecordingMode {
                recordingActionBar
            } else {
                screenshotActionBar
            }

            if closingMode == .automatically && !state.isPinnedOpen {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.08))
                        Rectangle()
                            .fill(state.isHovered ? Color.orange.opacity(0.75) : Color.accentColor.opacity(0.85))
                            .frame(width: max(0, proxy.size.width * state.remainingFraction))
                            .animation(.linear(duration: 0.1), value: state.remainingFraction)
                    }
                }
                .frame(height: 2.5)
                .clipShape(Capsule())
                .padding(.horizontal, 10)
                .padding(.bottom, 5)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
        .padding(4)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .onHover { hovering in
            onHoverChanged(hovering)
        }
    }

    private var screenshotActionBar: some View {
        HStack(spacing: 2) {
            actionButton("doc.on.clipboard", label: L10n.tr("quick_preview.action.copy"), action: onCopy)
            actionButton("square.and.arrow.down", label: L10n.tr("quick_preview.action.save"), action: onSave)
            actionButton("pencil.and.outline", label: L10n.tr("quick_preview.action.edit"), action: onEdit)
            actionButton("text.viewfinder", label: L10n.tr("quick_preview.action.ocr"), action: onOCR)
            actionButton("pin", label: L10n.tr("quick_preview.action.pin"), action: onPin)
            actionButton("eye.slash", label: L10n.tr("quick_preview.action.redact"), action: onRedact)
            actionButton("rectangle.inset.filled", label: L10n.tr("quick_preview.action.beautify"), action: onBeautify)
            actionButton("icloud.and.arrow.up", label: L10n.tr("quick_preview.action.upload"), action: onUpload)
            actionButton("trash", label: L10n.tr("quick_preview.action.close"), isDestructive: true, action: onClose)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 7)
    }

    private var recordingActionBar: some View {
        HStack(spacing: 2) {
            actionButton("doc.on.clipboard", label: L10n.tr("quick_preview.recording.copy_file"), action: onCopy)
            actionButton("folder", label: L10n.tr("quick_preview.recording.reveal"), action: onRevealInFinder)
            if state.recordingFormat == .mp4 && state.recordingDuration > 0.4 {
                actionButton(
                    "scissors",
                    label: L10n.tr("quick_preview.recording.trim"),
                    isSelected: state.isTrimPanelExpanded,
                    action: onToggleTrimPanel
                )
            }
            if state.recordingFormat == .mp4 {
                actionButton("sparkles", label: L10n.tr("quick_preview.recording.to_gif"), action: onConvertToGIF)
            }
            actionButton("trash", label: L10n.tr("quick_preview.recording.trash"), isDestructive: true, action: onTrashRecording)
            actionButton("xmark", label: L10n.tr("quick_preview.action.close"), action: onClose)
        }
        .disabled(state.isProcessingMedia)
        .padding(.horizontal, 6)
        .padding(.vertical, 7)
    }

    private var trimTimelinePanel: some View {
        let total = max(state.recordingDuration, 0.4)
        let minGap = min(0.25, 0.25 / total)
        let startSec = state.trimStartFraction * total
        let endSec = state.trimEndFraction * total
        let selectedDuration = max(0, endSec - startSec)

        return VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text(L10n.tr("quick_preview.recording.trim_range", QuickPreviewWindowController.formatTime(startSec), QuickPreviewWindowController.formatTime(endSec)))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(QuickPreviewWindowController.formatTime(selectedDuration))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                Button(L10n.tr("quick_preview.recording.trim_apply"), action: onApplyTrim)
                    .buttonStyle(BSToolbarIconButtonStyle(isProminent: true, compact: true))
                    .font(.system(size: 10, weight: .semibold))
                    .disabled(state.isProcessingMedia)
            }

            HStack(spacing: 8) {
                Text(L10n.tr("quick_preview.recording.trim_start"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { state.trimStartFraction },
                        set: { next in
                            state.trimStartFraction = min(max(0, next), max(0, state.trimEndFraction - minGap))
                        }
                    ),
                    in: 0...1
                )
                .controlSize(.mini)
            }

            HStack(spacing: 8) {
                Text(L10n.tr("quick_preview.recording.trim_end"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { state.trimEndFraction },
                        set: { next in
                            state.trimEndFraction = max(min(1, next), min(1, state.trimStartFraction + minGap))
                        }
                    ),
                    in: 0...1
                )
                .controlSize(.mini)
            }
        }
        .padding(7)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func actionButton(
        _ symbol: String,
        label: String,
        isDestructive: Bool = false,
        isSelected: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .foregroundStyle(isDestructive ? Color.red : (isSelected ? Color.accentColor : Color.primary))
            .contentShape(Rectangle())
        }
        .buttonStyle(BSToolbarIconButtonStyle(isSelected: isSelected, compact: true))
        .help(label)
    }
}
