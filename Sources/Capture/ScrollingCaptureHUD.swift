import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Floating non-intrusive HUD overlay displayed during Scrolling Capture (SPEC §2.6).
/// Positioned beside the scrolling capture rect, excluded from screen captures (`sharingType = .none`),
/// displaying live stitched pixel dimensions, frame count, live preview thumbnail, progress bar,
/// status/warning banner, capture-region border highlight, and interactive controls.
@MainActor
internal final class ScrollingCaptureHUDOverlay {
    private let panel: CaptureHUDPanel
    private let borderPanel: CaptureBorderOverlayPanel
    private let hudView: ScrollingHUDContentView
    private let escapeKeyMonitor = EscapeKeyMonitor()
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var onStopOrDone: (() -> Void)?
    private var onCancel: (() -> Void)?
    private var onRestart: (() -> Void)?
    private var onToggleMode: (() -> Void)?
    private var onTogglePause: (() -> Void)?
    private var onUndoLastFrame: (() -> Void)?
    private var isManual: Bool
    private var isPaused: Bool = false
    private var latestFrameCount: Int = 0
    private var pendingEscapeCancelDeadline: Date?

    init(
        targetRectQuartz: CGRect,
        displayFrameQuartz: CGRect,
        primaryDisplayHeight: CGFloat,
        direction: ScrollDirection,
        isManual: Bool,
        maxHeight: Int,
        onStopOrDone: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onRestart: (() -> Void)? = nil,
        onToggleMode: (() -> Void)? = nil,
        onTogglePause: (() -> Void)? = nil,
        onUndoLastFrame: (() -> Void)? = nil
    ) {
        self.isManual = isManual
        self.onStopOrDone = onStopOrDone
        self.onCancel = onCancel
        self.onRestart = onRestart
        self.onToggleMode = onToggleMode
        self.onTogglePause = onTogglePause
        self.onUndoLastFrame = onUndoLastFrame

        let hudSize = CGSize(width: 348, height: 196)
        let targetAppKit = CaptureCoordinateConverter.quartzToAppKit(
            rect: targetRectQuartz,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let displayAppKit = CaptureCoordinateConverter.quartzToAppKit(
            rect: displayFrameQuartz,
            primaryDisplayHeight: primaryDisplayHeight
        )

        // Place HUD cleanly outside the capture rect if space permits (right, left, or corner fallback)
        var originX = targetAppKit.maxX + 16
        var originY = targetAppKit.maxY - hudSize.height
        if originX + hudSize.width > displayAppKit.maxX - 12 {
            originX = targetAppKit.minX - hudSize.width - 16
        }
        if originX < displayAppKit.minX + 12 {
            originX = displayAppKit.maxX - hudSize.width - 24
            originY = displayAppKit.minY + 36
        }
        originX = min(max(displayAppKit.minX + 12, originX), displayAppKit.maxX - hudSize.width - 12)
        originY = min(max(displayAppKit.minY + 12, originY), displayAppKit.maxY - hudSize.height - 12)

        self.panel = CaptureHUDPanel(contentRect: CGRect(origin: CGPoint(x: originX, y: originY), size: hudSize))
        self.borderPanel = CaptureBorderOverlayPanel(targetRectAppKit: targetAppKit)
        self.hudView = ScrollingHUDContentView(
            frame: CGRect(origin: .zero, size: hudSize),
            direction: direction,
            isManual: isManual,
            maxHeight: maxHeight,
            onDone: onStopOrDone,
            onCancel: onCancel,
            onRestart: onRestart,
            onToggleMode: onToggleMode,
            onTogglePause: onTogglePause,
            onUndoLastFrame: onUndoLastFrame
        )
        self.panel.contentView = self.hudView
    }

    var windowID: CGWindowID {
        CGWindowID(panel.windowNumber)
    }

    var excludedWindowIDs: Set<CGWindowID> {
        var ids: Set<CGWindowID> = []
        if panel.windowNumber > 0 {
            ids.insert(CGWindowID(panel.windowNumber))
        }
        if borderPanel.windowNumber > 0 {
            ids.insert(CGWindowID(borderPanel.windowNumber))
        }
        return ids
    }

    func show() {
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return }
        borderPanel.orderFrontRegardless()
        panel.orderFrontRegardless()
        installKeyMonitors()
    }

    func update(
        widthPixels: Int,
        heightPixels: Int,
        frameCount: Int,
        maxHeight: Int,
        previewImage: CGImage? = nil
    ) {
        latestFrameCount = frameCount
        hudView.update(
            widthPixels: widthPixels,
            heightPixels: heightPixels,
            frameCount: frameCount,
            maxHeight: maxHeight,
            previewImage: previewImage
        )
    }

    func setManualMode(_ isManual: Bool) {
        self.isManual = isManual
        hudView.setManualMode(isManual)
    }

    func setPaused(_ paused: Bool) {
        self.isPaused = paused
        hudView.setPaused(paused)
        borderPanel.setPaused(paused)
    }

    func showStatusBanner(message: String, isWarning: Bool) {
        hudView.showStatusBanner(message: message, isWarning: isWarning)
    }

    func clearStatusBanner() {
        pendingEscapeCancelDeadline = nil
        hudView.clearStatusBanner()
    }

    func dismiss() {
        escapeKeyMonitor.stop()
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        onStopOrDone = nil
        onCancel = nil
        onRestart = nil
        onToggleMode = nil
        onTogglePause = nil
        onUndoLastFrame = nil
        borderPanel.orderOut(nil)
        borderPanel.close()
        panel.orderOut(nil)
        panel.close()
    }

    private func installKeyMonitors() {
        guard !escapeKeyMonitor.isMonitoring && globalKeyMonitor == nil && localKeyMonitor == nil else { return }

        let handleEscapeAction: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            if self.latestFrameCount > 1 {
                let now = Date()
                if let deadline = self.pendingEscapeCancelDeadline, now <= deadline {
                    self.pendingEscapeCancelDeadline = nil
                    self.onCancel?()
                } else {
                    self.pendingEscapeCancelDeadline = now.addingTimeInterval(3.0)
                    self.showStatusBanner(
                        message: L10n.tr("capture_hud.scrolling.esc_confirm_discard"),
                        isWarning: true
                    )
                }
            } else {
                self.onCancel?()
            }
        }

        escapeKeyMonitor.start(onEscape: handleEscapeAction)

        let handleKeyCode: @MainActor (Int) -> Bool = { [weak self] code in
            guard let self else { return false }
            if code == kVK_Return || code == kVK_ANSI_KeypadEnter || code == kVK_Space {
                self.onStopOrDone?()
                return true
            }
            if code == kVK_Escape {
                handleEscapeAction()
                return true
            }
            return false
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { event in
            let code = Int(event.keyCode)
            Task { @MainActor in
                _ = handleKeyCode(code)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            let code = Int(event.keyCode)
            return handleKeyCode(code) ? nil : event
        }
    }
}

/// Non-interactive border frame highlighting the active scrolling capture region.
@MainActor
private final class CaptureBorderOverlayPanel: NSPanel {
    private let borderView: CaptureBorderOverlayView

    init(targetRectAppKit: CGRect) {
        let pad: CGFloat = 3
        let expanded = targetRectAppKit.insetBy(dx: -pad, dy: -pad)
        self.borderView = CaptureBorderOverlayView(frame: CGRect(origin: .zero, size: expanded.size))
        super.init(
            contentRect: expanded,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        self.ignoresMouseEvents = true
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.level = .statusBar
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.sharingType = .none
        self.isReleasedWhenClosed = false
        self.hidesOnDeactivate = false
        self.contentView = borderView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setPaused(_ paused: Bool) {
        borderView.isPaused = paused
    }
}

@MainActor
private final class CaptureBorderOverlayView: NSView {
    var isPaused: Bool = false {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        path.lineWidth = 2.0
        if isPaused {
            NSColor.systemOrange.withAlphaComponent(0.9).setStroke()
            path.setLineDash([6, 4], count: 2, phase: 0)
        } else {
            NSColor.systemBlue.withAlphaComponent(0.9).setStroke()
        }
        path.stroke()
    }
}

@MainActor
private final class ScrollingHUDContentView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let metricsLabel = NSTextField(labelWithString: "")
    private let statusBannerView = NSView()
    private let statusBannerLabel = NSTextField(labelWithString: "")
    private let previewContainer = NSView()
    private let previewImageView = NSImageView()
    private let progressTrack = NSView()
    private let progressFill = NSView()
    private let doneButton = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: "", target: nil, action: nil)
    private let restartButton = NSButton(title: "", target: nil, action: nil)
    private let modeToggleButton = NSButton(title: "", target: nil, action: nil)
    private let pauseButton = NSButton(title: "", target: nil, action: nil)
    private let undoButton = NSButton(title: "", target: nil, action: nil)

    private var onDone: (() -> Void)?
    private var onCancel: (() -> Void)?
    private var onRestart: (() -> Void)?
    private var onToggleMode: (() -> Void)?
    private var onTogglePause: (() -> Void)?
    private var onUndoLastFrame: (() -> Void)?
    private let direction: ScrollDirection
    private var isManual: Bool
    private var isPaused: Bool = false
    private var currentProgress: CGFloat = 0

    init(
        frame: CGRect,
        direction: ScrollDirection,
        isManual: Bool,
        maxHeight: Int,
        onDone: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onRestart: (() -> Void)?,
        onToggleMode: (() -> Void)?,
        onTogglePause: (() -> Void)?,
        onUndoLastFrame: (() -> Void)?
    ) {
        self.direction = direction
        self.isManual = isManual
        self.onDone = onDone
        self.onCancel = onCancel
        self.onRestart = onRestart
        self.onToggleMode = onToggleMode
        self.onTogglePause = onTogglePause
        self.onUndoLastFrame = onUndoLastFrame
        super.init(frame: frame)
        self.wantsLayer = true
        self.layer?.cornerRadius = 14
        self.layer?.backgroundColor = NSColor(calibratedWhite: 0.1, alpha: 0.94).cgColor
        self.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        self.layer?.borderWidth = 1.0

        let previewWidth: CGFloat = 54
        let previewHeight: CGFloat = 78
        let contentX: CGFloat = 14 + previewWidth + 10
        let contentW: CGFloat = frame.width - contentX - 14

        previewContainer.wantsLayer = true
        previewContainer.layer?.cornerRadius = 7
        previewContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        previewContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        previewContainer.layer?.borderWidth = 0.75
        previewContainer.layer?.masksToBounds = true
        previewContainer.frame = CGRect(x: 14, y: frame.height - previewHeight - 14, width: previewWidth, height: previewHeight)
        addSubview(previewContainer)

        previewImageView.imageScaling = .scaleProportionallyUpOrDown
        previewImageView.imageAlignment = .alignBottom
        previewImageView.frame = previewContainer.bounds
        previewContainer.addSubview(previewImageView)

        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.frame = CGRect(x: contentX, y: frame.height - 30, width: contentW, height: 18)
        addSubview(titleLabel)

        metricsLabel.stringValue = L10n.tr("capture_hud.scrolling.metrics_initial", maxHeight)
        metricsLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        metricsLabel.textColor = NSColor.white.withAlphaComponent(0.78)
        metricsLabel.frame = CGRect(x: contentX, y: frame.height - 52, width: contentW, height: 16)
        addSubview(metricsLabel)

        progressTrack.wantsLayer = true
        progressTrack.layer?.cornerRadius = 3
        progressTrack.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
        progressTrack.frame = CGRect(x: contentX, y: frame.height - 68, width: contentW, height: 6)
        addSubview(progressTrack)

        progressFill.wantsLayer = true
        progressFill.layer?.cornerRadius = 3
        progressFill.layer?.backgroundColor = NSColor.systemBlue.cgColor
        progressFill.frame = CGRect(x: 0, y: 0, width: 0, height: 6)
        progressTrack.addSubview(progressFill)

        // Status / warning banner
        statusBannerView.wantsLayer = true
        statusBannerView.layer?.cornerRadius = 6
        statusBannerView.frame = CGRect(x: 14, y: 76, width: frame.width - 28, height: 22)
        statusBannerView.isHidden = true
        addSubview(statusBannerView)

        statusBannerLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        statusBannerLabel.textColor = .white
        statusBannerLabel.lineBreakMode = .byTruncatingTail
        statusBannerLabel.frame = CGRect(x: 8, y: 3, width: statusBannerView.bounds.width - 16, height: 16)
        statusBannerView.addSubview(statusBannerLabel)

        // Secondary controls row (Pause / Mode / Undo / Restart)
        var extraX: CGFloat = 14
        let buttonH: CGFloat = 24
        let rowY: CGFloat = 46
        if onTogglePause != nil {
            pauseButton.bezelStyle = .rounded
            pauseButton.controlSize = .small
            pauseButton.target = self
            pauseButton.action = #selector(handlePauseClick)
            pauseButton.frame = CGRect(x: extraX, y: rowY, width: 66, height: buttonH)
            addSubview(pauseButton)
            extraX += 72
        }
        if onToggleMode != nil {
            modeToggleButton.bezelStyle = .rounded
            modeToggleButton.controlSize = .small
            modeToggleButton.target = self
            modeToggleButton.action = #selector(handleModeToggleClick)
            modeToggleButton.frame = CGRect(x: extraX, y: rowY, width: 72, height: buttonH)
            addSubview(modeToggleButton)
            extraX += 78
        }
        if onUndoLastFrame != nil {
            undoButton.title = L10n.tr("capture_hud.scrolling.undo_frame_button")
            undoButton.bezelStyle = .rounded
            undoButton.controlSize = .small
            undoButton.target = self
            undoButton.action = #selector(handleUndoClick)
            undoButton.isEnabled = false
            undoButton.frame = CGRect(x: extraX, y: rowY, width: 78, height: buttonH)
            addSubview(undoButton)
            extraX += 84
        }
        if onRestart != nil {
            restartButton.title = L10n.tr("capture_hud.scrolling.restart_button")
            restartButton.bezelStyle = .rounded
            restartButton.controlSize = .small
            restartButton.target = self
            restartButton.action = #selector(handleRestartClick)
            restartButton.frame = CGRect(x: extraX, y: rowY, width: 64, height: buttonH)
            addSubview(restartButton)
        }

        // Primary bottom action row
        doneButton.bezelStyle = .rounded
        doneButton.controlSize = .small
        doneButton.target = self
        doneButton.action = #selector(handleDoneClick)
        doneButton.frame = CGRect(x: frame.width - 108, y: 12, width: 94, height: 26)
        addSubview(doneButton)

        cancelButton.title = L10n.tr("common.cancel")
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.target = self
        cancelButton.action = #selector(handleCancelClick)
        cancelButton.frame = CGRect(x: frame.width - 190, y: 12, width: 74, height: 26)
        addSubview(cancelButton)

        refreshModeAndPauseLabels()
    }

    func setManualMode(_ isManual: Bool) {
        self.isManual = isManual
        refreshModeAndPauseLabels()
    }

    func setPaused(_ paused: Bool) {
        self.isPaused = paused
        refreshModeAndPauseLabels()
    }

    func showStatusBanner(message: String, isWarning: Bool) {
        statusBannerLabel.stringValue = message
        statusBannerView.layer?.backgroundColor = (isWarning
            ? NSColor.systemOrange.withAlphaComponent(0.28)
            : NSColor.systemBlue.withAlphaComponent(0.24)).cgColor
        statusBannerView.layer?.borderColor = (isWarning
            ? NSColor.systemOrange.withAlphaComponent(0.65)
            : NSColor.systemBlue.withAlphaComponent(0.5)).cgColor
        statusBannerView.layer?.borderWidth = 0.75
        statusBannerView.isHidden = false
    }

    func clearStatusBanner() {
        statusBannerView.isHidden = true
        statusBannerLabel.stringValue = ""
    }

    private func refreshModeAndPauseLabels() {
        let dirText = direction == .down
            ? L10n.tr("capture_hud.scrolling.down")
            : L10n.tr("capture_hud.scrolling.up")
        let baseTitle = isManual
            ? L10n.tr("capture_hud.scrolling.title_manual", dirText)
            : L10n.tr("capture_hud.scrolling.title_auto", dirText)
        titleLabel.stringValue = isPaused
            ? "\(baseTitle) · \(L10n.tr("capture_hud.scrolling.paused_badge"))"
            : baseTitle
        doneButton.title = L10n.tr("capture_hud.scrolling.done_button")
        modeToggleButton.title = isManual
            ? L10n.tr("capture_hud.scrolling.switch_auto_button")
            : L10n.tr("capture_hud.scrolling.switch_manual_button")
        pauseButton.title = isPaused
            ? L10n.tr("capture_hud.scrolling.resume_button")
            : L10n.tr("capture_hud.scrolling.pause_button")
        progressFill.layer?.backgroundColor = (isPaused ? NSColor.systemOrange : NSColor.systemBlue).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(
        widthPixels: Int,
        heightPixels: Int,
        frameCount: Int,
        maxHeight: Int,
        previewImage: CGImage?
    ) {
        metricsLabel.stringValue = L10n.tr("capture_hud.scrolling.metrics_live", widthPixels, heightPixels, frameCount)
        undoButton.isEnabled = frameCount > 1
        let clampedProgress = min(1.0, max(0.0, CGFloat(heightPixels) / CGFloat(max(1, maxHeight))))
        currentProgress = clampedProgress
        progressFill.frame = CGRect(
            x: 0,
            y: 0,
            width: progressTrack.bounds.width * clampedProgress,
            height: progressTrack.bounds.height
        )
        if let previewImage {
            previewImageView.image = NSImage(
                cgImage: previewImage,
                size: NSSize(width: previewImage.width, height: previewImage.height)
            )
        }
    }

    @objc private func handleDoneClick() { onDone?() }
    @objc private func handleCancelClick() { onCancel?() }
    @objc private func handleRestartClick() { onRestart?() }
    @objc private func handleModeToggleClick() { onToggleMode?() }
    @objc private func handlePauseClick() { onTogglePause?() }
    @objc private func handleUndoClick() { onUndoLastFrame?() }
}
