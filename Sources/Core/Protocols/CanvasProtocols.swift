import AppKit
import Combine
import CoreGraphics
import Foundation

/// Pure image/annotation/backdrop/transform compositing engine implemented by `canvas-eng` in `Sources/Canvas/` (SPEC §4 & §6).
public protocol CanvasRendering: Sendable {
    func renderDocument(
        _ document: ScreenshotDocument,
        includeBackdrop: Bool,
        downscaleTo1x: Bool
    ) throws -> CGImage

    func renderAnnotations(
        on baseImage: CGImage,
        annotations: [Annotation],
        scaleFactor: CGFloat
    ) throws -> CGImage

    func renderBackdrop(
        around image: CGImage,
        backdrop: BackdropConfig,
        scaleFactor: CGFloat
    ) throws -> CGImage

    func renderThumbnail(for image: CGImage, maxPixelDimension: Int) -> CGImage?

    /// Computes expanded canvas insets (clamped up to 6,000 pt per direction) required to contain all annotations.
    func computeExtendedCanvasInsets(for document: ScreenshotDocument) -> ExtendedCanvasInsets

    /// Renders the document into a crisp vector PDF where shapes, arrows, counters, rulers, and text remain vector.
    func renderVectorPDF(
        _ document: ScreenshotDocument,
        includeBackdrop: Bool,
        downscaleTo1x: Bool
    ) throws -> Data
}

public extension CanvasRendering {
    func renderVectorPDF(
        _ document: ScreenshotDocument,
        includeBackdrop: Bool,
        downscaleTo1x: Bool
    ) throws -> Data {
        _ = (document, includeBackdrop, downscaleTo1x)
        throw JiestError.notImplemented("renderVectorPDF")
    }
}

/// Stateful per-window editor session controller implemented by `canvas-eng` in `Sources/Canvas/` (SPEC §4, §5, §6).
/// `ui-sys-eng` drives the editor toolbar, contextual sub-toolbar, inspector popovers, and menu actions through this protocol.
@MainActor
public protocol CanvasSessionControlling: AnyObject {
    var sessionID: UUID { get }
    var document: ScreenshotDocument { get }
    func setOutputBlocked(_ blocked: Bool)
    var activeTool: ToolType { get set }
    var currentStyle: AnnotationStyle { get set }
    var selectedAnnotationID: UUID? { get set }
    var activeSelectionRect: CGRect? { get set }
    var zoomLevel: CGFloat { get set }
    var measurementUnit: MeasurementUnit { get set }
    var snapToObjects: Bool { get set }
    var returnToSelectAfterDrawing: Bool { get set }
    var isToolLocked: Bool { get set }
    var canUndo: Bool { get }
    var canRedo: Bool { get }
    var stateDidChange: AnyPublisher<Void, Never> { get }
    var zoomDidChange: AnyPublisher<CGFloat, Never> { get }
    var hoveredPixelColor: BSColor? { get }
    var hoveredDocumentPoint: CGPoint? { get }
    var hoveredColorDidChange: AnyPublisher<BSColor?, Never> { get }

    // MARK: - Undo / Redo
    func undo()
    func redo()

    // MARK: - Annotations
    func addAnnotation(_ annotation: Annotation)
    func updateAnnotation(_ annotation: Annotation)
    func deleteAnnotation(id: UUID)
    func deleteSelectedAnnotation()
    func clearAllAnnotations()
    func selectAllAnnotations()
    func randomizeHandDrawnSeed()
    func setSelectedConcealIntensity(_ level: Int)
    func setSelectedSpotlightDimness(_ level: Int)
    func overrideSelectedCounterLabel(_ label: String)
    func convertSelectedRulerToDoubleArrow()
    @discardableResult
    func reverseSelectedArrowDirection() -> Bool

    // MARK: - Selection & Precision Nudging
    func nudgeSelectionOrAnnotation(dx: CGFloat, dy: CGFloat)
    func resizeSelection(dw: CGFloat, dh: CGFloat)
    func imprintSelectionSize()

    // MARK: - Non-Destructive Crop, Resize, Rotate, Rasterize, Backdrop
    func applyCrop(_ rect: CGRect)
    func resetCrop()
    func applyResize(_ spec: CanvasResizeSpec) throws
    func applyResizePreset(_ preset: ResizePreset) throws
    func rotateClockwise()
    func rotateCounterclockwise()
    func rasterize() throws
    func updateBackdrop(_ backdrop: BackdropConfig)
    func removeBackdrop()

    // MARK: - Image Overlays & Compare GIF
    func insertImageOverlay(_ image: CGImage, at rect: CGRect?) throws
    func toggleOverlayTransparency(id: UUID)
    func exportCompareGIF(overlayID: UUID) throws -> Data

    // MARK: - Zoom & Corner Navigation
    func zoomIn()
    func zoomOut()
    func zoomToFit()
    func zoomToActualSize()
    func zoomToSelection()
    func zoomToSelectionTopLeft()
    func zoomToSelectionBottomRight()

    // MARK: - Clipboard Annotation Actions
    @discardableResult
    func copySelectedAnnotations() -> Bool
    @discardableResult
    func pasteFromClipboardOrInternal() -> Bool
    @discardableResult
    func copySelectedAnnotationStyle() -> Bool
    @discardableResult
    func pasteStyleToSelectedAnnotations() -> Bool

    // MARK: - Layer Panel Controls
    func toggleAnnotationHidden(id: UUID)
    func toggleAnnotationLocked(id: UUID)
    func moveAnnotation(fromIndex: Int, toIndex: Int)

    // MARK: - Rendering & Persistence
    func renderFinalImage(includeBackdrop: Bool, downscaleTo1x: Bool) throws -> CGImage
    func markSaved(at url: URL)
}

public extension CanvasSessionControlling {
    var zoomDidChange: AnyPublisher<CGFloat, Never> {
        Empty<CGFloat, Never>().eraseToAnyPublisher()
    }
    var hoveredPixelColor: BSColor? { nil }
    var hoveredDocumentPoint: CGPoint? { nil }
    var hoveredColorDidChange: AnyPublisher<BSColor?, Never> {
        Empty<BSColor?, Never>().eraseToAnyPublisher()
    }

    @discardableResult
    func copySelectedAnnotations() -> Bool { false }

    @discardableResult
    func pasteFromClipboardOrInternal() -> Bool { false }

    @discardableResult
    func reverseSelectedArrowDirection() -> Bool { false }

    var returnToSelectAfterDrawing: Bool {
        get { false }
        set {}
    }

    var isToolLocked: Bool {
        get { false }
        set {}
    }

    @discardableResult
    func copySelectedAnnotationStyle() -> Bool { false }

    @discardableResult
    func pasteStyleToSelectedAnnotations() -> Bool { false }

    func toggleAnnotationHidden(id: UUID) { _ = id }

    func toggleAnnotationLocked(id: UUID) { _ = id }

    func moveAnnotation(fromIndex: Int, toIndex: Int) { _ = (fromIndex, toIndex) }
}

/// Factory creating canvas sessions and interactive editor views, implemented by `canvas-eng` in `Sources/Canvas/`.
@MainActor
public protocol CanvasSessionProviding: AnyObject {
    func makeSession(
        for document: ScreenshotDocument,
        defaultStyle: AnnotationStyle,
        measurementUnit: MeasurementUnit,
        snapToObjects: Bool,
        tools: ToolsModuleServices
    ) -> any CanvasSessionControlling

    func makeCanvasView(for session: any CanvasSessionControlling) -> NSView
}

/// Dependency container returned by `CanvasModule.makeServices(...)` in `Sources/Canvas/`.
@MainActor
public struct CanvasModuleServices {
    public let renderer: any CanvasRendering
    public let sessionProvider: any CanvasSessionProviding

    public init(
        renderer: any CanvasRendering,
        sessionProvider: any CanvasSessionProviding
    ) {
        self.renderer = renderer
        self.sessionProvider = sessionProvider
    }
}
