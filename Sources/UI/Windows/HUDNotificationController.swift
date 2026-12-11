import AppKit
import Foundation
import SwiftUI

/// Translucent macOS floating HUD toast pill (e.g. "Copied to Clipboard", "Saved", "Copied #FF3B30", "QR Copied — Click to Open URL").
@MainActor
final class HUDNotificationController {
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    private(set) var lastTitle: String?
    private(set) var lastSubtitle: String?

    func show(
        title: String,
        subtitle: String?,
        systemImage: String?,
        actionTitle: String?,
        onAction: (@MainActor () -> Void)?
    ) {
        lastTitle = title
        lastSubtitle = subtitle
        dismissTask?.cancel()

        guard !UIRuntimeEnvironment.isUnitTestHost else { return }

        let hasAction = actionTitle != nil && onAction != nil
        let view = HUDToastPillView(
            title: title,
            subtitle: subtitle,
            systemImage: systemImage ?? "checkmark.circle.fill",
            actionTitle: actionTitle,
            onAction: { [weak self] in
                onAction?()
                self?.dismiss()
            },
            onDismiss: { [weak self] in
                self?.dismiss()
            }
        )

        let hosting = NSHostingController(rootView: view)
        let fittingSize = hosting.sizeThatFits(in: NSSize(width: 420, height: 120))
        let width = max(210, min(420, fittingSize.width))
        let height = max(46, min(100, fittingSize.height))

        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(
            x: visible.midX - width / 2,
            y: visible.maxY - height - 38,
            width: width,
            height: height
        )

        let hudPanel = panel ?? makePanel(frame: frame)
        hudPanel.contentViewController = hosting
        hudPanel.setFrame(frame, display: true)
        hudPanel.ignoresMouseEvents = !hasAction
        hudPanel.alphaValue = 0
        hudPanel.orderFrontRegardless()
        panel = hudPanel

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            hudPanel.animator().alphaValue = 1.0
        }

        let durationSeconds: Double = hasAction ? 5.0 : 2.3
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(durationSeconds * 1000)))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 0
        } completionHandler: {
            Task { @MainActor in
                panel.orderOut(nil)
            }
        }
    }

    private func makePanel(frame: NSRect) -> NSPanel {
        let p = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        return p
    }
}

private struct HUDToastPillView: View {
    @ObservedObject private var localization = LocalizationManager.shared
    let title: String
    let subtitle: String?
    let systemImage: String
    let actionTitle: String?
    let onAction: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if let actionTitle {
                Spacer(minLength: 6)
                Button(actionTitle, action: onAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(L10n.tr("common.close"))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}
