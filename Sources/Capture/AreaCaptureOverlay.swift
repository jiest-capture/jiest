import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Quick action triggered from the floating toolbar in area selection confirmation mode.
public enum AreaQuickAction: String, Sendable, CaseIterable, Hashable {
    case copy
    case save
    case pin
    case ocr
    case edit
    case cancel

    public var localizedTitle: String {
        switch self {
        case .copy: return L10n.tr("common.copy")
        case .save: return L10n.tr("common.save")
        case .pin: return L10n.tr("capture_hud.area.action_pin")
        case .ocr: return L10n.tr("capture_hud.area.action_ocr")
        case .edit: return L10n.tr("common.edit")
        case .cancel: return L10n.tr("common.cancel")
        }
    }
}

/// Outcome emitted by `AreaCaptureOverlayCoordinator`.
internal enum AreaOverlaySelectionOutcome: Sendable {
    /// User completed a rectangular area selection in Quartz global coordinates.
    case rect(CGRect)
    /// User selected a quick action from the confirmation toolbar for the selected rectangle.
    case quickAction(CGRect, AreaQuickAction)
    /// User clicked a highlighted window (or pressed Return on it) to capture that window.
    case window(WindowInfo)
    /// User stacked multiple windows via `Control + Click` / `Command + Click` (click without drag)
    /// and confirmed multi-window capture (ordered in screen z-order).
    case windows([WindowInfo])
    /// User cancelled (`Esc` or Right-click).
    case cancelled
}

/// Multi-monitor interactive unified Area + Window Capture overlay supporting:
/// - **Unified Trigger:** Displays the full-bleed screen ruler crosshair + coordinates badge while
///   simultaneously highlighting the window under the cursor (when enabled).
///   - Press + release without dragging (`< 4.0 pt`) → Selected Window Capture (`.window`).
///   - `Control + Click` or `Command + Click` without dragging (`< 4.0 pt`) → Multi-Window
///     Stacking mode (`.windows`), preserving original screen layout and gaps.
///   - Press + drag (`>= 4.0 pt`) → Area Capture (`.rect`), monotonically latched so dragging back
///     never falls back to window capture.
/// - **Advanced Mode:** Frozen full-resolution snapshots of all active displays, live crosshair,
///   dimension readout (`PX`/`PT` toggle via `P`), `L` circular magnifying loupe with pixel grid &
///   live color readout, `Z` 10× fullscreen zoom centered on cursor, `Cmd` slow-cursor precision
///   mode (~0.25× velocity), `WASD`/Arrow 1px (or `Shift` 10px) nudging, `Shift` 1:1 square lock,
///   `Tab`/`Shift+Tab` overlapping window cycling, `Space` window-highlight toggle (or drag-pan),
///   and `Esc`/Right-click cancel.
/// - **Legacy Mode:** Live unfrozen transparent overlay across all active displays with the same
///   unified click-window / drag-area interaction.
@MainActor
internal final class AreaCaptureOverlayCoordinator {
    static let dragThresholdPoints: CGFloat = 4.0

    struct DisplayLayer {
        let display: DisplayInfo
        let frozenImage: CGImage?
        let backgroundView: AreaFrozenBackgroundView?
        let window: CaptureOverlayWindow
        let view: AreaCaptureOverlayView
    }

    internal enum SelectionAdjustHandle: CaseIterable, Equatable, Sendable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private enum SelectionDragAction: Equatable {
        case none
        case move(anchorQuartz: CGPoint, initialRect: CGRect)
        case resize(handle: SelectionAdjustHandle, initialRect: CGRect)
    }

    private enum InteractionState: Equatable {
        case idleHovering
        case mouseDownPending(
            startQuartz: CGPoint,
            rawAccumulator: CGVector,
            pendingWindow: WindowInfo?,
            pendingElement: DetectedUIElement?,
            hadMultiSelectModifier: Bool
        )
        case draggingArea(startQuartz: CGPoint)
        case adjustingSelection
        case adjustingExternalPending(startQuartz: CGPoint, rawAccumulator: CGVector)
        case ignoringLeftUntilRelease
    }

    private let mode: AreaCaptureMode
    private let allowWindowSwitch: Bool
    private let enableSmartElementDetection: Bool
    private let colorFormat: ColorCopyFormat
    let primaryDisplayHeight: CGFloat
    private let confirmBeforeFinish: Bool
    let showQuickActionBar: Bool
    private let onQuickAction: (@MainActor (CGRect, AreaQuickAction) -> Void)?
    private let availableWindows: [WindowInfo]
    private let windowZOrderIndex: [CGWindowID: Int]
    private var layers: [DisplayLayer] = []

    // Unified gesture state machine
    private var interactionState: InteractionState = .idleHovering

    // Interactive state (all in Quartz global coordinates, top-left origin)
    private(set) var cursorQuartz: CGPoint
    private var lastRawMouseQuartz: CGPoint
    private var deferredMoveStartQuartz: CGPoint?
    private var deferredMoveInitialRect: CGRect?
    private var selectionDragAction: SelectionDragAction = .none
    private(set) var hoveredAdjustHandle: SelectionAdjustHandle?
    private(set) var hoveredQuickAction: AreaQuickAction?
    private(set) var isSpacePanning: Bool = false
    private var lastSpacePanCursorQuartz: CGPoint?
    private(set) var isLoupeEnabled: Bool = false
    private(set) var isZoom10xEnabled: Bool = false
    private var zoomKeyDownTimestamp: TimeInterval?
    private var zoomWasEnabledBeforeKeyDown: Bool = false
    private(set) var isSlowCursorActive: Bool = false
    /// When Area Capture is launched via a global shortcut containing `⌘` (such as `⌃⌘A`),
    /// `Command` is already physically held down as the overlay appears. Suppress `⌘` slow-cursor
    /// precision mode (and `⌘` multi-select arming) until the initial `Command` key is fully
    /// released once so releasing the launch hotkey never causes a stall or accidental multi-select.
    private(set) var requiresCommandReleaseBeforeSlowMode: Bool
    /// Analogous launch-hotkey latch for `Control` (e.g. `⌃⌘A`) so releasing the launch hotkey
    /// does not falsely arm multi-window selection before the user intentionally presses `Control`.
    private(set) var requiresControlReleaseBeforeMultiSelect: Bool
    private(set) var isShiftPressed: Bool = false
    private(set) var isOptionPressed: Bool = false
    private(set) var isWindowHighlightEnabled: Bool
    private(set) var isElementDetectionMode: Bool = false
    private(set) var pendingConfirmedRect: CGRect?
    var selectionShape: AreaSelectionShape = .rectangle
    var activeMarkupTool: AreaQuickAnnotationTool?
    var overlayStrokes: [AreaOverlayAnnotationStroke] = []
    var lassoQuartzPoints: [CGPoint] = []
    private var markupDraftStartQuartz: CGPoint?
    private var markupDraftEndQuartz: CGPoint?
    private var markupText: String = ""
    private var markupTextOriginQuartz: CGPoint?
    private(set) var hoveredWindow: WindowInfo?
    private var windowOverlapCycleIndex: Int = 0
    private var lastWindowStackSignature: [CGWindowID] = []

    // Multi-window stacking state (`Control + Click` / `Command + Click` without dragging)
    private(set) var isMultiSelectMode: Bool = false
    private(set) var isMultiSelectModifierHeld: Bool = false
    private(set) var selectedWindows: [WindowInfo] = []
    private var selectedWindowIDSet: Set<CGWindowID> = []
    private var hudConfirmRectsByDisplay: [CGDirectDisplayID: CGRect] = [:]
    private var hudCancelRectsByDisplay: [CGDirectDisplayID: CGRect] = [:]

    // Derived state properties
    var isDragging: Bool {
        if case .draggingArea = interactionState { return true }
        return false
    }

    var isMouseDownPending: Bool {
        if case .mouseDownPending = interactionState { return true }
        return false
    }

    var isAdjustingSelection: Bool {
        if case .adjustingSelection = interactionState { return true }
        return false
    }

    var dragStartQuartz: CGPoint? {
        if case .draggingArea(let start) = interactionState { return start }
        return nil
    }

    var isWindowSwitchAllowed: Bool { allowWindowSwitch }

    var shouldAllowWindowClick: Bool {
        allowWindowSwitch && isWindowHighlightEnabled && !isLoupeEnabled && !isZoom10xEnabled
    }

    var shouldShowInlineWindowHighlight: Bool {
        guard shouldAllowWindowClick else { return false }
        switch interactionState {
        case .idleHovering, .mouseDownPending:
            return isMultiSelectMode || hoveredUIElement != nil || hoveredWindow != nil
        case .draggingArea, .adjustingSelection, .adjustingExternalPending, .ignoringLeftUntilRelease:
            return false
        }
    }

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

    var currentWindowOverlapCount: Int {
        lastWindowStackSignature.count
    }

    var currentWindowOverlapDisplayIndex: Int {
        guard !lastWindowStackSignature.isEmpty else { return 0 }
        return (windowOverlapCycleIndex % lastWindowStackSignature.count) + 1
    }

    private let elementDetector = AccessibilityElementDetector()
    private var detectedElementChain: [DetectedUIElement] = []
    private var selectedElementIndex: Int = 0
    var hoveredUIElement: DetectedUIElement? {
        guard isElementDetectionMode,
              !detectedElementChain.isEmpty,
              selectedElementIndex < detectedElementChain.count else {
            return nil
        }
        return detectedElementChain[selectedElementIndex]
    }
    var isAccessibilityTrusted: Bool {
        AccessibilityElementDetector.isAccessibilityTrusted
    }
    private(set) var unit: MeasurementUnit

    let escapeKeyMonitor: EscapeKeyMonitor
    private var localMonitor: Any?
    private var globalMouseAndFlagsMonitor: Any?
    private var lastProcessedMouseEventSignature: (eventNumber: Int, type: NSEvent.EventType)?
    private var focusReassertTask: Task<Void, Never>?
    private var previousFrontmostApp: NSRunningApplication?
    private var didPushCursor: Bool = false
    private var continuation: CheckedContinuation<AreaOverlaySelectionOutcome, Never>?
    private(set) var isFinished: Bool = false

    var overlayWindows: [CaptureOverlayWindow] {
        layers.map(\.window)
    }

    var allDisplays: [DisplayInfo] {
        layers.map(\.display)
    }

    init(
        mode: AreaCaptureMode,
        displays: [DisplayInfo],
        frozenSnapshots: [(display: DisplayInfo, image: CGImage)],
        availableWindows: [WindowInfo],
        primaryDisplayHeight: CGFloat,
        initialMouseQuartz: CGPoint,
        unit: MeasurementUnit,
        colorFormat: ColorCopyFormat,
        allowWindowSwitch: Bool = true,
        confirmBeforeFinish: Bool = false,
        enableSmartElementDetection: Bool = false,
        initialModifierFlags: NSEvent.ModifierFlags = CaptureRuntimeEnvironment.isUnitTestHost ? [] : NSEvent.modifierFlags,
        escapeCarbonBackend: (any EscapeCarbonHotKeyBackend)? = nil,
        showQuickActionBar: Bool = true,
        onQuickAction: (@MainActor (CGRect, AreaQuickAction) -> Void)? = nil
    ) {
        self.escapeKeyMonitor = EscapeKeyMonitor(carbonBackend: escapeCarbonBackend)
        self.mode = mode
        self.confirmBeforeFinish = confirmBeforeFinish
        self.enableSmartElementDetection = enableSmartElementDetection
        self.showQuickActionBar = showQuickActionBar
        self.onQuickAction = onQuickAction
        let filteredWindows = WindowCandidateFilter.filter(
            availableWindows,
            displays: displays,
            excludingSelf: true,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )
        self.availableWindows = filteredWindows
        var zOrderMap: [CGWindowID: Int] = [:]
        zOrderMap.reserveCapacity(filteredWindows.count)
        for (index, window) in filteredWindows.enumerated() where zOrderMap[window.windowID] == nil {
            zOrderMap[window.windowID] = index
        }
        self.windowZOrderIndex = zOrderMap
        self.primaryDisplayHeight = primaryDisplayHeight
        self.cursorQuartz = initialMouseQuartz
        self.lastRawMouseQuartz = initialMouseQuartz
        self.requiresCommandReleaseBeforeSlowMode = initialModifierFlags.contains(.command)
        self.requiresControlReleaseBeforeMultiSelect = initialModifierFlags.contains(.control)
        self.unit = unit
        self.colorFormat = colorFormat
        self.allowWindowSwitch = allowWindowSwitch
        self.isWindowHighlightEnabled = allowWindowSwitch

        let snapshotByID = Dictionary(uniqueKeysWithValues: frozenSnapshots.map { ($0.display.displayID, $0.image) })

        for display in displays {
            let appKitFrame = CaptureCoordinateConverter.quartzToAppKit(
                rect: display.frame,
                primaryDisplayHeight: primaryDisplayHeight
            )
            let localBounds = CGRect(origin: .zero, size: appKitFrame.size)
            let frozenImg = (mode == .advanced) ? snapshotByID[display.displayID] : nil

            let overlayWindow = CaptureOverlayWindow(
                displayInfo: display,
                appKitFrame: appKitFrame,
                isOpaque: (mode == .advanced && frozenImg != nil)
            )
            let overlayView = AreaCaptureOverlayView(
                frame: localBounds,
                display: display,
                frozenImage: frozenImg
            )
            overlayView.autoresizingMask = [.width, .height]
            overlayView.coordinator = self

            let bgView: AreaFrozenBackgroundView?
            if let frozenImg {
                // Host the static frozen display snapshot on a dedicated GPU CALayer so 60/120Hz mouse
                // movement only redraws the lightweight HUD crosshair layer rather than CPU-blitting
                // full 4K/5K display bitmaps on every frame.
                let containerView = NSView(frame: localBounds)
                containerView.wantsLayer = true
                let frozenBG = AreaFrozenBackgroundView(
                    frame: localBounds,
                    frozenImage: frozenImg,
                    backingScaleFactor: display.backingScaleFactor
                )
                frozenBG.autoresizingMask = [.width, .height]
                containerView.addSubview(frozenBG)
                containerView.addSubview(overlayView)
                overlayWindow.contentView = containerView
                bgView = frozenBG
            } else {
                overlayWindow.contentView = overlayView
                bgView = nil
            }

            overlayWindow.onCancel = { [weak self] in
                self?.complete(with: .cancelled)
            }
            overlayWindow.onKeyDown = { [weak self] event in
                self?.processOverlayKeyDown(event) ?? false
            }

            layers.append(
                DisplayLayer(
                    display: display,
                    frozenImage: frozenImg,
                    backgroundView: bgView,
                    window: overlayWindow,
                    view: overlayView
                )
            )
        }

        if allowWindowSwitch {
            updateHoveredWindow(at: initialMouseQuartz)
        }

        elementDetector.onChainUpdated = { [weak self] chain in
            guard let self,
                  !self.isFinished,
                  self.isElementDetectionMode,
                  self.shouldAllowWindowClick,
                  case .idleHovering = self.interactionState else {
                return
            }
            if chain.first?.screenFrame != self.detectedElementChain.first?.screenFrame {
                self.detectedElementChain = chain
                self.selectedElementIndex = 0
                self.refreshAllViews()
            }
        }
    }

    /// Presents all overlay windows and suspends until the user selects a rect, selects a window, or cancels.
    func run() async -> AreaOverlaySelectionOutcome {
        guard !layers.isEmpty else { return .cancelled }

        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.present()
        }
    }

    /// Programmatically cancels an active overlay (used for re-entrant safety when a new capture starts).
    func cancel() {
        complete(with: .cancelled)
    }

    /// Active selection rectangle in Quartz global coordinates (applying `Shift` 1:1 square lock if held).
    var activeSelectionQuartzRect: CGRect? {
        if case .adjustingSelection = interactionState, let pendingConfirmedRect {
            return pendingConfirmedRect
        }
        guard case .draggingArea(let start) = interactionState else { return nil }
        var end = cursorQuartz
        if isShiftPressed {
            let dx = end.x - start.x
            let dy = end.y - start.y
            let side = max(abs(dx), abs(dy))
            end = CGPoint(
                x: start.x + (dx >= 0 ? side : -side),
                y: start.y + (dy >= 0 ? side : -side)
            )
        }
        if isOptionPressed {
            let halfW = abs(end.x - start.x)
            let halfH = abs(end.y - start.y)
            return CGRect(
                x: start.x - halfW,
                y: start.y - halfH,
                width: halfW * 2,
                height: halfH * 2
            )
        }
        return CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }

    /// Backing scale factor of the display currently under `cursorQuartz`.
    var activeScaleFactor: CGFloat {
        if let layer = layers.first(where: { $0.display.frame.contains(cursorQuartz) }) {
            return max(1.0, layer.display.backingScaleFactor)
        }
        return max(1.0, layers.first?.display.backingScaleFactor ?? 2.0)
    }

    var activeColorFormat: ColorCopyFormat { colorFormat }
    var activeMode: AreaCaptureMode { mode }

    // MARK: - Presentation & Lifecycle

    private func present() {
        previousFrontmostApp = CaptureRuntimeEnvironment.capturePreviousFrontmostApp()

        if !CaptureRuntimeEnvironment.isUnitTestHost {
            let liveFlags = resolvedModifierFlags(for: NSEvent.modifierFlags)
            if liveFlags.contains(.command) {
                requiresCommandReleaseBeforeSlowMode = true
            } else if requiresCommandReleaseBeforeSlowMode {
                requiresCommandReleaseBeforeSlowMode = false
            }
            if liveFlags.contains(.control) {
                requiresControlReleaseBeforeMultiSelect = true
            } else if requiresControlReleaseBeforeMultiSelect {
                requiresControlReleaseBeforeMultiSelect = false
            }
            let liveMouseQuartz = currentHardwareMouseQuartz()
            cursorQuartz = liveMouseQuartz
            lastRawMouseQuartz = liveMouseQuartz
        }

        if allowWindowSwitch && isWindowHighlightEnabled {
            updateHoveredWindow(at: cursorQuartz)
        }

        escapeKeyMonitor.start { [weak self] in
            self?.complete(with: .cancelled)
        }
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return }
        installEventMonitors()

        CaptureRuntimeEnvironment.activateAppForInteractiveOverlay()
        focusOverlayWindows()

        NSCursor.crosshair.push()
        didPushCursor = true
        refreshAllViews()

        // Re-assert overlay key focus if an LSUIElement background activation or menu close
        // handshake was still completing on the WindowServer side.
        focusReassertTask = Task { @MainActor [weak self] in
            for delayMs in [35, 95] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self, !self.isFinished, !Task.isCancelled else { return }
                guard !self.isDragging,
                      !self.isMouseDownPending,
                      NSEvent.pressedMouseButtons == 0 else {
                    continue
                }
                if !NSApp.isActive || !self.layers.contains(where: { $0.window.isKeyWindow }) {
                    CaptureRuntimeEnvironment.activateAppForInteractiveOverlay()
                    self.focusFocusLayerOnly()
                }
            }
        }
    }

    private func focusOverlayWindows() {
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
    }

    private func focusFocusLayerOnly() {
        let focusLayer = layers.first(where: { $0.display.frame.contains(cursorQuartz) }) ?? layers.first
        if let focusLayer {
            focusLayer.window.makeKeyAndOrderFront(nil)
            focusLayer.window.makeFirstResponder(focusLayer.view)
        }
    }

    private func installEventMonitors() {
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved,
            .leftMouseDown,
            .leftMouseDragged,
            .leftMouseUp,
            .rightMouseDown,
            .keyDown,
            .keyUp,
            .flagsChanged
        ]

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, !self.isFinished else { return event }
            return self.handleEvent(event, mouseLocationOverrideQuartz: nil) ? nil : event
        }

        // Bridge the brief LSUIElement background-to-active WindowServer focus transition when
        // triggered via global hotkeys (e.g. `Control + Command + A`) so clicks, drags, mouse
        // movement, and modifier releases are captured seamlessly from millisecond 0.
        if !CaptureRuntimeEnvironment.isUnitTestHost {
            globalMouseAndFlagsMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .flagsChanged]
            ) { [weak self] event in
                let type = event.type
                let flags = event.modifierFlags
                let eventNumber = event.eventNumber
                let clickCount = event.clickCount
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleGlobalPassiveEvent(
                            type: type,
                            modifierFlags: flags,
                            eventNumber: eventNumber,
                            clickCount: clickCount
                        )
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleGlobalPassiveEvent(
                            type: type,
                            modifierFlags: flags,
                            eventNumber: eventNumber,
                            clickCount: clickCount
                        )
                    }
                }
            }
        }
    }

    private func tearDown() {
        focusReassertTask?.cancel()
        focusReassertTask = nil
        escapeKeyMonitor.stop()

        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMouseAndFlagsMonitor {
            NSEvent.removeMonitor(globalMouseAndFlagsMonitor)
            self.globalMouseAndFlagsMonitor = nil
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
            layer.window.onKeyDown = nil
            layer.window.orderOut(nil)
            layer.window.close()
        }
        layers.removeAll()
    }

    private func complete(with outcome: AreaOverlaySelectionOutcome) {
        guard !isFinished else { return }
        isFinished = true
        let prevApp = previousFrontmostApp
        previousFrontmostApp = nil
        tearDown()
        if case .cancelled = outcome {
            CaptureRuntimeEnvironment.restorePreviousAppIfAppropriate(prevApp)
        }
        let cont = continuation
        continuation = nil
        cont?.resume(returning: outcome)
    }

    private func refreshAllViews() {
        for layer in layers {
            layer.view.needsDisplay = true
        }
    }

    // MARK: - Event Handling

    /// Processes an `NSEvent` directly (exposed internally for deterministic unit testing).
    @discardableResult
    func processOverlayEvent(
        _ event: NSEvent,
        mouseLocationOverrideQuartz: CGPoint? = nil
    ) -> Bool {
        guard !isFinished else { return false }
        return handleEvent(event, mouseLocationOverrideQuartz: mouseLocationOverrideQuartz)
    }

    private func shouldDeduplicateMouseEvent(eventNumber: Int, type: NSEvent.EventType) -> Bool {
        guard eventNumber != 0 else { return false }
        if let last = lastProcessedMouseEventSignature,
           last.eventNumber == eventNumber && last.type == type {
            return true
        }
        lastProcessedMouseEventSignature = (eventNumber, type)
        return false
    }

    private func handleGlobalPassiveEvent(
        type: NSEvent.EventType,
        modifierFlags: NSEvent.ModifierFlags,
        eventNumber: Int,
        clickCount: Int
    ) {
        guard !isFinished else { return }
        switch type {
        case .flagsChanged:
            let changed = syncModifierFlags(modifierFlags, rawMouseOverrideQuartz: nil, useExactFlags: true)
            if changed {
                refreshAllViews()
            }
        case .mouseMoved, .leftMouseDragged:
            let rawQuartz = currentHardwareMouseQuartz()
            applyMouseMovement(rawQuartz: rawQuartz, modifierFlags: modifierFlags, isLeftDragged: type == .leftMouseDragged)
        case .leftMouseDown:
            guard !shouldDeduplicateMouseEvent(eventNumber: eventNumber, type: .leftMouseDown) else { return }
            let rawQuartz = currentHardwareMouseQuartz()
            handleLeftMouseDown(rawQuartz: rawQuartz, modifierFlags: modifierFlags, clickCount: clickCount)
        case .leftMouseUp:
            guard !shouldDeduplicateMouseEvent(eventNumber: eventNumber, type: .leftMouseUp) else { return }
            let rawQuartz = currentHardwareMouseQuartz()
            handleLeftMouseUp(rawQuartz: rawQuartz, modifierFlags: modifierFlags)
        case .rightMouseDown:
            guard !shouldDeduplicateMouseEvent(eventNumber: eventNumber, type: .rightMouseDown) else { return }
            let rawQuartz = currentHardwareMouseQuartz()
            handleRightMouseDown(rawQuartz: rawQuartz, modifierFlags: modifierFlags)
        default:
            break
        }
    }

    private func handleEvent(
        _ event: NSEvent,
        mouseLocationOverrideQuartz: CGPoint?
    ) -> Bool {
        switch event.type {
        case .mouseMoved, .leftMouseDragged:
            let rawQuartz = mouseLocationOverrideQuartz ?? currentHardwareMouseQuartz()
            applyMouseMovement(
                rawQuartz: rawQuartz,
                modifierFlags: event.modifierFlags,
                isLeftDragged: event.type == .leftMouseDragged
            )
            return true

        case .leftMouseDown:
            if mouseLocationOverrideQuartz == nil,
               shouldDeduplicateMouseEvent(eventNumber: event.eventNumber, type: .leftMouseDown) {
                return true
            }
            let rawQuartz = mouseLocationOverrideQuartz ?? currentHardwareMouseQuartz()
            handleLeftMouseDown(
                rawQuartz: rawQuartz,
                modifierFlags: event.modifierFlags,
                clickCount: event.clickCount
            )
            return true

        case .leftMouseUp:
            if mouseLocationOverrideQuartz == nil,
               shouldDeduplicateMouseEvent(eventNumber: event.eventNumber, type: .leftMouseUp) {
                return true
            }
            let rawQuartz = mouseLocationOverrideQuartz ?? currentHardwareMouseQuartz()
            handleLeftMouseUp(rawQuartz: rawQuartz, modifierFlags: event.modifierFlags)
            return true

        case .rightMouseDown:
            if mouseLocationOverrideQuartz == nil,
               shouldDeduplicateMouseEvent(eventNumber: event.eventNumber, type: .rightMouseDown) {
                return true
            }
            let rawQuartz = mouseLocationOverrideQuartz ?? currentHardwareMouseQuartz()
            handleRightMouseDown(rawQuartz: rawQuartz, modifierFlags: event.modifierFlags)
            return true

        case .flagsChanged:
            _ = syncModifierFlags(event.modifierFlags, rawMouseOverrideQuartz: mouseLocationOverrideQuartz, useExactFlags: true)
            if isAdjustingSelection && selectionDragAction != .none {
                applySelectionDragAction()
            }
            refreshAllViews()
            return true

        case .keyDown:
            return handleKeyDown(event)

        case .keyUp:
            if Int(event.keyCode) == kVK_Space {
                if isSpacePanning {
                    isSpacePanning = false
                    lastSpacePanCursorQuartz = nil
                    return true
                }
            }
            if Int(event.keyCode) == kVK_ANSI_Z && mode == .advanced {
                let heldDuration = zoomKeyDownTimestamp.map { event.timestamp - $0 } ?? 0
                zoomKeyDownTimestamp = nil
                if zoomWasEnabledBeforeKeyDown {
                    // Key press toggled zoom OFF.
                    isZoom10xEnabled = false
                } else if heldDuration >= 0.25 {
                    // User held Z momentarily for precision zoom -> release exits zoom.
                    isZoom10xEnabled = false
                }
                // Otherwise (quick tap < 250ms), keep zoom toggled ON until next tap of Z.
                if !isZoom10xEnabled, case .idleHovering = interactionState, shouldAllowWindowClick {
                    updateHoveredWindow(at: cursorQuartz)
                }
                refreshAllViews()
                return true
            }
            return false

        default:
            return false
        }
    }

    private func handleLeftMouseDown(
        rawQuartz: CGPoint,
        modifierFlags: NSEvent.ModifierFlags,
        clickCount: Int
    ) {
        let resolvedFlags = resolvedModifierFlags(for: modifierFlags)
        _ = syncModifierFlags(resolvedFlags, rawMouseOverrideQuartz: rawQuartz)
        updateCursorPosition(fromRawQuartz: rawQuartz)

        if isMultiSelectMode {
            if isPointInHUDConfirmButton(cursorQuartz) {
                confirmMultiSelection()
                return
            }
            if isPointInHUDCancelButton(cursorQuartz) {
                cancel()
                return
            }
            updateHoveredWindow(at: cursorQuartz)
            interactionState = .mouseDownPending(
                startQuartz: cursorQuartz,
                rawAccumulator: .zero,
                pendingWindow: hoveredWindow,
                pendingElement: nil,
                hadMultiSelectModifier: true
            )
            refreshAllViews()
            return
        }

        if case .adjustingSelection = interactionState, let confirmed = pendingConfirmedRect {
            if showQuickActionBar, let action = hitTestQuickAction(at: cursorQuartz, for: confirmed) {
                triggerQuickAction(action, for: confirmed)
                return
            }
            if showQuickActionBar, let markup = hitTestMarkupTool(at: cursorQuartz, for: confirmed) {
                activeMarkupTool = markup
                refreshAllViews()
                return
            }
            if showQuickActionBar, hitTestMarkupUndo(at: cursorQuartz, for: confirmed) {
                if !overlayStrokes.isEmpty { overlayStrokes.removeLast() }
                refreshAllViews()
                return
            }
            if let tool = activeMarkupTool, confirmed.insetBy(dx: -2, dy: -2).contains(cursorQuartz) {
                if tool == .text {
                    markupTextOriginQuartz = cursorQuartz
                    markupText = ""
                    refreshAllViews()
                    return
                }
                markupDraftStartQuartz = cursorQuartz
                markupDraftEndQuartz = cursorQuartz
                refreshAllViews()
                return
            }
            if let handle = hitTestAdjustHandle(at: cursorQuartz, rect: confirmed) {
                deferredMoveStartQuartz = nil
                deferredMoveInitialRect = nil
                selectionDragAction = .resize(handle: handle, initialRect: confirmed)
                hoveredAdjustHandle = handle
                refreshAllViews()
                return
            }
            if confirmed.contains(cursorQuartz) {
                if clickCount >= 2 {
                    deferredMoveStartQuartz = nil
                    deferredMoveInitialRect = nil
                    selectionDragAction = .none
                    complete(with: .rect(confirmed))
                    return
                }
                // Preserve pendingConfirmedRect on clickCount == 1 so double-click confirms,
                // while dragging >= 2pt translates the existing selection.
                deferredMoveStartQuartz = cursorQuartz
                deferredMoveInitialRect = confirmed
                return
            }

            // Clicking outside confirmed selection in `confirmBeforeFinish` mode:
            // releasing without dragging exits adjustingSelection back to idleHovering
            // (without firing window capture); dragging >= 4pt starts a new area drag.
            deferredMoveStartQuartz = nil
            deferredMoveInitialRect = nil
            selectionDragAction = .none
            hoveredAdjustHandle = nil
            hoveredQuickAction = nil
            interactionState = .adjustingExternalPending(
                startQuartz: cursorQuartz,
                rawAccumulator: .zero
            )
            refreshAllViews()
            return
        }

        deferredMoveStartQuartz = nil
        deferredMoveInitialRect = nil
        selectionDragAction = .none
        isSpacePanning = false
        lastSpacePanCursorQuartz = nil

        let pendingWindow: WindowInfo?
        let pendingElement: DetectedUIElement?
        if shouldAllowWindowClick {
            updateHoveredWindow(at: cursorQuartz)
            pendingWindow = hoveredWindow
            pendingElement = isElementDetectionMode ? hoveredUIElement : nil
        } else {
            pendingWindow = nil
            pendingElement = nil
        }

        let hadMultiSelectMod = shouldAllowWindowClick && hasDirectMultiSelectModifier(in: resolvedFlags)
        interactionState = .mouseDownPending(
            startQuartz: cursorQuartz,
            rawAccumulator: .zero,
            pendingWindow: pendingWindow,
            pendingElement: pendingElement,
            hadMultiSelectModifier: hadMultiSelectMod
        )
        refreshAllViews()
    }

    private func handleLeftMouseUp(
        rawQuartz: CGPoint,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        deferredMoveStartQuartz = nil
        deferredMoveInitialRect = nil
        isSpacePanning = false
        lastSpacePanCursorQuartz = nil

        let resolvedFlags = resolvedModifierFlags(for: modifierFlags)
        _ = syncModifierFlags(resolvedFlags, rawMouseOverrideQuartz: rawQuartz)
        updateCursorPosition(fromRawQuartz: rawQuartz)

        switch interactionState {
        case .ignoringLeftUntilRelease:
            interactionState = .idleHovering
            if shouldAllowWindowClick {
                updateHoveredWindow(at: cursorQuartz)
            }
            refreshAllViews()

        case .adjustingExternalPending:
            // Released without dragging outside the confirmed selection -> exit adjusting mode cleanly.
            pendingConfirmedRect = nil
            hoveredAdjustHandle = nil
            hoveredQuickAction = nil
            activeMarkupTool = nil
            markupDraftStartQuartz = nil
            markupDraftEndQuartz = nil
            markupTextOriginQuartz = nil
            markupText = ""
            overlayStrokes.removeAll()
            lassoQuartzPoints.removeAll()
            interactionState = .idleHovering
            if shouldAllowWindowClick {
                updateHoveredWindow(at: cursorQuartz)
            }
            refreshAllViews()

        case .mouseDownPending(_, _, let pendingWindow, let pendingElement, let hadMultiSelectModifier):
            if isMultiSelectMode {
                if isPointInHUDConfirmButton(cursorQuartz) {
                    confirmMultiSelection()
                    return
                }
                if isPointInHUDCancelButton(cursorQuartz) {
                    cancel()
                    return
                }
                if let win = pendingWindow {
                    toggleSelection(for: win)
                }
                interactionState = .idleHovering
                refreshAllViews()
                return
            }

            // Released without reaching the drag threshold -> Selected Window Capture or Multi-Window Stacking.
            if shouldAllowWindowClick {
                let wantsMultiSelect = hadMultiSelectModifier || hasDirectMultiSelectModifier(in: resolvedFlags)
                if wantsMultiSelect, let win = pendingWindow {
                    enterMultiSelectMode(with: win, rawQuartz: rawQuartz)
                    refreshAllViews()
                    return
                }
                if let element = pendingElement {
                    let quartzFrame = CaptureCoordinateConverter.appKitToQuartz(
                        rect: element.screenFrame,
                        primaryDisplayHeight: primaryDisplayHeight
                    )
                    if quartzFrame.width >= 4 && quartzFrame.height >= 4 {
                        complete(with: .rect(quartzFrame))
                        return
                    }
                }
                if let win = pendingWindow {
                    complete(with: .window(win))
                    return
                }
            }
            // Clicked empty desktop (or window highlight disabled) -> reset cleanly to idle.
            interactionState = .idleHovering
            refreshAllViews()

        case .draggingArea:
            // Monotonically latched Area Capture flow: never falls back to window capture.
            if let rect = activeSelectionQuartzRect, rect.width >= 2 && rect.height >= 2 {
                if confirmBeforeFinish {
                    if selectionShape == .freehandLasso, lassoQuartzPoints.count >= 3 {
                        pendingConfirmedRect = Self.boundingRect(of: lassoQuartzPoints)
                    } else {
                        pendingConfirmedRect = rect
                    }
                    interactionState = .adjustingSelection
                    updateAdjustHoverState()
                    refreshAllViews()
                } else {
                    complete(with: .rect(rect))
                }
            } else {
                // Dragged out and dragged back to origin (< 2x2): reset to idle without firing window capture.
                lassoQuartzPoints.removeAll()
                interactionState = .idleHovering
                if shouldAllowWindowClick {
                    updateHoveredWindow(at: cursorQuartz)
                }
                refreshAllViews()
            }

        case .adjustingSelection:
            if let start = markupDraftStartQuartz, let tool = activeMarkupTool, let rect = pendingConfirmedRect {
                let end = markupDraftEndQuartz ?? cursorQuartz
                let localStart = CGPoint(x: start.x - rect.minX, y: start.y - rect.minY)
                let localEnd = CGPoint(x: end.x - rect.minX, y: end.y - rect.minY)
                if hypot(localEnd.x - localStart.x, localEnd.y - localStart.y) >= 3 {
                    overlayStrokes.append(AreaOverlayAnnotationStroke(
                        tool: tool,
                        start: localStart,
                        end: localEnd
                    ))
                }
                markupDraftStartQuartz = nil
                markupDraftEndQuartz = nil
                refreshAllViews()
                return
            }
            if selectionDragAction != .none {
                selectionDragAction = .none
                updateAdjustHoverState()
                refreshAllViews()
            }

        case .idleHovering:
            break
        }
    }

    private func handleRightMouseDown(
        rawQuartz: CGPoint,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        let resolvedFlags = resolvedModifierFlags(for: modifierFlags)
        _ = syncModifierFlags(resolvedFlags, rawMouseOverrideQuartz: rawQuartz)
        updateCursorPosition(fromRawQuartz: rawQuartz)

        // macOS can deliver `Control + Click` as a secondary/right click. Treat `Control`/`Command`
        // + Right-Click while hovering or mouse-down pending as a multi-window stacking click instead of cancelling.
        let canHandleRightClickMultiSelect: Bool
        switch interactionState {
        case .idleHovering, .mouseDownPending:
            canHandleRightClickMultiSelect = true
        default:
            canHandleRightClickMultiSelect = false
        }
        if shouldAllowWindowClick,
           hasDirectMultiSelectModifier(in: resolvedFlags),
           canHandleRightClickMultiSelect {
            if isMultiSelectMode {
                if isPointInHUDConfirmButton(cursorQuartz) {
                    confirmMultiSelection()
                    return
                }
                if isPointInHUDCancelButton(cursorQuartz) {
                    cancel()
                    return
                }
                updateHoveredWindow(at: cursorQuartz)
                if let win = hoveredWindow {
                    toggleSelection(for: win)
                }
                interactionState = .idleHovering
                refreshAllViews()
                return
            }
            updateHoveredWindow(at: cursorQuartz)
            if let win = hoveredWindow {
                enterMultiSelectMode(with: win, rawQuartz: rawQuartz)
                refreshAllViews()
                return
            }
        }

        switch interactionState {
        case .mouseDownPending, .draggingArea, .adjustingExternalPending:
            // Cancel the in-flight gesture and stay in the overlay until left mouse is released.
            isSpacePanning = false
            lastSpacePanCursorQuartz = nil
            lassoQuartzPoints.removeAll()
            interactionState = .ignoringLeftUntilRelease
            refreshAllViews()
        case .idleHovering, .adjustingSelection, .ignoringLeftUntilRelease:
            complete(with: .cancelled)
        }
    }

    /// Combines event modifier flags with AppKit's live flags and Quartz hardware state
    /// (in production runs) so `Control + Click` and `Command + Click` are detected reliably.
    internal func resolvedModifierFlags(for eventFlags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        var combined = eventFlags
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

    /// Direct modifier check for actual mouse clicks: never blocked by launch-hotkey release latches
    /// so users launching via `⌃⌘A` can immediately `Control+Click` or `Command+Click` to stack windows.
    private func hasDirectMultiSelectModifier(in flags: NSEvent.ModifierFlags) -> Bool {
        flags.contains(.control) || flags.contains(.command)
    }

    /// Passive hover preview check: respects launch-hotkey release latches so opening via `⌃⌘A`
    /// does not flash a green multi-select border before the user releases the shortcut.
    private func isMultiSelectModifierActive(in flags: NSEvent.ModifierFlags) -> Bool {
        let controlHeld = flags.contains(.control) && !requiresControlReleaseBeforeMultiSelect
        let commandHeld = flags.contains(.command) && !requiresCommandReleaseBeforeSlowMode
        return controlHeld || commandHeld
    }

    private func enterMultiSelectMode(with window: WindowInfo, rawQuartz: CGPoint) {
        isMultiSelectMode = true
        isSlowCursorActive = false
        cursorQuartz = rawQuartz
        lastRawMouseQuartz = rawQuartz
        isElementDetectionMode = false
        detectedElementChain = []
        selectedElementIndex = 0
        appendSelection(window)
        interactionState = .idleHovering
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

    func confirmMultiSelection() {
        guard !isFinished, !selectedWindows.isEmpty else { return }
        let ordered = selectedWindowsInScreenZOrder
        if ordered.count == 1 {
            complete(with: .window(ordered[0]))
        } else {
            complete(with: .windows(ordered))
        }
    }

    func removeLastSelectedWindow() {
        guard !isFinished, !selectedWindows.isEmpty else { return }
        let removed = selectedWindows.removeLast()
        selectedWindowIDSet.remove(removed.windowID)
        if selectedWindows.isEmpty {
            exitMultiSelectMode()
        }
        refreshAllViews()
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
        if let activeLayer = layers.first(where: { $0.display.frame.contains(cursorQuartz) }),
           let rect = rectsByDisplay[activeLayer.display.displayID] {
            return rect
        }
        return rectsByDisplay.values.first
    }

    @discardableResult
    private func syncModifierFlags(
        _ flags: NSEvent.ModifierFlags,
        rawMouseOverrideQuartz: CGPoint?,
        useExactFlags: Bool = false
    ) -> Bool {
        let resolved = useExactFlags ? flags : resolvedModifierFlags(for: flags)
        let prevShift = isShiftPressed
        let prevOption = isOptionPressed
        let prevSlow = isSlowCursorActive
        let prevMultiSelectHeld = isMultiSelectModifierHeld

        isShiftPressed = resolved.contains(.shift)
        isOptionPressed = resolved.contains(.option)

        if requiresControlReleaseBeforeMultiSelect && !resolved.contains(.control) {
            requiresControlReleaseBeforeMultiSelect = false
        }

        if isMultiSelectMode {
            // Disable 0.25x slow-cursor mode while stacking multiple windows so holding `⌘`
            // across clicks never lags the crosshair behind the hardware pointer.
            isSlowCursorActive = false
            if requiresCommandReleaseBeforeSlowMode && !resolved.contains(.command) {
                requiresCommandReleaseBeforeSlowMode = false
            }
        } else if requiresCommandReleaseBeforeSlowMode {
            if !resolved.contains(.command) {
                requiresCommandReleaseBeforeSlowMode = false
            }
            isSlowCursorActive = false
        } else {
            let newSlow = resolved.contains(.command)
            if newSlow != isSlowCursorActive {
                let wasSlow = isSlowCursorActive
                isSlowCursorActive = newSlow
                if wasSlow && !newSlow {
                    // Re-anchor hardware cursor to the precision-aligned crosshair without
                    // macOS's 250ms warp suppression so releasing `⌘` never snaps/jumps away.
                    Self.warpMouseCursorImmediate(to: cursorQuartz)
                    lastRawMouseQuartz = cursorQuartz
                } else {
                    lastRawMouseQuartz = rawMouseOverrideQuartz ?? currentHardwareMouseQuartz()
                }
            }
        }

        isMultiSelectModifierHeld = shouldAllowWindowClick && isMultiSelectModifierActive(in: resolved)

        return (prevShift != isShiftPressed)
            || (prevOption != isOptionPressed)
            || (prevSlow != isSlowCursorActive)
            || (prevMultiSelectHeld != isMultiSelectModifierHeld)
    }

    @discardableResult
    func processOverlayKeyDown(_ event: NSEvent) -> Bool {
        guard !isFinished else { return false }
        return handleKeyDown(event)
    }

    func lassoPointsLocal(to rect: CGRect) -> [CGPoint] {
        lassoQuartzPoints.map { CGPoint(x: $0.x - rect.minX, y: $0.y - rect.minY) }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        if EscapeKeyMonitor.isEscapeOrCancelEvent(event) {
            if markupTextOriginQuartz != nil || activeMarkupTool != nil {
                markupTextOriginQuartz = nil
                markupText = ""
                activeMarkupTool = nil
                markupDraftStartQuartz = nil
                markupDraftEndQuartz = nil
                refreshAllViews()
                return true
            }
            complete(with: .cancelled)
            return true
        }

        let keyCode = Int(event.keyCode)
        if event.modifierFlags.contains(.command), keyCode == kVK_ANSI_Z, isAdjustingSelection {
            if !overlayStrokes.isEmpty {
                overlayStrokes.removeLast()
                refreshAllViews()
            }
            return true
        }

        if let origin = markupTextOriginQuartz, isAdjustingSelection,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter {
                let content = markupText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !content.isEmpty, let rect = pendingConfirmedRect {
                    overlayStrokes.append(AreaOverlayAnnotationStroke(
                        tool: .text,
                        start: CGPoint(x: origin.x - rect.minX, y: origin.y - rect.minY),
                        end: CGPoint(x: origin.x - rect.minX, y: origin.y - rect.minY),
                        text: content
                    ))
                }
                markupText = ""
                markupTextOriginQuartz = nil
                refreshAllViews()
                return true
            }
            if keyCode == kVK_Delete || keyCode == kVK_ForwardDelete {
                if !markupText.isEmpty { markupText.removeLast() }
                refreshAllViews()
                return true
            }
            if let chars = event.characters, !chars.isEmpty, keyCode != kVK_Escape {
                markupText.append(chars)
                refreshAllViews()
                return true
            }
        }

        // Ignore residual or key-repeated shortcut strokes carrying Command, Control, or Option
        // (e.g. `Control + Command + A` launching Area Capture must never fire `A` 1px nudging).
        // In selection confirmation mode, allow Option for 4-edge fine resizing.
        let disallowedModifiers: NSEvent.ModifierFlags = isAdjustingSelection
            ? [.command, .control]
            : [.command, .control, .option]
        if !event.modifierFlags.intersection(disallowedModifiers).isEmpty {
            return true
        }

        switch keyCode {
        case kVK_Escape:
            complete(with: .cancelled)
            return true

        case kVK_ANSI_F:
            if isAdjustingSelection || isDragging {
                switch selectionShape {
                case .rectangle: selectionShape = .roundedRectangle
                case .roundedRectangle: selectionShape = .freehandLasso
                case .freehandLasso: selectionShape = .rectangle
                }
                refreshAllViews()
                return true
            }
            return true

        case kVK_ANSI_R where isAdjustingSelection,
             kVK_ANSI_A where isAdjustingSelection,
             kVK_ANSI_M where isAdjustingSelection,
             kVK_ANSI_T where isAdjustingSelection:
            switch keyCode {
            case kVK_ANSI_R: activeMarkupTool = .rectangle
            case kVK_ANSI_A: activeMarkupTool = .arrow
            case kVK_ANSI_M: activeMarkupTool = .mosaic
            case kVK_ANSI_T: activeMarkupTool = .text
            default: break
            }
            refreshAllViews()
            return true

        case kVK_Return, kVK_ANSI_KeypadEnter:
            if isMultiSelectMode {
                confirmMultiSelection()
                return true
            }
            if let rect = activeSelectionQuartzRect, rect.width >= 2, rect.height >= 2 {
                complete(with: .rect(rect))
                return true
            }
            if case .idleHovering = interactionState, shouldAllowWindowClick {
                if let element = hoveredUIElement {
                    let quartzFrame = CaptureCoordinateConverter.appKitToQuartz(
                        rect: element.screenFrame,
                        primaryDisplayHeight: primaryDisplayHeight
                    )
                    if quartzFrame.width >= 4 && quartzFrame.height >= 4 {
                        complete(with: .rect(quartzFrame))
                        return true
                    }
                }
                if let hoveredWindow {
                    complete(with: .window(hoveredWindow))
                    return true
                }
            }
            return true

        case kVK_Delete, kVK_ForwardDelete:
            if isMultiSelectMode {
                removeLastSelectedWindow()
                return true
            }
            return false

        case kVK_ANSI_L:
            if !event.isARepeat && mode == .advanced && !isMultiSelectMode {
                isLoupeEnabled.toggle()
                if !isLoupeEnabled, case .idleHovering = interactionState, shouldAllowWindowClick {
                    updateHoveredWindow(at: cursorQuartz)
                }
                refreshAllViews()
            }
            return true

        case kVK_ANSI_Z:
            if mode == .advanced && !event.isARepeat && !isMultiSelectMode {
                zoomWasEnabledBeforeKeyDown = isZoom10xEnabled
                zoomKeyDownTimestamp = event.timestamp
                isZoom10xEnabled = true
                refreshAllViews()
            }
            return true

        case kVK_ANSI_P:
            if !event.isARepeat {
                unit.toggle()
                refreshAllViews()
            }
            return true

        case kVK_ANSI_E:
            if !event.isARepeat,
               !isMultiSelectMode,
               case .idleHovering = interactionState,
               allowWindowSwitch,
               enableSmartElementDetection,
               isWindowHighlightEnabled {
                isElementDetectionMode.toggle()
                if isElementDetectionMode {
                    refreshHoveredUIElement(at: cursorQuartz)
                } else {
                    detectedElementChain = []
                    selectedElementIndex = 0
                }
                refreshAllViews()
                return true
            }
            return false

        case kVK_Tab:
            if case .idleHovering = interactionState, shouldAllowWindowClick {
                if !isMultiSelectMode && isElementDetectionMode && !detectedElementChain.isEmpty {
                    let count = detectedElementChain.count
                    if event.modifierFlags.contains(.shift) {
                        selectedElementIndex = (selectedElementIndex - 1 + count) % count
                    } else {
                        selectedElementIndex = (selectedElementIndex + 1) % count
                    }
                    refreshAllViews()
                    return true
                }
                cycleOverlappingWindows(reverse: event.modifierFlags.contains(.shift))
                return true
            }
            return false

        case kVK_Space:
            if isMultiSelectMode {
                if !event.isARepeat {
                    confirmMultiSelection()
                }
                return true
            }
            if isDragging {
                if !isSpacePanning {
                    isSpacePanning = true
                    lastSpacePanCursorQuartz = cursorQuartz
                }
                return true
            }
            if !event.isARepeat {
                if isAdjustingSelection, let rect = pendingConfirmedRect {
                    complete(with: .rect(rect))
                    return true
                }
                if case .idleHovering = interactionState, allowWindowSwitch {
                    isWindowHighlightEnabled.toggle()
                    if isWindowHighlightEnabled {
                        updateHoveredWindow(at: cursorQuartz)
                        if isElementDetectionMode {
                            refreshHoveredUIElement(at: cursorQuartz)
                        }
                    } else {
                        hoveredWindow = nil
                        lastWindowStackSignature = []
                        windowOverlapCycleIndex = 0
                        detectedElementChain = []
                        selectedElementIndex = 0
                    }
                    refreshAllViews()
                }
            }
            return true

        case kVK_ANSI_W, kVK_UpArrow:
            nudgeOrAdjust(dxPixels: 0, dyPixels: -nudgeStep(event: event), resizeEdges: event.modifierFlags.contains(.option))
            return true

        case kVK_LeftArrow, kVK_ANSI_A:
            nudgeOrAdjust(dxPixels: -nudgeStep(event: event), dyPixels: 0, resizeEdges: event.modifierFlags.contains(.option))
            return true

        case kVK_RightArrow, kVK_ANSI_D:
            nudgeOrAdjust(dxPixels: nudgeStep(event: event), dyPixels: 0, resizeEdges: event.modifierFlags.contains(.option))
            return true

        case kVK_DownArrow, kVK_ANSI_S:
            nudgeOrAdjust(dxPixels: 0, dyPixels: nudgeStep(event: event), resizeEdges: event.modifierFlags.contains(.option))
            return true

        default:
            return false
        }
    }

    private func nudgeStep(event: NSEvent) -> CGFloat {
        event.modifierFlags.contains(.shift) ? 10.0 : 1.0
    }

    private func nudgeOrAdjust(dxPixels: CGFloat, dyPixels: CGFloat, resizeEdges: Bool) {
        if isAdjustingSelection, var rect = pendingConfirmedRect {
            let scale = activeScaleFactor
            let dxPoints = dxPixels / scale
            let dyPoints = dyPixels / scale
            if resizeEdges {
                if dxPoints != 0 {
                    rect.size.width = max(2.0, rect.width + dxPoints)
                }
                if dyPoints != 0 {
                    rect.size.height = max(2.0, rect.height + dyPoints)
                }
            } else {
                rect.origin.x += dxPoints
                rect.origin.y += dyPoints
            }
            pendingConfirmedRect = clampRectToDisplays(rect)
            refreshAllViews()
            return
        }
        nudgeCursor(dxPixels: dxPixels, dyPixels: dyPixels)
    }

    private func nudgeCursor(dxPixels: CGFloat, dyPixels: CGFloat) {
        let scale = activeScaleFactor
        let dxPoints = dxPixels / scale
        let dyPoints = dyPixels / scale
        cursorQuartz = clampToDisplays(
            CGPoint(x: cursorQuartz.x + dxPoints, y: cursorQuartz.y + dyPoints)
        )
        lastRawMouseQuartz = cursorQuartz
        Self.warpMouseCursorImmediate(to: cursorQuartz)
        if case .idleHovering = interactionState, shouldAllowWindowClick {
            updateHoveredWindow(at: cursorQuartz)
        }
        refreshAllViews()
    }

    /// Warps the macOS hardware mouse cursor without triggering Quartz's default 250ms local
    /// hardware mouse movement suppression interval.
    private static func warpMouseCursorImmediate(to quartzPoint: CGPoint) {
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return }
        if let source = CGEventSource(stateID: .combinedSessionState) {
            source.localEventsSuppressionInterval = 0.0
        }
        CGWarpMouseCursorPosition(quartzPoint)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func currentHardwareMouseQuartz() -> CGPoint {
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return lastRawMouseQuartz }
        return CaptureCoordinateConverter.appKitToQuartz(
            point: NSEvent.mouseLocation,
            primaryDisplayHeight: primaryDisplayHeight
        )
    }

    private func applyMouseMovement(
        rawQuartz: CGPoint,
        modifierFlags: NSEvent.ModifierFlags,
        isLeftDragged: Bool = false
    ) {
        let prevCursor = cursorQuartz
        let prevHovered = hoveredWindow?.windowID
        let prevHandle = hoveredAdjustHandle
        let prevQuick = hoveredQuickAction
        let prevState = interactionState

        let rawDelta = CGVector(
            dx: rawQuartz.x - lastRawMouseQuartz.x,
            dy: rawQuartz.y - lastRawMouseQuartz.y
        )

        let flagsChanged = syncModifierFlags(modifierFlags, rawMouseOverrideQuartz: rawQuartz)

        if isLeftDragged,
           case .adjustingSelection = interactionState,
           selectionDragAction == .none,
           let deferredStart = deferredMoveStartQuartz,
           let initialRect = deferredMoveInitialRect {
            let distance = hypot(rawQuartz.x - deferredStart.x, rawQuartz.y - deferredStart.y)
            if distance >= 2 {
                selectionDragAction = .move(anchorQuartz: deferredStart, initialRect: initialRect)
                deferredMoveStartQuartz = nil
                deferredMoveInitialRect = nil
            }
        }

        updateCursorPosition(fromRawQuartz: rawQuartz)

        switch interactionState {
        case .mouseDownPending(let startQuartz, var acc, let pendingWindow, let pendingElement, let hadMultiSelectModifier):
            acc.dx += rawDelta.dx
            acc.dy += rawDelta.dy
            let resolvedFlags = resolvedModifierFlags(for: modifierFlags)
            let isControlOnlyMultiSelectClick = hadMultiSelectModifier
                && resolvedFlags.contains(.control)
                && !resolvedFlags.contains(.command)
            let effectiveDragThreshold: CGFloat = isControlOnlyMultiSelectClick ? 12.0 : Self.dragThresholdPoints
            if !isMultiSelectMode && hypot(acc.dx, acc.dy) >= effectiveDragThreshold {
                interactionState = .draggingArea(startQuartz: startQuartz)
                if selectionShape == .freehandLasso {
                    lassoQuartzPoints = [startQuartz, cursorQuartz]
                }
            } else {
                interactionState = .mouseDownPending(
                    startQuartz: startQuartz,
                    rawAccumulator: acc,
                    pendingWindow: pendingWindow,
                    pendingElement: pendingElement,
                    hadMultiSelectModifier: hadMultiSelectModifier
                )
            }

        case .adjustingExternalPending(let startQuartz, var acc):
            acc.dx += rawDelta.dx
            acc.dy += rawDelta.dy
            if hypot(acc.dx, acc.dy) >= Self.dragThresholdPoints {
                pendingConfirmedRect = nil
                hoveredAdjustHandle = nil
                hoveredQuickAction = nil
                activeMarkupTool = nil
                markupDraftStartQuartz = nil
                markupDraftEndQuartz = nil
                markupTextOriginQuartz = nil
                markupText = ""
                overlayStrokes.removeAll()
                interactionState = .draggingArea(startQuartz: startQuartz)
                if selectionShape == .freehandLasso {
                    lassoQuartzPoints = [startQuartz, cursorQuartz]
                }
            } else {
                interactionState = .adjustingExternalPending(
                    startQuartz: startQuartz,
                    rawAccumulator: acc
                )
            }

        case .draggingArea(let start):
            if selectionShape == .freehandLasso, !isSpacePanning {
                lassoQuartzPoints.append(cursorQuartz)
            }
            if isSpacePanning {
                let anchor = lastSpacePanCursorQuartz ?? prevCursor
                let dx = cursorQuartz.x - anchor.x
                let dy = cursorQuartz.y - anchor.y
                if dx != 0 || dy != 0 {
                    let shifted = clampToDisplays(CGPoint(x: start.x + dx, y: start.y + dy))
                    interactionState = .draggingArea(startQuartz: shifted)
                }
                lastSpacePanCursorQuartz = cursorQuartz
            }

        case .adjustingSelection:
            if markupDraftStartQuartz != nil {
                markupDraftEndQuartz = cursorQuartz
            }
            applySelectionDragAction()
            updateAdjustHoverState()

        case .idleHovering:
            if shouldAllowWindowClick {
                updateHoveredWindow(at: cursorQuartz)
                if isElementDetectionMode {
                    refreshHoveredUIElement(at: cursorQuartz)
                }
            }

        case .ignoringLeftUntilRelease:
            break
        }

        if flagsChanged
            || interactionState != prevState
            || cursorQuartz != prevCursor
            || hoveredWindow?.windowID != prevHovered
            || hoveredAdjustHandle != prevHandle
            || hoveredQuickAction != prevQuick {
            refreshAllViews()
        }
    }

    private func applySelectionDragAction() {
        switch selectionDragAction {
        case .none:
            return
        case .move(let anchorQuartz, let initialRect):
            let dx = cursorQuartz.x - anchorQuartz.x
            let dy = cursorQuartz.y - anchorQuartz.y
            let moved = CGRect(
                x: initialRect.origin.x + dx,
                y: initialRect.origin.y + dy,
                width: initialRect.width,
                height: initialRect.height
            )
            pendingConfirmedRect = clampRectToDisplays(moved)
        case .resize(let handle, let initialRect):
            var minX = initialRect.minX
            var maxX = initialRect.maxX
            var minY = initialRect.minY
            var maxY = initialRect.maxY
            if isOptionPressed {
                let centerX = initialRect.midX
                let centerY = initialRect.midY
                switch handle {
                case .topLeft, .topRight, .bottomRight, .bottomLeft:
                    var halfW = max(1.0, abs(cursorQuartz.x - centerX))
                    var halfH = max(1.0, abs(cursorQuartz.y - centerY))
                    if isShiftPressed {
                        let side = max(halfW, halfH)
                        halfW = side
                        halfH = side
                    }
                    minX = centerX - halfW
                    maxX = centerX + halfW
                    minY = centerY - halfH
                    maxY = centerY + halfH
                case .left, .right:
                    let halfW = max(1.0, abs(cursorQuartz.x - centerX))
                    minX = centerX - halfW
                    maxX = centerX + halfW
                case .top, .bottom:
                    let halfH = max(1.0, abs(cursorQuartz.y - centerY))
                    minY = centerY - halfH
                    maxY = centerY + halfH
                }
            } else {
                switch handle {
                case .topLeft:
                    minX = cursorQuartz.x
                    minY = cursorQuartz.y
                case .top:
                    minY = cursorQuartz.y
                case .topRight:
                    maxX = cursorQuartz.x
                    minY = cursorQuartz.y
                case .right:
                    maxX = cursorQuartz.x
                case .bottomRight:
                    maxX = cursorQuartz.x
                    maxY = cursorQuartz.y
                case .bottom:
                    maxY = cursorQuartz.y
                case .bottomLeft:
                    minX = cursorQuartz.x
                    maxY = cursorQuartz.y
                case .left:
                    minX = cursorQuartz.x
                }
            }
            let normalized = CGRect(
                x: min(minX, maxX),
                y: min(minY, maxY),
                width: max(2.0, abs(maxX - minX)),
                height: max(2.0, abs(maxY - minY))
            )
            pendingConfirmedRect = clampRectToDisplays(normalized)
        }
    }

    private func updateAdjustHoverState() {
        guard isAdjustingSelection, let rect = pendingConfirmedRect else {
            hoveredAdjustHandle = nil
            hoveredQuickAction = nil
            return
        }
        if selectionDragAction != .none {
            hoveredQuickAction = nil
            return
        }
        if showQuickActionBar, let action = hitTestQuickAction(at: cursorQuartz, for: rect) {
            hoveredQuickAction = action
            hoveredAdjustHandle = nil
            return
        }
        hoveredQuickAction = nil
        hoveredAdjustHandle = hitTestAdjustHandle(at: cursorQuartz, rect: rect)
    }

    private func triggerQuickAction(_ action: AreaQuickAction, for rect: CGRect) {
        onQuickAction?(rect, action)
        if action == .cancel {
            complete(with: .cancelled)
        } else {
            complete(with: .quickAction(rect, action))
        }
    }

    func handleCenterQuartz(for handle: SelectionAdjustHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func hitTestAdjustHandle(at point: CGPoint, rect: CGRect) -> SelectionAdjustHandle? {
        let hitRadius: CGFloat = 8.0
        for handle in SelectionAdjustHandle.allCases {
            let center = handleCenterQuartz(for: handle, in: rect)
            if hypot(point.x - center.x, point.y - center.y) <= hitRadius {
                return handle
            }
        }
        let edgeBand: CGFloat = 5.0
        if point.x >= rect.minX + hitRadius && point.x <= rect.maxX - hitRadius {
            if abs(point.y - rect.minY) <= edgeBand { return .top }
            if abs(point.y - rect.maxY) <= edgeBand { return .bottom }
        }
        if point.y >= rect.minY + hitRadius && point.y <= rect.maxY - hitRadius {
            if abs(point.x - rect.minX) <= edgeBand { return .left }
            if abs(point.x - rect.maxX) <= edgeBand { return .right }
        }
        return nil
    }

    struct QuickActionBarLayout {
        let barRectLocal: CGRect
        let items: [(action: AreaQuickAction, rectLocal: CGRect, title: String)]
    }

    func quickActionBarLayout(for rectQuartz: CGRect, on display: DisplayInfo) -> QuickActionBarLayout? {
        let localSel = CGRect(
            x: rectQuartz.minX - display.frame.minX,
            y: rectQuartz.minY - display.frame.minY,
            width: rectQuartz.width,
            height: rectQuartz.height
        )
        let bounds = CGRect(origin: .zero, size: display.frame.size)
        guard !localSel.intersection(bounds).isNull else { return nil }

        let actions = AreaQuickAction.allCases
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let itemHeight: CGFloat = 24
        let itemSpacing: CGFloat = 4
        let barPadX: CGFloat = 6
        let barPadY: CGFloat = 5
        var widths: [CGFloat] = []
        for action in actions {
            let title = action.localizedTitle
            let textW = (title as NSString).size(withAttributes: [.font: font]).width
            widths.append(max(36, ceil(textW) + 14))
        }
        let totalItemsW = widths.reduce(0, +) + itemSpacing * CGFloat(max(0, actions.count - 1))
        let barW = totalItemsW + barPadX * 2
        let barH = itemHeight + barPadY * 2

        var barX = localSel.maxX - barW
        if barX < 10 {
            barX = localSel.minX
        }
        barX = min(max(10, barX), max(10, bounds.width - barW - 10))

        let margin: CGFloat = 10
        let bottomSafeY = bounds.height - 56
        var barY = localSel.maxY + margin
        if barY + barH > bottomSafeY {
            if localSel.minY - margin - barH >= 10 {
                barY = localSel.minY - margin - barH
            } else {
                barY = min(bottomSafeY - barH, max(10, localSel.maxY - barH - 8))
            }
        }

        let barRect = CGRect(x: barX, y: barY, width: barW, height: barH)
        var items: [(action: AreaQuickAction, rectLocal: CGRect, title: String)] = []
        var cursorX = barRect.minX + barPadX
        for (idx, action) in actions.enumerated() {
            let w = widths[idx]
            let itemRect = CGRect(x: cursorX, y: barRect.minY + barPadY, width: w, height: itemHeight)
            items.append((action: action, rectLocal: itemRect, title: action.localizedTitle))
            cursorX += w + itemSpacing
        }
        return QuickActionBarLayout(barRectLocal: barRect, items: items)
    }

    private func hitTestQuickAction(at pointQuartz: CGPoint, for rectQuartz: CGRect) -> AreaQuickAction? {
        guard let layer = layers.first(where: { $0.display.frame.contains(pointQuartz) })
                ?? layers.first(where: { !$0.display.frame.intersection(rectQuartz).isNull }),
              let layout = quickActionBarLayout(for: rectQuartz, on: layer.display) else {
            return nil
        }
        let localPt = CGPoint(
            x: pointQuartz.x - layer.display.frame.minX,
            y: pointQuartz.y - layer.display.frame.minY
        )
        for item in layout.items where item.rectLocal.contains(localPt) {
            return item.action
        }
        return nil
    }

    private func markupBarLayout(for rectQuartz: CGRect, on display: DisplayInfo) -> (bar: CGRect, tools: [(AreaQuickAnnotationTool, CGRect)], undo: CGRect)? {
        guard let actionLayout = quickActionBarLayout(for: rectQuartz, on: display) else { return nil }
        let tools = AreaQuickAnnotationTool.allCases
        let item: CGFloat = 28
        let spacing: CGFloat = 4
        let width = item * CGFloat(tools.count + 1) + spacing * CGFloat(tools.count) + 12
        let height: CGFloat = 36
        var origin = CGPoint(x: actionLayout.barRectLocal.minX, y: actionLayout.barRectLocal.minY - height - 6)
        if origin.y < 8 {
            origin.y = actionLayout.barRectLocal.maxY + 6
        }
        let bar = CGRect(x: origin.x, y: origin.y, width: width, height: height)
        var buttons: [(AreaQuickAnnotationTool, CGRect)] = []
        var x = bar.minX + 6
        for tool in tools {
            buttons.append((tool, CGRect(x: x, y: bar.minY + 4, width: item, height: item)))
            x += item + spacing
        }
        let undo = CGRect(x: x, y: bar.minY + 4, width: item, height: item)
        return (bar, buttons, undo)
    }

    func markupBarLayoutForDrawing(
        for rectQuartz: CGRect,
        on display: DisplayInfo
    ) -> (bar: CGRect, tools: [(AreaQuickAnnotationTool, CGRect)], undo: CGRect)? {
        markupBarLayout(for: rectQuartz, on: display)
    }

    var markupDraftStartForDrawing: CGPoint? { markupDraftStartQuartz }
    var markupDraftEndForDrawing: CGPoint? { markupDraftEndQuartz }
    var markupTextOriginForDrawing: CGPoint? { markupTextOriginQuartz }
    var markupTextForDrawing: String { markupText }

    private func hitTestMarkupTool(at pointQuartz: CGPoint, for rectQuartz: CGRect) -> AreaQuickAnnotationTool? {
        guard let layer = layers.first(where: { $0.display.frame.contains(pointQuartz) }),
              let layout = markupBarLayout(for: rectQuartz, on: layer.display) else { return nil }
        let local = CGPoint(x: pointQuartz.x - layer.display.frame.minX, y: pointQuartz.y - layer.display.frame.minY)
        return layout.tools.first { $0.1.contains(local) }?.0
    }

    private func hitTestMarkupUndo(at pointQuartz: CGPoint, for rectQuartz: CGRect) -> Bool {
        guard let layer = layers.first(where: { $0.display.frame.contains(pointQuartz) }),
              let layout = markupBarLayout(for: rectQuartz, on: layer.display) else { return false }
        let local = CGPoint(x: pointQuartz.x - layer.display.frame.minX, y: pointQuartz.y - layer.display.frame.minY)
        return layout.undo.contains(local)
    }

    private static func boundingRect(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: max(2, maxX - minX), height: max(2, maxY - minY))
    }

    private func clampRectToDisplays(_ rect: CGRect) -> CGRect {
        guard !layers.isEmpty else { return rect }
        var union = layers[0].display.frame
        for layer in layers.dropFirst() {
            union = union.union(layer.display.frame)
        }
        var r = rect.standardized
        r.size.width = min(max(2.0, r.size.width), max(2.0, union.width))
        r.size.height = min(max(2.0, r.size.height), max(2.0, union.height))
        r.origin.x = min(max(union.minX, r.origin.x), union.maxX - r.size.width)
        r.origin.y = min(max(union.minY, r.origin.y), union.maxY - r.size.height)
        return r
    }

    private func refreshHoveredUIElement(at quartzPoint: CGPoint) {
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return }
        let appKitPoint = CaptureCoordinateConverter.quartzToAppKit(
            point: quartzPoint,
            primaryDisplayHeight: primaryDisplayHeight
        )
        let chain = elementDetector.elementChain(atAppKitPoint: appKitPoint)
        if chain.first?.screenFrame != detectedElementChain.first?.screenFrame {
            detectedElementChain = chain
            selectedElementIndex = 0
        }
    }

    private func updateCursorPosition(fromRawQuartz rawQuartz: CGPoint) {
        if isSlowCursorActive || isZoom10xEnabled {
            let factor: CGFloat = isZoom10xEnabled ? 0.12 : 0.25
            let dx = (rawQuartz.x - lastRawMouseQuartz.x) * factor
            let dy = (rawQuartz.y - lastRawMouseQuartz.y) * factor
            cursorQuartz = clampToDisplays(CGPoint(x: cursorQuartz.x + dx, y: cursorQuartz.y + dy))
        } else {
            cursorQuartz = rawQuartz
        }
        lastRawMouseQuartz = rawQuartz
    }

    private func clampToDisplays(_ point: CGPoint) -> CGPoint {
        if layers.contains(where: { $0.display.frame.contains(point) }) {
            return point
        }
        guard let nearest = CaptureCoordinateConverter.displayContaining(
            quartzPoint: point,
            displays: layers.map(\.display)
        ) else {
            return point
        }
        return CGPoint(
            x: min(max(nearest.frame.minX, point.x), nearest.frame.maxX),
            y: min(max(nearest.frame.minY, point.y), nearest.frame.maxY)
        )
    }

    fileprivate func handleTrackingMouseEnter(modifierFlags: NSEvent.ModifierFlags) {
        guard !isFinished else { return }
        let rawQuartz = currentHardwareMouseQuartz()
        _ = syncModifierFlags(modifierFlags, rawMouseOverrideQuartz: rawQuartz)
        if !isSlowCursorActive && !isZoom10xEnabled {
            cursorQuartz = rawQuartz
            lastRawMouseQuartz = rawQuartz
        }
        if !CaptureRuntimeEnvironment.isUnitTestHost,
           let activeLayer = layers.first(where: { $0.display.frame.contains(rawQuartz) }),
           !activeLayer.window.isKeyWindow {
            activeLayer.window.makeKeyAndOrderFront(nil)
            activeLayer.window.makeFirstResponder(activeLayer.view)
        }
        if case .idleHovering = interactionState, shouldAllowWindowClick {
            updateHoveredWindow(at: cursorQuartz)
        }
        refreshAllViews()
    }

    fileprivate func handleTrackingMouseMove(modifierFlags: NSEvent.ModifierFlags) {
        guard !isFinished else { return }
        let rawQuartz = currentHardwareMouseQuartz()
        applyMouseMovement(rawQuartz: rawQuartz, modifierFlags: modifierFlags)
    }

    private func updateHoveredWindow(at quartzPoint: CGPoint) {
        let stack = WindowCandidateFilter.windowsContaining(quartzPoint, in: availableWindows)
        let signature = stack.map(\.windowID)
        if signature != lastWindowStackSignature {
            lastWindowStackSignature = signature
            windowOverlapCycleIndex = 0
        }
        hoveredWindow = stack.isEmpty ? nil : stack[windowOverlapCycleIndex % stack.count]
    }

    /// Cycles selection among overlapping windows under the current cursor (`Tab` / `Shift+Tab`).
    func cycleOverlappingWindows(reverse: Bool = false) {
        let stack = WindowCandidateFilter.windowsContaining(cursorQuartz, in: availableWindows)
        lastWindowStackSignature = stack.map(\.windowID)
        guard stack.count > 1 else {
            windowOverlapCycleIndex = 0
            hoveredWindow = stack.first
            refreshAllViews()
            return
        }
        if reverse {
            windowOverlapCycleIndex = (windowOverlapCycleIndex - 1 + stack.count) % stack.count
        } else {
            windowOverlapCycleIndex = (windowOverlapCycleIndex + 1) % stack.count
        }
        hoveredWindow = stack[windowOverlapCycleIndex]
        refreshAllViews()
    }
}

/// GPU layer-hosted static background view displaying the frozen display snapshot directly via
/// `CALayer.contents` (`isFlipped == false`, so `CGImage` renders upright with zero CPU pixel
/// blitting when the foreground crosshair HUD redraws on mouse movement).
@MainActor
internal final class AreaFrozenBackgroundView: NSView {
    private let frozenImage: CGImage
    private let scaleFactor: CGFloat

    init(frame: CGRect, frozenImage: CGImage, backingScaleFactor: CGFloat) {
        self.frozenImage = frozenImage
        self.scaleFactor = max(1.0, backingScaleFactor)
        super.init(frame: frame)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .never
        configureLayer()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        configureLayer()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    private func configureLayer() {
        guard let layer = self.layer else { return }
        layer.contents = frozenImage
        layer.contentsGravity = .resize
        layer.contentsScale = scaleFactor
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .linear
        layer.isOpaque = true
    }
}

/// Flipped `NSView` rendering the lightweight interactive HUD layer (inline window highlight,
/// crosshair, selection frame, coordinates/dimensions pill, magnifying loupe, or 10× zoomed crop)
/// for a single display.
@MainActor
internal final class AreaCaptureOverlayView: NSView {
    weak var coordinator: AreaCaptureOverlayCoordinator?

    private let display: DisplayInfo
    private let frozenImage: CGImage?
    private var trackingArea: NSTrackingArea?

    init(
        frame: CGRect,
        display: DisplayInfo,
        frozenImage: CGImage?
    ) {
        self.display = display
        self.frozenImage = frozenImage
        super.init(frame: frame)
        self.wantsLayer = true
        self.layer?.isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        if EscapeKeyMonitor.isEscapeOrCancelEvent(event) {
            coordinator?.cancel()
            return
        }
        _ = coordinator?.processOverlayKeyDown(event)
    }

    override func cancelOperation(_ sender: Any?) {
        coordinator?.cancel()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        // Include `.mouseMoved` with `.activeAlways` so cursor movement is delivered immediately
        // even before macOS finishes activating the LSUIElement app after a global hotkey press.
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
        coordinator?.handleTrackingMouseEnter(modifierFlags: event.modifierFlags)
    }

    override func mouseMoved(with event: NSEvent) {
        coordinator?.handleTrackingMouseMove(modifierFlags: event.modifierFlags)
    }

    override func mouseDragged(with event: NSEvent) {
        coordinator?.handleTrackingMouseMove(modifierFlags: event.modifierFlags)
    }

    override func mouseDown(with event: NSEvent) {
        _ = coordinator?.processOverlayEvent(event)
    }

    override func mouseUp(with event: NSEvent) {
        _ = coordinator?.processOverlayEvent(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        _ = coordinator?.processOverlayEvent(event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext,
              let coord = coordinator else {
            return
        }

        let displayFrame = display.frame
        let cursorOnThisDisplay = displayFrame.contains(coord.cursorQuartz)
        let cursorLocal = CGPoint(
            x: coord.cursorQuartz.x - displayFrame.minX,
            y: coord.cursorQuartz.y - displayFrame.minY
        )

        let zoomTransform: Zoom10xTransform?
        if let frozenImage, coord.isZoom10xEnabled && cursorOnThisDisplay {
            zoomTransform = makeZoom10xTransform(image: frozenImage, cursorLocal: cursorLocal)
        } else {
            zoomTransform = nil
        }

        // 1. Base layer:
        //    - Standard Advanced mode: `AreaFrozenBackgroundView` renders `frozenImage` directly on
        //      a static GPU CALayer behind this transparent HUD view (zero CPU full-screen blit).
        //    - 10× Zoom mode (`Z`): draw only the cropped 10× magnified viewport above the base layer.
        //    - Legacy mode: transparent live pass-through with subtle 0.06 tint before selection.
        if let frozenImage, let zt = zoomTransform {
            drawZoomed10xFrozenImage(frozenImage, transform: zt, in: context)
        } else {
            context.clear(bounds)
            if frozenImage == nil && coord.activeSelectionQuartzRect == nil {
                context.setFillColor(NSColor.black.withAlphaComponent(0.06).cgColor)
                context.fill(bounds)
            }
        }

        let projectedCursor = zoomTransform?.project(localPoint: cursorLocal) ?? cursorLocal

        // 2. Inline Window / UI Element Highlight (coexists with crosshair before dragging starts)
        if coord.shouldShowInlineWindowHighlight && zoomTransform == nil {
            drawInlineWindowHighlight(coord: coord, in: context)
        }

        // 3. Selection Dimmed Scrim + Crisp Selection Frame
        if let globalSel = coord.activeSelectionQuartzRect {
            let localSel = CGRect(
                x: globalSel.minX - displayFrame.minX,
                y: globalSel.minY - displayFrame.minY,
                width: globalSel.width,
                height: globalSel.height
            )
            let drawSel = zoomTransform?.project(localRect: localSel) ?? localSel
            let clippedSel = drawSel.intersection(bounds)

            // Dim exterior outside selection rectangle using even-odd fill.
            context.saveGState()
            let scrimPath = CGMutablePath()
            scrimPath.addRect(bounds)
            if !clippedSel.isNull && clippedSel.width > 0 && clippedSel.height > 0 {
                scrimPath.addRect(clippedSel)
            }
            context.setFillColor(NSColor.black.withAlphaComponent(0.32).cgColor)
            context.addPath(scrimPath)
            context.fillPath(using: .evenOdd)

            if !clippedSel.isNull && clippedSel.width > 0 && clippedSel.height > 0 {
                // Crisp dual-contrast border
                context.setStrokeColor(NSColor.black.withAlphaComponent(0.65).cgColor)
                context.setLineWidth(2.0)
                context.stroke(clippedSel)

                context.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
                context.setLineWidth(1.0)
                context.stroke(clippedSel.insetBy(dx: 0.5, dy: 0.5))

                if coord.isAdjustingSelection && zoomTransform == nil {
                    drawAdjustHandles(for: localSel, coord: coord, in: context)
                }
            }
            context.restoreGState()

            if coord.isAdjustingSelection && coord.showQuickActionBar && zoomTransform == nil {
                drawQuickActionBar(for: globalSel, coord: coord, in: context)
                drawMarkupBar(for: globalSel, coord: coord, in: context)
                drawOverlayStrokes(in: globalSel, coord: coord, context: context)
            }
            if coord.selectionShape == .freehandLasso, coord.lassoQuartzPoints.count >= 2, zoomTransform == nil {
                drawLasso(coord.lassoQuartzPoints, in: context)
            }

            // Floating dimension readout badge
            if cursorOnThisDisplay {
                let scale = max(1.0, display.backingScaleFactor)
                let wVal = (coord.unit == .pixels) ? Int((globalSel.width * scale).rounded()) : Int(globalSel.width.rounded())
                let hVal = (coord.unit == .pixels) ? Int((globalSel.height * scale).rounded()) : Int(globalSel.height.rounded())
                let suffix = coord.unit.shortLabel.lowercased()
                let label = "\(wVal) × \(hVal) \(suffix)"
                let badgeOrigin = CGPoint(x: projectedCursor.x + 16, y: projectedCursor.y + 16)
                _ = OverlayDrawingHelpers.drawPillBadge(
                    text: label,
                    at: badgeOrigin,
                    in: context,
                    fontSize: 12,
                    clampBounds: bounds
                )
            }
        }

        // 4. Full-bleed precision crosshair on the active display
        var cursorPillRect: CGRect?
        var hintBarRect: CGRect?
        if cursorOnThisDisplay {
            drawCrosshair(at: projectedCursor, in: context)

            // Coordinates badge before drag starts (when loupe is off)
            if !coord.isDragging && !coord.isAdjustingSelection && !coord.isLoupeEnabled {
                let scale = max(1.0, display.backingScaleFactor)
                let xVal = (coord.unit == .pixels) ? Int((cursorLocal.x * scale).rounded()) : Int(cursorLocal.x.rounded())
                let yVal = (coord.unit == .pixels) ? Int((cursorLocal.y * scale).rounded()) : Int(cursorLocal.y.rounded())
                let zoomTag = coord.isZoom10xEnabled
                    ? "  10×"
                    : (coord.isSlowCursorActive ? "  \(L10n.tr("capture_hud.slow_tag"))" : "")
                let label = "\(xVal), \(yVal) \(coord.unit.shortLabel.lowercased())\(zoomTag)"
                cursorPillRect = OverlayDrawingHelpers.drawPillBadge(
                    text: label,
                    at: CGPoint(x: projectedCursor.x + 16, y: projectedCursor.y + 16),
                    in: context,
                    fontSize: 11.5,
                    clampBounds: bounds
                )
            }

            // 5. Compact bottom shortcut bar (or interactive Multi-Select HUD bar)
            hintBarRect = drawShortcutHintBar(coord: coord, in: context)
        } else {
            coord.updateHUDButtonRects(confirmQuartz: nil, cancelQuartz: nil, forDisplayID: display.displayID)
        }

        // 6. Window / Element Info Pill (drawn on owner display with collision avoidance)
        if coord.shouldShowInlineWindowHighlight && zoomTransform == nil {
            drawInlineWindowInfoPill(
                coord: coord,
                cursorPillRect: cursorPillRect,
                hintBarRect: hintBarRect,
                in: context
            )
        }

        // 7. Magnifying Loupe Lens (`L` toggle in Advanced mode; drawn on top of pills)
        if cursorOnThisDisplay && coord.isLoupeEnabled && !coord.isZoom10xEnabled, let frozenImage {
            OverlayDrawingHelpers.drawMagnifyingLoupe(
                in: context,
                viewBounds: bounds,
                cursorViewPoint: cursorLocal,
                displayImage: frozenImage,
                pixelBuffer: nil,
                displayFrame: displayFrame,
                colorFormat: coord.activeColorFormat
            )
        }
    }

    private func drawInlineWindowHighlight(
        coord: AreaCaptureOverlayCoordinator,
        in context: CGContext
    ) {
        let clampRect = bounds.insetBy(dx: 8, dy: 8)

        // A. Multi-window stacking combined bounding box + already-selected windows
        var selectedBadgeRects: [CGWindowID: CGRect] = [:]
        if coord.isMultiSelectMode {
            if coord.selectedCount >= 2,
               let combinedQuartz = coord.combinedSelectionFrame,
               combinedQuartz.intersects(display.frame) {
                drawCombinedMultiSelectPreview(combinedQuartz: combinedQuartz, in: context, clampRect: clampRect)
            }
            for window in coord.selectedWindows where window.frame.intersects(display.frame) {
                let badgeRect = drawSelectedMultiWindow(
                    window,
                    order: coord.selectionOrderNumber(for: window.windowID) ?? 1,
                    in: context,
                    clampRect: clampRect
                )
                selectedBadgeRects[window.windowID] = badgeRect
            }
        }

        if !coord.isMultiSelectMode, let element = coord.hoveredUIElement {
            let elementQuartz = CaptureCoordinateConverter.appKitToQuartz(
                rect: element.screenFrame,
                primaryDisplayHeight: coord.primaryDisplayHeight
            )
            let localRect = CGRect(
                x: elementQuartz.minX - display.frame.minX,
                y: elementQuartz.minY - display.frame.minY,
                width: elementQuartz.width,
                height: elementQuartz.height
            )
            let clipped = localRect.intersection(bounds)
            guard !clipped.isNull && clipped.width > 1 && clipped.height > 1 else { return }

            context.saveGState()
            context.clip(to: bounds)
            let radius = min(8.0, min(localRect.width, localRect.height) / 2.0)
            let path = CGPath(roundedRect: localRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            context.setFillColor(NSColor.systemPurple.withAlphaComponent(coord.isMouseDownPending ? 0.22 : 0.14).cgColor)
            context.addPath(path)
            context.fillPath()

            context.setStrokeColor(NSColor.black.withAlphaComponent(0.32).cgColor)
            context.setLineWidth(3.0)
            context.addPath(path)
            context.strokePath()

            context.setStrokeColor(NSColor.systemPurple.withAlphaComponent(0.92).cgColor)
            context.setLineWidth(2.0)
            context.addPath(path)
            context.strokePath()
            context.restoreGState()
            return
        }

        guard let hovered = coord.hoveredWindow else { return }
        if coord.isMultiSelectMode && coord.isWindowSelected(hovered.windowID) {
            drawHoveredSelectedMultiWindow(
                hovered,
                existingBadgeRect: selectedBadgeRects[hovered.windowID],
                in: context,
                clampRect: clampRect
            )
            return
        }

        let localRect = CGRect(
            x: hovered.frame.minX - display.frame.minX,
            y: hovered.frame.minY - display.frame.minY,
            width: hovered.frame.width,
            height: hovered.frame.height
        )
        let clipped = localRect.intersection(bounds)
        guard !clipped.isNull && clipped.width > 1 && clipped.height > 1 else { return }

        let isFlushWithScreen = abs(localRect.minX) <= 1.5
            && abs(localRect.minY) <= 1.5
            && abs(localRect.maxX - bounds.width) <= 1.5
            && abs(localRect.maxY - bounds.height) <= 1.5
        let cornerRadius: CGFloat = isFlushWithScreen ? 0.0 : min(10.0, min(localRect.width, localRect.height) / 2.0)

        let multiSelectArmed = coord.isMultiSelectMode || coord.isMultiSelectModifierHeld
        let accentColor: NSColor = multiSelectArmed ? .systemGreen : .systemBlue

        context.saveGState()
        context.clip(to: bounds)
        let path = CGPath(roundedRect: localRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        // Subtle fill so crosshair & screen contents stay sharp and unobstructed.
        let fillAlpha: CGFloat = coord.isMouseDownPending ? 0.16 : 0.10
        context.setFillColor(accentColor.withAlphaComponent(fillAlpha).cgColor)
        context.addPath(path)
        context.fillPath()

        // Dual-contrast border: dark outer halo + vibrant accent inner line.
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.32).cgColor)
        context.setLineWidth(3.0)
        context.addPath(path)
        context.strokePath()

        context.setStrokeColor(accentColor.withAlphaComponent(0.90).cgColor)
        context.setLineWidth(2.0)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    private func drawCombinedMultiSelectPreview(
        combinedQuartz: CGRect,
        in context: CGContext,
        clampRect: CGRect
    ) {
        let localCombined = combinedQuartz.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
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

        let dimText = "\(Int(combinedQuartz.width.rounded())) × \(Int(combinedQuartz.height.rounded()))"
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
            y: preferredY < clampRect.minY ? ((visibleCombined.isNull ? localCombined.minY : localCombined.minY) + 8) : preferredY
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
    private func drawSelectedMultiWindow(
        _ window: WindowInfo,
        order: Int,
        in context: CGContext,
        clampRect: CGRect
    ) -> CGRect {
        let localRect = window.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY).intersection(bounds)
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

        let titlePart = window.title.isEmpty ? window.ownerName : "\(window.ownerName) — \(window.title)"
        let dims = "\(Int(window.frame.width.rounded())) × \(Int(window.frame.height.rounded()))"
        let badgeText = titlePart.isEmpty
            ? "#\(order)  (\(dims))"
            : "#\(order)  \(titlePart)  (\(dims))"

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

    private func drawHoveredSelectedMultiWindow(
        _ window: WindowInfo,
        existingBadgeRect: CGRect?,
        in context: CGContext,
        clampRect: CGRect
    ) {
        let localRect = window.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY).intersection(bounds)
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

    private func drawInlineWindowInfoPill(
        coord: AreaCaptureOverlayCoordinator,
        cursorPillRect: CGRect?,
        hintBarRect: CGRect?,
        in context: CGContext
    ) {
        if !coord.isMultiSelectMode, let element = coord.hoveredUIElement {
            let elementQuartz = CaptureCoordinateConverter.appKitToQuartz(
                rect: element.screenFrame,
                primaryDisplayHeight: coord.primaryDisplayHeight
            )
            let owner = CaptureCoordinateConverter.displayIntersectingMost(
                quartzRect: elementQuartz,
                displays: coord.allDisplays
            )
            guard owner?.displayID == display.displayID else { return }

            let clipped = CGRect(
                x: elementQuartz.minX - display.frame.minX,
                y: elementQuartz.minY - display.frame.minY,
                width: elementQuartz.width,
                height: elementQuartz.height
            ).intersection(bounds)
            guard !clipped.isNull && clipped.width > 1 && clipped.height > 1 else { return }

            let dims = "\(Int(elementQuartz.width.rounded())) × \(Int(elementQuartz.height.rounded()))"
            let label = "\(element.displayBadge)  (\(dims))  ·  \(L10n.tr("capture_hud.element.tab_hint"))"
            drawStatusDotPill(
                text: label,
                dotColor: .systemPurple,
                preferredAnchor: CGPoint(x: clipped.minX + 8, y: max(8, clipped.minY - 28)),
                fallbackAnchors: [
                    CGPoint(x: clipped.minX + 8, y: clipped.minY + 8),
                    CGPoint(x: clipped.minX + 8, y: clipped.maxY + 8)
                ],
                avoidRects: [cursorPillRect, hintBarRect].compactMap { $0 },
                in: context
            )
            return
        }

        guard let hovered = coord.hoveredWindow else { return }
        if coord.isMultiSelectMode && coord.isWindowSelected(hovered.windowID) {
            return
        }
        let owner = CaptureCoordinateConverter.displayIntersectingMost(
            quartzRect: hovered.frame,
            displays: coord.allDisplays
        )
        guard owner?.displayID == display.displayID else { return }

        let clipped = CGRect(
            x: hovered.frame.minX - display.frame.minX,
            y: hovered.frame.minY - display.frame.minY,
            width: hovered.frame.width,
            height: hovered.frame.height
        ).intersection(bounds)
        guard !clipped.isNull && clipped.width > 1 && clipped.height > 1 else { return }

        let titlePart = hovered.title.isEmpty ? hovered.ownerName : "\(hovered.ownerName) — \(hovered.title)"
        let dims = "\(Int(hovered.frame.width.rounded())) × \(Int(hovered.frame.height.rounded()))"
        let overlapSuffix = coord.currentWindowOverlapCount > 1
            ? "  [\(coord.currentWindowOverlapDisplayIndex)/\(coord.currentWindowOverlapCount) · Tab]"
            : ""
        let label = "\(titlePart)  (\(dims))\(overlapSuffix)"

        let dotColor: NSColor = (coord.isMultiSelectMode || coord.isMultiSelectModifierHeld) ? .systemGreen : .systemBlue
        drawStatusDotPill(
            text: label,
            dotColor: dotColor,
            preferredAnchor: CGPoint(x: clipped.minX + 12, y: clipped.minY + 12),
            fallbackAnchors: [
                CGPoint(x: clipped.minX + 12, y: clipped.maxY - 36),
                CGPoint(x: clipped.maxX - 240, y: clipped.minY + 12),
                CGPoint(x: clipped.minX + 12, y: max(10, clipped.minY - 32))
            ],
            avoidRects: [cursorPillRect, hintBarRect].compactMap { $0 },
            in: context
        )
    }

    private func drawStatusDotPill(
        text: String,
        dotColor: NSColor,
        preferredAnchor: CGPoint,
        fallbackAnchors: [CGPoint],
        avoidRects: [CGRect],
        in context: CGContext
    ) {
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let dotDiameter: CGFloat = 6.0
        let dotSpacing: CGFloat = 6.0
        let padX: CGFloat = 10.0
        let padY: CGFloat = 5.0
        let pillSize = CGSize(
            width: min(bounds.width - 16, ceil(textSize.width) + padX * 2 + dotDiameter + dotSpacing),
            height: ceil(textSize.height) + padY * 2
        )

        func clampedRect(for origin: CGPoint) -> CGRect {
            let x = min(max(8, origin.x), max(8, bounds.width - pillSize.width - 8))
            let y = min(max(8, origin.y), max(8, bounds.height - pillSize.height - 8))
            return CGRect(origin: CGPoint(x: x, y: y), size: pillSize)
        }

        let candidates = ([preferredAnchor] + fallbackAnchors).map(clampedRect(for:))
        let chosenRect = candidates.first { candidate in
            !avoidRects.contains { $0.insetBy(dx: -4, dy: -4).intersects(candidate) }
        } ?? candidates[0]

        context.saveGState()
        let path = CGPath(roundedRect: chosenRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        context.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 0.84).cgColor)
        context.addPath(path)
        context.fillPath()

        context.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        context.setLineWidth(1.0)
        context.addPath(path)
        context.strokePath()

        let dotRect = CGRect(
            x: chosenRect.minX + padX,
            y: chosenRect.midY - dotDiameter / 2.0,
            width: dotDiameter,
            height: dotDiameter
        )
        context.setFillColor(dotColor.cgColor)
        context.fillEllipse(in: dotRect)

        let textRect = CGRect(
            x: dotRect.maxX + dotSpacing,
            y: chosenRect.minY + padY,
            width: max(0, chosenRect.width - (dotRect.maxX - chosenRect.minX) - dotSpacing - padX),
            height: ceil(textSize.height)
        )
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        (text as NSString).draw(
            with: textRect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attrs
        )
        NSGraphicsContext.restoreGraphicsState()
        context.restoreGState()
    }

    private struct Zoom10xTransform {
        let zoom: CGFloat
        let scaleX: CGFloat
        let scaleY: CGFloat
        let srcMinX: CGFloat
        let srcMinY: CGFloat
        let visiblePixelsW: CGFloat
        let visiblePixelsH: CGFloat

        func project(localPoint pt: CGPoint) -> CGPoint {
            CGPoint(
                x: (pt.x * scaleX - srcMinX) * zoom,
                y: (pt.y * scaleY - srcMinY) * zoom
            )
        }

        func project(localRect rect: CGRect) -> CGRect {
            let p1 = project(localPoint: rect.origin)
            let p2 = project(localPoint: CGPoint(x: rect.maxX, y: rect.maxY))
            return CGRect(
                x: min(p1.x, p2.x),
                y: min(p1.y, p2.y),
                width: abs(p2.x - p1.x),
                height: abs(p2.y - p1.y)
            )
        }
    }

    private func makeZoom10xTransform(image: CGImage, cursorLocal: CGPoint) -> Zoom10xTransform {
        let zoom: CGFloat = 10.0
        let scaleX = CGFloat(image.width) / max(1, display.frame.width)
        let scaleY = CGFloat(image.height) / max(1, display.frame.height)
        let focusPX = cursorLocal.x * scaleX
        let focusPY = cursorLocal.y * scaleY
        let visiblePixelsW = bounds.width / zoom
        let visiblePixelsH = bounds.height / zoom
        let srcMinX = max(0, min(CGFloat(image.width) - visiblePixelsW, focusPX - visiblePixelsW / 2))
        let srcMinY = max(0, min(CGFloat(image.height) - visiblePixelsH, focusPY - visiblePixelsH / 2))
        return Zoom10xTransform(
            zoom: zoom,
            scaleX: scaleX,
            scaleY: scaleY,
            srcMinX: srcMinX,
            srcMinY: srcMinY,
            visiblePixelsW: visiblePixelsW,
            visiblePixelsH: visiblePixelsH
        )
    }

    private func drawZoomed10xFrozenImage(
        _ image: CGImage,
        transform: Zoom10xTransform,
        in context: CGContext
    ) {
        let zoom = transform.zoom
        let srcMinX = transform.srcMinX
        let srcMinY = transform.srcMinY

        let cropRect = CGRect(
            x: floor(srcMinX),
            y: floor(srcMinY),
            width: ceil(transform.visiblePixelsW) + 1,
            height: ceil(transform.visiblePixelsH) + 1
        ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))

        context.saveGState()
        context.setFillColor(NSColor.black.cgColor)
        context.fill(bounds)

        if let cropped = image.cropping(to: cropRect) {
            let drawRect = CGRect(
                x: (cropRect.minX - srcMinX) * zoom,
                y: (cropRect.minY - srcMinY) * zoom,
                width: cropRect.width * zoom,
                height: cropRect.height * zoom
            )
            context.interpolationQuality = .none
            context.translateBy(x: drawRect.minX, y: drawRect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(cropped, in: CGRect(origin: .zero, size: drawRect.size))
        }
        context.restoreGState()

        // Subtle pixel grid overlay at 10× zoom
        context.saveGState()
        context.setStrokeColor(NSColor(calibratedWhite: 0.5, alpha: 0.22).cgColor)
        context.setLineWidth(0.5)
        let startOffsetX = (ceil(srcMinX) - srcMinX) * zoom
        var gx = startOffsetX
        while gx < bounds.width {
            context.move(to: CGPoint(x: gx, y: 0))
            context.addLine(to: CGPoint(x: gx, y: bounds.height))
            gx += zoom
        }
        let startOffsetY = (ceil(srcMinY) - srcMinY) * zoom
        var gy = startOffsetY
        while gy < bounds.height {
            context.move(to: CGPoint(x: 0, y: gy))
            context.addLine(to: CGPoint(x: bounds.width, y: gy))
            gy += zoom
        }
        context.strokePath()
        context.restoreGState()
    }

    private func drawCrosshair(at point: CGPoint, in context: CGContext) {
        let x = floor(point.x) + 0.5
        let y = floor(point.y) + 0.5

        context.saveGState()
        // Outer subtle shadow stroke for contrast over bright backgrounds
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        context.setLineWidth(2.0)
        context.move(to: CGPoint(x: x, y: 0))
        context.addLine(to: CGPoint(x: x, y: bounds.height))
        context.move(to: CGPoint(x: 0, y: y))
        context.addLine(to: CGPoint(x: bounds.width, y: y))
        context.strokePath()

        // Crisp inner hairline
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
        context.setLineWidth(1.0)
        context.move(to: CGPoint(x: x, y: 0))
        context.addLine(to: CGPoint(x: x, y: bounds.height))
        context.move(to: CGPoint(x: 0, y: y))
        context.addLine(to: CGPoint(x: bounds.width, y: y))
        context.strokePath()
        context.restoreGState()
    }

    private func drawAdjustHandles(
        for localSel: CGRect,
        coord: AreaCaptureOverlayCoordinator,
        in context: CGContext
    ) {
        let handleSize: CGFloat = 8.0
        let half = handleSize / 2.0
        let centers: [(AreaCaptureOverlayCoordinator.SelectionAdjustHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: localSel.minX, y: localSel.minY)),
            (.top, CGPoint(x: localSel.midX, y: localSel.minY)),
            (.topRight, CGPoint(x: localSel.maxX, y: localSel.minY)),
            (.right, CGPoint(x: localSel.maxX, y: localSel.midY)),
            (.bottomRight, CGPoint(x: localSel.maxX, y: localSel.maxY)),
            (.bottom, CGPoint(x: localSel.midX, y: localSel.maxY)),
            (.bottomLeft, CGPoint(x: localSel.minX, y: localSel.maxY)),
            (.left, CGPoint(x: localSel.minX, y: localSel.midY))
        ]
        for (handle, pt) in centers {
            let r = CGRect(x: pt.x - half, y: pt.y - half, width: handleSize, height: handleSize)
            let path = CGPath(roundedRect: r, cornerWidth: 2.0, cornerHeight: 2.0, transform: nil)
            let isHovered = (coord.hoveredAdjustHandle == handle)
            context.setFillColor((isHovered ? NSColor.systemBlue : NSColor.white).cgColor)
            context.addPath(path)
            context.fillPath()
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.75).cgColor)
            context.setLineWidth(1.0)
            context.addPath(path)
            context.strokePath()
        }
    }

    private func drawQuickActionBar(
        for globalSel: CGRect,
        coord: AreaCaptureOverlayCoordinator,
        in context: CGContext
    ) {
        guard let layout = coord.quickActionBarLayout(for: globalSel, on: display) else { return }
        context.saveGState()
        let barPath = CGPath(roundedRect: layout.barRectLocal, cornerWidth: 10, cornerHeight: 10, transform: nil)
        context.setFillColor(NSColor(calibratedWhite: 0.1, alpha: 0.92).cgColor)
        context.addPath(barPath)
        context.fillPath()
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor)
        context.setLineWidth(1.0)
        context.addPath(barPath)
        context.strokePath()

        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        for item in layout.items {
            let isHovered = (coord.hoveredQuickAction == item.action)
            let itemPath = CGPath(roundedRect: item.rectLocal, cornerWidth: 6, cornerHeight: 6, transform: nil)
            if item.action == .edit {
                context.setFillColor(
                    (isHovered ? NSColor.systemBlue : NSColor.systemBlue.withAlphaComponent(0.82)).cgColor
                )
                context.addPath(itemPath)
                context.fillPath()
            } else if isHovered {
                let bg = item.action == .cancel
                    ? NSColor.systemRed.withAlphaComponent(0.78)
                    : NSColor.white.withAlphaComponent(0.22)
                context.setFillColor(bg.cgColor)
                context.addPath(itemPath)
                context.fillPath()
            }

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white
            ]
            let str = item.title as NSString
            let textSize = str.size(withAttributes: attrs)
            let textPoint = CGPoint(
                x: item.rectLocal.midX - textSize.width / 2,
                y: item.rectLocal.midY - textSize.height / 2
            )
            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: context, flipped: true)
            NSGraphicsContext.current = nsCtx
            str.draw(at: textPoint, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }
        context.restoreGState()
    }

    private func drawMarkupBar(
        for globalSel: CGRect,
        coord: AreaCaptureOverlayCoordinator,
        in context: CGContext
    ) {
        guard let layout = coord.markupBarLayoutForDrawing(for: globalSel, on: display) else { return }
        context.saveGState()
        let barPath = CGPath(roundedRect: layout.bar, cornerWidth: 10, cornerHeight: 10, transform: nil)
        context.setFillColor(NSColor(calibratedWhite: 0.12, alpha: 0.94).cgColor)
        context.addPath(barPath)
        context.fillPath()
        let symbols: [AreaQuickAnnotationTool: String] = [
            .rectangle: "□",
            .arrow: "↗",
            .mosaic: "▦",
            .text: "T"
        ]
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        for (tool, rect) in layout.tools {
            if coord.activeMarkupTool == tool {
                context.setFillColor(NSColor.systemBlue.withAlphaComponent(0.9).cgColor)
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil))
                context.fillPath()
            }
            let title = symbols[tool] ?? ""
            drawCentered(title, in: rect, font: font, context: context)
        }
        drawCentered("↩", in: layout.undo, font: font, context: context)
        context.restoreGState()
    }

    private func drawOverlayStrokes(
        in globalSel: CGRect,
        coord: AreaCaptureOverlayCoordinator,
        context: CGContext
    ) {
        var strokes = coord.overlayStrokes
        if let tool = coord.activeMarkupTool, let start = coord.markupDraftStartForDrawing, let end = coord.markupDraftEndForDrawing {
            strokes.append(AreaOverlayAnnotationStroke(
                tool: tool,
                start: CGPoint(x: start.x - globalSel.minX, y: start.y - globalSel.minY),
                end: CGPoint(x: end.x - globalSel.minX, y: end.y - globalSel.minY)
            ))
        }
        if let origin = coord.markupTextOriginForDrawing, !coord.markupTextForDrawing.isEmpty {
            strokes.append(AreaOverlayAnnotationStroke(
                tool: .text,
                start: CGPoint(x: origin.x - globalSel.minX, y: origin.y - globalSel.minY),
                end: CGPoint(x: origin.x - globalSel.minX, y: origin.y - globalSel.minY),
                text: coord.markupTextForDrawing
            ))
        }
        guard !strokes.isEmpty else { return }
        context.saveGState()
        context.translateBy(x: globalSel.minX - display.frame.minX, y: globalSel.minY - display.frame.minY)
        for stroke in strokes {
            context.setStrokeColor(NSColor.systemRed.cgColor)
            context.setFillColor(NSColor.systemRed.cgColor)
            context.setLineWidth(2.5)
            switch stroke.tool {
            case .rectangle, .mosaic:
                let rect = CGRect(
                    x: min(stroke.start.x, stroke.end.x),
                    y: min(stroke.start.y, stroke.end.y),
                    width: abs(stroke.end.x - stroke.start.x),
                    height: abs(stroke.end.y - stroke.start.y)
                )
                if stroke.tool == .mosaic {
                    context.setFillColor(NSColor.systemRed.withAlphaComponent(0.25).cgColor)
                    context.fill(rect)
                }
                context.stroke(rect)
            case .arrow:
                context.beginPath()
                context.move(to: stroke.start)
                context.addLine(to: stroke.end)
                context.strokePath()
            case .text:
                let label = stroke.text ?? ""
                drawCentered(label, in: CGRect(x: stroke.start.x, y: stroke.start.y - 10, width: 160, height: 22), font: NSFont.systemFont(ofSize: 14, weight: .bold), context: context, alignLeft: true)
            }
        }
        context.restoreGState()
    }

    private func drawLasso(_ points: [CGPoint], in context: CGContext) {
        guard let first = points.first else { return }
        context.saveGState()
        context.beginPath()
        context.move(to: CGPoint(x: first.x - display.frame.minX, y: first.y - display.frame.minY))
        for point in points.dropFirst() {
            context.addLine(to: CGPoint(x: point.x - display.frame.minX, y: point.y - display.frame.minY))
        }
        context.setStrokeColor(NSColor.systemYellow.cgColor)
        context.setLineWidth(2)
        context.strokePath()
        context.restoreGState()
    }

    private func drawCentered(_ text: String, in rect: CGRect, font: NSFont, context: CGContext, alignLeft: Bool = false) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let point = alignLeft
            ? CGPoint(x: rect.minX, y: rect.midY - size.height / 2)
            : CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        (text as NSString).draw(at: point, withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }

    @discardableResult
    private func drawShortcutHintBar(coord: AreaCaptureOverlayCoordinator, in context: CGContext) -> CGRect {
        let localCursor = CGPoint(
            x: coord.cursorQuartz.x - display.frame.minX,
            y: coord.cursorQuartz.y - display.frame.minY
        )

        if coord.isMultiSelectMode {
            let cursorNearBottom = localCursor.y > bounds.height - 96
            let hudClamp = bounds.insetBy(dx: 12, dy: 12)
            let edgeMargin: CGFloat = 24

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

            let hintRect = OverlayDrawingHelpers.drawPillBadge(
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
                confirmQuartz: confirmLocalRect.offsetBy(dx: display.frame.minX, dy: display.frame.minY),
                cancelQuartz: cancelLocalRect.offsetBy(dx: display.frame.minX, dy: display.frame.minY),
                forDisplayID: display.displayID
            )
            return hintRect.union(confirmLocalRect).union(cancelLocalRect)
        }

        coord.updateHUDButtonRects(confirmQuartz: nil, cancelQuartz: nil, forDisplayID: display.displayID)

        let hint: String
        if coord.isAdjustingSelection {
            hint = L10n.tr("capture_hud.area.adjust_hint")
        } else if coord.activeMode == .advanced {
            let key = coord.isWindowSwitchAllowed
                ? "capture_hud.area.advanced_hint"
                : "capture_hud.area.advanced_hint_no_window"
            hint = L10n.tr(key, coord.unit.shortLabel)
        } else {
            let key = coord.isWindowSwitchAllowed
                ? "capture_hud.area.legacy_hint"
                : "capture_hud.area.legacy_hint_no_window"
            hint = L10n.tr(key, coord.unit.shortLabel)
        }
        let pillWidth = OverlayDrawingHelpers.measurePillBadgeSize(text: hint, fontSize: 11).width
        let hintY = (localCursor.y > bounds.height - 84) ? 18 : (bounds.height - 44)
        let origin = CGPoint(
            x: max(12, (bounds.width - pillWidth) / 2),
            y: hintY
        )
        return OverlayDrawingHelpers.drawPillBadge(
            text: hint,
            at: origin,
            in: context,
            fontSize: 11,
            backgroundColor: NSColor(calibratedWhite: 0.08, alpha: 0.78),
            clampBounds: bounds
        )
    }
}
