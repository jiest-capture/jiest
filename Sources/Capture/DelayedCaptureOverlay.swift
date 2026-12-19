import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Floating, non-intrusive countdown pill shown during Delayed Capture (SPEC §2.5).
/// Excluded from screen capture (`sharingType = .none`), does not steal focus from the user's
/// active menu/app, and listens globally & locally for `Esc` to cancel cleanly.
@MainActor
internal final class DelayedCaptureCountdownOverlay {
    private let panel: CaptureHUDPanel
    private let view: CountdownPillView
    private let pillSize = CGSize(width: 208, height: 68)
    private let escapeKeyMonitor = EscapeKeyMonitor()
    private var globalMouseMonitor: Any?
    private var lastScreenNumber: UInt32?
    private var onCancel: (() -> Void)?

    init(
        totalSeconds: Int,
        displayFrameQuartz: CGRect,
        primaryDisplayHeight: CGFloat,
        onCancel: @escaping () -> Void
    ) {
        self.onCancel = onCancel

        let screenAppKit = CaptureCoordinateConverter.quartzToAppKit(
            rect: displayFrameQuartz,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let origin = CGPoint(
            x: screenAppKit.maxX - pillSize.width - 28,
            y: screenAppKit.minY + 36
        )

        self.panel = CaptureHUDPanel(contentRect: CGRect(origin: origin, size: pillSize))
        self.view = CountdownPillView(
            frame: CGRect(origin: .zero, size: pillSize),
            totalSeconds: max(1, totalSeconds)
        )
        self.panel.contentView = self.view
    }

    var windowID: CGWindowID {
        CGWindowID(panel.windowNumber)
    }

    func show(remainingSeconds: Int) {
        update(remainingSeconds: remainingSeconds)
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return }
        panel.orderFrontRegardless()
        installCancelMonitors()
        installMouseFollowMonitor()
    }

    func update(remainingSeconds: Int) {
        view.remainingSeconds = remainingSeconds
        view.needsDisplay = true
        updatePositionForMouseScreen()
    }

    func dismiss() {
        escapeKeyMonitor.stop()
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        lastScreenNumber = nil
        onCancel = nil
        panel.orderOut(nil)
        panel.close()
    }

    private func installMouseFollowMonitor() {
        guard !CaptureRuntimeEnvironment.isUnitTestHost, globalMouseMonitor == nil else { return }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.updatePositionForMouseScreen()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.updatePositionForMouseScreen()
                }
            }
        }
    }

    private func updatePositionForMouseScreen() {
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first else {
            return
        }
        let screenNumber = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        if let screenNumber, screenNumber == lastScreenNumber {
            return
        }
        lastScreenNumber = screenNumber
        let visible = screen.visibleFrame
        let origin = CGPoint(
            x: visible.maxX - pillSize.width - 28,
            y: visible.minY + 36
        )
        panel.setFrameOrigin(origin)
    }

    private func installCancelMonitors() {
        guard !escapeKeyMonitor.isMonitoring else { return }
        escapeKeyMonitor.start { [weak self] in
            self?.onCancel?()
        }
    }
}

@MainActor
private final class CountdownPillView: NSView {
    let totalSeconds: Int
    var remainingSeconds: Int

    init(frame: CGRect, totalSeconds: Int) {
        self.totalSeconds = max(1, totalSeconds)
        self.remainingSeconds = max(1, totalSeconds)
        super.init(frame: frame)
        self.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(bounds)

        let bgRect = bounds.insetBy(dx: 2, dy: 2)
        let bgPath = CGPath(roundedRect: bgRect, cornerWidth: 16, cornerHeight: 16, transform: nil)

        context.saveGState()
        context.setFillColor(NSColor(calibratedWhite: 0.1, alpha: 0.88).cgColor)
        context.addPath(bgPath)
        context.fillPath()

        context.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        context.setLineWidth(1.0)
        context.addPath(bgPath)
        context.strokePath()
        context.restoreGState()

        // Progress ring on the left
        let ringCenter = CGPoint(x: 36, y: bounds.midY)
        let ringRadius: CGFloat = 18
        context.saveGState()
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        context.setLineWidth(3.0)
        context.addArc(center: ringCenter, radius: ringRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        context.strokePath()

        let fraction = CGFloat(max(0, remainingSeconds)) / CGFloat(totalSeconds)
        let startAngle = CGFloat.pi / 2
        let endAngle = startAngle - fraction * CGFloat.pi * 2
        context.setStrokeColor(NSColor.systemBlue.cgColor)
        context.setLineWidth(3.2)
        context.setLineCap(.round)
        context.addArc(center: ringCenter, radius: ringRadius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        context.strokePath()
        context.restoreGState()

        // Big countdown digit inside ring
        let digitAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let digitStr = NSAttributedString(string: "\(max(0, remainingSeconds))", attributes: digitAttrs)
        let digitSize = digitStr.size()
        digitStr.draw(at: CGPoint(
            x: ringCenter.x - digitSize.width / 2,
            y: ringCenter.y - digitSize.height / 2
        ))

        // Status text & Esc hint on right
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.68)
        ]
        let title = NSAttributedString(
            string: L10n.tr("capture_hud.delayed.capturing_in", max(0, remainingSeconds)),
            attributes: titleAttrs
        )
        let subtitle = NSAttributedString(
            string: L10n.tr("capture_hud.delayed.esc_cancel"),
            attributes: subAttrs
        )
        title.draw(at: CGPoint(x: 66, y: bounds.midY + 2))
        subtitle.draw(at: CGPoint(x: 66, y: bounds.midY - 16))
    }
}
