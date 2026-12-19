import AppKit
import Foundation
import SwiftUI

/// Floating always-on-top recording control pill and non-captured dashed region border (M4-8).
@MainActor
public final class RecordingControlHUDController {
    private var panel: NSPanel?
    private var regionBorderWindow: NSWindow?
    private var regionBorderView: RecordingRegionBorderView?
    private let viewModel = RecordingHUDViewModel()

    public var onStop: (@MainActor () -> Void)?
    public var onCancel: (@MainActor () -> Void)?
    public var onTogglePause: (@MainActor () -> Void)?

    public init() {}

    public func show(
        format: RecordingFormat,
        region: CGRect? = nil,
        maxDurationSeconds: Int? = nil
    ) {
        viewModel.format = format
        viewModel.elapsedSeconds = 0
        viewModel.frameCount = 0
        viewModel.isPaused = false
        viewModel.maxDurationSeconds = maxDurationSeconds

        guard !UIRuntimeEnvironment.isUnitTestHost else { return }

        let size = NSSize(width: 296, height: 44)
        let targetVisible = Self.resolveTargetScreen(for: region)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(x: targetVisible.midX - size.width / 2, y: targetVisible.maxY - size.height - 24)

        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(origin: origin, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.sharingType = .none

            let root = RecordingControlHUDView(
                viewModel: viewModel,
                onTogglePause: { [weak self] in self?.onTogglePause?() },
                onStop: { [weak self] in self?.onStop?() },
                onCancel: { [weak self] in self?.onCancel?() }
            )
            let hosting = NSHostingController(rootView: root)
            hosting.sizingOptions = []
            p.contentViewController = hosting
            self.panel = p
        } else {
            panel?.setFrameOrigin(origin)
        }

        if let region, region.width >= 16, region.height >= 16 {
            showRegionBorder(around: region)
        } else {
            dismissRegionBorder()
        }

        panel?.orderFrontRegardless()
    }

    public func update(elapsedSeconds: TimeInterval, frameCount: Int) {
        viewModel.elapsedSeconds = elapsedSeconds
        viewModel.frameCount = frameCount
    }

    public func setPaused(_ paused: Bool) {
        viewModel.isPaused = paused
        regionBorderView?.isPaused = paused
    }

    /// Runs a centered 3-2-1 pre-recording countdown on the recording target display.
    /// Returns `false` if cancelled via `Esc` or `Cmd+.`.
    public func runPreRecordingCountdown(
        seconds: Int = 3,
        region: CGRect? = nil
    ) async -> Bool {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return true }
        let targetScreen = Self.resolveTargetScreen(for: region)
        return await RecordingPreCountdownOverlay.run(
            seconds: seconds,
            targetScreenFrame: targetScreen?.frame
        )
    }

    public func dismiss() {
        dismissRegionBorder()
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }

    /// Resolves the display visible frame for HUD placement based on the recording `region`
    /// (maximum intersection) or current cursor screen for fullscreen recordings.
    public static func resolveTargetVisibleFrame(
        for region: CGRect?,
        mouseLocation: NSPoint,
        screenBounds: [(frame: CGRect, visibleFrame: CGRect)]
    ) -> CGRect? {
        guard !screenBounds.isEmpty else { return nil }
        if let region, region.width >= 16, region.height >= 16 {
            let bestByArea = screenBounds.max { lhs, rhs in
                let a = lhs.frame.intersection(region)
                let b = rhs.frame.intersection(region)
                let areaA = a.isNull ? 0 : (a.width * a.height)
                let areaB = b.isNull ? 0 : (b.width * b.height)
                return areaA < areaB
            }
            if let bestByArea, !bestByArea.frame.intersection(region).isNull {
                return bestByArea.visibleFrame
            }
            let center = CGPoint(x: region.midX, y: region.midY)
            if let containingCenter = screenBounds.first(where: { $0.frame.contains(center) }) {
                return containingCenter.visibleFrame
            }
        }
        if let byMouse = screenBounds.first(where: { $0.frame.contains(mouseLocation) }) {
            return byMouse.visibleFrame
        }
        return screenBounds.first?.visibleFrame
    }

    private static func resolveTargetScreen(for region: CGRect?) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return NSScreen.main }
        if let region, region.width >= 16, region.height >= 16 {
            let bestByArea = screens.max { lhs, rhs in
                let a = lhs.frame.intersection(region)
                let b = rhs.frame.intersection(region)
                let areaA = a.isNull ? 0 : (a.width * a.height)
                let areaB = b.isNull ? 0 : (b.width * b.height)
                return areaA < areaB
            }
            if let bestByArea, !bestByArea.frame.intersection(region).isNull {
                return bestByArea
            }
            let center = CGPoint(x: region.midX, y: region.midY)
            if let containingCenter = screens.first(where: { $0.frame.contains(center) }) {
                return containingCenter
            }
        }
        let mouse = NSEvent.mouseLocation
        return screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? screens.first
    }

    private func showRegionBorder(around region: CGRect) {
        dismissRegionBorder()
        let borderFrame = region.insetBy(dx: -3, dy: -3)
        let win = UnconstrainedRecordingBorderWindow(
            contentRect: borderFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.sharingType = .none

        let borderView = RecordingRegionBorderView(frame: NSRect(origin: .zero, size: borderFrame.size))
        borderView.isPaused = viewModel.isPaused
        win.contentView = borderView
        win.orderFrontRegardless()

        self.regionBorderWindow = win
        self.regionBorderView = borderView
    }

    private func dismissRegionBorder() {
        regionBorderWindow?.orderOut(nil)
        regionBorderWindow?.close()
        regionBorderWindow = nil
        regionBorderView = nil
    }
}

/// Borderless overlay window that disables AppKit's menu-bar/screen-edge frame clamping
/// so the recording dashed border stays pixel-aligned with the selected capture rectangle.
@MainActor
internal final class UnconstrainedRecordingBorderWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private final class RecordingRegionBorderView: NSView {
    var isPaused: Bool = false {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        let strokeRect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = CGPath(roundedRect: strokeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.setStrokeColor((isPaused ? NSColor.systemOrange : NSColor.systemRed).withAlphaComponent(0.92).cgColor)
        ctx.setLineWidth(2.2)
        ctx.setLineDash(phase: 0, lengths: [7, 5])
        ctx.addPath(path)
        ctx.strokePath()
    }
}

@MainActor
private final class RecordingHUDViewModel: ObservableObject {
    @Published var format: RecordingFormat = .mp4
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var frameCount: Int = 0
    @Published var isPaused: Bool = false
    @Published var maxDurationSeconds: Int?

    var formattedElapsed: String {
        let total = max(0, Int(elapsedSeconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    var isNearLimit: Bool {
        guard let maxDur = maxDurationSeconds else { return false }
        let remaining = Double(maxDur) - elapsedSeconds
        return remaining <= 5.0
    }
}

private struct RecordingControlHUDView: View {
    @ObservedObject var viewModel: RecordingHUDViewModel
    let onTogglePause: @MainActor () -> Void
    let onStop: @MainActor () -> Void
    let onCancel: @MainActor () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(viewModel.isPaused ? Color.orange : Color.red)
                .frame(width: 9, height: 9)

            Text(viewModel.formattedElapsed)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(viewModel.isNearLimit ? Color.red : Color.white)

            Text(viewModel.isPaused ? L10n.tr("recording.hud.paused") : viewModel.format.fileExtension.uppercased())
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(viewModel.isPaused ? Color.orange : Color.white.opacity(0.85))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.16), in: Capsule())

            Spacer(minLength: 2)

            Button(action: onTogglePause) {
                Image(systemName: viewModel.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.16), in: Circle())
            }
            .buttonStyle(.plain)
            .help(viewModel.isPaused ? L10n.tr("recording.hud.resume") : L10n.tr("recording.hud.pause"))

            Button(action: onStop) {
                Label(L10n.tr("recording.hud.stop"), systemImage: "stop.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.red, in: Capsule())
            }
            .buttonStyle(.plain)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(width: 22, height: 22)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .help(L10n.tr("common.cancel"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.84), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
    }
}

enum RecordingExitChoice {
    case save, keep, discard

    @MainActor static func ask() -> Self {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.tr("recording.exit.title")
        alert.informativeText = L10n.tr("recording.exit.detail")
        alert.addButton(withTitle: L10n.tr("recording.exit.save")).keyEquivalent = "\r"
        alert.addButton(withTitle: L10n.tr("recording.exit.keep")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: L10n.tr("recording.exit.discard")).hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertThirdButtonReturn: return .discard
        default: return .keep
        }
    }
}
