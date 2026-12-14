import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Multi-monitor interactive Window Picker overlay for `captureAnyWindow(windowID: nil)`.
/// Highlights the topmost visible window under the cursor across all displays (including
/// normal windows, menus, sheets, and floating palettes), clicking selects that window,
/// `Tab` cycles overlapping windows under the cursor, and `Esc` or Right-click cancels cleanly (SPEC §2.4).
@MainActor
internal final class WindowPickerOverlayCoordinator {
    private struct DisplayLayer {
        let display: DisplayInfo
        let window: CaptureOverlayWindow
        let view: WindowPickerOverlayView
    }

    private let primaryDisplayHeight: CGFloat
    private let windows: [WindowInfo]
    private var layers: [DisplayLayer] = []
    private(set) var cursorQuartz: CGPoint
    private(set) var hoveredWindow: WindowInfo?
    private var overlapCycleIndex: Int = 0
    private var lastStackSignature: [CGWindowID] = []

    var currentOverlapCount: Int {
        lastStackSignature.count
    }

    var currentOverlapDisplayIndex: Int {
        guard !lastStackSignature.isEmpty else { return 0 }
        return (overlapCycleIndex % lastStackSignature.count) + 1
    }

    private let escapeKeyMonitor = EscapeKeyMonitor()
    private var localMonitor: Any?
    private var focusReassertTask: Task<Void, Never>?
    private var previousFrontmostApp: NSRunningApplication?
    private var didPushCursor: Bool = false
    private var continuation: CheckedContinuation<WindowInfo?, Never>?
    private var isFinished: Bool = false

    init(
        displays: [DisplayInfo],
        windows: [WindowInfo],
        primaryDisplayHeight: CGFloat,
        initialMouseQuartz: CGPoint,
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) {
        let filteredWindows = WindowCandidateFilter.filter(
            windows,
            displays: displays,
            excludingSelf: true,
            selfPID: selfPID
        )
        self.windows = filteredWindows
        self.primaryDisplayHeight = primaryDisplayHeight
        self.cursorQuartz = initialMouseQuartz

        let initialStack = WindowCandidateFilter.windowsContaining(initialMouseQuartz, in: filteredWindows)
        self.lastStackSignature = initialStack.map(\.windowID)
        self.hoveredWindow = initialStack.first

        for display in displays {
            let appKitFrame = CaptureCoordinateConverter.quartzToAppKit(
                rect: display.frame,
                primaryDisplayHeight: primaryDisplayHeight
            )
            let overlayWindow = CaptureOverlayWindow(
                displayInfo: display,
                appKitFrame: appKitFrame,
                isOpaque: false
            )
            let view = WindowPickerOverlayView(
                frame: CGRect(origin: .zero, size: appKitFrame.size),
                display: display
            )
            view.coordinator = self
            overlayWindow.contentView = view
            overlayWindow.onCancel = { [weak self] in
                self?.complete(with: nil)
            }
            layers.append(DisplayLayer(display: display, window: overlayWindow, view: view))
        }
    }

    func run() async -> WindowInfo? {
        guard !layers.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.present()
        }
    }

    func cancel() {
        complete(with: nil)
    }

    /// Updates cursor & hovered window for the given Quartz coordinate (exposed internally for deterministic tests & tracking).
    func updateHover(at quartzPoint: CGPoint, promoteDisplayFocus: Bool = true) {
        cursorQuartz = quartzPoint
        let stack = WindowCandidateFilter.windowsContaining(quartzPoint, in: windows)
        let signature = stack.map(\.windowID)
        if signature != lastStackSignature {
            lastStackSignature = signature
            overlapCycleIndex = 0
        }
        hoveredWindow = stack.isEmpty ? nil : stack[overlapCycleIndex % stack.count]

        if promoteDisplayFocus,
           let activeLayer = layers.first(where: { $0.display.frame.contains(quartzPoint) }),
           !activeLayer.window.isKeyWindow {
            activeLayer.window.makeKeyAndOrderFront(nil)
            activeLayer.window.makeFirstResponder(activeLayer.view)
        }
        refreshAll()
    }

    /// Cycles selection among overlapping windows at the current cursor position (`Tab` / `Shift+Tab`).
    func cycleOverlappingWindows(reverse: Bool = false) {
        let stack = WindowCandidateFilter.windowsContaining(cursorQuartz, in: windows)
        guard stack.count > 1 else {
            hoveredWindow = stack.first
            refreshAll()
            return
        }
        if reverse {
            overlapCycleIndex = (overlapCycleIndex - 1 + stack.count) % stack.count
        } else {
            overlapCycleIndex = (overlapCycleIndex + 1) % stack.count
        }
        hoveredWindow = stack[overlapCycleIndex]
        refreshAll()
    }

    fileprivate func handleTrackingMouseMove() {
        guard !isFinished else { return }
        let pt = CaptureCoordinateConverter.appKitToQuartz(
            point: NSEvent.mouseLocation,
            primaryDisplayHeight: primaryDisplayHeight
        )
        updateHover(at: pt)
    }

    private func present() {
        previousFrontmostApp = CaptureRuntimeEnvironment.capturePreviousFrontmostApp()
        installMonitors()
        CaptureRuntimeEnvironment.activateAppForInteractiveOverlay()
        var focusLayer = layers.first
        for layer in layers {
            if layer.display.frame.contains(cursorQuartz) {
                focusLayer = layer
            }
            layer.window.orderFrontRegardless()
        }
        if let focusLayer {
            focusLayer.window.makeKeyAndOrderFront(nil)
            focusLayer.window.makeFirstResponder(focusLayer.view)
        }

        NSCursor.pointingHand.push()
        didPushCursor = true
        refreshAll()

        focusReassertTask = Task { @MainActor [weak self] in
            for delayMs in [35, 95] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self, !self.isFinished, !Task.isCancelled else { return }
                if !CaptureRuntimeEnvironment.isUnitTestHost,
                   (!NSApp.isActive || !self.layers.contains(where: { $0.window.isKeyWindow })) {
                    CaptureRuntimeEnvironment.activateAppForInteractiveOverlay()
                    let target = self.layers.first(where: { $0.display.frame.contains(self.cursorQuartz) }) ?? self.layers.first
                    if let target {
                        target.window.makeKeyAndOrderFront(nil)
                        target.window.makeFirstResponder(target.view)
                    }
                }
            }
        }
    }

    private func installMonitors() {
        escapeKeyMonitor.start { [weak self] in
            self?.complete(with: nil)
        }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, !self.isFinished else { return event }
            return self.handleEvent(event) ? nil : event
        }
    }

    private func handleEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .mouseMoved:
            let pt = CaptureCoordinateConverter.appKitToQuartz(
                point: NSEvent.mouseLocation,
                primaryDisplayHeight: primaryDisplayHeight
            )
            updateHover(at: pt)
            return true

        case .leftMouseDown:
            let pt = CaptureCoordinateConverter.appKitToQuartz(
                point: NSEvent.mouseLocation,
                primaryDisplayHeight: primaryDisplayHeight
            )
            updateHover(at: pt, promoteDisplayFocus: false)
            if let picked = hoveredWindow {
                complete(with: picked)
            }
            return true

        case .rightMouseDown:
            complete(with: nil)
            return true

        case .keyDown:
            if EscapeKeyMonitor.isEscapeOrCancelEvent(event) {
                complete(with: nil)
                return true
            }
            let code = Int(event.keyCode)
            if code == kVK_Tab {
                cycleOverlappingWindows(reverse: event.modifierFlags.contains(.shift))
                return true
            }
            if (code == kVK_Return || code == kVK_ANSI_KeypadEnter), let hoveredWindow {
                complete(with: hoveredWindow)
                return true
            }
            return false

        default:
            return false
        }
    }

    private func refreshAll() {
        for layer in layers {
            layer.view.needsDisplay = true
        }
    }

    private func complete(with window: WindowInfo?) {
        guard !isFinished else { return }
        isFinished = true
        focusReassertTask?.cancel()
        focusReassertTask = nil
        let prevApp = previousFrontmostApp
        previousFrontmostApp = nil
        escapeKeyMonitor.stop()
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if didPushCursor {
            NSCursor.pop()
            didPushCursor = false
        }
        for layer in layers {
            layer.view.coordinator = nil
            layer.window.onCancel = nil
            layer.window.orderOut(nil)
            layer.window.close()
        }
        layers.removeAll()
        if window == nil {
            CaptureRuntimeEnvironment.restorePreviousAppIfAppropriate(prevApp)
        }

        let cont = continuation
        continuation = nil
        cont?.resume(returning: window)
    }
}

@MainActor
internal final class WindowPickerOverlayView: NSView {
    weak var coordinator: WindowPickerOverlayCoordinator?
    private let display: DisplayInfo
    private var trackingArea: NSTrackingArea?

    init(frame: CGRect, display: DisplayInfo) {
        self.display = display
        super.init(frame: frame)
        self.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        coordinator?.handleTrackingMouseMove()
    }

    override func mouseMoved(with event: NSEvent) {
        coordinator?.handleTrackingMouseMove()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext,
              let coord = coordinator else {
            return
        }

        context.clear(bounds)
        context.setFillColor(NSColor.black.withAlphaComponent(0.14).cgColor)
        context.fill(bounds)

        if let hovered = coord.hoveredWindow {
            let localRect = CGRect(
                x: hovered.frame.minX - display.frame.minX,
                y: hovered.frame.minY - display.frame.minY,
                width: hovered.frame.width,
                height: hovered.frame.height
            ).intersection(bounds)

            if !localRect.isNull && localRect.width > 1 && localRect.height > 1 {
                let path = CGPath(roundedRect: localRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
                context.saveGState()
                context.setFillColor(NSColor.systemBlue.withAlphaComponent(0.24).cgColor)
                context.addPath(path)
                context.fillPath()

                context.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.95).cgColor)
                context.setLineWidth(2.5)
                context.addPath(path)
                context.strokePath()
                context.restoreGState()

                let ownerText = Self.truncatedTitle(hovered.ownerName, maxLength: 32)
                let windowTitle = Self.truncatedTitle(hovered.title, maxLength: 48)
                let titleText = windowTitle.isEmpty
                    ? ownerText
                    : "\(ownerText) — \(windowTitle)"
                let dims = "\(Int(hovered.frame.width.rounded())) × \(Int(hovered.frame.height.rounded()))"
                let overlapSuffix = coord.currentOverlapCount > 1
                    ? "  [\(coord.currentOverlapDisplayIndex)/\(coord.currentOverlapCount) · Tab]"
                    : ""
                _ = OverlayDrawingHelpers.drawPillBadge(
                    text: "\(titleText)  (\(dims))\(overlapSuffix)",
                    at: CGPoint(x: localRect.minX + 12, y: localRect.minY + 12),
                    in: context,
                    fontSize: 12,
                    clampBounds: bounds
                )
            }
        }

        if display.frame.contains(coord.cursorQuartz) {
            let hint = L10n.tr("capture_hud.window_picker.hint")
            let pillWidth = OverlayDrawingHelpers.measurePillBadgeSize(text: hint, fontSize: 11.5).width
            let cursorLocalY = coord.cursorQuartz.y - display.frame.minY
            let hintY = (cursorLocalY > bounds.height - 84) ? 18 : (bounds.height - 46)
            _ = OverlayDrawingHelpers.drawPillBadge(
                text: hint,
                at: CGPoint(x: max(16, (bounds.width - pillWidth) / 2), y: hintY),
                in: context,
                fontSize: 11.5,
                clampBounds: bounds
            )
        }
    }

    private static func truncatedTitle(_ text: String, maxLength: Int) -> String {
        guard maxLength > 1, text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
    }
}
