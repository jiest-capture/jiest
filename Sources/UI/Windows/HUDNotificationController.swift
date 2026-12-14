import AppKit
import Foundation
import SwiftUI

enum HUDNotificationLevel: Sendable, Equatable {
    case info
    case success
    case warning
    case error

    static func infer(from systemImage: String?) -> HUDNotificationLevel {
        guard let name = systemImage?.lowercased() else { return .info }
        if name.contains("exclamationmark") || name.contains("xmark") {
            return .error
        }
        if name.contains("checkmark") {
            return .success
        }
        if name.contains("slash") || name.contains("warning") {
            return .warning
        }
        return .info
    }

    var defaultSystemImage: String {
        switch self {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .info: return .accentColor
        case .success: return Color(nsColor: .systemGreen)
        case .warning: return Color(nsColor: .systemOrange)
        case .error: return Color(nsColor: .systemRed)
        }
    }

    var backgroundTint: Color {
        switch self {
        case .info: return Color.accentColor.opacity(0.08)
        case .success: return Color(nsColor: .systemGreen).opacity(0.10)
        case .warning: return Color(nsColor: .systemOrange).opacity(0.12)
        case .error: return Color(nsColor: .systemRed).opacity(0.13)
        }
    }

    var borderColor: Color {
        switch self {
        case .info: return Color.primary.opacity(0.14)
        case .success: return Color(nsColor: .systemGreen).opacity(0.32)
        case .warning: return Color(nsColor: .systemOrange).opacity(0.38)
        case .error: return Color(nsColor: .systemRed).opacity(0.45)
        }
    }

    func duration(hasAction: Bool) -> TimeInterval {
        if hasAction { return 5.5 }
        switch self {
        case .info: return 2.4
        case .success: return 2.4
        case .warning: return 3.5
        case .error: return 5.0
        }
    }
}

private struct HUDToastItem: Identifiable {
    let id: UUID
    let title: String
    let subtitle: String?
    let systemImage: String
    let level: HUDNotificationLevel
    let actionTitle: String?
    let onAction: (@MainActor () -> Void)?
    let totalDuration: TimeInterval
    var remainingDuration: TimeInterval
    var timerStartedAt: Date?
    var isHovered: Bool = false
}

@MainActor
private final class HUDToastQueueStore: ObservableObject {
    @Published var items: [HUDToastItem] = []
}

@MainActor
private final class HUDStackPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Multi-toast translucent macOS floating HUD stack with semantic levels and hover-to-pause timers.
@MainActor
final class HUDNotificationController {
    private static let maxVisibleToasts = 3
    private static let maxPanelWidth: CGFloat = 432
    private static let minPanelWidth: CGFloat = 240
    private static let topMargin: CGFloat = 38

    private let store = HUDToastQueueStore()
    private var panel: HUDStackPanel?
    private var hostingController: NSHostingController<HUDToastStackView>?
    private var dismissTasks: [UUID: Task<Void, Never>] = [:]
    private var isPanelVisible = false

    private(set) var lastTitle: String?
    private(set) var lastSubtitle: String?

    func show(
        title: String,
        subtitle: String?,
        systemImage: String?,
        actionTitle: String?,
        onAction: (@MainActor () -> Void)?,
        level: HUDNotificationLevel? = nil
    ) {
        lastTitle = title
        lastSubtitle = subtitle

        guard !UIRuntimeEnvironment.isUnitTestHost else { return }

        let resolvedLevel = level ?? HUDNotificationLevel.infer(from: systemImage)
        let resolvedImage = systemImage ?? resolvedLevel.defaultSystemImage
        let hasAction = actionTitle != nil && onAction != nil
        let duration = resolvedLevel.duration(hasAction: hasAction)

        let item = HUDToastItem(
            id: UUID(),
            title: title,
            subtitle: subtitle,
            systemImage: resolvedImage,
            level: resolvedLevel,
            actionTitle: actionTitle,
            onAction: onAction,
            totalDuration: duration,
            remainingDuration: duration,
            timerStartedAt: Date(),
            isHovered: false
        )

        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            if store.items.count >= Self.maxVisibleToasts, let oldest = store.items.last {
                dismissTasks[oldest.id]?.cancel()
                dismissTasks.removeValue(forKey: oldest.id)
                store.items.removeLast()
            }
            store.items.insert(item, at: 0)
        }

        ensurePanelPresented()
        updatePanelLayout(animated: isPanelVisible)
        scheduleDismiss(for: item.id, delay: duration)
    }

    func dismiss() {
        for task in dismissTasks.values {
            task.cancel()
        }
        dismissTasks.removeAll()
        store.items.removeAll()
        hidePanel()
    }

    func dismiss(id: UUID) {
        dismissTasks[id]?.cancel()
        dismissTasks.removeValue(forKey: id)

        withAnimation(.easeInOut(duration: 0.18)) {
            store.items.removeAll { $0.id == id }
        }

        if store.items.isEmpty {
            hidePanel()
        } else {
            updatePanelLayout(animated: true)
        }
    }

    private func handleHoverChanged(id: UUID, hovering: Bool) {
        guard let index = store.items.firstIndex(where: { $0.id == id }) else { return }
        store.items[index].isHovered = hovering

        if hovering {
            dismissTasks[id]?.cancel()
            dismissTasks.removeValue(forKey: id)
            if let startedAt = store.items[index].timerStartedAt {
                let elapsed = Date().timeIntervalSince(startedAt)
                let remaining = max(1.0, store.items[index].remainingDuration - elapsed)
                store.items[index].remainingDuration = remaining
                store.items[index].timerStartedAt = nil
            }
        } else {
            let resumeDelay = max(1.2, store.items[index].remainingDuration)
            store.items[index].remainingDuration = resumeDelay
            store.items[index].timerStartedAt = Date()
            scheduleDismiss(for: id, delay: resumeDelay)
        }
    }

    private func handleAction(id: UUID) {
        guard let item = store.items.first(where: { $0.id == id }) else { return }
        let action = item.onAction
        dismiss(id: id)
        action?()
    }

    private func scheduleDismiss(for id: UUID, delay: TimeInterval) {
        dismissTasks[id]?.cancel()
        let milliseconds = max(200, Int((delay * 1000).rounded()))
        dismissTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(milliseconds))
            guard !Task.isCancelled else { return }
            self?.dismiss(id: id)
        }
    }

    private func ensurePanelPresented() {
        let rootView = HUDToastStackView(
            store: store,
            onAction: { [weak self] id in self?.handleAction(id: id) },
            onDismiss: { [weak self] id in self?.dismiss(id: id) },
            onHoverChanged: { [weak self] id, hovering in self?.handleHoverChanged(id: id, hovering: hovering) }
        )

        if let hostingController {
            hostingController.rootView = rootView
        } else {
            hostingController = NSHostingController(rootView: rootView)
        }

        let targetFrame = computePanelFrame()
        let hudPanel = panel ?? makePanel(frame: targetFrame)
        if hudPanel.contentViewController !== hostingController {
            hudPanel.contentViewController = hostingController
        }

        hudPanel.ignoresMouseEvents = false
        panel = hudPanel

        if !isPanelVisible {
            hudPanel.setFrame(targetFrame, display: true)
            hudPanel.alphaValue = 0
            hudPanel.orderFrontRegardless()
            isPanelVisible = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                hudPanel.animator().alphaValue = 1.0
            }
        } else {
            hudPanel.orderFrontRegardless()
        }
    }

    private func updatePanelLayout(animated: Bool) {
        guard let panel else { return }
        let targetFrame = computePanelFrame()
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private func computePanelFrame() -> NSRect {
        let fittingSize = hostingController?.sizeThatFits(
            in: NSSize(width: Self.maxPanelWidth, height: 380)
        ) ?? NSSize(width: 300, height: 58)

        let width = max(Self.minPanelWidth, min(Self.maxPanelWidth, ceil(fittingSize.width) + 12))
        let height = max(52, min(380, ceil(fittingSize.height) + 8))

        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSRect(
            x: round(visible.midX - width / 2),
            y: round(visible.maxY - height - Self.topMargin),
            width: width,
            height: height
        )
    }

    private func hidePanel() {
        guard let panel else {
            isPanelVisible = false
            return
        }
        isPanelVisible = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.store.items.isEmpty else { return }
                panel.orderOut(nil)
            }
        }
    }

    private func makePanel(frame: NSRect) -> HUDStackPanel {
        let p = HUDStackPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = false
        return p
    }
}

private struct HUDToastStackView: View {
    @ObservedObject var store: HUDToastQueueStore
    @ObservedObject private var localization = LocalizationManager.shared
    let onAction: @MainActor (UUID) -> Void
    let onDismiss: @MainActor (UUID) -> Void
    let onHoverChanged: @MainActor (UUID, Bool) -> Void

    var body: some View {
        VStack(spacing: 8) {
            ForEach(store.items) { item in
                HUDStackedToastRowView(
                    item: item,
                    onAction: { onAction(item.id) },
                    onDismiss: { onDismiss(item.id) },
                    onHoverChanged: { hovering in onHoverChanged(item.id, hovering) }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: 420)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: store.items.map(\.id))
    }
}

private struct HUDStackedToastRowView: View {
    let item: HUDToastItem
    let onAction: @MainActor () -> Void
    let onDismiss: @MainActor () -> Void
    let onHoverChanged: @MainActor (Bool) -> Void

    @State private var isLocalHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(item.level.accentColor)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 4)

            if let actionTitle = item.actionTitle, item.onAction != nil {
                Button(actionTitle) {
                    onAction()
                }
                .buttonStyle(.borderedProminent)
                .tint(item.level.accentColor)
                .controlSize(.small)
                .fixedSize()
            }

            if isLocalHovered || item.actionTitle != nil {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("common.close"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minWidth: 220, maxWidth: 416, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(item.level.backgroundTint)
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(item.level.borderColor, lineWidth: 1)
        }
        .shadow(color: Color.black.opacity(0.18), radius: 12, x: 0, y: 5)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            if item.actionTitle == nil {
                onDismiss()
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isLocalHovered = hovering
            }
            onHoverChanged(hovering)
        }
    }
}
