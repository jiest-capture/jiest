import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Floating non-intrusive HUD overlay displayed during Scrolling Capture (SPEC §2.6).
/// Positioned beside the scrolling capture rect, excluded from screen captures (`sharingType = .none`),
/// displaying live stitched pixel dimensions, frame count, progress bar against `maxHeight`,
/// Auto/Manual mode status, and interactive `Done` / `Cancel` controls.
@MainActor
internal final class ScrollingCaptureHUDOverlay {
    private let panel: CaptureHUDPanel
    private let hudView: ScrollingHUDContentView
    private let escapeKeyMonitor = EscapeKeyMonitor()
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var onStopOrDone: (() -> Void)?
    private var onCancel: (() -> Void)?
    private let isManual: Bool

    init(
        targetRectQuartz: CGRect,
        displayFrameQuartz: CGRect,
        primaryDisplayHeight: CGFloat,
        direction: ScrollDirection,
        isManual: Bool,
        maxHeight: Int,
        onStopOrDone: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.isManual = isManual
        self.onStopOrDone = onStopOrDone
        self.onCancel = onCancel

        let hudSize = CGSize(width: 288, height: 112)
        let targetAppKit = CaptureCoordinateConverter.quartzToAppKit(
            rect: targetRectQuartz,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let displayAppKit = CaptureCoordinateConverter.quartzToAppKit(
            rect: displayFrameQuartz,
            primaryDisplayHeight: primaryDisplayHeight
        )

        // Place HUD cleanly outside the capture rect if space permits (right, left, above, or corner fallback)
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
        self.hudView = ScrollingHUDContentView(
            frame: CGRect(origin: .zero, size: hudSize),
            direction: direction,
            isManual: isManual,
            maxHeight: maxHeight,
            onDone: onStopOrDone,
            onCancel: onCancel
        )
        self.panel.contentView = self.hudView
    }

    var windowID: CGWindowID {
        CGWindowID(panel.windowNumber)
    }

    func show() {
        panel.orderFrontRegardless()
        installKeyMonitors()
    }

    func update(widthPixels: Int, heightPixels: Int, frameCount: Int, maxHeight: Int) {
        hudView.update(widthPixels: widthPixels, heightPixels: heightPixels, frameCount: frameCount, maxHeight: maxHeight)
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
        panel.orderOut(nil)
        panel.close()
    }

    private func installKeyMonitors() {
        guard !escapeKeyMonitor.isMonitoring && globalKeyMonitor == nil && localKeyMonitor == nil else { return }

        let handleEscapeAction: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            if self.isManual {
                self.onCancel?()
            } else {
                // Auto scrolling: Esc stops and preserves stitched frames captured so far (SPEC §2.6).
                self.onStopOrDone?()
            }
        }

        escapeKeyMonitor.start(onEscape: handleEscapeAction)

        let handleKeyCode: @MainActor (Int) -> Bool = { [weak self] code in
            guard let self else { return false }
            if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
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

@MainActor
private final class ScrollingHUDContentView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let metricsLabel = NSTextField(labelWithString: "")
    private let progressTrack = NSView()
    private let progressFill = NSView()
    private let doneButton = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: "", target: nil, action: nil)

    private var onDone: (() -> Void)?
    private var onCancel: (() -> Void)?
    private var currentProgress: CGFloat = 0

    init(
        frame: CGRect,
        direction: ScrollDirection,
        isManual: Bool,
        maxHeight: Int,
        onDone: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.onDone = onDone
        self.onCancel = onCancel
        super.init(frame: frame)
        self.wantsLayer = true
        self.layer?.cornerRadius = 14
        self.layer?.backgroundColor = NSColor(calibratedWhite: 0.1, alpha: 0.9).cgColor
        self.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        self.layer?.borderWidth = 1.0

        let dirText = direction == .down
            ? L10n.tr("capture_hud.scrolling.down")
            : L10n.tr("capture_hud.scrolling.up")
        titleLabel.stringValue = isManual
            ? L10n.tr("capture_hud.scrolling.title_manual", dirText)
            : L10n.tr("capture_hud.scrolling.title_auto", dirText)
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.frame = CGRect(x: 14, y: frame.height - 28, width: frame.width - 28, height: 18)
        addSubview(titleLabel)

        metricsLabel.stringValue = L10n.tr("capture_hud.scrolling.metrics_initial", maxHeight)
        metricsLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        metricsLabel.textColor = NSColor.white.withAlphaComponent(0.75)
        metricsLabel.frame = CGRect(x: 14, y: frame.height - 48, width: frame.width - 28, height: 16)
        addSubview(metricsLabel)

        progressTrack.wantsLayer = true
        progressTrack.layer?.cornerRadius = 3
        progressTrack.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
        progressTrack.frame = CGRect(x: 14, y: frame.height - 62, width: frame.width - 28, height: 6)
        addSubview(progressTrack)

        progressFill.wantsLayer = true
        progressFill.layer?.cornerRadius = 3
        progressFill.layer?.backgroundColor = NSColor.systemBlue.cgColor
        progressFill.frame = CGRect(x: 0, y: 0, width: 0, height: 6)
        progressTrack.addSubview(progressFill)

        doneButton.title = isManual
            ? L10n.tr("capture_hud.scrolling.done_button")
            : L10n.tr("capture_hud.scrolling.stop_button")
        doneButton.bezelStyle = .rounded
        doneButton.controlSize = .small
        doneButton.target = self
        doneButton.action = #selector(handleDoneClick)
        doneButton.frame = CGRect(x: frame.width - 104, y: 12, width: 90, height: 26)
        addSubview(doneButton)

        cancelButton.title = L10n.tr("common.cancel")
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.target = self
        cancelButton.action = #selector(handleCancelClick)
        cancelButton.frame = CGRect(x: frame.width - 186, y: 12, width: 74, height: 26)
        addSubview(cancelButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(widthPixels: Int, heightPixels: Int, frameCount: Int, maxHeight: Int) {
        metricsLabel.stringValue = L10n.tr("capture_hud.scrolling.metrics_live", widthPixels, heightPixels, frameCount)
        let clampedProgress = min(1.0, max(0.0, CGFloat(heightPixels) / CGFloat(max(1, maxHeight))))
        currentProgress = clampedProgress
        progressFill.frame = CGRect(
            x: 0,
            y: 0,
            width: progressTrack.bounds.width * clampedProgress,
            height: progressTrack.bounds.height
        )
    }

    @objc private func handleDoneClick() {
        onDone?()
    }

    @objc private func handleCancelClick() {
        onCancel?()
    }
}
