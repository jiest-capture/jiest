import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Interactive multi-monitor Screen Color Picker overlay (SPEC §3.2).
/// Displays a floating circular magnifying loupe following the cursor with a 15×15 pixel grid,
/// highlighted center pixel reticle, and live formatted `BSColor` readout (`HEX`, `RGB`, `HSL`,
/// `OKLCH`, `SwiftUI`, etc.). Click picks and returns `ColorSample`; `F` cycles color format;
/// `Esc` or Right-click cancels.
@MainActor
internal final class ColorPickerOverlayCoordinator {
    private struct DisplayLayer {
        let display: DisplayInfo
        let image: CGImage
        let window: CaptureOverlayWindow
        let view: ColorPickerOverlayView
    }

    private let primaryDisplayHeight: CGFloat
    private var layers: [DisplayLayer] = []
    private(set) var cursorQuartz: CGPoint
    private(set) var format: ColorCopyFormat

    private let escapeKeyMonitor = EscapeKeyMonitor()
    private var localMonitor: Any?
    private var globalMouseMonitor: Any?
    private var previousFrontmostApp: NSRunningApplication?
    private var didPushCursor: Bool = false
    private var continuation: CheckedContinuation<ColorSample?, Never>?
    private var isFinished: Bool = false

    init(
        displaySnapshots: [(display: DisplayInfo, image: CGImage)],
        primaryDisplayHeight: CGFloat,
        initialMouseQuartz: CGPoint,
        format: ColorCopyFormat
    ) {
        self.primaryDisplayHeight = primaryDisplayHeight
        self.cursorQuartz = initialMouseQuartz
        self.format = format

        for snapshot in displaySnapshots {
            let appKitFrame = CaptureCoordinateConverter.quartzToAppKit(
                rect: snapshot.display.frame,
                primaryDisplayHeight: primaryDisplayHeight
            )
            let localBounds = CGRect(origin: .zero, size: appKitFrame.size)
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

            let view = ColorPickerOverlayView(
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
                    window: overlayWindow,
                    view: view
                )
            )
        }
    }

    func run() async -> ColorSample? {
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
            let sample = sampleAtCurrentCursor()
            complete(with: sample)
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
        if code == kVK_Escape {
            complete(with: nil)
            return true
        }
        if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
            complete(with: sampleAtCurrentCursor())
            return true
        }
        if code == kVK_ANSI_F && !event.isARepeat {
            cycleFormat()
            refreshAll()
            return true
        }
        return false
    }

    private func cycleFormat() {
        let all = ColorCopyFormat.allCases
        guard let idx = all.firstIndex(of: format) else { return }
        format = all[(idx + 1) % all.count]
    }

    private func sampleAtCurrentCursor() -> ColorSample? {
        guard let layer = layers.first(where: { $0.display.frame.contains(cursorQuartz) }) ?? layers.first else {
            return nil
        }
        let imgSize = CGSize(width: layer.image.width, height: layer.image.height)
        guard let pixelPt = CaptureCoordinateConverter.quartzPointToPixelPoint(
            cursorQuartz,
            inDisplayFrame: layer.display.frame,
            imagePixelSize: imgSize
        ) else {
            return nil
        }
        let px = Int(pixelPt.x)
        let py = Int(pixelPt.y)
        let color = CapturePixelBuffer.sampleSinglePixel(from: layer.image, x: px, y: py) ?? .black
        return ColorSample(color: color, location: cursorQuartz, format: format)
    }

    private func refreshAll() {
        for layer in layers {
            layer.view.needsDisplay = true
        }
    }

    private func complete(with sample: ColorSample?) {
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
        cont?.resume(returning: sample)
    }
}

@MainActor
private final class ColorPickerOverlayView: NSView {
    weak var coordinator: ColorPickerOverlayCoordinator?

    private let display: DisplayInfo
    private let image: CGImage
    private var trackingArea: NSTrackingArea?

    init(
        frame: CGRect,
        display: DisplayInfo,
        image: CGImage
    ) {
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

        guard display.frame.contains(coord.cursorQuartz) else { return }

        let localCursor = CGPoint(
            x: coord.cursorQuartz.x - display.frame.minX,
            y: coord.cursorQuartz.y - display.frame.minY
        )

        OverlayDrawingHelpers.drawMagnifyingLoupe(
            in: context,
            viewBounds: bounds,
            cursorViewPoint: localCursor,
            displayImage: image,
            pixelBuffer: nil,
            displayFrame: display.frame,
            colorFormat: coord.format,
            loupeDiameter: 152,
            gridCells: 15,
            extraHint: "\(coord.format.displayName)"
        )

        let hint = L10n.tr("capture_hud.color_picker.hint", coord.format.displayName)
        let pillWidth = OverlayDrawingHelpers.measurePillBadgeSize(text: hint, fontSize: 11.5).width
        let hintY = (localCursor.y > bounds.height - 96) ? 18 : (bounds.height - 44)
        _ = OverlayDrawingHelpers.drawPillBadge(
            text: hint,
            at: CGPoint(x: max(12, (bounds.width - pillWidth) / 2), y: hintY),
            in: context,
            fontSize: 11.5,
            clampBounds: bounds
        )
    }
}
