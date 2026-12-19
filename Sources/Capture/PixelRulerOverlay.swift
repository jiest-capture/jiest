import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Interactive multi-monitor on-screen Pixel Ruler overlay (SPEC §3.1).
/// Casts real-time horizontal and vertical edge-detection rays under the cursor, rendering
/// Crisp red/accent distance lines, perpendicular end ticks, and pixel/point labels.
/// Controls:
/// - `P`: toggle `PX` / `PT`
/// - `1` or `↑`/`↓`: vertical axis focus
/// - `2` or `←`/`→`: horizontal axis focus
/// - `0` or `Space`: both axes
/// - Click / `Enter`: commit measurement and return `PixelMeasurement`
/// - `Esc` / Right-click: cancel cleanly
@MainActor
internal final class PixelRulerOverlayCoordinator {
    private struct DisplayLayer {
        let display: DisplayInfo
        let image: CGImage
        let pixelBuffer: CapturePixelBuffer?
        let window: CaptureOverlayWindow
        let view: PixelRulerOverlayView
    }

    private let primaryDisplayHeight: CGFloat
    private var layers: [DisplayLayer] = []
    private(set) var cursorQuartz: CGPoint
    private(set) var unit: MeasurementUnit
    private(set) var axis: RulerAxis = .both
    private(set) var currentBounds: DetectedEdgeBounds?
    private(set) var activeDisplayID: CGDirectDisplayID?

    private let escapeKeyMonitor = EscapeKeyMonitor()
    private var localMonitor: Any?
    private var globalMouseMonitor: Any?
    private var previousFrontmostApp: NSRunningApplication?
    private var didPushCursor: Bool = false
    private var continuation: CheckedContinuation<PixelMeasurement?, Never>?
    private var isFinished: Bool = false

    init(
        displaySnapshots: [(display: DisplayInfo, image: CGImage)],
        primaryDisplayHeight: CGFloat,
        initialMouseQuartz: CGPoint,
        unit: MeasurementUnit
    ) {
        self.primaryDisplayHeight = primaryDisplayHeight
        self.cursorQuartz = initialMouseQuartz
        self.unit = unit

        for snapshot in displaySnapshots {
            let appKitFrame = CaptureCoordinateConverter.quartzToAppKit(
                rect: snapshot.display.frame,
                primaryDisplayHeight: primaryDisplayHeight
            )
            let localBounds = CGRect(origin: .zero, size: appKitFrame.size)
            let buffer = CapturePixelBuffer(cgImage: snapshot.image)
            let overlayWindow = CaptureOverlayWindow(
                displayInfo: snapshot.display,
                appKitFrame: appKitFrame,
                isOpaque: true
            )
            let containerView = NSView(frame: localBounds)
            containerView.wantsLayer = true
            let frozenBG = AreaFrozenBackgroundView(
                frame: localBounds,
                frozenImage: snapshot.image,
                backingScaleFactor: snapshot.display.backingScaleFactor
            )
            frozenBG.autoresizingMask = [.width, .height]

            let view = PixelRulerOverlayView(
                frame: localBounds,
                display: snapshot.display,
                image: snapshot.image
            )
            view.autoresizingMask = [.width, .height]
            view.coordinator = self

            containerView.addSubview(frozenBG)
            containerView.addSubview(view)
            overlayWindow.contentView = containerView
            overlayWindow.onCancel = { [weak self] in
                self?.complete(with: nil)
            }
            overlayWindow.onKeyDown = { [weak self] event in
                self?.handleKeyDown(event) ?? false
            }
            layers.append(
                DisplayLayer(
                    display: snapshot.display,
                    image: snapshot.image,
                    pixelBuffer: buffer,
                    window: overlayWindow,
                    view: view
                )
            )
        }

        recomputeDetectedBounds()
    }

    func run() async -> PixelMeasurement? {
        guard !CaptureRuntimeEnvironment.isUnitTestHost, !layers.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.present()
        }
    }

    func cancel() {
        complete(with: nil)
    }

    private func present() {
        previousFrontmostApp = CaptureRuntimeEnvironment.capturePreviousFrontmostApp()
        cursorQuartz = CaptureCoordinateConverter.appKitToQuartz(
            point: NSEvent.mouseLocation,
            primaryDisplayHeight: primaryDisplayHeight
        )
        recomputeDetectedBounds()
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

        NSCursor.crosshair.push()
        didPushCursor = true
        refreshAll()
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
        if !CaptureRuntimeEnvironment.isUnitTestHost {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.updateCursorFromLiveMouse()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.updateCursorFromLiveMouse()
                    }
                }
            }
        }
    }

    fileprivate func updateCursorFromLiveMouse() {
        guard !isFinished, !CaptureRuntimeEnvironment.isUnitTestHost else { return }
        let rawQuartz = CaptureCoordinateConverter.appKitToQuartz(
            point: NSEvent.mouseLocation,
            primaryDisplayHeight: primaryDisplayHeight
        )
        guard rawQuartz != cursorQuartz else { return }
        cursorQuartz = rawQuartz
        recomputeDetectedBounds()
        refreshAll()
    }

    private func handleEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .mouseMoved:
            updateCursorFromLiveMouse()
            return true

        case .leftMouseDown:
            cursorQuartz = CaptureCoordinateConverter.appKitToQuartz(
                point: NSEvent.mouseLocation,
                primaryDisplayHeight: primaryDisplayHeight
            )
            recomputeDetectedBounds()
            complete(with: buildCurrentMeasurement())
            return true

        case .rightMouseDown:
            complete(with: nil)
            return true

        case .keyDown:
            return handleKeyDown(event)

        default:
            return false
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        if EscapeKeyMonitor.isEscapeOrCancelEvent(event) {
            complete(with: nil)
            return true
        }
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            return true
        }
        let code = Int(event.keyCode)
        switch code {
        case kVK_Escape:
            complete(with: nil)
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            complete(with: buildCurrentMeasurement())
            return true
        case kVK_ANSI_P:
            if !event.isARepeat {
                unit.toggle()
                refreshAll()
            }
            return true
        case kVK_ANSI_1, kVK_UpArrow, kVK_DownArrow:
            axis = .vertical
            refreshAll()
            return true
        case kVK_ANSI_2, kVK_LeftArrow, kVK_RightArrow:
            axis = .horizontal
            refreshAll()
            return true
        case kVK_ANSI_0, kVK_Space:
            axis = .both
            refreshAll()
            return true
        default:
            return false
        }
    }

    private func recomputeDetectedBounds() {
        guard let layer = layers.first(where: { $0.display.frame.contains(cursorQuartz) }) ?? layers.first,
              let buffer = layer.pixelBuffer else {
            currentBounds = nil
            activeDisplayID = nil
            return
        }
        let imgSize = CGSize(width: buffer.width, height: buffer.height)
        guard let pixelPt = CaptureCoordinateConverter.quartzPointToPixelPoint(
            cursorQuartz,
            inDisplayFrame: layer.display.frame,
            imagePixelSize: imgSize
        ) else {
            currentBounds = nil
            activeDisplayID = nil
            return
        }
        activeDisplayID = layer.display.displayID
        currentBounds = PixelEdgeDetector.detectBounds(
            in: buffer,
            atX: Int(pixelPt.x),
            y: Int(pixelPt.y)
        )
    }

    private func buildCurrentMeasurement() -> PixelMeasurement? {
        guard let bounds = currentBounds,
              let layer = layers.first(where: { $0.display.displayID == activeDisplayID }) ?? layers.first else {
            return nil
        }
        let scale = layer.display.frame.width > 0
            ? max(1.0, CGFloat(layer.image.width) / layer.display.frame.width)
            : max(1.0, layer.display.backingScaleFactor)
        return bounds.toPixelMeasurement(axis: axis, unit: unit, scaleFactor: scale)
    }

    private func refreshAll() {
        for layer in layers {
            layer.view.needsDisplay = true
        }
    }

    private func complete(with measurement: PixelMeasurement?) {
        guard !isFinished else { return }
        isFinished = true
        let prevApp = previousFrontmostApp
        previousFrontmostApp = nil
        escapeKeyMonitor.stop()
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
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
        CaptureRuntimeEnvironment.restorePreviousAppIfAppropriate(prevApp)

        let cont = continuation
        continuation = nil
        cont?.resume(returning: measurement)
    }
}

@MainActor
private final class PixelRulerOverlayView: NSView {
    weak var coordinator: PixelRulerOverlayCoordinator?

    private let display: DisplayInfo
    private let image: CGImage
    private var trackingArea: NSTrackingArea?

    init(frame: CGRect, display: DisplayInfo, image: CGImage) {
        self.display = display
        self.image = image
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
        coordinator?.updateCursorFromLiveMouse()
    }

    override func mouseMoved(with event: NSEvent) {
        coordinator?.updateCursorFromLiveMouse()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext,
              let coord = coordinator else {
            return
        }

        context.clear(bounds)

        guard coord.activeDisplayID == display.displayID,
              let detected = coord.currentBounds else {
            return
        }

        let scaleX = max(1.0, CGFloat(image.width) / max(1, display.frame.width))
        let scaleY = max(1.0, CGFloat(image.height) / max(1, display.frame.height))
        let scale = max(1.0, display.backingScaleFactor)

        let leftPt = CGFloat(detected.leftX) / scaleX
        let rightPt = CGFloat(detected.rightX) / scaleX
        let topPt = CGFloat(detected.topY) / scaleY
        let bottomPt = CGFloat(detected.bottomY) / scaleY
        let cursorXPt = CGFloat(detected.originX) / scaleX
        let cursorYPt = CGFloat(detected.originY) / scaleY

        let accent = BSColor.annotationRed.nsColor
        let capHalf: CGFloat = 5.5

        // Subtle bounding fill highlight when measuring both axes
        if coord.axis == .both {
            let box = CGRect(x: leftPt, y: topPt, width: max(0, rightPt - leftPt), height: max(0, bottomPt - topPt))
            context.saveGState()
            context.setFillColor(accent.withAlphaComponent(0.08).cgColor)
            context.fill(box)
            context.setStrokeColor(accent.withAlphaComponent(0.35).cgColor)
            context.setLineDash(phase: 0, lengths: [4, 3])
            context.setLineWidth(1.0)
            context.stroke(box)
            context.restoreGState()
        }

        let showHorizontal = (coord.axis == .horizontal || coord.axis == .both)
        let showVertical = (coord.axis == .vertical || coord.axis == .both)
        let isSmallTarget = (rightPt - leftPt) < 40 || (bottomPt - topPt) < 40

        var drawnHorizontalRect: CGRect?

        // Horizontal ruler line + T-caps + distance label
        if showHorizontal {
            drawRulerLine(
                from: CGPoint(x: leftPt, y: cursorYPt),
                to: CGPoint(x: rightPt, y: cursorYPt),
                capHalf: capHalf,
                isHorizontal: true,
                accent: accent,
                in: context
            )
            let spanVal = (coord.unit == .pixels)
                ? detected.horizontalSpanPixels
                : Int((CGFloat(detected.horizontalSpanPixels) / scale).rounded())
            let label = "\(spanVal) \(coord.unit.shortLabel.lowercased())"
            let hSize = OverlayDrawingHelpers.measurePillBadgeSize(
                text: label,
                fontSize: 11.5,
                paddingX: 7,
                paddingY: 3
            )
            let anchorTopY = isSmallTarget ? min(topPt, cursorYPt) : cursorYPt
            let preferAboveY = anchorTopY - hSize.height - 8
            let fallbackBelowY = max(bottomPt, cursorYPt) + 8
            let labelY = (preferAboveY >= bounds.minY + 8) ? preferAboveY : fallbackBelowY
            let labelPos = CGPoint(x: (leftPt + rightPt) / 2 - hSize.width / 2, y: labelY)
            drawnHorizontalRect = OverlayDrawingHelpers.drawPillBadge(
                text: label,
                at: labelPos,
                in: context,
                fontSize: 11.5,
                backgroundColor: accent.withAlphaComponent(0.92),
                textColor: .white,
                borderColor: NSColor.white.withAlphaComponent(0.35),
                paddingX: 7,
                paddingY: 3,
                clampBounds: bounds
            )
        }

        // Vertical ruler line + T-caps + distance label (collision-avoided for small <40pt controls)
        if showVertical {
            drawRulerLine(
                from: CGPoint(x: cursorXPt, y: topPt),
                to: CGPoint(x: cursorXPt, y: bottomPt),
                capHalf: capHalf,
                isHorizontal: false,
                accent: accent,
                in: context
            )
            let spanVal = (coord.unit == .pixels)
                ? detected.verticalSpanPixels
                : Int((CGFloat(detected.verticalSpanPixels) / scale).rounded())
            let label = "\(spanVal) \(coord.unit.shortLabel.lowercased())"
            let vSize = OverlayDrawingHelpers.measurePillBadgeSize(
                text: label,
                fontSize: 11.5,
                paddingX: 7,
                paddingY: 3
            )
            let baseRightX = (isSmallTarget ? max(rightPt, cursorXPt) : cursorXPt) + 10
            let baseLeftX = (isSmallTarget ? min(leftPt, cursorXPt) : cursorXPt) - vSize.width - 10
            var labelX = (baseRightX + vSize.width <= bounds.maxX - 8) ? baseRightX : baseLeftX
            var labelY = (topPt + bottomPt) / 2 - vSize.height / 2

            if let hRect = drawnHorizontalRect {
                let candidate = CGRect(origin: CGPoint(x: labelX, y: labelY), size: vSize)
                if hRect.insetBy(dx: -4, dy: -4).intersects(candidate) {
                    let pushedRightX = max(baseRightX, hRect.maxX + 8)
                    let pushedLeftX = min(baseLeftX, hRect.minX - vSize.width - 8)
                    if pushedRightX + vSize.width <= bounds.maxX - 8 {
                        labelX = pushedRightX
                    } else if pushedLeftX >= bounds.minX + 8 {
                        labelX = pushedLeftX
                    } else {
                        let belowY = max(bottomPt, hRect.maxY) + 8
                        if belowY + vSize.height <= bounds.maxY - 52 {
                            labelY = belowY
                        } else {
                            labelY = max(bounds.minY + 8, hRect.minY - vSize.height - 8)
                        }
                    }
                }
            }

            _ = OverlayDrawingHelpers.drawPillBadge(
                text: label,
                at: CGPoint(x: labelX, y: labelY),
                in: context,
                fontSize: 11.5,
                backgroundColor: accent.withAlphaComponent(0.92),
                textColor: .white,
                borderColor: NSColor.white.withAlphaComponent(0.35),
                paddingX: 7,
                paddingY: 3,
                clampBounds: bounds
            )
        }

        // Bottom shortcut hint (flips to top when cursor approaches bottom edge)
        let hint = L10n.tr("capture_hud.ruler.hint", coord.unit.shortLabel)
        let pillWidth = OverlayDrawingHelpers.measurePillBadgeSize(text: hint, fontSize: 11.5).width
        let hintY = (cursorYPt > bounds.height - 84) ? 18 : (bounds.height - 44)
        _ = OverlayDrawingHelpers.drawPillBadge(
            text: hint,
            at: CGPoint(x: max(12, (bounds.width - pillWidth) / 2), y: hintY),
            in: context,
            fontSize: 11.5,
            clampBounds: bounds
        )
    }

    private func drawRulerLine(
        from start: CGPoint,
        to end: CGPoint,
        capHalf: CGFloat,
        isHorizontal: Bool,
        accent: NSColor,
        in context: CGContext
    ) {
        context.saveGState()
        // Outer white halo for contrast on dark UI
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.65).cgColor)
        context.setLineWidth(3.0)
        context.move(to: start)
        context.addLine(to: end)
        context.strokePath()

        // Crisp accent line
        context.setStrokeColor(accent.cgColor)
        context.setLineWidth(1.5)
        context.move(to: start)
        context.addLine(to: end)

        // End T-caps
        if isHorizontal {
            context.move(to: CGPoint(x: start.x, y: start.y - capHalf))
            context.addLine(to: CGPoint(x: start.x, y: start.y + capHalf))
            context.move(to: CGPoint(x: end.x, y: end.y - capHalf))
            context.addLine(to: CGPoint(x: end.x, y: end.y + capHalf))
        } else {
            context.move(to: CGPoint(x: start.x - capHalf, y: start.y))
            context.addLine(to: CGPoint(x: start.x + capHalf, y: start.y))
            context.move(to: CGPoint(x: end.x - capHalf, y: end.y))
            context.addLine(to: CGPoint(x: end.x + capHalf, y: end.y))
        }
        context.strokePath()
        context.restoreGState()
    }
}
