import AppKit
import SwiftUI

// MARK: - Observable State for Codex-Style Draggable App Guide Dock

@MainActor
private final class PermissionDragDockState: ObservableObject {
    @Published var pane: SystemPrivacyPane = .screenRecording
    @Published var targetAppURL: URL = HelperProcessSupervisor.shared.dragTargetAppURL
    @Published var isGranted: Bool = false
    @Published var isDragging: Bool = false

    var targetDisplayName: String {
        targetAppURL.lastPathComponent
    }
}

/// Non-activating borderless floating panel that stays above System Settings without stealing focus.
@MainActor
private final class PermissionDragDockPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Non-Activating Floating Drag Guide Panel Controller

/// Codex-inspired floating guide bar anchored directly beneath the macOS System Settings apps list.
/// Displays a native draggable `JiestHelper.app` badge so users can drag the helper directly into
/// Screen Recording / Accessibility lists without clicking `+` or browsing `/Applications`.
@MainActor
final class PermissionDragDockPanelController {
    private static let panelWidth: CGFloat = 468
    private static let panelHeight: CGFloat = 86
    private static let settingsSidebarWidthEstimate: CGFloat = 215
    private static let verticalGapBelowSettings: CGFloat = 10

    private let state = PermissionDragDockState()
    private var panel: PermissionDragDockPanel?
    private var trackingTask: Task<Void, Never>?
    private var autoDismissTask: Task<Void, Never>?
    private var hasAnchoredToSettings = false

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    var activePane: SystemPrivacyPane {
        state.pane
    }

    func show(for pane: SystemPrivacyPane, targetAppURL: URL, isGranted: Bool) {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }

        autoDismissTask?.cancel()
        autoDismissTask = nil
        state.pane = pane
        state.targetAppURL = targetAppURL
        // Always show the draggable app chip when the user explicitly opens Settings from the panel;
        // switch to the green "Granted" confirmation only when permission transitions from denied -> granted.
        state.isGranted = false
        _ = isGranted
        state.isDragging = false
        hasAnchoredToSettings = false

        let panel = ensurePanel()
        updatePanelPosition(panel: panel, animate: false)
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        startTrackingSystemSettings()
    }

    func updateGrantedStatus(pane: SystemPrivacyPane, isGranted: Bool) {
        guard state.pane == pane else { return }
        let wasGranted = state.isGranted
        state.isGranted = isGranted

        if isGranted && !wasGranted && isVisible {
            autoDismissTask?.cancel()
            autoDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1400))
                guard !Task.isCancelled else { return }
                self?.dismiss()
            }
        }
    }

    func dismiss() {
        trackingTask?.cancel()
        trackingTask = nil
        autoDismissTask?.cancel()
        autoDismissTask = nil
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> PermissionDragDockPanel {
        if let existing = panel {
            return existing
        }

        let initialFrame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight)
        let newPanel = PermissionDragDockPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Match HUDNotificationController's proven .statusBar level so the dock reliably floats
        // above macOS System Settings even when Jiest (LSUIElement) is not the active app.
        newPanel.level = .statusBar
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.hidesOnDeactivate = false
        newPanel.ignoresMouseEvents = false
        // Keep false so dragging the JiestHelper.app chip is never hijacked as a panel move.
        newPanel.isMovableByWindowBackground = false
        newPanel.isReleasedWhenClosed = false

        let hosting = NSHostingController(
            rootView: PermissionDragDockView(
                state: state,
                onRevealInFinder: { [weak self] in
                    guard let url = self?.state.targetAppURL else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                },
                onClose: { [weak self] in
                    self?.dismiss()
                }
            )
        )
        hosting.sizingOptions = []
        newPanel.contentViewController = hosting
        newPanel.setContentSize(NSSize(width: Self.panelWidth, height: Self.panelHeight))
        self.panel = newPanel
        return newPanel
    }

    private func startTrackingSystemSettings() {
        trackingTask?.cancel()
        trackingTask = Task { @MainActor [weak self] in
            var missingSettingsTicks = 0
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let panel = self.panel, panel.isVisible else { return }

                if let settingsFrame = SystemSettingsNavigator.systemSettingsWindowFrameAppKit() {
                    let firstAnchor = !self.hasAnchoredToSettings
                    missingSettingsTicks = 0
                    self.hasAnchoredToSettings = true
                    self.positionPanel(panel, belowSystemSettings: settingsFrame, animate: !firstAnchor)
                    // Re-assert z-order when System Settings first appears or is active so the dock
                    // never falls behind System Settings after activation.
                    if firstAnchor || SystemSettingsNavigator.isSystemSettingsFrontmost {
                        panel.orderFrontRegardless()
                    }
                } else if self.hasAnchoredToSettings {
                    // Only auto-dismiss if System Settings was actually closed/quit, not during brief transitions.
                    if !SystemSettingsNavigator.isSystemSettingsRunning {
                        missingSettingsTicks += 1
                        if missingSettingsTicks >= 5 && !self.state.isDragging {
                            self.dismiss()
                            return
                        }
                    } else {
                        missingSettingsTicks = 0
                    }
                }
            }
        }
    }

    private func updatePanelPosition(panel: NSPanel, animate: Bool) {
        if let settingsFrame = SystemSettingsNavigator.systemSettingsWindowFrameAppKit() {
            hasAnchoredToSettings = true
            positionPanel(panel, belowSystemSettings: settingsFrame, animate: animate)
            return
        }

        // Fallback placement until System Settings finishes appearing: centered near lower-middle of active screen.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: visible.midX - Self.panelWidth / 2,
            y: visible.minY + max(56, visible.height * 0.16)
        )
        panel.setFrame(
            NSRect(origin: origin, size: NSSize(width: Self.panelWidth, height: Self.panelHeight)),
            display: true,
            animate: animate
        )
    }

    private func positionPanel(_ panel: NSPanel, belowSystemSettings settingsFrame: CGRect, animate: Bool) {
        let targetScreen = NSScreen.screens.first(where: { $0.frame.intersects(settingsFrame) }) ?? NSScreen.main
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // Align under the right-hand apps list column of System Settings (to the right of the ~215pt sidebar).
        let detailLeft = settingsFrame.minX + min(Self.settingsSidebarWidthEstimate, settingsFrame.width * 0.32)
        let detailWidth = max(Self.panelWidth, settingsFrame.maxX - detailLeft)
        let desiredWidth = min(max(Self.panelWidth, detailWidth - 16), visible.width - 24)
        let desiredX = max(
            visible.minX + 12,
            min(detailLeft + (detailWidth - desiredWidth) / 2, visible.maxX - desiredWidth - 12)
        )

        var desiredY = settingsFrame.minY - Self.panelHeight - Self.verticalGapBelowSettings
        if desiredY < visible.minY + 12 {
            // If System Settings sits flush against the Dock/bottom edge, anchor cleanly at the bottom edge.
            desiredY = visible.minY + 14
        }

        let nextFrame = NSRect(
            x: desiredX.rounded(),
            y: desiredY.rounded(),
            width: desiredWidth.rounded(),
            height: Self.panelHeight
        )
        if abs(panel.frame.origin.x - nextFrame.origin.x) > 1.5
            || abs(panel.frame.origin.y - nextFrame.origin.y) > 1.5
            || abs(panel.frame.width - nextFrame.width) > 1.5 {
            panel.setFrame(nextFrame, display: true, animate: animate)
        }
    }
}

// MARK: - SwiftUI Dock Content View

private struct PermissionDragDockView: View {
    @ObservedObject var state: PermissionDragDockState
    @ObservedObject private var localization = LocalizationManager.shared
    let onRevealInFinder: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if state.isGranted {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(Color.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("permissions.drag_dock.granted_title", state.pane.localizedTitle))
                            .font(.system(size: 13, weight: .semibold))
                        Text(L10n.tr("permissions.drag_dock.granted_subtitle"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            } else {
                // Native AppKit NSDraggingSource badge for 100% System Settings table drop compatibility
                DraggableAppChipRepresentable(
                    appURL: state.targetAppURL,
                    displayName: state.targetDisplayName,
                    onDraggingChanged: { dragging in
                        state.isDragging = dragging
                    }
                )
                .frame(width: 168, height: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(L10n.tr("permissions.drag_dock.title", state.pane.localizedTitle))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                    Text(L10n.tr("permissions.drag_dock.subtitle", state.targetDisplayName))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(spacing: 4) {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("common.close"))

                    Button(action: onRevealInFinder) {
                        Image(systemName: "folder")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("permissions.drag_dock.reveal_in_finder"))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    state.isGranted ? Color.green.opacity(0.45) : Color.accentColor.opacity(0.5),
                    lineWidth: 1.25
                )
        )
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}

// MARK: - Native NSDraggingSource App Badge (macOS System Settings Drop Compatible)

private struct DraggableAppChipRepresentable: NSViewRepresentable {
    let appURL: URL
    let displayName: String
    let onDraggingChanged: (Bool) -> Void

    func makeNSView(context: Context) -> DraggableAppChipView {
        let view = DraggableAppChipView(appURL: appURL, displayName: displayName)
        view.onDraggingChanged = onDraggingChanged
        return view
    }

    func updateNSView(_ nsView: DraggableAppChipView, context: Context) {
        nsView.update(appURL: appURL, displayName: displayName)
        nsView.onDraggingChanged = onDraggingChanged
    }
}

@MainActor
private final class DraggableAppChipView: NSView, NSDraggingSource {
    private var appURL: URL
    private var displayName: String
    private var appIcon: NSImage
    private var mouseDownPoint: NSPoint?
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    var onDraggingChanged: ((Bool) -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    private static func resolvedAppIcon(for appURL: URL, size: NSSize) -> NSImage {
        let icnsURL = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("AppIcon.icns")
        let icon: NSImage
        if let direct = NSImage(contentsOf: icnsURL) {
            icon = direct
        } else {
            icon = NSWorkspace.shared.icon(forFile: appURL.path)
        }
        icon.size = size
        return icon
    }

    init(appURL: URL, displayName: String) {
        self.appURL = appURL
        self.displayName = displayName
        self.appIcon = Self.resolvedAppIcon(for: appURL, size: NSSize(width: 34, height: 34))
        super.init(frame: .zero)
        self.wantsLayer = true
        self.toolTip = L10n.tr("permissions.drag_dock.chip_tooltip", displayName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(appURL: URL, displayName: String) {
        let refreshedIcon = Self.resolvedAppIcon(for: appURL, size: NSSize(width: 34, height: 34))
        self.appURL = appURL
        self.displayName = displayName
        self.appIcon = refreshedIcon
        self.toolTip = L10n.tr("permissions.drag_dock.chip_tooltip", displayName)
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        NSCursor.openHand.set()
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        NSCursor.arrow.set()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        if isHovered {
            NSCursor.openHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) >= 3 else { return }
        mouseDownPoint = nil

        let draggingItem = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        let dragImage = Self.resolvedAppIcon(for: appURL, size: NSSize(width: 48, height: 48))
        let dragRect = NSRect(
            x: current.x - 24,
            y: current.y - 24,
            width: 48,
            height: 48
        )
        draggingItem.setDraggingFrame(dragRect, contents: dragImage)

        onDraggingChanged?(true)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link] : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDraggingChanged?(false)
        NSCursor.arrow.set()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)

        let bgColor = isHovered
            ? NSColor.controlAccentColor.withAlphaComponent(0.16)
            : NSColor.controlAccentColor.withAlphaComponent(0.09)
        bgColor.setFill()
        path.fill()

        ctx.saveGState()
        let borderColor = isHovered
            ? NSColor.controlAccentColor.withAlphaComponent(0.85)
            : NSColor.controlAccentColor.withAlphaComponent(0.45)
        borderColor.setStroke()
        path.lineWidth = 1.25
        let dash: [CGFloat] = [4, 3]
        path.setLineDash(dash, count: 2, phase: 0)
        path.stroke()
        ctx.restoreGState()

        // Draw app icon
        let iconSize: CGFloat = 32
        let iconRect = NSRect(x: 9, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
        appIcon.draw(in: iconRect)

        // Draw app name + drag hint
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]
        let subtitleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let textX = iconRect.maxX + 7
        let maxTextW = max(20, bounds.width - textX - 8)
        let titleStr = NSAttributedString(string: displayName, attributes: titleAttrs)
        titleStr.draw(in: NSRect(x: textX, y: bounds.midY - 1, width: maxTextW, height: 16))

        let dragHint = NSAttributedString(
            string: L10n.tr("permissions.drag_dock.drag_me"),
            attributes: subtitleAttrs
        )
        dragHint.draw(in: NSRect(x: textX, y: bounds.midY - 15, width: maxTextW, height: 14))
    }
}
