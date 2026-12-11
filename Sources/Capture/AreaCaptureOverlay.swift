import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Outcome emitted by `AreaCaptureOverlayCoordinator`.
internal enum AreaOverlaySelectionOutcome: Sendable {
    /// User completed a rectangular area selection in Quartz global coordinates.
    case rect(CGRect)
    /// User pressed `Space` to switch to Window Picker mode and clicked a window.
    case window(WindowInfo)
    /// User cancelled (`Esc` or Right-click).
    case cancelled
}

/// Multi-monitor interactive Area Capture overlay supporting:
/// - **Advanced Mode:** Frozen full-resolution snapshots of all active displays, live crosshair,
///   dimension readout (`PX`/`PT` toggle via `P`), `L` circular magnifying loupe with pixel grid &
///   live color readout, `Z` 10× fullscreen zoom centered on cursor, `Cmd` slow-cursor precision
///   mode (~0.25× velocity), `WASD`/Arrow 1px (or `Shift` 10px) nudging, `Shift` 1:1 square lock,
///   `Space` switch to Window Picker hover mode, and `Esc`/Right-click cancel.
/// - **Legacy Mode:** Live unfrozen transparent overlay across all active displays with crosshair,
///   selection rect, dimension readout, nudging, square lock, window switch, and cancel.
@MainActor
internal final class AreaCaptureOverlayCoordinator {
    struct DisplayLayer {
        let display: DisplayInfo
        let frozenImage: CGImage?
        let backgroundView: AreaFrozenBackgroundView?
        let window: CaptureOverlayWindow
        let view: AreaCaptureOverlayView
    }

    private let mode: AreaCaptureMode
    private let allowWindowSwitch: Bool
    private let colorFormat: ColorCopyFormat
    private let primaryDisplayHeight: CGFloat
    private let availableWindows: [WindowInfo]
    private var layers: [DisplayLayer] = []

    // Interactive state (all in Quartz global coordinates, top-left origin)
    private(set) var cursorQuartz: CGPoint
    private var lastRawMouseQuartz: CGPoint
    private(set) var dragStartQuartz: CGPoint?
    private(set) var isDragging: Bool = false
    private(set) var isLoupeEnabled: Bool = false
    private(set) var isZoom10xEnabled: Bool = false
    private var zoomKeyDownTimestamp: TimeInterval?
    private var zoomWasEnabledBeforeKeyDown: Bool = false
    private(set) var isSlowCursorActive: Bool = false
    /// When Area Capture is launched via a global shortcut containing `⌘` (such as `⌃⌘A`),
    /// `Command` is already physically held down as the overlay appears. Suppress `⌘` slow-cursor
    /// precision mode until the initial `Command` key is fully released once so releasing the
    /// launch hotkey never causes a temporary `0.25×` cursor stall followed by a sudden snap.
    private(set) var requiresCommandReleaseBeforeSlowMode: Bool
    private(set) var isShiftPressed: Bool = false
    private(set) var isWindowPickerMode: Bool = false
    private(set) var hoveredWindow: WindowInfo?
    private let elementDetector = AccessibilityElementDetector()
    private var detectedElementChain: [DetectedUIElement] = []
    private var selectedElementIndex: Int = 0
    var hoveredUIElement: DetectedUIElement? {
        guard !detectedElementChain.isEmpty, selectedElementIndex < detectedElementChain.count else { return nil }
        return detectedElementChain[selectedElementIndex]
    }
    private(set) var unit: MeasurementUnit

    let escapeKeyMonitor: EscapeKeyMonitor
    private var localMonitor: Any?
    private var globalMouseAndFlagsMonitor: Any?
    private var focusReassertTask: Task<Void, Never>?
    private var previousFrontmostApp: NSRunningApplication?
    private var didPushCursor: Bool = false
    private var continuation: CheckedContinuation<AreaOverlaySelectionOutcome, Never>?
    private(set) var isFinished: Bool = false

    var overlayWindows: [CaptureOverlayWindow] {
        layers.map(\.window)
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
        initialModifierFlags: NSEvent.ModifierFlags = NSEvent.modifierFlags,
        escapeCarbonBackend: (any EscapeCarbonHotKeyBackend)? = nil
    ) {
        self.escapeKeyMonitor = EscapeKeyMonitor(carbonBackend: escapeCarbonBackend)
        self.mode = mode
        self.availableWindows = WindowCandidateFilter.filter(
            availableWindows,
            displays: displays,
            excludingSelf: true,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )
        self.primaryDisplayHeight = primaryDisplayHeight
        self.cursorQuartz = initialMouseQuartz
        self.lastRawMouseQuartz = initialMouseQuartz
        self.requiresCommandReleaseBeforeSlowMode = initialModifierFlags.contains(.command)
        self.unit = unit
        self.colorFormat = colorFormat
        self.allowWindowSwitch = allowWindowSwitch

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
        guard isDragging, let start = dragStartQuartz else { return nil }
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
            let liveFlags = NSEvent.modifierFlags
            if liveFlags.contains(.command) {
                requiresCommandReleaseBeforeSlowMode = true
            } else if requiresCommandReleaseBeforeSlowMode {
                requiresCommandReleaseBeforeSlowMode = false
            }
            let liveMouseQuartz = currentHardwareMouseQuartz()
            cursorQuartz = liveMouseQuartz
            lastRawMouseQuartz = liveMouseQuartz
        }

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
                if !CaptureRuntimeEnvironment.isUnitTestHost,
                   (!NSApp.isActive || !self.layers.contains(where: { $0.window.isKeyWindow })) {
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
        // Bind dedicated ESC listener immediately upon entering Area Capture.
        escapeKeyMonitor.start { [weak self] in
            self?.complete(with: .cancelled)
        }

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
        // triggered via global hotkeys (e.g. `Control + Command + A`) so mouse movement and
        // modifier releases are tracked at full frame rate from millisecond 0.
        if !CaptureRuntimeEnvironment.isUnitTestHost {
            globalMouseAndFlagsMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDragged, .flagsChanged]
            ) { [weak self] event in
                let type = event.type
                let flags = event.modifierFlags
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleGlobalPassiveEvent(type: type, modifierFlags: flags)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleGlobalPassiveEvent(type: type, modifierFlags: flags)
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

    private func handleGlobalPassiveEvent(
        type: NSEvent.EventType,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        guard !isFinished else { return }
        switch type {
        case .flagsChanged:
            let changed = syncModifierFlags(modifierFlags, rawMouseOverrideQuartz: nil)
            if changed {
                refreshAllViews()
            }
        case .mouseMoved, .leftMouseDragged:
            let rawQuartz = currentHardwareMouseQuartz()
            applyMouseMovement(rawQuartz: rawQuartz, modifierFlags: modifierFlags)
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
            applyMouseMovement(rawQuartz: rawQuartz, modifierFlags: event.modifierFlags)
            return true

        case .leftMouseDown:
            let rawQuartz = mouseLocationOverrideQuartz ?? currentHardwareMouseQuartz()
            _ = syncModifierFlags(event.modifierFlags, rawMouseOverrideQuartz: rawQuartz)
            updateCursorPosition(fromRawQuartz: rawQuartz)
            if isWindowPickerMode {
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
                hoveredWindow = hitTestWindow(at: cursorQuartz)
                if let win = hoveredWindow {
                    complete(with: .window(win))
                } else {
                    refreshAllViews()
                }
                return true
            }
            dragStartQuartz = cursorQuartz
            isDragging = true
            refreshAllViews()
            return true

        case .leftMouseUp:
            let rawQuartz = mouseLocationOverrideQuartz ?? currentHardwareMouseQuartz()
            _ = syncModifierFlags(event.modifierFlags, rawMouseOverrideQuartz: rawQuartz)
            updateCursorPosition(fromRawQuartz: rawQuartz)
            if isWindowPickerMode {
                return true
            }
            guard isDragging, let rect = activeSelectionQuartzRect else {
                isDragging = false
                dragStartQuartz = nil
                return true
            }
            if rect.width >= 2 && rect.height >= 2 {
                complete(with: .rect(rect))
            } else {
                // Tiny click without drag resets selection so user can try again (or Esc to cancel).
                isDragging = false
                dragStartQuartz = nil
                refreshAllViews()
            }
            return true

        case .rightMouseDown:
            complete(with: .cancelled)
            return true

        case .flagsChanged:
            _ = syncModifierFlags(event.modifierFlags, rawMouseOverrideQuartz: mouseLocationOverrideQuartz)
            refreshAllViews()
            return true

        case .keyDown:
            return handleKeyDown(event)

        case .keyUp:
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
                refreshAllViews()
                return true
            }
            return false

        default:
            return false
        }
    }

    @discardableResult
    private func syncModifierFlags(
        _ flags: NSEvent.ModifierFlags,
        rawMouseOverrideQuartz: CGPoint?
    ) -> Bool {
        let prevShift = isShiftPressed
        let prevSlow = isSlowCursorActive

        isShiftPressed = flags.contains(.shift)

        if requiresCommandReleaseBeforeSlowMode {
            if !flags.contains(.command) {
                requiresCommandReleaseBeforeSlowMode = false
            }
            isSlowCursorActive = false
            return (prevShift != isShiftPressed) || (prevSlow != isSlowCursorActive)
        }

        let newSlow = flags.contains(.command)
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

        return (prevShift != isShiftPressed) || (prevSlow != isSlowCursorActive)
    }

    @discardableResult
    func processOverlayKeyDown(_ event: NSEvent) -> Bool {
        guard !isFinished else { return false }
        return handleKeyDown(event)
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        if EscapeKeyMonitor.isEscapeOrCancelEvent(event) {
            complete(with: .cancelled)
            return true
        }

        // Ignore residual or key-repeated shortcut strokes carrying Command, Control, or Option
        // (e.g. `Control + Command + A` launching Area Capture must never fire `A` 1px nudging).
        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        if !event.modifierFlags.intersection(disallowedModifiers).isEmpty {
            return true
        }

        let keyCode = Int(event.keyCode)
        switch keyCode {
        case kVK_Escape:
            complete(with: .cancelled)
            return true

        case kVK_Return, kVK_ANSI_KeypadEnter:
            if isWindowPickerMode, let hoveredWindow {
                complete(with: .window(hoveredWindow))
                return true
            }
            if let rect = activeSelectionQuartzRect, rect.width >= 2, rect.height >= 2 {
                complete(with: .rect(rect))
                return true
            }
            return true

        case kVK_ANSI_L:
            if !event.isARepeat && mode == .advanced {
                isLoupeEnabled.toggle()
                refreshAllViews()
            }
            return true

        case kVK_ANSI_Z:
            if mode == .advanced && !event.isARepeat {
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

        case kVK_Tab:
            if isWindowPickerMode && !detectedElementChain.isEmpty {
                selectedElementIndex = (selectedElementIndex + 1) % detectedElementChain.count
                refreshAllViews()
                return true
            }
            return false

        case kVK_Space:
            if !event.isARepeat && allowWindowSwitch {
                isWindowPickerMode.toggle()
                if isWindowPickerMode {
                    isDragging = false
                    dragStartQuartz = nil
                    isZoom10xEnabled = false
                    hoveredWindow = hitTestWindow(at: cursorQuartz)
                    refreshHoveredUIElement(at: cursorQuartz)
                } else {
                    hoveredWindow = nil
                    detectedElementChain = []
                    selectedElementIndex = 0
                }
                refreshAllViews()
            }
            return true

        case kVK_LeftArrow, kVK_ANSI_A:
            nudgeCursor(dxPixels: -nudgeStep(event: event), dyPixels: 0)
            return true

        case kVK_RightArrow, kVK_ANSI_D:
            nudgeCursor(dxPixels: nudgeStep(event: event), dyPixels: 0)
            return true

        case kVK_UpArrow, kVK_ANSI_W:
            nudgeCursor(dxPixels: 0, dyPixels: -nudgeStep(event: event))
            return true

        case kVK_DownArrow, kVK_ANSI_S:
            nudgeCursor(dxPixels: 0, dyPixels: nudgeStep(event: event))
            return true

        default:
            return false
        }
    }

    private func nudgeStep(event: NSEvent) -> CGFloat {
        event.modifierFlags.contains(.shift) ? 10.0 : 1.0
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
        if isWindowPickerMode {
            hoveredWindow = hitTestWindow(at: cursorQuartz)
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
        CaptureCoordinateConverter.appKitToQuartz(
            point: NSEvent.mouseLocation,
            primaryDisplayHeight: primaryDisplayHeight
        )
    }

    private func applyMouseMovement(
        rawQuartz: CGPoint,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        let prevCursor = cursorQuartz
        let prevHovered = hoveredWindow?.windowID
        let flagsChanged = syncModifierFlags(modifierFlags, rawMouseOverrideQuartz: rawQuartz)
        updateCursorPosition(fromRawQuartz: rawQuartz)
        if isWindowPickerMode {
            hoveredWindow = hitTestWindow(at: cursorQuartz)
            refreshHoveredUIElement(at: cursorQuartz)
        }
        if flagsChanged || cursorQuartz != prevCursor || hoveredWindow?.windowID != prevHovered {
            refreshAllViews()
        }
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
        if let activeLayer = layers.first(where: { $0.display.frame.contains(rawQuartz) }),
           !activeLayer.window.isKeyWindow {
            activeLayer.window.makeKeyAndOrderFront(nil)
            activeLayer.window.makeFirstResponder(activeLayer.view)
        }
        if isWindowPickerMode {
            hoveredWindow = hitTestWindow(at: cursorQuartz)
        }
        refreshAllViews()
    }

    fileprivate func handleTrackingMouseMove(modifierFlags: NSEvent.ModifierFlags) {
        guard !isFinished else { return }
        let rawQuartz = currentHardwareMouseQuartz()
        applyMouseMovement(rawQuartz: rawQuartz, modifierFlags: modifierFlags)
    }

    private func hitTestWindow(at quartzPoint: CGPoint) -> WindowInfo? {
        WindowCandidateFilter.hitTest(at: quartzPoint, in: availableWindows)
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

/// Flipped `NSView` rendering the lightweight interactive HUD layer (crosshair, selection frame,
/// coordinates/dimensions pill, magnifying loupe, or 10× zoomed crop) for a single display.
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
        //    - Legacy mode: transparent live pass-through.
        if let frozenImage, let zt = zoomTransform {
            drawZoomed10xFrozenImage(frozenImage, transform: zt, in: context)
        } else {
            context.clear(bounds)
        }

        // 2. Window Picker Mode (`Space` pressed)
        if coord.isWindowPickerMode {
            drawWindowPickerLayer(coord: coord, cursorOnThisDisplay: cursorOnThisDisplay, in: context)
            return
        }

        let projectedCursor = zoomTransform?.project(localPoint: cursorLocal) ?? cursorLocal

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
            }
            context.restoreGState()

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
        } else if frozenImage == nil {
            // Subtle tint in Legacy mode before drag begins so user clearly sees capture is active.
            context.setFillColor(NSColor.black.withAlphaComponent(0.06).cgColor)
            context.fill(bounds)
        }

        // 4. Full-bleed precision crosshair on the active display
        if cursorOnThisDisplay {
            drawCrosshair(at: projectedCursor, in: context)

            // Coordinates badge before drag starts (when loupe is off)
            if !coord.isDragging && !coord.isLoupeEnabled {
                let scale = max(1.0, display.backingScaleFactor)
                let xVal = (coord.unit == .pixels) ? Int((cursorLocal.x * scale).rounded()) : Int(cursorLocal.x.rounded())
                let yVal = (coord.unit == .pixels) ? Int((cursorLocal.y * scale).rounded()) : Int(cursorLocal.y.rounded())
                let zoomTag = coord.isZoom10xEnabled
                    ? "  10×"
                    : (coord.isSlowCursorActive ? "  \(L10n.tr("capture_hud.slow_tag"))" : "")
                let label = "\(xVal), \(yVal) \(coord.unit.shortLabel.lowercased())\(zoomTag)"
                _ = OverlayDrawingHelpers.drawPillBadge(
                    text: label,
                    at: CGPoint(x: projectedCursor.x + 16, y: projectedCursor.y + 16),
                    in: context,
                    fontSize: 11.5,
                    clampBounds: bounds
                )
            }

            // 5. Magnifying Loupe Lens (`L` toggle in Advanced mode; samples a 15×15 patch on demand)
            if coord.isLoupeEnabled && !coord.isZoom10xEnabled, let frozenImage {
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

            // 6. Compact bottom shortcut bar
            drawShortcutHintBar(coord: coord, in: context)
        }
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

    private func drawWindowPickerLayer(
        coord: AreaCaptureOverlayCoordinator,
        cursorOnThisDisplay: Bool,
        in context: CGContext
    ) {
        context.saveGState()
        context.setFillColor(NSColor.black.withAlphaComponent(0.18).cgColor)
        context.fill(bounds)

        if let element = coord.hoveredUIElement {
            let primaryH = NSScreen.screens.first?.frame.height ?? display.frame.height
            let elementQuartz = CaptureCoordinateConverter.appKitToQuartz(
                rect: element.screenFrame,
                primaryDisplayHeight: primaryH
            )
            let localRect = CGRect(
                x: elementQuartz.minX - display.frame.minX,
                y: elementQuartz.minY - display.frame.minY,
                width: elementQuartz.width,
                height: elementQuartz.height
            ).intersection(bounds)

            if !localRect.isNull && localRect.width > 1 && localRect.height > 1 {
                let path = CGPath(roundedRect: localRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
                context.setFillColor(NSColor.systemPurple.withAlphaComponent(0.22).cgColor)
                context.addPath(path)
                context.fillPath()

                context.setStrokeColor(NSColor.systemPurple.withAlphaComponent(0.95).cgColor)
                context.setLineWidth(2.2)
                context.addPath(path)
                context.strokePath()

                let dims = "\(Int(elementQuartz.width.rounded())) × \(Int(elementQuartz.height.rounded()))"
                let label = "\(element.displayBadge)  (\(dims))  ·  \(L10n.tr("capture_hud.element.tab_hint"))"
                _ = OverlayDrawingHelpers.drawPillBadge(
                    text: label,
                    at: CGPoint(x: localRect.minX + 8, y: max(8, localRect.minY - 26)),
                    in: context,
                    fontSize: 11.5,
                    clampBounds: bounds
                )
            }
        } else if let hovered = coord.hoveredWindow {
            let localRect = CGRect(
                x: hovered.frame.minX - display.frame.minX,
                y: hovered.frame.minY - display.frame.minY,
                width: hovered.frame.width,
                height: hovered.frame.height
            ).intersection(bounds)

            if !localRect.isNull && localRect.width > 1 && localRect.height > 1 {
                let path = CGPath(roundedRect: localRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
                context.setFillColor(NSColor.systemBlue.withAlphaComponent(0.24).cgColor)
                context.addPath(path)
                context.fillPath()

                context.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.95).cgColor)
                context.setLineWidth(2.5)
                context.addPath(path)
                context.strokePath()

                let titlePart = hovered.title.isEmpty ? hovered.ownerName : "\(hovered.ownerName) — \(hovered.title)"
                let dims = "\(Int(hovered.frame.width.rounded())) × \(Int(hovered.frame.height.rounded()))"
                let label = "\(titlePart)  (\(dims))"
                _ = OverlayDrawingHelpers.drawPillBadge(
                    text: label,
                    at: CGPoint(x: localRect.minX + 12, y: localRect.minY + 12),
                    in: context,
                    fontSize: 12,
                    clampBounds: bounds
                )
            }
        }
        context.restoreGState()

        if cursorOnThisDisplay {
            let hint = L10n.tr("capture_hud.area.window_hint")
            let pillWidth = OverlayDrawingHelpers.measurePillBadgeSize(text: hint, fontSize: 11.5).width
            _ = OverlayDrawingHelpers.drawPillBadge(
                text: hint,
                at: CGPoint(x: max(16, (bounds.width - pillWidth) / 2), y: bounds.height - 46),
                in: context,
                fontSize: 11.5,
                clampBounds: bounds
            )
        }
    }

    private func drawShortcutHintBar(coord: AreaCaptureOverlayCoordinator, in context: CGContext) {
        let hint: String
        if coord.activeMode == .advanced {
            hint = L10n.tr("capture_hud.area.advanced_hint", coord.unit.shortLabel)
        } else {
            hint = L10n.tr("capture_hud.area.legacy_hint", coord.unit.shortLabel)
        }
        let pillWidth = OverlayDrawingHelpers.measurePillBadgeSize(text: hint, fontSize: 11).width
        let origin = CGPoint(
            x: max(12, (bounds.width - pillWidth) / 2),
            y: bounds.height - 44
        )
        _ = OverlayDrawingHelpers.drawPillBadge(
            text: hint,
            at: origin,
            in: context,
            fontSize: 11,
            backgroundColor: NSColor(calibratedWhite: 0.08, alpha: 0.78),
            clampBounds: bounds
        )
    }
}
