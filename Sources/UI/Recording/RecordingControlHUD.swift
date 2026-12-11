import AppKit
import Foundation
import SwiftUI

/// Floating always-on-top recording control pill excluded from ScreenCaptureKit output (M4-8).
@MainActor
public final class RecordingControlHUDController {
    private var panel: NSPanel?
    private let viewModel = RecordingHUDViewModel()

    public var onStop: (@MainActor () -> Void)?
    public var onCancel: (@MainActor () -> Void)?

    public init() {}

    public func show(format: RecordingFormat) {
        viewModel.format = format
        viewModel.elapsedSeconds = 0
        viewModel.frameCount = 0

        guard !UIRuntimeEnvironment.isUnitTestHost else { return }

        if panel == nil {
            let size = NSSize(width: 248, height: 42)
            let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 24)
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
            // Exclude HUD itself from screen recordings!
            p.sharingType = .none

            let root = RecordingControlHUDView(
                viewModel: viewModel,
                onStop: { [weak self] in self?.onStop?() },
                onCancel: { [weak self] in self?.onCancel?() }
            )
            let hosting = NSHostingController(rootView: root)
            hosting.sizingOptions = []
            p.contentViewController = hosting
            self.panel = p
        }

        panel?.orderFrontRegardless()
    }

    public func update(elapsedSeconds: TimeInterval, frameCount: Int) {
        viewModel.elapsedSeconds = elapsedSeconds
        viewModel.frameCount = frameCount
    }

    public func dismiss() {
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }
}

@MainActor
private final class RecordingHUDViewModel: ObservableObject {
    @Published var format: RecordingFormat = .mp4
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var frameCount: Int = 0

    var formattedElapsed: String {
        let total = max(0, Int(elapsedSeconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct RecordingControlHUDView: View {
    @ObservedObject var viewModel: RecordingHUDViewModel
    let onStop: @MainActor () -> Void
    let onCancel: @MainActor () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color.red)
                .frame(width: 9, height: 9)

            Text(viewModel.formattedElapsed)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)

            Text(viewModel.format.fileExtension.uppercased())
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.16), in: Capsule())

            Spacer(minLength: 4)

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
