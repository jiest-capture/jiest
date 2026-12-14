import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Centered Clip View

/// Custom `NSClipView` that keeps the zoomed canvas centered whenever smaller than the scroll viewport.
final class CenteredCanvasClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        guard let documentView else { return constrained }
        let docFrame = documentView.frame

        if constrained.width > docFrame.width {
            constrained.origin.x = -((constrained.width - docFrame.width) * 0.5).rounded()
        }
        if constrained.height > docFrame.height {
            constrained.origin.y = -((constrained.height - docFrame.height) * 0.5).rounded()
        }
        return constrained
    }
}

// MARK: - Interactive Handle Kinds

private enum CanvasHandle: Equatable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    case lineStart, lineEnd
    case arrowControl
    case counterNub
    case magnifierSource
    case magnifierCallout
    case magnifierRadius
}

private enum DragMode {
    case none
    case pan(lastWindowPoint: CGPoint)
    case drawNew(startDocPoint: CGPoint, currentPoints: [CGPoint])
    case selectMarquee(anchorDocPoint: CGPoint)
    case selectAnnotationsMarquee(anchorDocPoint: CGPoint, additive: Bool)
    case moveAnnotation(
        originalAnnotations: [UUID: Annotation],
        startDocPoint: CGPoint
    )
    case moveSelectionRect(originalRect: CGRect, startDocPoint: CGPoint)
    case resizeSelectionRect(handle: CanvasHandle, originalRect: CGRect)
    case dragHandle(
        annotationID: UUID,
        handle: CanvasHandle,
        originalAnnotation: Annotation
    )
}

private enum LiveRulerMode: Equatable {
    case none
    case vertical
    case horizontal
    case both
}

// MARK: - Container Scroll View

/// Viewport-pinned minimap overlay fixed to the top-right corner of `CanvasContainerScrollView`.
final class CanvasMinimapOverlayView: NSView {
    static let cardPadding: CGFloat = 4.0
    static let viewportInset: CGFloat = 12.0

    weak var scrollView: CanvasContainerScrollView?
    private(set) var renderedImageRect: CGRect = .zero

    override var isFlipped: Bool { true }

    static func computeLayout(
        imagePixelSize: CGSize,
        maxCardWidth: CGFloat = BSTheme.minimapMaxWidth,
        maxCardHeight: CGFloat = BSTheme.minimapMaxHeight,
        padding: CGFloat = cardPadding
    ) -> (cardSize: CGSize, imageRect: CGRect) {
        let imageW = max(1.0, imagePixelSize.width)
        let imageH = max(1.0, imagePixelSize.height)
        let maxContentW = max(1.0, maxCardWidth - padding * 2.0)
        let maxContentH = max(1.0, maxCardHeight - padding * 2.0)
        let scale = min(maxContentW / imageW, maxContentH / imageH)
        let fittedW = imageW * scale
        let fittedH = imageH * scale
        let cardSize = CGSize(
            width: min(maxCardWidth, ceil(fittedW + padding * 2.0 - 0.0001)),
            height: min(maxCardHeight, ceil(fittedH + padding * 2.0 - 0.0001))
        )
        let imageRect = CGRect(
            x: (cardSize.width - fittedW) * 0.5,
            y: (cardSize.height - fittedH) * 0.5,
            width: fittedW,
            height: fittedH
        )
        return (cardSize, imageRect)
    }

    func updateImageRect(_ rect: CGRect) {
        renderedImageRect = rect
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let scrollView,
              let image = scrollView.canvasView.minimapCompositeImage else { return }

        let cardBounds = bounds
        let imageRect = renderedImageRect.isEmpty
            ? Self.computeLayout(imagePixelSize: CGSize(width: image.width, height: image.height)).imageRect
            : renderedImageRect

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.58).cgColor)
        ctx.addPath(CGPath(roundedRect: cardBounds, cornerWidth: 8, cornerHeight: 8, transform: nil))
        ctx.fillPath()

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(CGPath(roundedRect: cardBounds.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 8, cornerHeight: 8, transform: nil))
        ctx.strokePath()

        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.addPath(CGPath(roundedRect: imageRect, cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.clip()
        ctx.translateBy(x: imageRect.minX, y: imageRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: imageRect.size))
        ctx.restoreGState()

        let clip = scrollView.contentView.bounds
        let docImageFrame = scrollView.canvasView.compositeImageFrameInView
        if docImageFrame.width > 0, docImageFrame.height > 0 {
            let visibleInImage = clip.intersection(docImageFrame)
            let normX = min(1.0, max(0.0, (visibleInImage.minX - docImageFrame.minX) / docImageFrame.width))
            let normY = min(1.0, max(0.0, (visibleInImage.minY - docImageFrame.minY) / docImageFrame.height))
            let normW = min(1.0, max(0.0, visibleInImage.width / docImageFrame.width))
            let normH = min(1.0, max(0.0, visibleInImage.height / docImageFrame.height))

            let indicatorW = min(imageRect.width, max(8.0, normW * imageRect.width))
            let indicatorH = min(imageRect.height, max(8.0, normH * imageRect.height))
            let rawX = imageRect.minX + normX * imageRect.width
            let rawY = imageRect.minY + normY * imageRect.height
            let indicator = CGRect(
                x: min(imageRect.maxX - indicatorW, max(imageRect.minX, rawX)),
                y: min(imageRect.maxY - indicatorH, max(imageRect.minY, rawY)),
                width: indicatorW,
                height: indicatorH
            )
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.12).cgColor)
            ctx.fill(indicator)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(indicator)
        }
        ctx.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {
        scrollToMinimapPoint(convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        scrollToMinimapPoint(convert(event.locationInWindow, from: nil))
    }

    private func scrollToMinimapPoint(_ pt: CGPoint) {
        guard let scrollView else { return }
        let imageRect = renderedImageRect
        guard imageRect.width > 0, imageRect.height > 0 else { return }
        let fx = min(1.0, max(0.0, (pt.x - imageRect.minX) / imageRect.width))
        let fy = min(1.0, max(0.0, (pt.y - imageRect.minY) / imageRect.height))

        let clip = scrollView.contentView
        let docImageFrame = scrollView.canvasView.compositeImageFrameInView
        let targetCenterX = docImageFrame.minX + fx * docImageFrame.width
        let targetCenterY = docImageFrame.minY + fy * docImageFrame.height
        let desiredOrigin = CGPoint(
            x: targetCenterX - clip.bounds.width * 0.5,
            y: targetCenterY - clip.bounds.height * 0.5
        )
        let constrained = clip.constrainBoundsRect(CGRect(origin: desiredOrigin, size: clip.bounds.size)).origin
        clip.setBoundsOrigin(constrained)
        scrollView.reflectScrolledClipView(clip)
        needsDisplay = true
    }
}

/// Top-level `NSView` returned by `CanvasSessionProviding.makeCanvasView(for:)`.
final class CanvasContainerScrollView: NSScrollView {
    let canvasView: InteractiveCanvasView
    let minimapOverlayView: CanvasMinimapOverlayView
    private var isApplyingInitialFitLayout = false

    init(session: CanvasSession, renderer: CanvasRenderer) {
        self.canvasView = InteractiveCanvasView(session: session, renderer: renderer)
        self.minimapOverlayView = CanvasMinimapOverlayView(frame: .zero)
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))

        let clipView = CenteredCanvasClipView()
        clipView.drawsBackground = true
        clipView.backgroundColor = NSColor.controlBackgroundColor
        clipView.postsBoundsChangedNotifications = true
        self.contentView = clipView

        self.documentView = canvasView
        self.hasVerticalScroller = true
        self.hasHorizontalScroller = true
        self.autohidesScrollers = true
        self.borderType = .noBorder
        self.allowsMagnification = false
        self.drawsBackground = true
        self.backgroundColor = NSColor.windowBackgroundColor

        minimapOverlayView.scrollView = self
        minimapOverlayView.isHidden = true
        addSubview(minimapOverlayView)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClipBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )

        canvasView.containerScrollView = self
        canvasView.onCompositeImageUpdated = { [weak self] in
            self?.updateMinimapOverlayLayout()
        }
        canvasView.refreshFromSession(invalidateRenderCache: true)
        updateMinimapOverlayLayout()
    }

    @objc private func handleClipBoundsDidChange(_ notification: Notification) {
        minimapOverlayView.needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        window?.makeFirstResponder(canvasView) ?? false
    }

    func scheduleInitialFitIfOversized() {
        canvasView.armInitialFitIfOversized()
        needsLayout = true
    }

    func updateMinimapOverlayLayout() {
        guard canvasView.shouldShowMinimap,
              let image = canvasView.minimapCompositeImage else {
            minimapOverlayView.isHidden = true
            return
        }
        let layout = CanvasMinimapOverlayView.computeLayout(
            imagePixelSize: CGSize(width: image.width, height: image.height),
            maxCardWidth: BSTheme.minimapMaxWidth,
            maxCardHeight: BSTheme.minimapMaxHeight
        )
        let inset = CanvasMinimapOverlayView.viewportInset
        let cardSize = layout.cardSize
        let originX = max(inset, bounds.width - cardSize.width - inset)
        let originY = isFlipped ? inset : max(inset, bounds.height - cardSize.height - inset)
        minimapOverlayView.frame = CGRect(
            x: originX.rounded(),
            y: originY.rounded(),
            width: cardSize.width,
            height: cardSize.height
        )
        minimapOverlayView.updateImageRect(layout.imageRect)
        minimapOverlayView.isHidden = false
        minimapOverlayView.needsDisplay = true
    }

    override func layout() {
        super.layout()
        guard !isApplyingInitialFitLayout else { return }
        isApplyingInitialFitLayout = true
        defer { isApplyingInitialFitLayout = false }
        let didApplyInitialFit = canvasView.applyInitialFitIfNeeded()
        canvasView.updateDocumentFrameIfNeeded()
        if didApplyInitialFit {
            super.layout()
            canvasView.centerCanvasInClipView()
        }
        updateMinimapOverlayLayout()
    }

    override func magnify(with event: NSEvent) {
        canvasView.handleMagnifyGesture(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        canvasView.handleSmartMagnify(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        if canvasView.handleScrollWheelZoomIfNeeded(with: event) {
            return
        }
        super.scrollWheel(with: event)
    }
}

// MARK: - Interactive Retina Canvas View

final class InteractiveCanvasView: NSView, NSTextViewDelegate {
    let session: CanvasSession
    let renderer: CanvasRenderer
    weak var containerScrollView: NSScrollView?
    var onCompositeImageUpdated: (@MainActor () -> Void)?

    var shouldShowMinimap: Bool {
        session.document.pixelSize.height >= 1800 && cachedCompositeImage != nil
    }

    var minimapCompositeImage: CGImage? {
        cachedCompositeImage
    }

    var compositeImageFrameInView: CGRect {
        let compSize = renderedCompositePixelSize
        let ppp = pointsPerPixel
        return CGRect(
            x: workspaceMargin,
            y: workspaceMargin,
            width: (compSize.width * ppp).rounded(),
            height: (compSize.height * ppp).rounded()
        )
    }

    private var cancellables: Set<AnyCancellable> = []
    private struct OrientedBaseCacheKey: Equatable {
        let baseImageID: ObjectIdentifier
        let cropRect: CGRect?
        let rotation: DocumentRotation
    }

    private var cachedCompositeImage: CGImage?
    private var cachedOrientedBaseImage: CGImage?
    private var cachedOrientedBaseKey: OrientedBaseCacheKey?
    private var cachedCardOriginInComposite: CGPoint = .zero
    private var cachedExtendedInsets: ExtendedCanvasInsets = .zero

    private let workspaceMargin: CGFloat = 28.0
    private var dragMode: DragMode = .none
    private var draftAnnotation: Annotation?
    private var activeSnapGuides: [SnapGuide] = []
    private var liveExcludedAnnotationIDs: Set<UUID> = []
    private var annotationMarqueeRect: CGRect?

    private var activeExcludedAnnotationIDs: Set<UUID> {
        var ids = liveExcludedAnnotationIDs
        if let editingID = editingTextAnnotationID {
            ids.insert(editingID)
        }
        return ids
    }

    // Live ruler & hover inspection
    private var liveRulerMode: LiveRulerMode = .none
    private var liveRulerBounds: CGRect?
    private var lastHoverDocPoint: CGPoint?
    private var isSpacePanHeld = false
    private var trackingAreaRef: NSTrackingArea?
    private var hoveredHandle: CanvasHandle?

    // Inline floating text editor
    private var inlineTextView: NSTextView?
    private var editingTextAnnotationID: UUID?
    private var editingTextDocOrigin: CGPoint = .zero
    private var editingTextDocBoxSize: CGSize?

    /// Exposes the currently active inline floating `NSTextView` (if any) for inspection and tests.
    var activeInlineTextView: NSTextView? { inlineTextView }

    // Trackpad pinch-to-zoom state & magnetic detents
    private var pinchRawZoom: CGFloat?
    private var pinchSnappedDetent: CGFloat?

    // Transient feedback badge inside canvas (e.g. color copied)
    private(set) var transientToastText: String?
    private var transientToastWorkItem: DispatchWorkItem?

    // Initial oversized auto-fit state
    private var needsInitialFitIfOversized = false
    private var isApplyingInitialFit = false
    private var hasUserModifiedZoom = false

    // Transient bottom-center zoom HUD pill (pinch / smart-magnify / wheel zoom)
    private(set) var transientZoomBadgeText: String?
    private var transientZoomBadgeWorkItem: DispatchWorkItem?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(session: CanvasSession, renderer: CanvasRenderer) {
        self.session = session
        self.renderer = renderer
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))

        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .onSetNeedsDisplay
        self.registerForDraggedTypes([.fileURL, .png, .tiff])

        bindSession()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func bindSession() {
        session.stateDidChange
            .sink { [weak self] in
                guard let self else { return }
                if !self.liveExcludedAnnotationIDs.isEmpty {
                    let nextInsets = self.renderer.computeExtendedCanvasInsets(for: self.session.document)
                    self.refreshFromSession(invalidateRenderCache: nextInsets != self.cachedExtendedInsets)
                } else {
                    self.refreshFromSession(invalidateRenderCache: true)
                }
            }
            .store(in: &cancellables)

        session.zoomDidChange
            .sink { [weak self] _ in
                guard let self else { return }
                if !self.isApplyingInitialFit {
                    self.hasUserModifiedZoom = true
                    self.needsInitialFitIfOversized = false
                }
                self.refreshFromSession(invalidateRenderCache: false)
            }
            .store(in: &cancellables)

        session.zoomCommandPublisher
            .sink { [weak self] cmd in
                self?.handleZoomCommand(cmd)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .jiestLanguageDidChange)
            .sink { [weak self] _ in
                self?.needsDisplay = true
            }
            .store(in: &cancellables)
    }

    // MARK: - Render Cache & Geometry Synchronization

    func refreshFromSession(invalidateRenderCache: Bool) {
        if invalidateRenderCache {
            rebuildRenderCache()
        }
        updateDocumentFrameIfNeeded()
        if inlineTextView != nil {
            syncInlineTextViewStyle()
        }
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    private func rebuildRenderCache() {
        let doc = session.document
        cachedExtendedInsets = renderer.computeExtendedCanvasInsets(for: doc)
        let orientedKey = OrientedBaseCacheKey(
            baseImageID: ObjectIdentifier(doc.baseImage),
            cropRect: doc.cropRect,
            rotation: doc.rotation
        )
        if cachedOrientedBaseKey != orientedKey || cachedOrientedBaseImage == nil {
            cachedOrientedBaseImage = try? session.makeOrientedBaseImage()
            cachedOrientedBaseKey = cachedOrientedBaseImage != nil ? orientedKey : nil
        }

        var renderDoc = doc
        renderDoc.extendedCanvas = cachedExtendedInsets
        let excludedIDs = activeExcludedAnnotationIDs

        if let output = try? renderer.renderDocumentWithLayout(
            renderDoc,
            includeBackdrop: doc.backdrop.isEnabled,
            downscaleTo1x: false,
            excludingAnnotationIDs: excludedIDs
        ) {
            cachedCompositeImage = output.image
            cachedCardOriginInComposite = output.contentOrigin
        } else {
            cachedCompositeImage = nil
            let scale = max(1.0, doc.scaleFactor)
            cachedCardOriginInComposite = CGPoint(
                x: (cachedExtendedInsets.left * scale).rounded(),
                y: (cachedExtendedInsets.top * scale).rounded()
            )
        }
        onCompositeImageUpdated?()
    }

    private var renderedCompositePixelSize: CGSize {
        if let img = cachedCompositeImage {
            return CGSize(width: CGFloat(img.width), height: CGFloat(img.height))
        }
        return session.document.pixelSize
    }

    /// View points per canonical document pixel.
    private var pointsPerPixel: CGFloat {
        let scale = max(1.0, session.document.scaleFactor)
        return session.zoomLevel / scale
    }

    func updateDocumentFrameIfNeeded() {
        let compSize = renderedCompositePixelSize
        let ppp = pointsPerPixel
        let desiredW = max(100, (compSize.width * ppp).rounded(.down) + workspaceMargin * 2)
        let desiredH = max(100, (compSize.height * ppp).rounded(.down) + workspaceMargin * 2)
        let newSize = CGSize(width: desiredW, height: desiredH)
        if abs(frame.width - newSize.width) > 0.01 || abs(frame.height - newSize.height) > 0.01 {
            setFrameSize(newSize)
            needsDisplay = true
        }
    }

    // MARK: - Canonical <-> View Coordinate Conversion

    func viewPoint(fromDocumentPoint docPoint: CGPoint) -> CGPoint {
        let ppp = pointsPerPixel
        let compX = docPoint.x + cachedCardOriginInComposite.x
        let compY = docPoint.y + cachedCardOriginInComposite.y
        return CGPoint(
            x: workspaceMargin + compX * ppp,
            y: workspaceMargin + compY * ppp
        )
    }

    func documentPoint(fromViewPoint viewPt: CGPoint) -> CGPoint {
        let ppp = max(pointsPerPixel, 0.0001)
        let compX = (viewPt.x - workspaceMargin) / ppp
        let compY = (viewPt.y - workspaceMargin) / ppp
        return CGPoint(
            x: compX - cachedCardOriginInComposite.x,
            y: compY - cachedCardOriginInComposite.y
        )
    }

    func viewRect(fromDocumentRect rect: CGRect) -> CGRect {
        let r = rect.standardized
        let tl = viewPoint(fromDocumentPoint: CGPoint(x: r.minX, y: r.minY))
        let br = viewPoint(fromDocumentPoint: CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)
    }

    func documentRect(fromViewRect rect: CGRect) -> CGRect {
        let r = rect.standardized
        let tl = documentPoint(fromViewPoint: CGPoint(x: r.minX, y: r.minY))
        let br = documentPoint(fromViewPoint: CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)
    }

    // MARK: - Zoom & Viewport Navigation

    func armInitialFitIfOversized() {
        if !hasUserModifiedZoom {
            needsInitialFitIfOversized = true
        }
    }

    @discardableResult
    func applyInitialFitIfNeeded() -> Bool {
        guard needsInitialFitIfOversized, !hasUserModifiedZoom else { return false }
        guard let scrollView = containerScrollView else { return false }
        let clipSize = scrollView.contentView.bounds.size
        let comp = renderedCompositePixelSize
        guard clipSize.width > workspaceMargin * 2 + 1,
              clipSize.height > workspaceMargin * 2 + 1,
              comp.width > 0,
              comp.height > 0 else {
            return false
        }

        needsInitialFitIfOversized = false
        let targetZoom = computeFitZoomLevel(allowUpscaling: false)
        if abs(session.zoomLevel - targetZoom) > 0.0005 {
            isApplyingInitialFit = true
            defer { isApplyingInitialFit = false }
            session.zoomLevel = targetZoom
        }
        updateDocumentFrameIfNeeded()
        centerCanvasInClipView()
        return true
    }

    func centerCanvasInClipView() {
        guard let scrollView = containerScrollView else { return }
        let clipView = scrollView.contentView
        let targetOrigin = clipView.constrainBoundsRect(
            NSRect(origin: .zero, size: clipView.bounds.size)
        ).origin
        clipView.setBoundsOrigin(targetOrigin)
        scrollView.reflectScrolledClipView(clipView)
    }

    func computeFitZoomLevel(allowUpscaling: Bool = true) -> CGFloat {
        guard let scrollView = containerScrollView else {
            return 1.0
        }
        let clipSize = scrollView.contentView.bounds.size
        let comp = renderedCompositePixelSize
        guard clipSize.width > 1, clipSize.height > 1, comp.width > 0, comp.height > 0 else {
            return 1.0
        }
        let safetyInset: CGFloat = 1.0
        let availW = max(100, clipSize.width - workspaceMargin * 2 - safetyInset)
        let availH = max(100, clipSize.height - workspaceMargin * 2 - safetyInset)
        let scale = max(1.0, session.document.scaleFactor)
        let pointW = max(1, comp.width / scale)
        let pointH = max(1, comp.height / scale)
        let rawFit = min(availW / pointW, availH / pointH)
        let flooredFit = floor(rawFit * 10_000.0) / 10_000.0
        let upperBound: CGFloat = allowUpscaling ? 16.0 : 1.0
        return min(max(flooredFit, 0.1), upperBound)
    }

    private func handleZoomCommand(_ command: CanvasZoomCommand) {
        switch command {
        case .zoomToFit:
            let fitZoom = computeFitZoomLevel()
            session.zoomLevel = fitZoom
            updateDocumentFrameIfNeeded()
            centerCanvasInClipView()
            flashZoomHUD(for: fitZoom, isFitSnap: true)
        case .zoomToActualSize:
            session.zoomLevel = 1.0
            updateDocumentFrameIfNeeded()
            flashZoomHUD(for: 1.0)
        case .zoomToRect(let docRect):
            guard let scrollView = containerScrollView else { return }
            let r = docRect.standardized
            guard r.width > 1 && r.height > 1 else { return }
            let availW = max(80, scrollView.contentView.bounds.width - 48)
            let availH = max(80, scrollView.contentView.bounds.height - 48)
            let scale = max(1.0, session.document.scaleFactor)
            let targetZoom = min(availW / (r.width / scale), availH / (r.height / scale))
            let clamped = min(max(targetZoom, 0.1), 16.0)
            session.zoomLevel = clamped
            updateDocumentFrameIfNeeded()
            scrollDocumentPointToCenter(CGPoint(x: r.midX, y: r.midY))
            flashZoomHUD(for: clamped)
        case .zoomToPoint(let docPoint, let zoom):
            let clamped = min(max(zoom, 0.1), 16.0)
            session.zoomLevel = clamped
            updateDocumentFrameIfNeeded()
            scrollDocumentPointToCenter(docPoint)
            flashZoomHUD(for: clamped)
        case .setZoom(let zoom):
            updateDocumentFrameIfNeeded()
            flashZoomHUD(for: min(max(zoom, 0.1), 16.0))
        }
    }

    private func scrollDocumentPointToCenter(_ docPoint: CGPoint) {
        guard let clipView = containerScrollView?.contentView else { return }
        let vp = viewPoint(fromDocumentPoint: docPoint)
        let clipBounds = clipView.bounds
        let targetOrigin = CGPoint(
            x: vp.x - clipBounds.width * 0.5,
            y: vp.y - clipBounds.height * 0.5
        )
        let constrained = clipView.constrainBoundsRect(CGRect(origin: targetOrigin, size: clipBounds.size))
        clipView.setBoundsOrigin(constrained.origin)
        containerScrollView?.reflectScrolledClipView(clipView)
    }

    func zoomCentered(around viewPt: CGPoint, newZoom: CGFloat, showZoomBadge: Bool = false, isFitSnap: Bool = false) {
        let clamped = min(max(newZoom, 0.1), 16.0)
        guard abs(clamped - session.zoomLevel) > 0.0005 else {
            if showZoomBadge {
                flashZoomHUD(for: clamped, isFitSnap: isFitSnap)
            }
            return
        }
        let anchorDocPt = documentPoint(fromViewPoint: viewPt)
        let clipView = containerScrollView?.contentView
        let oldVisibleOrigin = clipView?.bounds.origin ?? .zero
        let offsetInClip = CGPoint(x: viewPt.x - oldVisibleOrigin.x, y: viewPt.y - oldVisibleOrigin.y)

        session.zoomLevel = clamped
        updateDocumentFrameIfNeeded()

        if let clipView {
            let newViewPt = viewPoint(fromDocumentPoint: anchorDocPt)
            let targetOrigin = CGPoint(x: newViewPt.x - offsetInClip.x, y: newViewPt.y - offsetInClip.y)
            let constrained = clipView.constrainBoundsRect(CGRect(origin: targetOrigin, size: clipView.bounds.size))
            clipView.setBoundsOrigin(constrained.origin)
            containerScrollView?.reflectScrolledClipView(clipView)
        }

        if inlineTextView != nil {
            syncInlineTextViewStyle()
        }
        if showZoomBadge {
            flashZoomHUD(for: clamped, isFitSnap: isFitSnap)
        }
        needsDisplay = true
    }

    func handleMagnifyGesture(with event: NSEvent) {
        applyPinchMagnification(
            event.magnification,
            phase: event.phase,
            windowLocation: event.locationInWindow
        )
    }

    /// Drives trackpad two-finger pinch-to-zoom with cursor anchoring, magnetic detents (`100%` & `Fit`), and HUD feedback.
    func applyPinchMagnification(_ magnification: CGFloat, phase: NSEvent.Phase, windowLocation: CGPoint) {
        if phase == .began || pinchRawZoom == nil {
            pinchRawZoom = session.zoomLevel
            pinchSnappedDetent = nil
        }

        let factor = max(0.5, min(2.0, 1.0 + magnification))
        let nextRaw = min(max((pinchRawZoom ?? session.zoomLevel) * factor, 0.1), 16.0)
        pinchRawZoom = nextRaw

        let fitZoom = computeFitZoomLevel()
        var detents: [(zoom: CGFloat, isFit: Bool)] = [(1.0, false)]
        if abs(fitZoom - 1.0) >= 0.04 {
            detents.append((fitZoom, true))
        }

        var displayZoom = nextRaw
        var snappedFit = false
        var matchedDetent: CGFloat?
        for candidate in detents {
            if abs(nextRaw - candidate.zoom) / max(candidate.zoom, 0.1) <= 0.035 {
                displayZoom = candidate.zoom
                snappedFit = candidate.isFit
                matchedDetent = candidate.zoom
                break
            }
        }

        if let matched = matchedDetent {
            if pinchSnappedDetent == nil || abs((pinchSnappedDetent ?? 0) - matched) > 0.001 {
                pinchSnappedDetent = matched
                if window != nil {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
        } else {
            pinchSnappedDetent = nil
        }

        let viewPt = convert(windowLocation, from: nil)
        zoomCentered(around: viewPt, newZoom: displayZoom, showZoomBadge: true, isFitSnap: snappedFit)

        if phase == .ended || phase == .cancelled {
            pinchRawZoom = nil
            pinchSnappedDetent = nil
        }
    }

    func handleSmartMagnify(with event: NSEvent) {
        performSmartMagnify(atWindowLocation: event.locationInWindow)
    }

    /// Trackpad two-finger double-tap smart zoom toggling between Fit and 100% (or 200% if already fitting at >= 95%).
    func performSmartMagnify(atWindowLocation windowLocation: CGPoint) {
        let fitZoom = computeFitZoomLevel()
        let isNearFit = abs(session.zoomLevel - fitZoom) / max(fitZoom, 0.1) <= 0.05
        let viewPt = convert(windowLocation, from: nil)

        if isNearFit {
            let targetZoom: CGFloat = (fitZoom < 0.95) ? 1.0 : 2.0
            zoomCentered(around: viewPt, newZoom: targetZoom, showZoomBadge: true, isFitSnap: false)
        } else {
            session.zoomLevel = fitZoom
            updateDocumentFrameIfNeeded()
            if let clipView = containerScrollView?.contentView {
                let constrained = clipView.constrainBoundsRect(clipView.bounds)
                clipView.setBoundsOrigin(constrained.origin)
                containerScrollView?.reflectScrolledClipView(clipView)
            }
            flashZoomHUD(for: fitZoom, isFitSnap: true)
            needsDisplay = true
        }
    }

    @discardableResult
    func handleScrollWheelZoomIfNeeded(with event: NSEvent) -> Bool {
        let wantsWheelZoom = event.modifierFlags.contains(.command) || (!event.hasPreciseScrollingDeltas && abs(event.scrollingDeltaY) > 0)
        guard wantsWheelZoom else { return false }
        let reverse = session.preferencesStore?.preferences.reverseMouseWheelZoom ?? false
        let rawDelta = event.scrollingDeltaY * (reverse ? -1.0 : 1.0)
        let factor = 1.0 + (rawDelta * 0.025)
        let vp = convert(event.locationInWindow, from: nil)
        zoomCentered(around: vp, newZoom: session.zoomLevel * max(0.5, min(1.5, factor)), showZoomBadge: true)
        return true
    }

    // MARK: - Tracking Area & Cursors

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(visibleRect, cursor: cursorForActiveTool())
    }

    private func cursorForActiveTool() -> NSCursor {
        if isSpacePanHeld {
            return .openHand
        }
        switch session.activeTool {
        case .select:
            return .arrow
        case .text:
            return .iBeam
        case .arrow, .line, .rectangle, .oval, .freehand, .highlighter, .conceal,
             .spotlight, .counter, .magnifier, .ruler, .crop, .ocr, .colorSample, .imageOverlay,
             .callout, .keycap, .watermark, .polyline:
            return .crosshair
        }
    }

    private func cursorForHandle(_ handle: CanvasHandle) -> NSCursor {
        switch handle {
        case .left, .right:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        case .topLeft, .bottomRight:
            return Self.nwseResizeCursor
        case .topRight, .bottomLeft:
            return Self.neswResizeCursor
        case .lineStart, .lineEnd, .arrowControl, .counterNub,
             .magnifierSource, .magnifierCallout, .magnifierRadius:
            return .openHand
        }
    }

    private static let nwseResizeCursor: NSCursor = {
        if #available(macOS 15.0, *) {
            return NSCursor.frameResize(position: .topLeft, directions: .all)
        }
        return makeDiagonalResizeCursor(nwse: true)
    }()

    private static let neswResizeCursor: NSCursor = {
        if #available(macOS 15.0, *) {
            return NSCursor.frameResize(position: .topRight, directions: .all)
        }
        return makeDiagonalResizeCursor(nwse: false)
    }()

    private static func makeDiagonalResizeCursor(nwse: Bool) -> NSCursor {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.translateBy(x: size.width * 0.5, y: size.height * 0.5)
            ctx.rotate(by: nwse ? (.pi / 4.0) : (-.pi / 4.0))

            let path = CGMutablePath()
            path.move(to: CGPoint(x: -6.5, y: 0))
            path.addLine(to: CGPoint(x: -3.0, y: -3.2))
            path.addLine(to: CGPoint(x: -3.0, y: -1.1))
            path.addLine(to: CGPoint(x: 3.0, y: -1.1))
            path.addLine(to: CGPoint(x: 3.0, y: -3.2))
            path.addLine(to: CGPoint(x: 6.5, y: 0))
            path.addLine(to: CGPoint(x: 3.0, y: 3.2))
            path.addLine(to: CGPoint(x: 3.0, y: 1.1))
            path.addLine(to: CGPoint(x: -3.0, y: 1.1))
            path.addLine(to: CGPoint(x: -3.0, y: 3.2))
            path.closeSubpath()

            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(2.0)
            ctx.setLineJoin(.round)
            ctx.addPath(path)
            ctx.strokePath()

            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            return true
        }
        return NSCursor(image: img, hotSpot: NSPoint(x: 9, y: 9))
    }

    private func updateCursorForHover(at viewPt: CGPoint) {
        guard !isSpacePanHeld, inlineTextView == nil else { return }
        if case .none = dragMode {
            let hitHandle = hitTestHandle(at: viewPt)?.handle
            if hitHandle != hoveredHandle {
                hoveredHandle = hitHandle
                if let hitHandle {
                    cursorForHandle(hitHandle).set()
                } else {
                    cursorForActiveTool().set()
                }
            }
        }
    }

    // MARK: - Drawing (High-DPI Retina)

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let compSize = renderedCompositePixelSize
        let ppp = pointsPerPixel
        let imageFrame = CGRect(
            x: workspaceMargin,
            y: workspaceMargin,
            width: (compSize.width * ppp).rounded(),
            height: (compSize.height * ppp).rounded()
        )

        // 1. Subtle checkerboard under transparent regions / extended canvas
        drawCheckerboard(in: imageFrame, ctx: ctx)

        // 2. Subtle card drop shadow around canvas frame (when backdrop is off)
        if !session.document.backdrop.isEnabled {
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -2),
                blur: 8,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.22)
            )
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.01))
            ctx.fill(imageFrame)
            ctx.restoreGState()
        }

        // 3. Draw cached rendered composite upright
        if let composite = cachedCompositeImage {
            ctx.saveGState()
            ctx.interpolationQuality = session.zoomLevel >= 4.0 ? .none : .high
            ctx.translateBy(x: imageFrame.minX, y: imageFrame.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(composite, in: CGRect(origin: .zero, size: imageFrame.size))
            ctx.restoreGState()
        }

        // 3b. Live vector rendering for actively dragged/resized annotations excluded from cachedCompositeImage
        if !liveExcludedAnnotationIDs.isEmpty {
            let liveAnnotations = session.document.annotations
                .filter { liveExcludedAnnotationIDs.contains($0.id) && $0.id != editingTextAnnotationID }
                .sorted { $0.zIndex < $1.zIndex }
            if !liveAnnotations.isEmpty {
                ctx.saveGState()
                let originView = viewPoint(fromDocumentPoint: .zero)
                ctx.translateBy(x: originView.x, y: originView.y)
                ctx.scaleBy(x: ppp, y: ppp)
                for ann in liveAnnotations {
                    renderer.annotationRenderer.drawSingleAnnotation(
                        ann,
                        in: ctx,
                        scaleFactor: session.document.scaleFactor,
                        originOffset: .zero,
                        sourceImageForMagnifier: cachedOrientedBaseImage
                    )
                }
                ctx.restoreGState()
            }
        }

        // 4. Draft in-progress annotation preview (60fps without re-rendering full document)
        if let draft = draftAnnotation {
            ctx.saveGState()
            let originView = viewPoint(fromDocumentPoint: .zero)
            ctx.translateBy(x: originView.x, y: originView.y)
            ctx.scaleBy(x: ppp, y: ppp)
            renderer.annotationRenderer.drawSingleAnnotation(
                draft,
                in: ctx,
                scaleFactor: session.document.scaleFactor,
                originOffset: .zero,
                sourceImageForMagnifier: cachedOrientedBaseImage
            )
            ctx.restoreGState()

            if case .conceal(let r, let mode, _, _) = draft.kind,
               mode == .mosaic,
               (r.width > 4 || r.height > 4) {
                let vr = viewRect(fromDocumentRect: r)
                let label = L10n.tr("canvas.badge.mosaic_granularity", draft.style.mosaicGranularity)
                drawPillLabel(
                    label,
                    center: CGPoint(x: vr.midX, y: max(16, vr.minY - 14)),
                    bg: CGColor(srgbRed: 0.10, green: 0.10, blue: 0.13, alpha: 0.88),
                    ctx: ctx
                )
            }
        }

        // 4b. Live dashed boundary & granularity badge while resizing an existing mosaic annotation
        if case .dragHandle(let annID, _, _) = dragMode,
           let resizing = session.document.annotations.first(where: { $0.id == annID }),
           case .conceal(let r, let mode, let shape, _) = resizing.kind,
           mode == .mosaic {
            let vr = viewRect(fromDocumentRect: r)
            let outlinePath: CGPath = (shape == .oval) ? CGPath(ellipseIn: vr, transform: nil) : CGPath(rect: vr, transform: nil)
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.55))
            ctx.setLineWidth(1.8)
            ctx.addPath(outlinePath)
            ctx.strokePath()
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
            ctx.setLineWidth(1.2)
            ctx.setLineDash(phase: 0, lengths: [5, 3])
            ctx.addPath(outlinePath)
            ctx.strokePath()
            ctx.restoreGState()

            let label = L10n.tr("canvas.badge.mosaic_granularity", resizing.style.mosaicGranularity)
            drawPillLabel(
                label,
                center: CGPoint(x: vr.midX, y: max(16, vr.minY - 14)),
                bg: CGColor(srgbRed: 0.10, green: 0.10, blue: 0.13, alpha: 0.88),
                ctx: ctx
            )
        }

        // 5. Pixel Grid at >= 400% zoom (SPEC §4.2)
        if session.zoomLevel >= 4.0 {
            drawPixelGrid(in: dirtyRect, imageFrame: imageFrame, ctx: ctx)
        }

        // 6. Active Selection Marquee + 8 Handles + Dimension Pill
        if let selRect = session.activeSelectionRect {
            drawSelectionMarquee(docRect: selRect, ctx: ctx)
        }

        // 6b. Multi-Annotation Marquee Selection Box
        if let marquee = annotationMarqueeRect, marquee.width > 1 || marquee.height > 1 {
            let vr = viewRect(fromDocumentRect: marquee)
            let accent = NSColor.controlAccentColor.cgColor
            ctx.saveGState()
            ctx.setFillColor(accent.copy(alpha: 0.12) ?? accent)
            ctx.fill(vr)
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.25)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(vr)
            ctx.restoreGState()
        }

        // 7. Selected Annotation Bounding Box & Interactive Handles
        drawSelectedAnnotationChrome(ctx: ctx)

        // 8. Live Snapping Alignment Guides
        if !activeSnapGuides.isEmpty {
            drawSnapGuides(activeSnapGuides, ctx: ctx)
        }

        // 9. Live Edge-Detecting Screen Pixel Ruler
        if liveRulerMode != .none, let hover = lastHoverDocPoint {
            drawLiveRulerOverlay(hoverDocPoint: hover, detectedBounds: liveRulerBounds, ctx: ctx)
        }

        // 10. Transient Toast Pill (e.g. "Copied #FF3B30")
        if let toast = transientToastText {
            drawTransientToast(toast, ctx: ctx)
        }

        // 11. Transient Zoom HUD Pill (bottom-center)
        if let zoomBadge = transientZoomBadgeText {
            drawTransientZoomBadge(zoomBadge, ctx: ctx)
        }
    }

    private func drawCheckerboard(in rect: CGRect, ctx: CGContext) {
        let cell: CGFloat = 10
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let lightTile = isDark
            ? CGColor(srgbRed: 0.19, green: 0.19, blue: 0.21, alpha: 1)
            : CGColor(srgbRed: 0.94, green: 0.94, blue: 0.96, alpha: 1)
        let darkTile = isDark
            ? CGColor(srgbRed: 0.145, green: 0.145, blue: 0.16, alpha: 1)
            : CGColor(srgbRed: 0.85, green: 0.85, blue: 0.88, alpha: 1)

        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.setFillColor(lightTile)
        ctx.fill(rect)
        ctx.setFillColor(darkTile)

        let cols = Int(ceil(rect.width / cell))
        let rows = Int(ceil(rect.height / cell))
        for r in 0..<rows {
            for c in 0..<cols where (r + c).isMultiple(of: 2) {
                ctx.fill(CGRect(
                    x: rect.minX + CGFloat(c) * cell,
                    y: rect.minY + CGFloat(r) * cell,
                    width: cell,
                    height: cell
                ))
            }
        }
        ctx.restoreGState()
    }

    private func drawPixelGrid(in dirtyRect: CGRect, imageFrame: CGRect, ctx: CGContext) {
        let pixelStep = pointsPerPixel
        guard pixelStep >= 2.0 else { return }
        let visible = dirtyRect.intersection(imageFrame)
        guard !visible.isEmpty else { return }

        ctx.saveGState()
        ctx.setStrokeColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.55, alpha: 0.24))
        ctx.setLineWidth(0.5)

        let startCol = max(0, Int(floor((visible.minX - imageFrame.minX) / pixelStep)))
        let endCol = Int(ceil((visible.maxX - imageFrame.minX) / pixelStep))
        let startRow = max(0, Int(floor((visible.minY - imageFrame.minY) / pixelStep)))
        let endRow = Int(ceil((visible.maxY - imageFrame.minY) / pixelStep))

        ctx.beginPath()
        for col in startCol...endCol {
            let x = imageFrame.minX + CGFloat(col) * pixelStep
            ctx.move(to: CGPoint(x: x, y: visible.minY))
            ctx.addLine(to: CGPoint(x: x, y: visible.maxY))
        }
        for row in startRow...endRow {
            let y = imageFrame.minY + CGFloat(row) * pixelStep
            ctx.move(to: CGPoint(x: visible.minX, y: y))
            ctx.addLine(to: CGPoint(x: visible.maxX, y: y))
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawSelectionMarquee(docRect: CGRect, ctx: CGContext) {
        let vr = viewRect(fromDocumentRect: docRect)
        let docFullView = viewRect(fromDocumentRect: CGRect(origin: .zero, size: session.document.pixelSize))

        // Subtle exterior dimming around selection marquee
        ctx.saveGState()
        let dimPath = CGMutablePath()
        dimPath.addRect(docFullView)
        dimPath.addRect(vr)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24))
        ctx.addPath(dimPath)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // Crisp double-contrast dashed border
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.65))
        ctx.setLineWidth(1.5)
        ctx.stroke(vr)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
        ctx.setLineWidth(1.2)
        ctx.setLineDash(phase: 0, lengths: [5, 4])
        ctx.stroke(vr)
        ctx.restoreGState()

        // 8 resize handles
        for (_, pt) in rectHandles(for: vr) {
            drawHandleCircle(at: pt, fill: .white, stroke: NSColor.controlAccentColor.cgColor, radius: 4.5, ctx: ctx)
        }

        // Dimension readout pill
        let scale = max(1.0, session.document.scaleFactor)
        let wVal = session.measurementUnit == .pixels ? Int(docRect.width.rounded()) : Int((docRect.width / scale).rounded())
        let hVal = session.measurementUnit == .pixels ? Int(docRect.height.rounded()) : Int((docRect.height / scale).rounded())
        let label = "\(wVal) × \(hVal) \(session.measurementUnit.shortLabel.lowercased())"
        drawPillLabel(label, center: CGPoint(x: vr.midX, y: max(16, vr.minY - 14)), bg: CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 0.85), ctx: ctx)
    }

    private func drawSelectedAnnotationChrome(ctx: CGContext) {
        let selectedIDs = session.selectedAnnotationIDs.isEmpty
            ? (session.selectedAnnotationID.map { Set([$0]) } ?? [])
            : session.selectedAnnotationIDs
        guard !selectedIDs.isEmpty else { return }

        let accent = NSColor.controlAccentColor.cgColor

        for ann in session.document.annotations where selectedIDs.contains(ann.id) && ann.id != editingTextAnnotationID {
            switch ann.kind {
            case .line(let s, let e), .ruler(let s, let e, _):
                drawHandleCircle(at: viewPoint(fromDocumentPoint: s), fill: .white, stroke: accent, radius: 5, ctx: ctx)
                drawHandleCircle(at: viewPoint(fromDocumentPoint: e), fill: .white, stroke: accent, radius: 5, ctx: ctx)
            case .arrow(let s, let e, let c):
                let vs = viewPoint(fromDocumentPoint: s)
                let ve = viewPoint(fromDocumentPoint: e)
                let midDoc = c.map { CanvasGeometry.quadraticBezierPoint(p0: s, p1: $0, p2: e, t: 0.5) }
                    ?? CGPoint(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5)
                let vm = viewPoint(fromDocumentPoint: midDoc)
                // Tail handle (`lineStart`): white circle with accent outline
                drawHandleCircle(at: vs, fill: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), stroke: accent, radius: 5, ctx: ctx)
                // Arrowhead tip handle (`lineEnd`): distinct accent-colored diamond with crisp white rim
                drawHandleDiamond(at: ve, fill: accent, stroke: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), radius: 6.5, ctx: ctx)
                // Distinct amber midpoint arch bend handle (`arrowControl`)
                drawHandleCircle(at: vm, fill: BSColor.annotationOrange.cgColor, stroke: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), radius: 5.5, ctx: ctx)
            case .counter(let pos, _, let angle, let visible):
                let vp = viewPoint(fromDocumentPoint: pos)
                let radiusDoc = max(ann.style.resolvedFontSize * 0.72, 14.0) * max(1.0, session.document.scaleFactor)
                let nubAngle = angle ?? 0
                let nubDist = visible ? radiusDoc * 1.62 : radiusDoc * 1.25
                let nubDoc = CGPoint(x: pos.x + cos(nubAngle) * nubDist, y: pos.y + sin(nubAngle) * nubDist)
                let vn = viewPoint(fromDocumentPoint: nubDoc)
                ctx.saveGState()
                ctx.setStrokeColor(accent)
                ctx.setLineWidth(1.0)
                ctx.setLineDash(phase: 0, lengths: [3, 3])
                ctx.beginPath()
                ctx.move(to: vp)
                ctx.addLine(to: vn)
                ctx.strokePath()
                ctx.restoreGState()
                drawHandleCircle(at: vn, fill: BSColor.annotationOrange.cgColor, stroke: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), radius: 5, ctx: ctx)
            case .magnifier(let srcCenter, _, let calloutCenter, let calloutRadius):
                let vSrc = viewPoint(fromDocumentPoint: srcCenter)
                let vCallout = viewPoint(fromDocumentPoint: calloutCenter)
                let vEdge = viewPoint(fromDocumentPoint: CGPoint(x: calloutCenter.x + calloutRadius, y: calloutCenter.y))
                if hypot(vCallout.x - vSrc.x, vCallout.y - vSrc.y) > 4.0 {
                    ctx.saveGState()
                    ctx.setStrokeColor(accent)
                    ctx.setLineWidth(1.0)
                    ctx.setLineDash(phase: 0, lengths: [3, 3])
                    ctx.beginPath()
                    ctx.move(to: vSrc)
                    ctx.addLine(to: vCallout)
                    ctx.strokePath()
                    ctx.restoreGState()
                }
                drawHandleCircle(at: vSrc, fill: BSColor.annotationOrange.cgColor, stroke: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), radius: 5, ctx: ctx)
                drawHandleDiamond(at: vCallout, fill: accent, stroke: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), radius: 5.5, ctx: ctx)
                drawHandleCircle(at: vEdge, fill: .white, stroke: accent, radius: 5, ctx: ctx)
            case .rectangle(let r), .oval(let r), .conceal(let r, _, _, _), .spotlight(let r, _), .imageOverlay(let r, _, _, _):
                let vr = viewRect(fromDocumentRect: r)
                drawBoundingSelectionBox(vr, accent: accent, showHandles: selectedIDs.count == 1, ctx: ctx)
            case .text:
                let box = CanvasGeometry.visualBoundingBox(for: ann, scaleFactor: session.document.scaleFactor)
                let vr = viewRect(fromDocumentRect: box)
                drawBoundingSelectionBox(vr, accent: accent, showHandles: selectedIDs.count == 1, ctx: ctx)
            case .callout(let r, let tailTip, _):
                let vr = viewRect(fromDocumentRect: r)
                drawBoundingSelectionBox(vr, accent: accent, showHandles: selectedIDs.count == 1, ctx: ctx)
                let vt = viewPoint(fromDocumentPoint: tailTip)
                drawHandleCircle(at: vt, fill: BSColor.annotationOrange.cgColor, stroke: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), radius: 5, ctx: ctx)
            case .polyline(let pts, _):
                for pt in pts {
                    drawHandleCircle(at: viewPoint(fromDocumentPoint: pt), fill: .white, stroke: accent, radius: 4.5, ctx: ctx)
                }
            case .keycap, .watermark:
                let box = CanvasGeometry.visualBoundingBox(for: ann, scaleFactor: session.document.scaleFactor)
                let vr = viewRect(fromDocumentRect: box)
                drawBoundingSelectionBox(vr, accent: accent, showHandles: false, ctx: ctx)
            case .freehand, .highlighter:
                let box = ann.boundingBox
                let vr = viewRect(fromDocumentRect: box)
                drawBoundingSelectionBox(vr, accent: accent, showHandles: selectedIDs.count == 1, ctx: ctx)
            }
        }
    }

    private func drawBoundingSelectionBox(_ vr: CGRect, accent: CGColor, showHandles: Bool, ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(1.25)
        ctx.stroke(vr)
        ctx.restoreGState()
        if showHandles {
            for (_, pt) in rectHandles(for: vr) {
                drawHandleCircle(at: pt, fill: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), stroke: accent, radius: 4.5, ctx: ctx)
            }
        }
    }

    private func drawHandleCircle(at pt: CGPoint, fill: CGColor, stroke: CGColor, radius: CGFloat, ctx: CGContext) {
        let rect = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 2, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
        ctx.setFillColor(fill)
        ctx.fillEllipse(in: rect)
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: rect)
        ctx.restoreGState()
    }

    private func drawHandleDiamond(at pt: CGPoint, fill: CGColor, stroke: CGColor, radius: CGFloat, ctx: CGContext) {
        let diamond = CGMutablePath()
        diamond.move(to: CGPoint(x: pt.x, y: pt.y - radius))
        diamond.addLine(to: CGPoint(x: pt.x + radius, y: pt.y))
        diamond.addLine(to: CGPoint(x: pt.x, y: pt.y + radius))
        diamond.addLine(to: CGPoint(x: pt.x - radius, y: pt.y))
        diamond.closeSubpath()

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 2.5, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.4))
        ctx.setFillColor(fill)
        ctx.addPath(diamond)
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(1.6)
        ctx.setLineJoin(.round)
        ctx.addPath(diamond)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawSnapGuides(_ guides: [SnapGuide], ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(BSColor.annotationPink.cgColor)
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: [4, 3])
        for guide in guides {
            ctx.beginPath()
            switch guide.orientation {
            case .vertical:
                let p1 = viewPoint(fromDocumentPoint: CGPoint(x: guide.coordinate, y: guide.start))
                let p2 = viewPoint(fromDocumentPoint: CGPoint(x: guide.coordinate, y: guide.end))
                ctx.move(to: p1)
                ctx.addLine(to: p2)
            case .horizontal:
                let p1 = viewPoint(fromDocumentPoint: CGPoint(x: guide.start, y: guide.coordinate))
                let p2 = viewPoint(fromDocumentPoint: CGPoint(x: guide.end, y: guide.coordinate))
                ctx.move(to: p1)
                ctx.addLine(to: p2)
            }
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawLiveRulerOverlay(hoverDocPoint: CGPoint, detectedBounds: CGRect?, ctx: CGContext) {
        let docBounds = CGRect(origin: .zero, size: session.document.pixelSize)
        let target = detectedBounds ?? docBounds
        let scale = max(1.0, session.document.scaleFactor)
        let accent = BSColor.annotationRed.cgColor

        func drawSpan(from docA: CGPoint, to docB: CGPoint) {
            let va = viewPoint(fromDocumentPoint: docA)
            let vb = viewPoint(fromDocumentPoint: docB)
            let distPx = hypot(docB.x - docA.x, docB.y - docA.y)
            guard distPx >= 1 else { return }

            ctx.saveGState()
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.5)
            ctx.beginPath()
            ctx.move(to: va)
            ctx.addLine(to: vb)
            ctx.strokePath()

            // Perpendicular ticks
            let isHoriz = abs(vb.x - va.x) >= abs(vb.y - va.y)
            let tick: CGFloat = 5
            ctx.beginPath()
            if isHoriz {
                ctx.move(to: CGPoint(x: va.x, y: va.y - tick)); ctx.addLine(to: CGPoint(x: va.x, y: va.y + tick))
                ctx.move(to: CGPoint(x: vb.x, y: vb.y - tick)); ctx.addLine(to: CGPoint(x: vb.x, y: vb.y + tick))
            } else {
                ctx.move(to: CGPoint(x: va.x - tick, y: va.y)); ctx.addLine(to: CGPoint(x: va.x + tick, y: va.y))
                ctx.move(to: CGPoint(x: vb.x - tick, y: vb.y)); ctx.addLine(to: CGPoint(x: vb.x + tick, y: vb.y))
            }
            ctx.strokePath()
            ctx.restoreGState()

            let val = session.measurementUnit == .pixels ? Int(distPx.rounded()) : Int((distPx / scale).rounded())
            let label = "\(val) \(session.measurementUnit.shortLabel.lowercased())"
            let mid = CGPoint(x: (va.x + vb.x) * 0.5, y: (va.y + vb.y) * 0.5)
            drawPillLabel(label, center: mid, bg: accent, ctx: ctx)
        }

        if liveRulerMode == .vertical || liveRulerMode == .both {
            drawSpan(
                from: CGPoint(x: hoverDocPoint.x, y: target.minY),
                to: CGPoint(x: hoverDocPoint.x, y: target.maxY)
            )
        }
        if liveRulerMode == .horizontal || liveRulerMode == .both {
            drawSpan(
                from: CGPoint(x: target.minX, y: hoverDocPoint.y),
                to: CGPoint(x: target.maxX, y: hoverDocPoint.y)
            )
        }
    }

    private func drawPillLabel(_ text: String, center: CGPoint, bg: CGColor, ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let nsStr = NSAttributedString(string: text, attributes: attrs)
        let size = nsStr.size()
        let pillRect = CGRect(
            x: center.x - size.width * 0.5 - 7,
            y: center.y - size.height * 0.5 - 3,
            width: size.width + 14,
            height: size.height + 6
        )
        let path = CGPath(roundedRect: pillRect, cornerWidth: pillRect.height * 0.5, cornerHeight: pillRect.height * 0.5, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(bg)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
        nsStr.draw(at: CGPoint(x: pillRect.minX + 7, y: pillRect.minY + 3))
    }

    private func drawTransientToast(_ text: String, ctx: CGContext) {
        let vis = visibleRect
        drawPillLabel(
            text,
            center: CGPoint(x: vis.midX, y: vis.minY + 26),
            bg: CGColor(srgbRed: 0.12, green: 0.12, blue: 0.15, alpha: 0.9),
            ctx: ctx
        )
    }

    private func drawTransientZoomBadge(_ text: String, ctx: CGContext) {
        let vis = visibleRect
        drawPillLabel(
            text,
            center: CGPoint(x: vis.midX, y: vis.maxY - 26),
            bg: CGColor(srgbRed: 0.10, green: 0.10, blue: 0.13, alpha: 0.88),
            ctx: ctx
        )
    }

    private func showTransientToast(_ text: String) {
        transientToastWorkItem?.cancel()
        transientToastText = text
        needsDisplay = true
        let item = DispatchWorkItem { [weak self] in
            self?.transientToastText = nil
            self?.needsDisplay = true
        }
        transientToastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: item)
    }

    private func flashZoomHUD(for zoom: CGFloat, isFitSnap: Bool = false) {
        let pct = Int((zoom * 100.0).rounded())
        let fitLabel = L10n.tr("editor.zoom.fit")
        let text = isFitSnap ? "\(pct)% · \(fitLabel)" : "\(pct)%"
        transientZoomBadgeWorkItem?.cancel()
        transientZoomBadgeText = text
        needsDisplay = true
        let item = DispatchWorkItem { [weak self] in
            self?.transientZoomBadgeText = nil
            self?.needsDisplay = true
        }
        transientZoomBadgeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: item)
    }

    // MARK: - Handle Layout & Hit Testing

    private func rectHandles(for rect: CGRect) -> [(CanvasHandle, CGPoint)] {
        var handles: [(CanvasHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: rect.minX, y: rect.minY)),
            (.topRight, CGPoint(x: rect.maxX, y: rect.minY)),
            (.bottomRight, CGPoint(x: rect.maxX, y: rect.maxY)),
            (.bottomLeft, CGPoint(x: rect.minX, y: rect.maxY))
        ]
        if rect.width >= 36.0 && rect.height >= 36.0 {
            handles.append(contentsOf: [
                (.top, CGPoint(x: rect.midX, y: rect.minY)),
                (.right, CGPoint(x: rect.maxX, y: rect.midY)),
                (.bottom, CGPoint(x: rect.midX, y: rect.maxY)),
                (.left, CGPoint(x: rect.minX, y: rect.midY))
            ])
        }
        return handles
    }

    private func effectiveHandleHitRadius(for rect: CGRect, base: CGFloat = 9.0) -> CGFloat {
        let minDim = min(rect.width, rect.height)
        if minDim < 36.0 {
            return min(base, max(4.5, minDim * 0.28))
        }
        return base
    }

    private func hitTestHandle(at viewPt: CGPoint) -> (annotationID: UUID?, handle: CanvasHandle)? {
        guard inlineTextView == nil else { return nil }
        let hitR: CGFloat = 9.0

        // Check selected annotation handles first
        if let id = session.selectedAnnotationID,
           let ann = session.document.annotations.first(where: { $0.id == id }) {
            switch ann.kind {
            case .line(let s, let e), .ruler(let s, let e, _):
                if hypot(viewPt.x - viewPoint(fromDocumentPoint: s).x, viewPt.y - viewPoint(fromDocumentPoint: s).y) <= hitR {
                    return (id, .lineStart)
                }
                if hypot(viewPt.x - viewPoint(fromDocumentPoint: e).x, viewPt.y - viewPoint(fromDocumentPoint: e).y) <= hitR {
                    return (id, .lineEnd)
                }
            case .arrow(let s, let e, let c):
                let ve = viewPoint(fromDocumentPoint: e)
                if hypot(viewPt.x - ve.x, viewPt.y - ve.y) <= hitR { return (id, .lineEnd) }
                let vs = viewPoint(fromDocumentPoint: s)
                if hypot(viewPt.x - vs.x, viewPt.y - vs.y) <= hitR { return (id, .lineStart) }
                let midDoc = c.map { CanvasGeometry.quadraticBezierPoint(p0: s, p1: $0, p2: e, t: 0.5) }
                    ?? CGPoint(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5)
                let vm = viewPoint(fromDocumentPoint: midDoc)
                if hypot(viewPt.x - vm.x, viewPt.y - vm.y) <= hitR { return (id, .arrowControl) }
            case .counter(let pos, _, let angle, let visible):
                let radiusDoc = max(ann.style.resolvedFontSize * 0.72, 14.0) * max(1.0, session.document.scaleFactor)
                let nubAngle = angle ?? 0
                let nubDist = visible ? radiusDoc * 1.62 : radiusDoc * 1.25
                let vn = viewPoint(fromDocumentPoint: CGPoint(x: pos.x + cos(nubAngle) * nubDist, y: pos.y + sin(nubAngle) * nubDist))
                if hypot(viewPt.x - vn.x, viewPt.y - vn.y) <= hitR { return (id, .counterNub) }
            case .magnifier(let srcCenter, _, let calloutCenter, let calloutRadius):
                let vEdge = viewPoint(fromDocumentPoint: CGPoint(x: calloutCenter.x + calloutRadius, y: calloutCenter.y))
                if hypot(viewPt.x - vEdge.x, viewPt.y - vEdge.y) <= hitR { return (id, .magnifierRadius) }
                let vCallout = viewPoint(fromDocumentPoint: calloutCenter)
                if hypot(viewPt.x - vCallout.x, viewPt.y - vCallout.y) <= hitR { return (id, .magnifierCallout) }
                let vSrc = viewPoint(fromDocumentPoint: srcCenter)
                if hypot(viewPt.x - vSrc.x, viewPt.y - vSrc.y) <= hitR { return (id, .magnifierSource) }
            case .rectangle(let r), .oval(let r), .conceal(let r, _, _, _), .spotlight(let r, _), .imageOverlay(let r, _, _, _):
                let vr = viewRect(fromDocumentRect: r)
                let rHit = effectiveHandleHitRadius(for: vr, base: hitR)
                for (handle, pt) in rectHandles(for: vr) {
                    if hypot(viewPt.x - pt.x, viewPt.y - pt.y) <= rHit { return (id, handle) }
                }
            case .text:
                let box = CanvasGeometry.visualBoundingBox(for: ann, scaleFactor: session.document.scaleFactor)
                let vr = viewRect(fromDocumentRect: box)
                let rHit = effectiveHandleHitRadius(for: vr, base: hitR)
                for (handle, pt) in rectHandles(for: vr) {
                    if hypot(viewPt.x - pt.x, viewPt.y - pt.y) <= rHit { return (id, handle) }
                }
            case .freehand, .highlighter, .callout, .polyline:
                let vr = viewRect(fromDocumentRect: ann.boundingBox)
                let rHit = effectiveHandleHitRadius(for: vr, base: hitR)
                for (handle, pt) in rectHandles(for: vr) {
                    if hypot(viewPt.x - pt.x, viewPt.y - pt.y) <= rHit { return (id, handle) }
                }
            case .keycap, .watermark:
                break
            }
        }

        // Check active selection marquee handles
        if let selRect = session.activeSelectionRect {
            let vr = viewRect(fromDocumentRect: selRect)
            let rHit = effectiveHandleHitRadius(for: vr, base: hitR)
            for (handle, pt) in rectHandles(for: vr) {
                if hypot(viewPt.x - pt.x, viewPt.y - pt.y) <= rHit { return (nil, handle) }
            }
        }

        return nil
    }

    private func topmostAnnotation(at docPoint: CGPoint) -> Annotation? {
        let sortedTopFirst = session.document.annotations.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.zIndex != rhs.element.zIndex {
                    return lhs.element.zIndex > rhs.element.zIndex
                }
                return lhs.offset > rhs.offset
            }
            .map(\.element)

        return sortedTopFirst.first {
            guard !$0.isHidden, !$0.isLocked else { return false }
            return CanvasGeometry.hitTestAnnotation(
                $0,
                at: docPoint,
                scaleFactor: session.document.scaleFactor,
                zoomLevel: session.zoomLevel,
                tolerance: 8.0
            )
        }
    }

    // MARK: - Mouse & Trackpad Events

    override func mouseMoved(with event: NSEvent) {
        let vp = convert(event.locationInWindow, from: nil)
        let docPt = documentPoint(fromViewPoint: vp)
        lastHoverDocPoint = docPt
        session.updateHoveredLocation(docPt, in: cachedOrientedBaseImage)
        updateCursorForHover(at: vp)

        if session.activeTool == .ruler && liveRulerMode == .none {
            liveRulerMode = .both
        }
        if liveRulerMode != .none, let base = cachedOrientedBaseImage {
            liveRulerBounds = session.detectRulerBounds(around: docPt, in: base)
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        lastHoverDocPoint = nil
        session.updateHoveredLocation(nil, in: nil)
        if hoveredHandle != nil {
            hoveredHandle = nil
            cursorForActiveTool().set()
        }
        if session.activeTool != .ruler && liveRulerMode != .none {
            liveRulerMode = .none
            liveRulerBounds = nil
            needsDisplay = true
        }
    }

    // MARK: - AppKit Standard Edit Responder Actions

    @objc func copy(_ sender: Any?) {
        if session.copySelectedAnnotations() {
            showTransientToast(L10n.tr("canvas.toast.copied_annotation"))
            return
        }
        nextResponder?.tryToPerform(#selector(copy(_:)), with: sender)
    }

    @objc func cut(_ sender: Any?) {
        if session.copySelectedAnnotations() {
            session.deleteSelectedAnnotation()
            showTransientToast(L10n.tr("canvas.toast.cut_annotation"))
            return
        }
        nextResponder?.tryToPerform(#selector(cut(_:)), with: sender)
    }

    @objc func paste(_ sender: Any?) {
        if session.pasteFromClipboardOrInternal() {
            return
        }
        nextResponder?.tryToPerform(#selector(paste(_:)), with: sender)
    }

    override func selectAll(_ sender: Any?) {
        session.selectAllAnnotations()
    }

    override func deleteBackward(_ sender: Any?) {
        if session.selectedAnnotationID != nil || !session.selectedAnnotationIDs.isEmpty {
            session.deleteSelectedAnnotation()
            return
        }
        nextResponder?.tryToPerform(#selector(deleteBackward(_:)), with: sender)
    }

    override func deleteForward(_ sender: Any?) {
        if session.selectedAnnotationID != nil || !session.selectedAnnotationIDs.isEmpty {
            session.deleteSelectedAnnotation()
            return
        }
        nextResponder?.tryToPerform(#selector(deleteForward(_:)), with: sender)
    }

    @objc func delete(_ sender: Any?) {
        deleteBackward(sender)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let vp = convert(event.locationInWindow, from: nil)
        let docPt = documentPoint(fromViewPoint: vp)

        // Commit open inline text editor if clicking outside it
        if inlineTextView != nil {
            commitInlineTextEditing()
        }

        // Spacebar pan
        if isSpacePanHeld {
            dragMode = .pan(lastWindowPoint: event.locationInWindow)
            NSCursor.closedHand.set()
            return
        }

        // Imprint live ruler measurement on click!
        if liveRulerMode != .none {
            imprintLiveRuler(at: docPt)
            return
        }

        // Color sample tool click copies color
        if session.activeTool == .colorSample {
            if let base = cachedOrientedBaseImage, let color = session.samplePixelColor(at: docPt, in: base) {
                let code = session.copyColorToPasteboard(color)
                showTransientToast(L10n.tr("canvas.toast.copied_color", code))
            }
            return
        }

        // Double-click interactions
        if event.clickCount == 2 {
            if let hit = hitTestHandle(at: vp), hit.handle == .arrowControl, let annID = hit.annotationID,
               var arrow = session.document.annotations.first(where: { $0.id == annID }),
               case .arrow(let s, let e, _) = arrow.kind {
                // Double-clicking curved arrow midpoint straightens it
                arrow.kind = .arrow(start: s, end: e, controlPoint: nil)
                session.updateAnnotation(arrow)
                return
            }
            if let ann = topmostAnnotation(at: docPt), case .text(let origin, let boxSize, let content) = ann.kind {
                session.selectedAnnotationID = ann.id
                beginInlineTextEditing(annotationID: ann.id, docOrigin: origin, boxSize: boxSize, initialText: content)
                return
            }
        }

        // 1. Check handle drags (selection or selected annotation)
        if let hit = hitTestHandle(at: vp) {
            if let annID = hit.annotationID,
               let ann = session.document.annotations.first(where: { $0.id == annID }),
               !ann.isLocked {
                session.beginInteractiveMutation()
                dragMode = .dragHandle(annotationID: annID, handle: hit.handle, originalAnnotation: ann)
                liveExcludedAnnotationIDs = [annID]
                rebuildRenderCache()
                needsDisplay = true
                return
            } else if let sel = session.activeSelectionRect {
                dragMode = .resizeSelectionRect(handle: hit.handle, originalRect: sel)
                return
            }
        }

        // 2. Select / Crop mode
        if session.activeTool == .select || session.activeTool == .crop {
            let shiftHeld = event.modifierFlags.contains(.shift)
            let optionHeld = event.modifierFlags.contains(.option)

            if session.activeTool == .select, let hitAnn = topmostAnnotation(at: docPt) {
                session.activeSelectionRect = nil
                if shiftHeld {
                    session.toggleAnnotationSelection(hitAnn.id)
                    return
                }
                if !session.selectedAnnotationIDs.contains(hitAnn.id) {
                    session.setSelectedAnnotationIDs([hitAnn.id], primary: hitAnn.id)
                } else {
                    session.selectedAnnotationID = hitAnn.id
                }
                if !hitAnn.isLocked {
                    let selectedSet = session.selectedAnnotationIDs.isEmpty ? Set([hitAnn.id]) : session.selectedAnnotationIDs
                    let targets = session.document.annotations.filter {
                        selectedSet.contains($0.id) && !$0.isLocked
                    }
                    if !targets.isEmpty {
                        let map = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
                        session.beginInteractiveMutation()
                        dragMode = .moveAnnotation(originalAnnotations: map, startDocPoint: docPt)
                        liveExcludedAnnotationIDs = Set(map.keys)
                        rebuildRenderCache()
                        needsDisplay = true
                    }
                }
                return
            }

            if let sel = session.activeSelectionRect, sel.contains(docPt) {
                dragMode = .moveSelectionRect(originalRect: sel, startDocPoint: docPt)
                return
            }

            if session.activeTool == .select && (shiftHeld || optionHeld) {
                session.activeSelectionRect = nil
                if !shiftHeld {
                    session.selectedAnnotationID = nil
                }
                annotationMarqueeRect = CGRect(origin: docPt, size: .zero)
                dragMode = .selectAnnotationsMarquee(anchorDocPoint: docPt, additive: shiftHeld)
                needsDisplay = true
                return
            }

            session.selectedAnnotationID = nil
            session.activeSelectionRect = CGRect(origin: docPt, size: .zero)
            dragMode = .selectMarquee(anchorDocPoint: docPt)
            return
        }

        // 3. Text tool: open inline NSTextView immediately
        if session.activeTool == .text {
            session.selectedAnnotationID = nil
            beginInlineTextEditing(annotationID: nil, docOrigin: docPt, boxSize: nil, initialText: "")
            return
        }

        // 4. Drawing Tools (Arrow, Line, Rect, Oval, Freehand, Highlighter, Conceal, Spotlight, Counter, Magnifier)
        session.selectedAnnotationID = nil
        session.activeSelectionRect = nil
        dragMode = .drawNew(startDocPoint: docPt, currentPoints: [docPt])
        draftAnnotation = makeDraftAnnotation(
            tool: session.activeTool,
            start: docPt,
            current: docPt,
            points: [docPt],
            shiftHeld: event.modifierFlags.contains(.shift)
        )
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let vp = convert(event.locationInWindow, from: nil)
        let docPt = documentPoint(fromViewPoint: vp)
        let shiftHeld = event.modifierFlags.contains(.shift)

        switch dragMode {
        case .none:
            break
        case .pan(let lastWinPt):
            let dx = event.locationInWindow.x - lastWinPt.x
            let dy = event.locationInWindow.y - lastWinPt.y
            if let clipView = containerScrollView?.contentView {
                var origin = clipView.bounds.origin
                origin.x -= dx
                origin.y += dy
                let constrained = clipView.constrainBoundsRect(CGRect(origin: origin, size: clipView.bounds.size))
                clipView.setBoundsOrigin(constrained.origin)
                containerScrollView?.reflectScrolledClipView(clipView)
            }
            dragMode = .pan(lastWindowPoint: event.locationInWindow)

        case .selectMarquee(let anchor):
            let raw = shiftHeld
                ? CanvasGeometry.squareRect(from: anchor, to: docPt)
                : CGRect(
                    x: min(anchor.x, docPt.x),
                    y: min(anchor.y, docPt.y),
                    width: abs(docPt.x - anchor.x),
                    height: abs(docPt.y - anchor.y)
                )
            let clamped = raw.intersection(CGRect(origin: .zero, size: session.document.pixelSize))
            session.activeSelectionRect = clamped

        case .selectAnnotationsMarquee(let anchor, _):
            annotationMarqueeRect = CGRect(
                x: min(anchor.x, docPt.x),
                y: min(anchor.y, docPt.y),
                width: abs(docPt.x - anchor.x),
                height: abs(docPt.y - anchor.y)
            )
            needsDisplay = true

        case .moveSelectionRect(let orig, let startPt):
            let dx = docPt.x - startPt.x
            let dy = docPt.y - startPt.y
            var moved = orig.offsetBy(dx: dx, dy: dy)
            moved.origin.x = min(max(0, moved.origin.x), max(0, session.document.pixelSize.width - moved.width))
            moved.origin.y = min(max(0, moved.origin.y), max(0, session.document.pixelSize.height - moved.height))
            session.activeSelectionRect = moved

        case .resizeSelectionRect(let handle, let orig):
            let resized = applyRectHandle(handle, to: orig, dragPoint: docPt, shiftHeld: shiftHeld)
            let clamped = resized.intersection(CGRect(origin: .zero, size: session.document.pixelSize))
            session.activeSelectionRect = clamped

        case .moveAnnotation(let originals, let startPt):
            var dx = docPt.x - startPt.x
            var dy = docPt.y - startPt.y
            activeSnapGuides = []

            if session.snapToObjects, let firstOrig = originals.values.first {
                var unionBox = firstOrig.boundingBox
                for ann in originals.values.dropFirst() {
                    unionBox = unionBox.union(ann.boundingBox)
                }
                let movingBox = unionBox.offsetBy(dx: dx, dy: dy)
                let otherBoxes = session.document.annotations
                    .filter { originals[$0.id] == nil }
                    .map(\.boundingBox)
                let snapThreshold = 8.0 / max(pointsPerPixel, 0.25)
                let snap = CanvasSnapEngine.computeSnap(
                    movingRect: movingBox,
                    canvasSize: session.document.pixelSize,
                    otherRects: otherBoxes,
                    threshold: snapThreshold
                )
                dx += snap.delta.width
                dy += snap.delta.height
                activeSnapGuides = snap.guides
            }

            let moved = originals.values.map { CanvasGeometry.translateAnnotation($0, dx: dx, dy: dy) }
            session.updateAnnotationsLive(moved)

        case .dragHandle(_, let handle, let orig):
            let updated = applyAnnotationHandle(handle, to: orig, dragPoint: docPt, shiftHeld: shiftHeld)
            session.updateAnnotationLive(updated)

        case .drawNew(let startPt, var pts):
            if session.activeTool == .highlighter && shiftHeld {
                let snapped = CanvasGeometry.snapEndpoint(from: startPt, to: docPt, stepRadians: .pi / 2.0)
                pts = [startPt, snapped]
            } else {
                pts.append(docPt)
            }
            dragMode = .drawNew(startDocPoint: startPt, currentPoints: pts)
            draftAnnotation = makeDraftAnnotation(
                tool: session.activeTool,
                start: startPt,
                current: docPt,
                points: pts,
                shiftHeld: shiftHeld
            )
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let vp = convert(event.locationInWindow, from: nil)
        let docPt = documentPoint(fromViewPoint: vp)
        let shiftHeld = event.modifierFlags.contains(.shift)

        defer {
            dragMode = .none
            draftAnnotation = nil
            annotationMarqueeRect = nil
            activeSnapGuides = []
            if !liveExcludedAnnotationIDs.isEmpty {
                liveExcludedAnnotationIDs.removeAll()
                rebuildRenderCache()
            }
            if isSpacePanHeld {
                NSCursor.openHand.set()
            }
            needsDisplay = true
        }

        switch dragMode {
        case .none, .pan, .moveSelectionRect, .resizeSelectionRect:
            break
        case .selectAnnotationsMarquee(_, let additive):
            if let marquee = annotationMarqueeRect, marquee.width >= 2 || marquee.height >= 2 {
                let scale = max(1.0, session.document.scaleFactor)
                let hits = session.document.annotations.filter {
                    CanvasGeometry.visualBoundingBox(for: $0, scaleFactor: scale).intersects(marquee)
                }
                let hitIDs = Set(hits.map(\.id))
                let finalIDs = additive ? session.selectedAnnotationIDs.union(hitIDs) : hitIDs
                session.setSelectedAnnotationIDs(finalIDs, primary: hits.last?.id ?? session.selectedAnnotationID)
            }
        case .selectMarquee:
            if let r = session.activeSelectionRect {
                if r.width < 2 && r.height < 2 {
                    session.activeSelectionRect = nil
                } else if session.activeTool == .select {
                    let scale = max(1.0, session.document.scaleFactor)
                    let hits = session.document.annotations.filter {
                        CanvasGeometry.visualBoundingBox(for: $0, scaleFactor: scale).intersects(r)
                    }
                    if hits.count >= 2 {
                        session.activeSelectionRect = nil
                        session.setSelectedAnnotationIDs(Set(hits.map(\.id)), primary: hits.last?.id)
                    }
                }
            }
        case .moveAnnotation, .dragHandle:
            liveExcludedAnnotationIDs.removeAll()
            session.commitInteractiveMutation()
            refreshFromSession(invalidateRenderCache: true)
        case .drawNew(let startPt, let pts):
            if let finalized = finalizeDrawnAnnotation(
                tool: session.activeTool,
                start: startPt,
                end: docPt,
                points: pts,
                shiftHeld: shiftHeld
            ) {
                session.addAnnotation(finalized)
                session.selectedAnnotationID = finalized.id
                if session.returnToSelectAfterDrawing, !session.isToolLocked, session.activeTool != .polyline {
                    session.activeTool = .select
                }
            }
        }
    }

    override func magnify(with event: NSEvent) {
        handleMagnifyGesture(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        handleSmartMagnify(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        if handleScrollWheelZoomIfNeeded(with: event) {
            return
        }
        super.scrollWheel(with: event)
    }

    // MARK: - Keyboard Shortcuts (SPEC §14.2)

    override func keyDown(with event: NSEvent) {
        // Never intercept while inline text editor is active
        if inlineTextView != nil {
            super.keyDown(with: event)
            return
        }

        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let chars = event.charactersIgnoringModifiers ?? ""
        let lower = chars.lowercased()
        let keyCode = Int(event.keyCode)

        // Spacebar hold for hand panning
        if keyCode == kVK_Space && flags.isEmpty {
            isSpacePanHeld = true
            NSCursor.openHand.set()
            return
        }

        // Escape: deselect -> reset tool -> bubble to window (Esc hide action)
        if keyCode == kVK_Escape {
            if session.selectedAnnotationID != nil || !session.selectedAnnotationIDs.isEmpty {
                session.selectedAnnotationID = nil
                return
            }
            if session.activeSelectionRect != nil {
                session.activeSelectionRect = nil
                return
            }
            if session.activeTool != .select {
                session.activeTool = .select
                return
            }
            super.keyDown(with: event)
            return
        }

        // Delete / Backspace
        if (keyCode == kVK_Delete || keyCode == kVK_ForwardDelete) && flags.isEmpty {
            if session.selectedAnnotationID != nil || !session.selectedAnnotationIDs.isEmpty {
                session.deleteSelectedAnnotation()
                return
            }
        }

        // Return / Enter
        if keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter {
            if flags == [.command] {
                session.convertSelectedRulerToDoubleArrow()
                return
            }
            if flags.isEmpty, let sel = session.activeSelectionRect {
                session.applyCrop(sel)
                return
            }
        }

        // Tab / Shift+Tab: Sample & Copy Pixel Color / Darkest Text Color (SPEC §3.2)
        if keyCode == kVK_Tab {
            if let hover = lastHoverDocPoint, let base = cachedOrientedBaseImage {
                let sampled = (flags == [.shift])
                    ? session.sampleDarkestTextColor(around: hover, in: base)
                    : session.samplePixelColor(at: hover, in: base)
                if let color = sampled {
                    let formatted = session.copyColorToPasteboard(color)
                    showTransientToast(
                        flags == [.shift]
                            ? L10n.tr("canvas.toast.text_color", formatted)
                            : L10n.tr("canvas.toast.copied_color", formatted)
                    )
                    return
                }
            }
        }

        // Arrow Keys: Nudge / Resize selection or annotation, OR live edge-detecting Ruler!
        if [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow].contains(keyCode) {
            let hasTarget = session.selectedAnnotationID != nil || session.activeSelectionRect != nil
            if hasTarget {
                let step: CGFloat = flags.contains(.shift) ? 10.0 : 1.0
                let dx: CGFloat = (keyCode == kVK_LeftArrow) ? -step : (keyCode == kVK_RightArrow ? step : 0)
                let dy: CGFloat = (keyCode == kVK_UpArrow) ? -step : (keyCode == kVK_DownArrow ? step : 0)
                if flags.contains(.command) {
                    session.resizeSelection(dw: dx, dh: dy)
                } else {
                    session.nudgeSelectionOrAnnotation(dx: dx, dy: dy)
                }
                return
            } else if flags.isEmpty {
                liveRulerMode = (keyCode == kVK_UpArrow || keyCode == kVK_DownArrow) ? .vertical : .horizontal
                if let pt = lastHoverDocPoint, let base = cachedOrientedBaseImage {
                    liveRulerBounds = session.detectRulerBounds(around: pt, in: base)
                }
                needsDisplay = true
                return
            }
        }

        // Command Shortcuts
        if flags.contains(.command) {
            switch lower {
            case "z":
                if flags.contains(.shift) { session.redo() } else { session.undo() }
                return
            case "a":
                if flags == [.command] { session.selectAllAnnotations(); return }
            case "c":
                if flags == [.command, .option] {
                    if session.copySelectedAnnotationStyle() {
                        showTransientToast(L10n.tr("canvas.toast.copied_style"))
                    }
                    return
                }
                if flags == [.command], session.copySelectedAnnotations() {
                    showTransientToast(L10n.tr("canvas.toast.copied_annotation"))
                    return
                }
            case "x":
                if flags == [.command], session.copySelectedAnnotations() {
                    session.deleteSelectedAnnotation()
                    showTransientToast(L10n.tr("canvas.toast.cut_annotation"))
                    return
                }
            case "v":
                if flags == [.command, .option] {
                    if session.pasteStyleToSelectedAnnotations() {
                        showTransientToast(L10n.tr("canvas.toast.pasted_style"))
                    }
                    return
                }
                if flags == [.command], session.pasteFromClipboardOrInternal() {
                    return
                }
            case "r":
                if flags == [.command, .shift] {
                    try? session.rasterize()
                    showTransientToast(L10n.tr("canvas.toast.rasterized"))
                    return
                } else if flags == [.command] {
                    session.randomizeHandDrawnSeed()
                    return
                }
            case "]":
                if flags == [.command, .shift] { session.rotateClockwise(); return }
            case "[":
                if flags == [.command, .shift] { session.rotateCounterclockwise(); return }
            case "=", "+":
                session.zoomIn(); return
            case "-":
                session.zoomOut(); return
            case "0":
                if flags == [.command] { session.zoomToActualSize(); return }
            case "1":
                if flags == [.command] { session.zoomToFit(); return }
            case "2":
                if flags == [.command] { session.zoomToSelection(); return }
            default:
                break
            }
            super.keyDown(with: event)
            return
        }

        // Unmodified / Shift single-key shortcuts
        if flags.isEmpty || flags == [.shift] {
            // Selected Counter digit/letter override (SPEC §5 #10)
            if let id = session.selectedAnnotationID,
               let ann = session.document.annotations.first(where: { $0.id == id }),
               case .counter = ann.kind,
               chars.count == 1,
               let scalar = chars.unicodeScalars.first,
               CharacterSet.alphanumerics.contains(scalar) {
                session.overrideSelectedCounterLabel(chars.uppercased())
                return
            }

            // Number keys 1..9: Spotlight dimness / Conceal intensity / Live Ruler 1 & 2
            if let digit = Int(chars), (1...9).contains(digit), flags.isEmpty {
                if let id = session.selectedAnnotationID,
                   let ann = session.document.annotations.first(where: { $0.id == id }) {
                    if case .spotlight = ann.kind {
                        session.setSelectedSpotlightDimness(digit)
                        showTransientToast(L10n.tr("canvas.toast.spotlight_dimness", digit * 10))
                        return
                    }
                    if case .conceal(_, let mode, _, _) = ann.kind {
                        if mode == .mosaic {
                            let presets = [4, 8, 12, 16, 20, 24, 30, 38, 48]
                            let granularity = presets[digit - 1]
                            session.currentStyle.mosaicGranularity = granularity
                            showTransientToast(L10n.tr("canvas.badge.mosaic_granularity", granularity))
                        } else {
                            session.setSelectedConcealIntensity(digit)
                            showTransientToast(L10n.tr("canvas.toast.conceal_intensity", digit))
                        }
                        return
                    }
                }
                if digit == 1 || digit == 2 {
                    liveRulerMode = (digit == 1) ? .vertical : .horizontal
                    if let pt = lastHoverDocPoint, let base = cachedOrientedBaseImage {
                        liveRulerBounds = session.detectRulerBounds(around: pt, in: base)
                    }
                    needsDisplay = true
                    return
                }
            }

            // `C` with active rectangular selection copies average color (SPEC §3.2)
            if lower == "c", let sel = session.activeSelectionRect, let base = cachedOrientedBaseImage {
                if let avg = session.sampleAverageColor(in: sel, of: base) {
                    let code = session.copyColorToPasteboard(avg)
                    showTransientToast(L10n.tr("canvas.toast.avg_color", code))
                    return
                }
            }

            // `P` toggles PX / PT units
            if lower == "p" && flags.isEmpty {
                session.measurementUnit.toggle()
                showTransientToast(L10n.tr("canvas.toast.units", session.measurementUnit.shortLabel))
                return
            }

            // `Q` / `W` selection corner zoom
            if lower == "q" && flags.isEmpty {
                session.zoomToSelectionTopLeft()
                return
            }
            if lower == "w" && flags.isEmpty {
                session.zoomToSelectionBottomRight()
                return
            }

            // Single-key tool shortcuts (a, l, r, o, t, d, h, b, s, c, m)
            if flags.isEmpty, let firstChar = lower.first, let tool = ToolType.fromShortcutKey(firstChar) {
                session.activeTool = tool
                return
            }
        }

        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        let keyCode = Int(event.keyCode)
        if keyCode == kVK_Space {
            isSpacePanHeld = false
            window?.invalidateCursorRects(for: self)
        }
        if [kVK_ANSI_1, kVK_ANSI_2, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow].contains(keyCode) {
            if session.activeTool != .ruler && liveRulerMode != .none {
                liveRulerMode = .none
                liveRulerBounds = nil
                needsDisplay = true
            }
        }
        super.keyUp(with: event)
    }

    // MARK: - Drag and Drop Image Insertion

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let pb = sender.draggingPasteboard
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingContentsConformToTypes: [UTType.image.identifier]])
            || pb.data(forType: .png) != nil
            || pb.data(forType: .tiff) != nil {
            return .copy
        }
        return []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let dropViewPt = convert(sender.draggingLocation, from: nil)
        let dropDocPt = documentPoint(fromViewPoint: dropViewPt)
        let pb = sender.draggingPasteboard

        var droppedImage: CGImage?
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingContentsConformToTypes: [UTType.image.identifier]]) as? [URL],
           let firstURL = urls.first {
            if let decoded = try? session.tools.imageEncoding.decodeImage(from: firstURL) {
                droppedImage = decoded.image
            } else if let src = CGImageSourceCreateWithURL(firstURL as CFURL, nil) {
                droppedImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
            }
        } else if let data = pb.data(forType: .png) ?? pb.data(forType: .tiff),
                  let src = CGImageSourceCreateWithData(data as CFData, nil) {
            droppedImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
        }

        guard let cgImage = droppedImage else { return false }
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        let targetRect = CGRect(x: dropDocPt.x - w * 0.5, y: dropDocPt.y - h * 0.5, width: w, height: h)
        do {
            try session.insertImageOverlay(cgImage, at: targetRect)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Inline Floating NSTextView Editing

    func beginInlineTextEditing(
        annotationID: UUID?,
        docOrigin: CGPoint,
        boxSize: CGSize?,
        initialText: String
    ) {
        commitInlineTextEditing()
        editingTextAnnotationID = annotationID
        editingTextDocOrigin = docOrigin
        editingTextDocBoxSize = boxSize

        if annotationID != nil {
            // Hide the committed text glyph layer underneath while editing so translucent text has zero ghosting
            rebuildRenderCache()
            needsDisplay = true
        }

        let viewOrigin = viewPoint(fromDocumentPoint: docOrigin)
        let fontSizePts = max(6.0, session.currentStyle.resolvedFontSize * session.zoomLevel)
        let widthPts = boxSize.map { max(40.0, $0.width * pointsPerPixel) } ?? 140.0
        let heightPts = max(fontSizePts * 1.65, (boxSize?.height ?? 0) * pointsPerPixel)

        let textView = NSTextView(frame: CGRect(x: viewOrigin.x, y: viewOrigin.y, width: widthPts, height: heightPts))
        textView.string = initialText
        textView.isRichText = false
        textView.isFieldEditor = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = (boxSize == nil)
        textView.textContainerInset = NSSize(width: 4, height: 2)
        textView.textContainer?.lineFragmentPadding = 2
        if let container = textView.textContainer {
            container.widthTracksTextView = (boxSize != nil)
            container.containerSize = boxSize != nil
                ? CGSize(width: max(20.0, widthPts - 8.0), height: .greatestFiniteMagnitude)
                : CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        textView.delegate = self
        textView.drawsBackground = true
        textView.wantsLayer = true
        textView.layer?.cornerRadius = 6
        textView.layer?.borderWidth = 1.5
        textView.layer?.borderColor = NSColor.controlAccentColor.cgColor

        addSubview(textView)
        inlineTextView = textView
        syncInlineTextViewStyle()
        window?.makeFirstResponder(textView)
    }

    /// Synchronizes `session.currentStyle` (font size, font family/hand-drawn, text color, fill background,
    /// alignment, and `alphaValue = style.opacity`) directly into the active floating `NSTextView`.
    func syncInlineTextViewStyle() {
        guard let textView = inlineTextView else { return }
        let style = session.currentStyle
        let fontSizePts = max(6.0, style.resolvedFontSize * session.zoomLevel)

        let resolvedFont: NSFont
        if style.isHandDrawn {
            resolvedFont = NSFont(name: "MarkerFelt-Wide", size: fontSizePts)
                ?? NSFont(name: "Noteworthy-Bold", size: fontSizePts)
                ?? NSFont.systemFont(ofSize: fontSizePts, weight: .medium)
        } else if style.fontName == "SF Pro Text" || style.fontName.isEmpty {
            resolvedFont = NSFont.systemFont(ofSize: fontSizePts, weight: .regular)
        } else {
            resolvedFont = NSFont(name: style.fontName, size: fontSizePts)
                ?? NSFont.systemFont(ofSize: fontSizePts, weight: .regular)
        }

        let resolvedTextColor: NSColor
        let resolvedBgColor: NSColor
        switch style.fillMode {
        case .transparent:
            resolvedTextColor = style.strokeColor.nsColor
            resolvedBgColor = NSColor.windowBackgroundColor.withAlphaComponent(0.18)
        case .translucent:
            let contrast: BSColor = style.strokeColor.relativeLuminance > 0.42 ? .black : .white
            resolvedTextColor = contrast.nsColor
            resolvedBgColor = style.strokeColor.withAlpha(style.strokeColor.alpha * 0.72).nsColor
        case .opaque:
            let contrast: BSColor = style.strokeColor.relativeLuminance > 0.42 ? .black : .white
            resolvedTextColor = contrast.nsColor
            resolvedBgColor = style.strokeColor.nsColor
        }

        let resolvedAlignment: NSTextAlignment
        switch style.textAlignment {
        case .left: resolvedAlignment = .left
        case .center: resolvedAlignment = .center
        case .right: resolvedAlignment = .right
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = resolvedAlignment

        textView.font = resolvedFont
        textView.textColor = resolvedTextColor
        textView.insertionPointColor = resolvedTextColor
        textView.backgroundColor = resolvedBgColor
        textView.alignment = resolvedAlignment
        textView.alphaValue = style.opacity
        textView.typingAttributes = [
            .font: resolvedFont,
            .foregroundColor: resolvedTextColor,
            .paragraphStyle: paragraph
        ]
        if let storage = textView.textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.addAttributes(
                [
                    .font: resolvedFont,
                    .foregroundColor: resolvedTextColor,
                    .paragraphStyle: paragraph
                ],
                range: fullRange
            )
        }

        updateInlineTextViewFrameToFitContent()
    }

    private func updateInlineTextViewFrameToFitContent() {
        guard let textView = inlineTextView else { return }
        let viewOrigin = viewPoint(fromDocumentPoint: editingTextDocOrigin)
        let fontSizePts = max(6.0, session.currentStyle.resolvedFontSize * session.zoomLevel)
        let insetX = textView.textContainerInset.width * 2.0
        let insetY = textView.textContainerInset.height * 2.0
        let minHeight = max(fontSizePts * 1.55, (editingTextDocBoxSize?.height ?? 0) * pointsPerPixel)

        if let explicitBox = editingTextDocBoxSize {
            let fixedWidth = max(40.0, explicitBox.width * pointsPerPixel)
            if let container = textView.textContainer {
                container.widthTracksTextView = true
                container.containerSize = CGSize(width: max(20.0, fixedWidth - insetX), height: .greatestFiniteMagnitude)
            }
            let contentHeight: CGFloat
            if let layoutManager = textView.layoutManager, let container = textView.textContainer {
                layoutManager.ensureLayout(for: container)
                contentHeight = ceil(layoutManager.usedRect(for: container).height + insetY + 8.0)
            } else {
                contentHeight = minHeight
            }
            textView.frame = CGRect(
                x: viewOrigin.x,
                y: viewOrigin.y,
                width: fixedWidth,
                height: max(minHeight, contentHeight)
            )
        } else {
            let minWidth: CGFloat = 120.0
            let maxAvailableWidth = max(minWidth, bounds.width - viewOrigin.x - 16.0)
            if let container = textView.textContainer {
                container.widthTracksTextView = false
                container.containerSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            }
            var targetWidth = minWidth
            var targetHeight = minHeight
            if let layoutManager = textView.layoutManager, let container = textView.textContainer {
                layoutManager.ensureLayout(for: container)
                let used = layoutManager.usedRect(for: container)
                targetWidth = min(maxAvailableWidth, max(minWidth, ceil(used.width + insetX + 18.0)))
                if used.width + insetX + 18.0 > maxAvailableWidth {
                    container.containerSize = CGSize(width: max(20.0, targetWidth - insetX), height: .greatestFiniteMagnitude)
                    layoutManager.ensureLayout(for: container)
                    let wrapped = layoutManager.usedRect(for: container)
                    targetHeight = max(minHeight, ceil(wrapped.height + insetY + 8.0))
                } else {
                    targetHeight = max(minHeight, ceil(used.height + insetY + 8.0))
                }
            }
            textView.frame = CGRect(
                x: viewOrigin.x,
                y: viewOrigin.y,
                width: targetWidth,
                height: targetHeight
            )
        }
    }

    func textDidChange(_ notification: Notification) {
        updateInlineTextViewFrameToFitContent()
    }

    func commitInlineTextEditing() {
        guard let textView = inlineTextView else { return }
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let preservedBoxSize = editingTextDocBoxSize
        textView.removeFromSuperview()
        inlineTextView = nil

        if let existingID = editingTextAnnotationID {
            editingTextAnnotationID = nil
            editingTextDocBoxSize = nil
            if text.isEmpty {
                session.deleteAnnotation(id: existingID)
            } else if var existing = session.document.annotations.first(where: { $0.id == existingID }) {
                existing.kind = .text(origin: editingTextDocOrigin, boxSize: preservedBoxSize, content: text)
                existing.style = session.currentStyle
                session.updateAnnotation(existing)
                // Always rebuild cache so the annotation hidden during inline editing reappears even if unchanged
                refreshFromSession(invalidateRenderCache: true)
            } else {
                refreshFromSession(invalidateRenderCache: true)
            }
        } else if !text.isEmpty {
            editingTextDocBoxSize = nil
            let ann = Annotation(
                kind: .text(origin: editingTextDocOrigin, boxSize: preservedBoxSize, content: text),
                style: session.currentStyle
            )
            session.addAnnotation(ann)
            session.selectedAnnotationID = ann.id
        } else {
            editingTextDocBoxSize = nil
        }
        window?.makeFirstResponder(self)
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if textView.hasMarkedText() {
                return false
            }
            commitInlineTextEditing()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)),
           NSApp.currentEvent?.modifierFlags.contains(.command) == true {
            if textView.hasMarkedText() {
                return false
            }
            commitInlineTextEditing()
            return true
        }
        return false
    }

    // MARK: - Live Ruler Imprinting

    private func imprintLiveRuler(at docPoint: CGPoint) {
        let docBounds = CGRect(origin: .zero, size: session.document.pixelSize)
        let target = liveRulerBounds ?? docBounds
        let start: CGPoint
        let end: CGPoint

        switch liveRulerMode {
        case .vertical:
            start = CGPoint(x: docPoint.x, y: target.minY)
            end = CGPoint(x: docPoint.x, y: target.maxY)
        case .horizontal:
            start = CGPoint(x: target.minX, y: docPoint.y)
            end = CGPoint(x: target.maxX, y: docPoint.y)
        case .both:
            if target.width >= target.height {
                start = CGPoint(x: target.minX, y: docPoint.y)
                end = CGPoint(x: target.maxX, y: docPoint.y)
            } else {
                start = CGPoint(x: docPoint.x, y: target.minY)
                end = CGPoint(x: docPoint.x, y: target.maxY)
            }
        case .none:
            return
        }

        guard hypot(end.x - start.x, end.y - start.y) >= 1 else { return }
        var style = session.currentStyle
        style.rulerUnit = session.measurementUnit
        let ruler = Annotation(kind: .ruler(start: start, end: end, unit: session.measurementUnit), style: style)
        session.addAnnotation(ruler)
        session.selectedAnnotationID = ruler.id
    }

    // MARK: - Draft & Finalized Annotation Builders

    func makeDraftAnnotation(
        tool: ToolType,
        start: CGPoint,
        current: CGPoint,
        points: [CGPoint],
        shiftHeld: Bool
    ) -> Annotation? {
        let style = session.currentStyle
        let snappedEnd = shiftHeld ? CanvasGeometry.snapEndpoint(from: start, to: current) : current
        let rect = shiftHeld
            ? CanvasGeometry.squareRect(from: start, to: current)
            : CGRect(
                x: min(start.x, current.x),
                y: min(start.y, current.y),
                width: abs(current.x - start.x),
                height: abs(current.y - start.y)
            )

        switch tool {
        case .arrow:
            // Holding Shift snaps arrow angle to 15° increments (includes 0°, 45°, 90°, 135°, 180°).
            let arrowEnd = shiftHeld
                ? CanvasGeometry.snapEndpoint(from: start, to: current, stepRadians: .pi / 12.0)
                : current
            return Annotation(kind: .arrow(start: start, end: arrowEnd, controlPoint: nil), style: style)
        case .line:
            return Annotation(kind: .line(start: start, end: snappedEnd), style: style)
        case .rectangle:
            return Annotation(kind: .rectangle(rect: rect), style: style)
        case .oval:
            return Annotation(kind: .oval(rect: rect), style: style)
        case .freehand:
            return Annotation(kind: .freehand(points: points), style: style)
        case .highlighter:
            return Annotation(kind: .highlighter(points: points), style: style)
        case .conceal:
            return Annotation(
                kind: .conceal(rect: rect, mode: style.concealMode, shape: style.concealShape, textBoxes: nil),
                style: style
            )
        case .spotlight:
            return Annotation(kind: .spotlight(rect: rect, shape: style.spotlightShape), style: style)
        case .counter:
            let dist = hypot(current.x - start.x, current.y - start.y)
            let showPointer = dist > 6.0
            let angle: CGFloat? = showPointer ? atan2(current.y - start.y, current.x - start.x) : nil
            return Annotation(
                kind: .counter(
                    position: start,
                    label: session.nextCounterLabel,
                    pointerAngleRadians: angle,
                    pointerVisible: showPointer
                ),
                style: style
            )
        case .callout:
            let body = CGRect(
                x: min(start.x, current.x),
                y: min(start.y, current.y),
                width: max(120, abs(current.x - start.x)),
                height: max(56, abs(current.y - start.y))
            )
            return Annotation(kind: .callout(rect: body, tailTip: start, content: ""), style: style)
        case .keycap:
            return Annotation(kind: .keycap(position: start, keys: ["⌘"]), style: style)
        case .watermark:
            return Annotation(
                kind: .watermark(
                    text: "CONFIDENTIAL",
                    tiled: shiftHeld,
                    angleDegrees: -24,
                    opacity: 0.28,
                    fontSize: style.resolvedFontSize
                ),
                style: style
            )
        case .polyline:
            return Annotation(kind: .polyline(points: points, hasArrowhead: true), style: style)
        case .magnifier:
            let radius = max(36 * session.document.scaleFactor, hypot(current.x - start.x, current.y - start.y))
            let srcR = max(12, radius / max(1.5, style.magnifierZoomFactor))
            return Annotation(
                kind: .magnifier(
                    sourceCenter: start,
                    sourceRadius: srcR,
                    calloutCenter: start,
                    calloutRadius: radius
                ),
                style: style
            )
        case .ruler:
            return Annotation(kind: .ruler(start: start, end: snappedEnd, unit: session.measurementUnit), style: style)
        default:
            return nil
        }
    }

    private func finalizeDrawnAnnotation(
        tool: ToolType,
        start: CGPoint,
        end: CGPoint,
        points: [CGPoint],
        shiftHeld: Bool
    ) -> Annotation? {
        if tool == .freehand {
            let processed = FreehandShapeDetector.processStroke(
                points: points,
                mode: session.currentStyle.shapeCorrection
            )
            switch processed {
            case .freehand(let smoothed):
                guard !smoothed.isEmpty else { return nil }
                return Annotation(kind: .freehand(points: smoothed), style: session.currentStyle)
            case .rectangle(let rect):
                return Annotation(kind: .rectangle(rect: rect), style: session.currentStyle)
            case .oval(let rect):
                return Annotation(kind: .oval(rect: rect), style: session.currentStyle)
            }
        }

        guard let draft = makeDraftAnnotation(tool: tool, start: start, current: end, points: points, shiftHeld: shiftHeld) else {
            return nil
        }

        // Ignore tiny accidental clicks for drag-based shapes (but allow single-click Counter, Magnifier, Freehand dot, Highlighter)
        switch draft.kind {
        case .rectangle(let r), .oval(let r), .conceal(let r, _, _, _), .spotlight(let r, _), .callout(let r, _, _):
            guard r.width >= 3 || r.height >= 3 else { return nil }
        case .polyline(let points, _):
            guard points.count >= 2 else { return nil }
        case .line(let s, let e), .arrow(let s, let e, _), .ruler(let s, let e, _):
            guard hypot(e.x - s.x, e.y - s.y) >= 3 else { return nil }
        default:
            break
        }
        return draft
    }

    // MARK: - Interactive Handle Updates

    private func applyRectHandle(
        _ handle: CanvasHandle,
        to orig: CGRect,
        dragPoint: CGPoint,
        shiftHeld: Bool = false,
        preserveOriginalAspect: Bool = false
    ) -> CGRect {
        if shiftHeld {
            let anchor: CGPoint?
            switch handle {
            case .topLeft: anchor = CGPoint(x: orig.maxX, y: orig.maxY)
            case .topRight: anchor = CGPoint(x: orig.minX, y: orig.maxY)
            case .bottomRight: anchor = CGPoint(x: orig.minX, y: orig.minY)
            case .bottomLeft: anchor = CGPoint(x: orig.maxX, y: orig.minY)
            default: anchor = nil
            }
            if let anchor {
                if preserveOriginalAspect, orig.width > 1, orig.height > 1 {
                    let aspect = orig.width / orig.height
                    let rawW = max(4, abs(dragPoint.x - anchor.x))
                    let rawH = max(4, abs(dragPoint.y - anchor.y))
                    let targetW: CGFloat
                    let targetH: CGFloat
                    if rawW / rawH >= aspect {
                        targetW = rawW
                        targetH = max(4, rawW / aspect)
                    } else {
                        targetH = rawH
                        targetW = max(4, rawH * aspect)
                    }
                    let x = dragPoint.x >= anchor.x ? anchor.x : anchor.x - targetW
                    let y = dragPoint.y >= anchor.y ? anchor.y : anchor.y - targetH
                    return CGRect(x: x, y: y, width: targetW, height: targetH)
                }
                let sq = CanvasGeometry.squareRect(from: anchor, to: dragPoint)
                let side = max(4, sq.width)
                return CGRect(x: sq.minX, y: sq.minY, width: side, height: side)
            }
        }

        var minX = orig.minX
        var maxX = orig.maxX
        var minY = orig.minY
        var maxY = orig.maxY

        switch handle {
        case .topLeft: minX = dragPoint.x; minY = dragPoint.y
        case .top: minY = dragPoint.y
        case .topRight: maxX = dragPoint.x; minY = dragPoint.y
        case .right: maxX = dragPoint.x
        case .bottomRight: maxX = dragPoint.x; maxY = dragPoint.y
        case .bottom: maxY = dragPoint.y
        case .bottomLeft: minX = dragPoint.x; maxY = dragPoint.y
        case .left: minX = dragPoint.x
        default: break
        }
        return CGRect(
            x: min(minX, maxX),
            y: min(minY, maxY),
            width: max(4, abs(maxX - minX)),
            height: max(4, abs(maxY - minY))
        )
    }

    private func applyAnnotationHandle(
        _ handle: CanvasHandle,
        to orig: Annotation,
        dragPoint: CGPoint,
        shiftHeld: Bool
    ) -> Annotation {
        var copy = orig
        switch orig.kind {
        case .line(let s, let e):
            if handle == .lineStart {
                let pt = shiftHeld ? CanvasGeometry.snapEndpoint(from: e, to: dragPoint) : dragPoint
                copy.kind = .line(start: pt, end: e)
            } else if handle == .lineEnd {
                let pt = shiftHeld ? CanvasGeometry.snapEndpoint(from: s, to: dragPoint) : dragPoint
                copy.kind = .line(start: s, end: pt)
            }
        case .ruler(let s, let e, let u):
            if handle == .lineStart {
                let pt = shiftHeld ? CanvasGeometry.snapEndpoint(from: e, to: dragPoint) : dragPoint
                copy.kind = .ruler(start: pt, end: e, unit: u)
            } else if handle == .lineEnd {
                let pt = shiftHeld ? CanvasGeometry.snapEndpoint(from: s, to: dragPoint) : dragPoint
                copy.kind = .ruler(start: s, end: pt, unit: u)
            }
        case .arrow(let s, let e, let c):
            switch handle {
            case .lineStart:
                let pt = shiftHeld ? CanvasGeometry.snapEndpoint(from: e, to: dragPoint, stepRadians: .pi / 12.0) : dragPoint
                copy.kind = .arrow(start: pt, end: e, controlPoint: c)
            case .lineEnd:
                let pt = shiftHeld ? CanvasGeometry.snapEndpoint(from: s, to: dragPoint, stepRadians: .pi / 12.0) : dragPoint
                copy.kind = .arrow(start: s, end: pt, controlPoint: c)
            case .arrowControl:
                let ctrl = CanvasGeometry.controlPointForQuadraticMidpoint(start: s, end: e, midpointOnCurve: dragPoint)
                copy.kind = .arrow(start: s, end: e, controlPoint: ctrl)
            default:
                break
            }
        case .counter(let pos, let label, _, _):
            if handle == .counterNub {
                let radiusDoc = max(orig.style.resolvedFontSize * 0.72, 14.0) * max(1.0, session.document.scaleFactor)
                let dist = hypot(dragPoint.x - pos.x, dragPoint.y - pos.y)
                if dist < radiusDoc * 0.85 {
                    copy.kind = .counter(position: pos, label: label, pointerAngleRadians: nil, pointerVisible: false)
                } else {
                    let angle = atan2(dragPoint.y - pos.y, dragPoint.x - pos.x)
                    copy.kind = .counter(position: pos, label: label, pointerAngleRadians: angle, pointerVisible: true)
                }
            }
        case .magnifier(let srcCenter, let srcRadius, let calloutCenter, let calloutRadius):
            if handle == .magnifierSource {
                copy.kind = .magnifier(
                    sourceCenter: dragPoint,
                    sourceRadius: srcRadius,
                    calloutCenter: calloutCenter,
                    calloutRadius: calloutRadius
                )
            } else if handle == .magnifierCallout {
                copy.kind = .magnifier(
                    sourceCenter: srcCenter,
                    sourceRadius: srcRadius,
                    calloutCenter: dragPoint,
                    calloutRadius: calloutRadius
                )
            } else if handle == .magnifierRadius {
                let newR = max(18, hypot(dragPoint.x - calloutCenter.x, dragPoint.y - calloutCenter.y))
                let newSrcR = max(8, newR / max(1.5, orig.style.magnifierZoomFactor))
                copy.kind = .magnifier(
                    sourceCenter: srcCenter,
                    sourceRadius: newSrcR,
                    calloutCenter: calloutCenter,
                    calloutRadius: newR
                )
            }
        case .rectangle(let r), .oval(let r), .conceal(let r, _, _, _), .spotlight(let r, _), .imageOverlay(let r, _, _, _):
            let updatedRect = applyRectHandle(handle, to: r, dragPoint: dragPoint, shiftHeld: shiftHeld)
            copy = CanvasGeometry.resizeAnnotation(orig, to: updatedRect)
        case .text:
            let box = CanvasGeometry.visualBoundingBox(for: orig, scaleFactor: session.document.scaleFactor)
            let updatedRect = applyRectHandle(handle, to: box, dragPoint: dragPoint, shiftHeld: shiftHeld, preserveOriginalAspect: true)
            copy = CanvasGeometry.resizeAnnotation(orig, to: updatedRect)
        case .freehand, .highlighter, .callout, .polyline:
            let updatedRect = applyRectHandle(handle, to: orig.boundingBox, dragPoint: dragPoint, shiftHeld: shiftHeld, preserveOriginalAspect: true)
            copy = CanvasGeometry.resizeAnnotation(orig, to: updatedRect)
        case .keycap, .watermark:
            break
        }
        return copy
    }
}
