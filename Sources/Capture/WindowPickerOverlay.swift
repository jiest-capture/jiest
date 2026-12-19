import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Multi-monitor interactive Window Picker overlay for `captureAnyWindow(windowID: nil)`.
/// Highlights the topmost visible window under the cursor across all displays (including
/// normal windows, menus, sheets, and floating palettes), clicking selects that window,
/// `Control + Click` or `Command + Click` enters Multi-Select mode to stack multiple windows
/// preserving their original screen layout and gaps, `Tab` cycles overlapping windows under
/// the cursor, and `Esc` or Right-click cancels cleanly (SPEC §2.4).
@MainActor
internal final class WindowPickerOverlayCoordinator {
    private struct DisplayLayer {
        let display: DisplayInfo
        let window: CaptureOverlayWindow
        let view: WindowPickerOverlayView
    }

    let allowMultiSelect: Bool

    private let displays: [DisplayInfo]
    private let primaryDisplayHeight: CGFloat
    private let windows: [WindowInfo]
    private let windowZOrderIndex: [CGWindowID: Int]
    private var layers: [DisplayLayer] = []
    private(set) var cursorQuartz: CGPoint
    private(set) var hoveredWindow: WindowInfo?
    private var overlapCycleIndex: Int = 0
    private var lastStackSignature: [CGWindowID] = []

    private(set) var isMultiSelectMode: Bool = false
    private(set) var isMultiSelectModifierHeld: Bool = false
    private(set) var selectedWindows: [WindowInfo] = []
    private var selectedWindowIDSet: Set<CGWindowID> = []
    private var hudConfirmRectsByDisplay: [CGDirectDisplayID: CGRect] = [:]
    private var hudCancelRectsByDisplay: [CGDirectDisplayID: CGRect] = [:]
    private var lastHandledClickTimestamp: TimeInterval = -1

    var selectedWindowIDs: Set<CGWindowID> {
        selectedWindowIDSet
    }

    var selectedCount: Int {
        selectedWindows.count
    }

    var combinedSelectionFrame: CGRect? {
        guard let firstFrame = selectedWindows.first?.frame else {
            return nil
        }
        return selectedWindows.dropFirst().reduce(firstFrame) { partial, window in
            partial.union(window.frame)
        }
    }

    var selectedWindowsInScreenZOrder: [WindowInfo] {
        selectedWindows.sorted { lhs, rhs in
            let lhsIndex = windowZOrderIndex[lhs.windowID] ?? Int.max
            let rhsIndex = windowZOrderIndex[rhs.windowID] ?? Int.max
            return lhsIndex < rhsIndex
        }
    }

    var hudConfirmButtonQuartzRect: CGRect? {
        activeHUDButtonRect(in: hudConfirmRectsByDisplay)
    }

    var hudCancelButtonQuartzRect: CGRect? {
        activeHUDButtonRect(in: hudCancelRectsByDisplay)
    }

    var currentOverlapCount: Int {
        lastStackSignature.count
    }

    var currentOverlapDisplayIndex: Int {
        guard !lastStackSignature.isEmpty else { return 0 }
        return (overlapCycleIndex % lastStackSignature.count) + 1
    }

    private let escapeKeyMonitor = EscapeKeyMonitor()
    private var localMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var focusReassertTask: Task<Void, Never>?
    private var previousFrontmostApp: NSRunningApplication?
    private var didPushCursor: Bool = false
    private var continuation: CheckedContinuation<[WindowInfo], Never>?
    private var isFinished: Bool = false

    var overlayWindows: [CaptureOverlayWindow] {
        layers.map(\.window)
    }

    init(
        displays: [DisplayInfo],
        windows: [WindowInfo],
        primaryDisplayHeight: CGFloat,
        initialMouseQuartz: CGPoint,
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        allowMultiSelect: Bool = true
    ) {
        let filteredWindows = WindowCandidateFilter.filter(
            windows,
            displays: displays,
            excludingSelf: true,
            selfPID: selfPID
        )
        self.displays = displays
        self.windows = filteredWindows
        self.primaryDisplayHeight = primaryDisplayHeight
        self.cursorQuartz = initialMouseQuartz
        self.allowMultiSelect = allowMultiSelect

        var zOrderMap: [CGWindowID: Int] = [:]
        zOrderMap.reserveCapacity(filteredWindows.count)
        for (index, window) in filteredWindows.enumerated() where zOrderMap[window.windowID] == nil {
            zOrderMap[window.windowID] = index
        }
        self.windowZOrderIndex = zOrderMap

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
                self?.complete(with: [])
            }
            layers.append(DisplayLayer(display: display, window: overlayWindow, view: view))
        }
    }

    func runMultiSelect() async -> [WindowInfo] {
        guard !layers.isEmpty, !isFinished else { return [] }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.present()
        }
    }

    func run() async -> WindowInfo? {
        await runMultiSelect().first
    }

    func cancel() {
        complete(with: [])
    }

    func selectionOrderNumber(for windowID: CGWindowID) -> Int? {
        selectedWindows.firstIndex(where: { $0.windowID == windowID }).map { $0 + 1 }
    }

    func isWindowSelected(_ windowID: CGWindowID) -> Bool {
        selectedWindowIDSet.contains(windowID)
    }

    func updateHUDButtonRects(
        confirmQuartz: CGRect?,
        cancelQuartz: CGRect?,
        forDisplayID displayID: CGDirectDisplayID
    ) {
        if let confirmQuartz {
            hudConfirmRectsByDisplay[displayID] = confirmQuartz
        } else {
            hudConfirmRectsByDisplay.removeValue(forKey: displayID)
        }

        if let cancelQuartz {
            hudCancelRectsByDisplay[displayID] = cancelQuartz
        } else {
            hudCancelRectsByDisplay.removeValue(forKey: displayID)
        }
    }

    /// Updates cursor & hovered window for the given Quartz coordinate (exposed internally for deterministic tests & tracking).
    func updateHover(at quartzPoint: CGPoint, promoteDisplayFocus: Bool = true) {
        guard !isFinished else { return }
        cursorQuartz = quartzPoint
        let stack = WindowCandidateFilter.windowsContaining(quartzPoint, in: windows)
        let signature = stack.map(\.windowID)
        if signature != lastStackSignature {
            lastStackSignature = signature
            overlapCycleIndex = 0
        } else if !stack.isEmpty {
            overlapCycleIndex = overlapCycleIndex % stack.count
        } else {
            overlapCycleIndex = 0
        }
        hoveredWindow = stack.isEmpty ? nil : stack[overlapCycleIndex]

        if promoteDisplayFocus, !CaptureRuntimeEnvironment.isUnitTestHost,
           let activeLayer = layers.first(where: { $0.display.frame.contains(quartzPoint) }),
           !activeLayer.window.isKeyWindow {
            activeLayer.window.makeKeyAndOrderFront(nil)
            activeLayer.window.makeFirstResponder(activeLayer.view)
        }
        refreshAll()
    }

    /// Cycles selection among overlapping windows at the current cursor position (`Tab` / `Shift+Tab`).
    func cycleOverlappingWindows(reverse: Bool = false) {
        guard !isFinished else { return }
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

    /// Handles a left mouse click at the given Quartz point with modifier flags.
    /// Returns `true` if the picker finished (confirmed or cancelled), `false` if it remains open.
    @discardableResult
    func handleLeftClick(at quartzPoint: CGPoint, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard !isFinished else { return true }

        if isMultiSelectMode {
            if isPointInHUDConfirmButton(quartzPoint) {
                confirmMultiSelection()
                return isFinished
            }
            if isPointInHUDCancelButton(quartzPoint) {
                cancel()
                return true
            }

            updateHover(at: quartzPoint, promoteDisplayFocus: false)
            if let picked = hoveredWindow {
                toggleSelection(for: picked)
                refreshAll()
            }
            return false
        }

        updateHover(at: quartzPoint, promoteDisplayFocus: false)

        let requestsMultiSelect = allowMultiSelect && (
            modifiers.contains(.control) || modifiers.contains(.command)
        )
        if requestsMultiSelect {
            guard let picked = hoveredWindow else { return false }
            isMultiSelectMode = true
            appendSelection(picked)
            refreshAll()
            return false
        }

        guard let picked = hoveredWindow else { return false }
        complete(with: [picked])
        return true
    }

    func confirmMultiSelection() {
        guard !isFinished, !selectedWindows.isEmpty else { return }
        complete(with: selectedWindowsInScreenZOrder)
    }

    func removeLastSelectedWindow() {
        guard !isFinished, !selectedWindows.isEmpty else { return }
        let removed = selectedWindows.removeLast()
        selectedWindowIDSet.remove(removed.windowID)
        if selectedWindows.isEmpty {
            exitMultiSelectMode()
        }
        refreshAll()
    }

    fileprivate func handleTrackingMouseMove() {
        guard !isFinished, !CaptureRuntimeEnvironment.isUnitTestHost else { return }
        let pt = CaptureCoordinateConverter.appKitToQuartz(
            point: NSEvent.mouseLocation,
            primaryDisplayHeight: primaryDisplayHeight
        )
        updateHover(at: pt)
    }

    fileprivate func handleViewLeftMouseDown(_ event: NSEvent) {
        guard !isFinished else { return }
        dispatchLeftClick(from: event)
    }

    fileprivate func handleViewRightMouseDown(_ event: NSEvent) {
        guard !isFinished else { return }
        let mods = resolvedModifierFlags(for: event)
        if allowMultiSelect && (mods.contains(.control) || mods.contains(.command)) {
            dispatchLeftClick(from: event)
        } else {
            complete(with: [])
        }
    }

    private func dispatchLeftClick(from event: NSEvent) {
        if event.timestamp > 0, abs(event.timestamp - lastHandledClickTimestamp) < 0.001 {
            return
        }
        lastHandledClickTimestamp = event.timestamp
        let pt = CaptureCoordinateConverter.appKitToQuartz(
            point: NSEvent.mouseLocation,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let mods = resolvedModifierFlags(for: event)
        _ = handleLeftClick(at: pt, modifiers: mods)
    }

    /// Combines the event's modifier flags, AppKit's live `NSEvent.modifierFlags`, and Quartz's
    /// hardware `CGEventSource.flagsState(.combinedSessionState)` so `Control + Click` and
    /// `Command + Click` are always detected reliably even during LSUIElement focus transitions
    /// or when macOS translates background Command-clicks / Control-clicks.
    internal func resolvedModifierFlags(for event: NSEvent?) -> NSEvent.ModifierFlags {
        var combined: NSEvent.ModifierFlags = event?.modifierFlags ?? []
        if !CaptureRuntimeEnvironment.isUnitTestHost {
            combined.formUnion(NSEvent.modifierFlags)
            let cgFlags = CGEventSource.flagsState(.combinedSessionState)
            if cgFlags.contains(.maskControl) { combined.insert(.control) }
            if cgFlags.contains(.maskCommand) { combined.insert(.command) }
            if cgFlags.contains(.maskShift) { combined.insert(.shift) }
            if cgFlags.contains(.maskAlternate) { combined.insert(.option) }
        }
        return combined
    }

    private func syncLiveModifierIndicator(from event: NSEvent?) {
        guard allowMultiSelect else {
            isMultiSelectModifierHeld = false
            return
        }
        let mods = resolvedModifierFlags(for: event)
        let held = mods.contains(.control) || mods.contains(.command)
        if held != isMultiSelectModifierHeld {
            isMultiSelectModifierHeld = held
            refreshAll()
        }
    }

    private func present() {
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return }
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
        syncLiveModifierIndicator(from: nil)
        refreshAll()

        focusReassertTask = Task { @MainActor [weak self] in
            for delayMs in [35, 95] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self, !self.isFinished, !Task.isCancelled else { return }
                if !NSApp.isActive || !self.layers.contains(where: { $0.window.isKeyWindow }) {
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
            self?.complete(with: [])
        }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown, .keyDown, .flagsChanged
        ]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, !self.isFinished else { return event }
            return self.handleEvent(event) ? nil : event
        }
        if !CaptureRuntimeEnvironment.isUnitTestHost {
            globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged]) { [weak self] event in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.syncLiveModifierIndicator(from: event)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.syncLiveModifierIndicator(from: nil)
                    }
                }
            }
        }
    }

    private func handleEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .flagsChanged:
            syncLiveModifierIndicator(from: event)
            return false

        case .mouseMoved, .leftMouseDragged:
            syncLiveModifierIndicator(from: event)
            let pt = CaptureCoordinateConverter.appKitToQuartz(
                point: NSEvent.mouseLocation,
                primaryDisplayHeight: primaryDisplayHeight
            )
            updateHover(at: pt)
            return true

        case .leftMouseDown:
            dispatchLeftClick(from: event)
            return true

        case .rightMouseDown:
            let mods = resolvedModifierFlags(for: event)
            if allowMultiSelect && (mods.contains(.control) || mods.contains(.command)) {
                dispatchLeftClick(from: event)
                return true
            }
            complete(with: [])
            return true

        case .keyDown:
            if EscapeKeyMonitor.isEscapeOrCancelEvent(event) {
                complete(with: [])
                return true
            }
            let code = Int(event.keyCode)
            if code == kVK_Tab {
                cycleOverlappingWindows(reverse: event.modifierFlags.contains(.shift))
                return true
            }
            if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
                if isMultiSelectMode {
                    confirmMultiSelection()
                } else if let hoveredWindow {
                    complete(with: [hoveredWindow])
                }
                return true
            }
            if code == kVK_Space, isMultiSelectMode {
                confirmMultiSelection()
                return true
            }
            if (code == kVK_Delete || code == kVK_ForwardDelete), isMultiSelectMode {
                removeLastSelectedWindow()
                return true
            }
            return false

        default:
            return false
        }
    }

    private func toggleSelection(for window: WindowInfo) {
        if selectedWindowIDSet.contains(window.windowID) {
            selectedWindows.removeAll { $0.windowID == window.windowID }
            selectedWindowIDSet.remove(window.windowID)
            if selectedWindows.isEmpty {
                exitMultiSelectMode()
            }
        } else {
            appendSelection(window)
        }
    }

    private func appendSelection(_ window: WindowInfo) {
        guard !selectedWindowIDSet.contains(window.windowID) else { return }
        selectedWindows.append(window)
        selectedWindowIDSet.insert(window.windowID)
    }

    private func exitMultiSelectMode() {
        isMultiSelectMode = false
        hudConfirmRectsByDisplay.removeAll()
        hudCancelRectsByDisplay.removeAll()
    }

    private func isPointInHUDConfirmButton(_ quartzPoint: CGPoint) -> Bool {
        hudConfirmRectsByDisplay.values.contains { $0.contains(quartzPoint) }
    }

    private func isPointInHUDCancelButton(_ quartzPoint: CGPoint) -> Bool {
        hudCancelRectsByDisplay.values.contains { $0.contains(quartzPoint) }
    }

    private func activeHUDButtonRect(in rectsByDisplay: [CGDirectDisplayID: CGRect]) -> CGRect? {
        if let activeDisplay = displays.first(where: { $0.frame.contains(cursorQuartz) }),
           let rect = rectsByDisplay[activeDisplay.displayID] {
            return rect
        }
        return rectsByDisplay.values.first
    }

    private func refreshAll() {
        for layer in layers {
            layer.view.needsDisplay = true
        }
    }

    private func complete(with selected: [WindowInfo]) {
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
        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
            self.globalFlagsMonitor = nil
        }
        if didPushCursor {
            NSCursor.pop()
            didPushCursor = false
        }
        hudConfirmRectsByDisplay.removeAll()
        hudCancelRectsByDisplay.removeAll()
        for layer in layers {
            layer.view.coordinator = nil
            layer.window.onCancel = nil
            layer.window.orderOut(nil)
            layer.window.close()
        }
        layers.removeAll()
        if selected.isEmpty {
            CaptureRuntimeEnvironment.restorePreviousAppIfAppropriate(prevApp)
        }

        let cont = continuation
        continuation = nil
        cont?.resume(returning: selected)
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

    override func mouseDown(with event: NSEvent) {
        coordinator?.handleViewLeftMouseDown(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        coordinator?.handleViewRightMouseDown(event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext,
              let coord = coordinator else {
            return
        }

        context.clear(bounds)
        context.setFillColor(NSColor.black.withAlphaComponent(0.14).cgColor)
        context.fill(bounds)

        let clampRect = bounds.insetBy(dx: 8, dy: 8)

        // 1. Combined multi-select bounding box preview (shows stitched footprint including gaps)
        if coord.isMultiSelectMode,
           coord.selectedCount >= 2,
           let combinedQuartz = coord.combinedSelectionFrame,
           combinedQuartz.intersects(display.frame) {
            drawCombinedSelectionPreview(
                combinedQuartz: combinedQuartz,
                in: context,
                clampRect: clampRect
            )
        }

        // 2. Selected windows (green highlight + numbered order badges)
        var selectedBadgeRects: [CGWindowID: CGRect] = [:]
        for window in coord.selectedWindows where window.frame.intersects(display.frame) {
            let badgeRect = drawSelectedWindow(
                window,
                order: coord.selectionOrderNumber(for: window.windowID) ?? 1,
                in: context,
                clampRect: clampRect
            )
            selectedBadgeRects[window.windowID] = badgeRect
        }

        // 3. Hovered window (orange dashed deselect border if already selected, else classic blue)
        if let hovered = coord.hoveredWindow, hovered.frame.intersects(display.frame) {
            if coord.isMultiSelectMode && coord.isWindowSelected(hovered.windowID) {
                drawHoveredSelectedWindow(
                    hovered,
                    existingBadgeRect: selectedBadgeRects[hovered.windowID],
                    in: context,
                    clampRect: clampRect
                )
            } else {
                drawHoveredUnselectedWindow(
                    hovered,
                    overlapIndex: coord.currentOverlapDisplayIndex,
                    overlapCount: coord.currentOverlapCount,
                    multiSelectArmed: coord.isMultiSelectMode || coord.isMultiSelectModifierHeld,
                    in: context,
                    clampRect: clampRect
                )
            }
        }

        // 4. Bottom / top HUD bar
        drawHUD(coord: coord, in: context)
    }

    // MARK: - Drawing Helpers

    private func localRect(fromQuartz quartzRect: CGRect) -> CGRect {
        quartzRect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
    }

    private func quartzRect(fromLocal localRect: CGRect) -> CGRect {
        localRect.offsetBy(dx: display.frame.minX, dy: display.frame.minY)
    }

    private func drawCombinedSelectionPreview(
        combinedQuartz: CGRect,
        in context: CGContext,
        clampRect: CGRect
    ) {
        let localCombined = localRect(fromQuartz: combinedQuartz)
        let strokeRect = localCombined.insetBy(dx: 1.0, dy: 1.0)
        let path = NSBezierPath(roundedRect: strokeRect, xRadius: 8, yRadius: 8)

        NSColor.systemGreen.withAlphaComponent(0.05).setFill()
        path.fill()

        context.saveGState()
        let dashPattern: [CGFloat] = [6, 4]
        path.lineWidth = 1.75
        path.setLineDash(dashPattern, count: dashPattern.count, phase: 0)
        let outlineColor = NSColor.systemGreen
            .blended(withFraction: 0.45, of: .white)?
            .withAlphaComponent(0.88) ?? NSColor.white.withAlphaComponent(0.85)
        outlineColor.setStroke()
        path.stroke()
        context.restoreGState()

        let width = Int(combinedQuartz.width.rounded())
        let height = Int(combinedQuartz.height.rounded())
        let dimText = "\(width) × \(height)"
        let badgeSize = OverlayDrawingHelpers.measurePillBadgeSize(
            text: dimText,
            fontSize: 11,
            paddingX: 8,
            paddingY: 3
        )

        let visibleCombined = localCombined.intersection(bounds)
        let preferredX = (visibleCombined.isNull ? localCombined.maxX : visibleCombined.maxX) - badgeSize.width
        let preferredY = (visibleCombined.isNull ? localCombined.minY : visibleCombined.minY) - badgeSize.height - 6
        let badgeOrigin = CGPoint(
            x: preferredX,
            y: preferredY < clampRect.minY ? ((visibleCombined.isNull ? localCombined.minY : visibleCombined.minY) + 8) : preferredY
        )

        _ = OverlayDrawingHelpers.drawPillBadge(
            text: dimText,
            at: badgeOrigin,
            in: context,
            fontSize: 11,
            backgroundColor: NSColor(calibratedRed: 0.05, green: 0.20, blue: 0.12, alpha: 0.88),
            textColor: .white,
            borderColor: NSColor.systemGreen.withAlphaComponent(0.75),
            paddingX: 8,
            paddingY: 3,
            clampBounds: clampRect
        )
    }

    @discardableResult
    private func drawSelectedWindow(
        _ window: WindowInfo,
        order: Int,
        in context: CGContext,
        clampRect: CGRect
    ) -> CGRect {
        let localRect = localRect(fromQuartz: window.frame).intersection(bounds)
        guard !localRect.isNull, localRect.width > 1, localRect.height > 1 else {
            return .zero
        }

        let path = CGPath(roundedRect: localRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        context.saveGState()
        context.setFillColor(NSColor.systemGreen.withAlphaComponent(0.22).cgColor)
        context.addPath(path)
        context.fillPath()

        context.setStrokeColor(NSColor.systemGreen.withAlphaComponent(0.95).cgColor)
        context.setLineWidth(2.5)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()

        let title = Self.formattedTitle(for: window)
        let dims = "\(Int(window.frame.width.rounded())) × \(Int(window.frame.height.rounded()))"
        let badgeText = title.isEmpty
            ? "#\(order)  (\(dims))"
            : "#\(order)  \(title)  (\(dims))"

        return OverlayDrawingHelpers.drawPillBadge(
            text: badgeText,
            at: CGPoint(x: localRect.minX + 12, y: localRect.minY + 12),
            in: context,
            fontSize: 12,
            backgroundColor: NSColor(calibratedRed: 0.05, green: 0.22, blue: 0.13, alpha: 0.90),
            textColor: .white,
            borderColor: NSColor.systemGreen.withAlphaComponent(0.85),
            clampBounds: clampRect
        )
    }

    private func drawHoveredSelectedWindow(
        _ window: WindowInfo,
        existingBadgeRect: CGRect?,
        in context: CGContext,
        clampRect: CGRect
    ) {
        let localRect = localRect(fromQuartz: window.frame).intersection(bounds)
        guard !localRect.isNull, localRect.width > 1, localRect.height > 1 else { return }

        let path = NSBezierPath(roundedRect: localRect.insetBy(dx: 1.5, dy: 1.5), xRadius: 10, yRadius: 10)
        context.saveGState()
        let dashPattern: [CGFloat] = [8, 5]
        path.lineWidth = 3.0
        path.setLineDash(dashPattern, count: dashPattern.count, phase: 0)
        NSColor.systemOrange.withAlphaComponent(0.95).setStroke()
        path.stroke()
        context.restoreGState()

        let deselectText = L10n.tr("capture_hud.window_picker.deselect_tag")
        let origin: CGPoint
        if let badgeRect = existingBadgeRect, !badgeRect.isEmpty {
            origin = CGPoint(x: badgeRect.minX, y: badgeRect.maxY + 6)
        } else {
            origin = CGPoint(x: localRect.minX + 12, y: localRect.minY + 12)
        }

        _ = OverlayDrawingHelpers.drawPillBadge(
            text: deselectText,
            at: origin,
            in: context,
            fontSize: 11.5,
            backgroundColor: NSColor(calibratedRed: 0.30, green: 0.14, blue: 0.02, alpha: 0.92),
            textColor: .white,
            borderColor: NSColor.systemOrange.withAlphaComponent(0.90),
            clampBounds: clampRect
        )
    }

    private func drawHoveredUnselectedWindow(
        _ window: WindowInfo,
        overlapIndex: Int,
        overlapCount: Int,
        multiSelectArmed: Bool,
        in context: CGContext,
        clampRect: CGRect
    ) {
        let localRect = localRect(fromQuartz: window.frame).intersection(bounds)
        guard !localRect.isNull, localRect.width > 1, localRect.height > 1 else { return }

        let accentColor: NSColor = multiSelectArmed ? .systemGreen : .systemBlue
        let path = CGPath(roundedRect: localRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        context.saveGState()
        context.setFillColor(accentColor.withAlphaComponent(0.24).cgColor)
        context.addPath(path)
        context.fillPath()

        context.setStrokeColor(accentColor.withAlphaComponent(0.95).cgColor)
        context.setLineWidth(2.5)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()

        let titleText = Self.formattedTitle(for: window)
        let dims = "\(Int(window.frame.width.rounded())) × \(Int(window.frame.height.rounded()))"
        let overlapSuffix = overlapCount > 1
            ? "  [\(overlapIndex)/\(overlapCount) · Tab]"
            : ""
        let label = titleText.isEmpty
            ? "(\(dims))\(overlapSuffix)"
            : "\(titleText)  (\(dims))\(overlapSuffix)"

        _ = OverlayDrawingHelpers.drawPillBadge(
            text: label,
            at: CGPoint(x: localRect.minX + 12, y: localRect.minY + 12),
            in: context,
            fontSize: 12,
            clampBounds: clampRect
        )
    }

    private func drawHUD(coord: WindowPickerOverlayCoordinator, in context: CGContext) {
        guard display.frame.contains(coord.cursorQuartz) else {
            coord.updateHUDButtonRects(
                confirmQuartz: nil,
                cancelQuartz: nil,
                forDisplayID: display.displayID
            )
            return
        }

        let localCursor = CGPoint(
            x: coord.cursorQuartz.x - display.frame.minX,
            y: coord.cursorQuartz.y - display.frame.minY
        )
        let cursorNearBottom = localCursor.y > bounds.height - 96
        let hudClamp = bounds.insetBy(dx: 12, dy: 12)
        let edgeMargin: CGFloat = 24

        if !coord.isMultiSelectMode {
            coord.updateHUDButtonRects(
                confirmQuartz: nil,
                cancelQuartz: nil,
                forDisplayID: display.displayID
            )
            let hint = L10n.tr("capture_hud.window_picker.hint")
            let pillSize = OverlayDrawingHelpers.measurePillBadgeSize(text: hint, fontSize: 11.5)
            let hintY = cursorNearBottom ? edgeMargin : (bounds.height - edgeMargin - pillSize.height)
            _ = OverlayDrawingHelpers.drawPillBadge(
                text: hint,
                at: CGPoint(x: max(16, (bounds.width - pillSize.width) / 2), y: hintY),
                in: context,
                fontSize: 11.5,
                clampBounds: hudClamp
            )
            return
        }

        let hintText = L10n.tr("capture_hud.window_picker.multi_hint", coord.selectedCount)
        let confirmText = L10n.tr("capture_hud.window_picker.confirm_button", coord.selectedCount)
        let cancelText = L10n.tr("common.cancel") + " (Esc)"

        let fontSize: CGFloat = 12
        let hintSize = OverlayDrawingHelpers.measurePillBadgeSize(text: hintText, fontSize: fontSize, paddingX: 12, paddingY: 6)
        let confirmSize = OverlayDrawingHelpers.measurePillBadgeSize(text: confirmText, fontSize: fontSize, paddingX: 14, paddingY: 6)
        let cancelSize = OverlayDrawingHelpers.measurePillBadgeSize(text: cancelText, fontSize: fontSize, paddingX: 12, paddingY: 6)

        let spacing: CGFloat = 10
        let singleRowWidth = hintSize.width + confirmSize.width + cancelSize.width + spacing * 2
        let maxAvailableWidth = bounds.width - 24

        let hintOrigin: CGPoint
        let confirmOrigin: CGPoint
        let cancelOrigin: CGPoint

        if singleRowWidth <= maxAvailableWidth {
            let rowHeight = max(hintSize.height, confirmSize.height, cancelSize.height)
            let baseY = cursorNearBottom ? edgeMargin : (bounds.height - edgeMargin - rowHeight)
            let startX = (bounds.width - singleRowWidth) / 2

            hintOrigin = CGPoint(x: startX, y: baseY + (rowHeight - hintSize.height) / 2)
            confirmOrigin = CGPoint(x: startX + hintSize.width + spacing, y: baseY + (rowHeight - confirmSize.height) / 2)
            cancelOrigin = CGPoint(x: startX + hintSize.width + spacing + confirmSize.width + spacing, y: baseY + (rowHeight - cancelSize.height) / 2)
        } else {
            let buttonRowHeight = max(confirmSize.height, cancelSize.height)
            let totalHeight = hintSize.height + 8 + buttonRowHeight
            let baseY = cursorNearBottom ? edgeMargin : (bounds.height - edgeMargin - totalHeight)
            let buttonsWidth = confirmSize.width + spacing + cancelSize.width
            let buttonsStartX = max(12, (bounds.width - buttonsWidth) / 2)

            hintOrigin = CGPoint(x: max(12, (bounds.width - hintSize.width) / 2), y: baseY)
            confirmOrigin = CGPoint(x: buttonsStartX, y: baseY + hintSize.height + 8 + (buttonRowHeight - confirmSize.height) / 2)
            cancelOrigin = CGPoint(x: buttonsStartX + confirmSize.width + spacing, y: baseY + hintSize.height + 8 + (buttonRowHeight - cancelSize.height) / 2)
        }

        _ = OverlayDrawingHelpers.drawPillBadge(
            text: hintText,
            at: hintOrigin,
            in: context,
            fontSize: fontSize,
            backgroundColor: NSColor(calibratedWhite: 0.08, alpha: 0.86),
            textColor: .white,
            borderColor: NSColor(calibratedWhite: 1.0, alpha: 0.22),
            paddingX: 12,
            paddingY: 6,
            clampBounds: hudClamp
        )

        let confirmHovered = CGRect(origin: confirmOrigin, size: confirmSize).contains(localCursor)
        let confirmLocalRect = OverlayDrawingHelpers.drawPillBadge(
            text: confirmText,
            at: confirmOrigin,
            in: context,
            fontSize: fontSize,
            backgroundColor: confirmHovered
                ? NSColor.systemGreen.withAlphaComponent(0.98)
                : NSColor.systemGreen.withAlphaComponent(0.88),
            textColor: .white,
            borderColor: NSColor.white.withAlphaComponent(confirmHovered ? 0.65 : 0.35),
            paddingX: 14,
            paddingY: 6,
            clampBounds: hudClamp
        )

        let cancelHovered = CGRect(origin: cancelOrigin, size: cancelSize).contains(localCursor)
        let cancelLocalRect = OverlayDrawingHelpers.drawPillBadge(
            text: cancelText,
            at: cancelOrigin,
            in: context,
            fontSize: fontSize,
            backgroundColor: cancelHovered
                ? NSColor.darkGray.withAlphaComponent(0.90)
                : NSColor(calibratedWhite: 0.08, alpha: 0.80),
            textColor: NSColor.white.withAlphaComponent(0.92),
            borderColor: NSColor.white.withAlphaComponent(cancelHovered ? 0.50 : 0.28),
            paddingX: 12,
            paddingY: 6,
            clampBounds: hudClamp
        )

        coord.updateHUDButtonRects(
            confirmQuartz: quartzRect(fromLocal: confirmLocalRect),
            cancelQuartz: quartzRect(fromLocal: cancelLocalRect),
            forDisplayID: display.displayID
        )
    }

    private static func formattedTitle(for window: WindowInfo) -> String {
        let ownerText = truncatedTitle(window.ownerName, maxLength: 32)
        let windowTitle = truncatedTitle(window.title, maxLength: 48)
        if ownerText.isEmpty {
            return windowTitle
        }
        return windowTitle.isEmpty ? ownerText : "\(ownerText) — \(windowTitle)"
    }

    private static func truncatedTitle(_ text: String, maxLength: Int) -> String {
        guard maxLength > 1, text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
    }
}
