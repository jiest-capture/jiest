import CoreGraphics
import Foundation

/// Full production `CanvasRendering` compositor (SPEC §4, §5, §6).
/// Pipeline: Non-destructive crop -> Editable rotation (0/90/180/270) -> Extended canvas (up to 6,000pt/dir) ->
/// All 13 annotation layers -> Optional Backdrop Beautifier -> Optional 1× Retina downscale.
/// Rendered document output paired with exact top-left pixel geometry for interactive view mapping and layered PDF export.
public struct DocumentRenderOutput: Sendable {
    public let image: CGImage
    /// Top-left pixel origin of canonical document `(0, 0)` inside `image`.
    public let contentOrigin: CGPoint
    /// Oriented canonical pixel size of the document before extended canvas / backdrop.
    public let contentSize: CGSize
    /// Extended canvas insets applied during this render pass.
    public let extendedInsets: ExtendedCanvasInsets
    /// Visible (possibly auto-cropped) content rectangle inside `image` when backdrop is enabled.
    public let visibleContentRect: CGRect?

    public init(
        image: CGImage,
        contentOrigin: CGPoint,
        contentSize: CGSize,
        extendedInsets: ExtendedCanvasInsets,
        visibleContentRect: CGRect?
    ) {
        self.image = image
        self.contentOrigin = contentOrigin
        self.contentSize = contentSize
        self.extendedInsets = extendedInsets
        self.visibleContentRect = visibleContentRect
    }
}

struct CanvasRenderer: CanvasRendering {
    let imageProcessing: any ImageProcessingServicing
    let imageEncoding: any ImageEncodingServicing
    let annotationRenderer: AnnotationRenderer
    let backdropRenderer: BackdropRenderer
    let renderCache: CanvasRenderCache

    init(
        imageProcessing: any ImageProcessingServicing,
        imageEncoding: any ImageEncodingServicing,
        renderCache: CanvasRenderCache = CanvasRenderCache()
    ) {
        self.imageProcessing = imageProcessing
        self.imageEncoding = imageEncoding
        self.renderCache = renderCache
        self.annotationRenderer = AnnotationRenderer(
            imageProcessing: imageProcessing,
            imageEncoding: imageEncoding
        )
        self.backdropRenderer = BackdropRenderer(
            imageProcessing: imageProcessing,
            imageEncoding: imageEncoding
        )
    }

    func renderDocument(
        _ document: ScreenshotDocument,
        includeBackdrop: Bool,
        downscaleTo1x: Bool
    ) throws -> CGImage {
        try renderDocumentWithLayout(
            document,
            includeBackdrop: includeBackdrop,
            downscaleTo1x: downscaleTo1x,
            excludingAnnotationIDs: []
        ).image
    }

    func renderDocument(
        _ document: ScreenshotDocument,
        includeBackdrop: Bool,
        downscaleTo1x: Bool,
        excludingAnnotationIDs: Set<UUID>
    ) throws -> CGImage {
        try renderDocumentWithLayout(
            document,
            includeBackdrop: includeBackdrop,
            downscaleTo1x: downscaleTo1x,
            excludingAnnotationIDs: excludingAnnotationIDs
        ).image
    }

    func renderDocumentWithLayout(
        _ document: ScreenshotDocument,
        includeBackdrop: Bool,
        downscaleTo1x: Bool,
        excludingAnnotationIDs: Set<UUID> = []
    ) throws -> DocumentRenderOutput {
        let insets = computeExtendedCanvasInsets(for: document)
        let scale = max(1.0, document.scaleFactor)
        let cacheKey = CanvasRenderCache.PreparedBaseKey(
            baseImageID: ObjectIdentifier(document.baseImage),
            baseWidth: document.baseImage.width,
            baseHeight: document.baseImage.height,
            cropRect: document.cropRect,
            rotation: document.rotation,
            extendedCanvas: insets,
            scaleFactor: scale
        )

        let canvasBase: CGImage
        let originOffset: CGPoint
        if let cached = renderCache.preparedBase(for: cacheKey) {
            canvasBase = cached.canvasBase
            originOffset = cached.originOffset
        } else {
            // 1. Non-destructive crop
            let cropped: CGImage
            if document.cropRect != nil {
                let rect = document.effectivePixelRect
                do {
                    cropped = try imageProcessing.crop(document.baseImage, to: rect)
                } catch JiestError.notImplemented {
                    cropped = try CanvasGeometry.cropCGImage(document.baseImage, to: rect)
                }
            } else {
                cropped = document.baseImage
            }

            // 2. Editable rotation (0° / 90° / 180° / 270°)
            let oriented = try rotateImage(cropped, by: document.rotation)

            // 3. Extended canvas expansion (clamped up to 6,000 pt in each direction)
            let leftPx = (insets.left * scale).rounded()
            let topPx = (insets.top * scale).rounded()
            let rightPx = (insets.right * scale).rounded()
            let bottomPx = (insets.bottom * scale).rounded()

            if leftPx > 0 || topPx > 0 || rightPx > 0 || bottomPx > 0 {
                let expandedW = max(1, oriented.width + Int(leftPx + rightPx))
                let expandedH = max(1, oriented.height + Int(topPx + bottomPx))
                guard let ctx = CanvasGeometry.makeRGBAContext(
                    width: expandedW,
                    height: expandedH,
                    colorSpace: document.baseImage.colorSpace
                ) else {
                    throw JiestError.imageProcessingFailed("Could not allocate extended canvas context.")
                }
                // In CG bottom-left coordinates, visual top inset shifts drawing down from top edge (`bottomPx` from bottom)
                let drawRect = CGRect(
                    x: leftPx,
                    y: bottomPx,
                    width: CGFloat(oriented.width),
                    height: CGFloat(oriented.height)
                )
                ctx.draw(oriented, in: drawRect)
                guard let expanded = ctx.makeImage() else {
                    throw JiestError.imageProcessingFailed("Could not materialize extended canvas image.")
                }
                canvasBase = expanded
                originOffset = CGPoint(x: leftPx, y: topPx)
            } else {
                canvasBase = oriented
                originOffset = .zero
            }

            renderCache.storePreparedBase(
                CanvasRenderCache.PreparedBaseEntry(canvasBase: canvasBase, originOffset: originOffset),
                for: cacheKey
            )
        }

        // 4. Composite all 13 annotation types (optionally excluding active live-drag annotations)
        let activeAnnotations: [Annotation]
        if excludingAnnotationIDs.isEmpty {
            activeAnnotations = document.annotations
        } else {
            activeAnnotations = document.annotations.filter { !excludingAnnotationIDs.contains($0.id) }
        }
        var composed = activeAnnotations.isEmpty
            ? canvasBase
            : try annotationRenderer.render(
                annotations: activeAnnotations,
                onto: canvasBase,
                scaleFactor: scale,
                originOffset: originOffset
            )

        var contentOrigin = originOffset
        var contentSize = document.pixelSize
        var visibleContentRect: CGRect? = nil

        // 5. Optional Backdrop Beautifier (preserving exact contentOrigin across autoCrop & window chrome)
        if includeBackdrop && document.backdrop.isEnabled {
            let backdropResult = try backdropRenderer.renderWithLayout(
                around: composed,
                backdrop: document.backdrop,
                scaleFactor: scale
            )
            composed = backdropResult.image
            contentOrigin = CGPoint(
                x: backdropResult.contentOrigin.x + originOffset.x,
                y: backdropResult.contentOrigin.y + originOffset.y
            )
            visibleContentRect = backdropResult.visibleContentRect
        }

        // 6. Optional 1× Retina downscale
        if downscaleTo1x && scale > 1.0 {
            composed = try downscaleImageTo1x(composed, currentScaleFactor: scale)
            contentOrigin = CGPoint(x: contentOrigin.x / scale, y: contentOrigin.y / scale)
            contentSize = CGSize(width: contentSize.width / scale, height: contentSize.height / scale)
            if let vis = visibleContentRect {
                visibleContentRect = CGRect(
                    x: vis.minX / scale,
                    y: vis.minY / scale,
                    width: vis.width / scale,
                    height: vis.height / scale
                )
            }
        }

        return DocumentRenderOutput(
            image: composed,
            contentOrigin: contentOrigin,
            contentSize: contentSize,
            extendedInsets: insets,
            visibleContentRect: visibleContentRect
        )
    }

    func renderAnnotations(
        on baseImage: CGImage,
        annotations: [Annotation],
        scaleFactor: CGFloat
    ) throws -> CGImage {
        try annotationRenderer.render(
            annotations: annotations,
            onto: baseImage,
            scaleFactor: max(1.0, scaleFactor),
            originOffset: .zero
        )
    }

    func renderBackdrop(
        around image: CGImage,
        backdrop: BackdropConfig,
        scaleFactor: CGFloat
    ) throws -> CGImage {
        try backdropRenderer.render(
            around: image,
            backdrop: backdrop,
            scaleFactor: max(1.0, scaleFactor)
        )
    }

    func renderVectorPDF(
        _ document: ScreenshotDocument,
        includeBackdrop: Bool,
        downscaleTo1x: Bool
    ) throws -> Data {
        try VectorPDFExporter(renderer: self).exportPDF(
            document,
            includeBackdrop: includeBackdrop,
            downscaleTo1x: downscaleTo1x
        )
    }

    func renderThumbnail(for image: CGImage, maxPixelDimension: Int) -> CGImage? {
        let maxDim = max(1, maxPixelDimension)
        let w = image.width
        let h = image.height
        guard w > 0 && h > 0 else { return nil }
        let longest = max(w, h)
        if longest <= maxDim {
            return image
        }
        let ratio = CGFloat(maxDim) / CGFloat(longest)
        let targetW = max(1, Int((CGFloat(w) * ratio).rounded()))
        let targetH = max(1, Int((CGFloat(h) * ratio).rounded()))
        return try? CanvasGeometry.resizeCGImage(image, width: targetW, height: targetH, interpolation: .highQuality)
    }

    /// Detects inner content rect after trimming uniform outer borders using `imageProcessing` with `BackdropRenderer` fallback.
    func detectUniformBorderRect(in image: CGImage) -> CGRect? {
        Self.detectUniformBorderRect(in: image, imageProcessing: imageProcessing)
    }

    /// Shared uniform-border detection helper reusable without Backdrop enabled.
    static func detectUniformBorderRect(
        in image: CGImage,
        imageProcessing: any ImageProcessingServicing
    ) -> CGRect? {
        imageProcessing.detectAutoCropRect(in: image) ?? BackdropRenderer.detectUniformBorderRect(in: image)
    }

    /// Computes extended canvas insets (in logical points, clamped to `0...6,000` pt per direction) required to contain all annotations.
    func computeExtendedCanvasInsets(for document: ScreenshotDocument) -> ExtendedCanvasInsets {
        let annotationInsets = Self.computeAnnotationOnlyInsets(
            annotations: document.annotations,
            orientedPixelSize: document.pixelSize,
            scaleFactor: document.scaleFactor
        )
        return ExtendedCanvasInsets(
            top: max(document.extendedCanvas.top, annotationInsets.top),
            left: max(document.extendedCanvas.left, annotationInsets.left),
            bottom: max(document.extendedCanvas.bottom, annotationInsets.bottom),
            right: max(document.extendedCanvas.right, annotationInsets.right)
        )
    }

    /// Pure overhang insets driven solely by `annotations` exceeding `[0..orientedPixelSize]`.
    static func computeAnnotationOnlyInsets(
        annotations: [Annotation],
        orientedPixelSize: CGSize,
        scaleFactor: CGFloat
    ) -> ExtendedCanvasInsets {
        guard !annotations.isEmpty else { return .zero }
        let scale = max(1.0, scaleFactor)
        var topPx: CGFloat = 0
        var leftPx: CGFloat = 0
        var bottomPx: CGFloat = 0
        var rightPx: CGFloat = 0

        for annotation in annotations {
            let box = CanvasGeometry.visualBoundingBox(for: annotation, scaleFactor: scale)
                .union(annotation.boundingBox)
            if box.minX < 0 {
                leftPx = max(leftPx, -box.minX)
            }
            if box.minY < 0 {
                topPx = max(topPx, -box.minY)
            }
            if box.maxX > orientedPixelSize.width {
                rightPx = max(rightPx, box.maxX - orientedPixelSize.width)
            }
            if box.maxY > orientedPixelSize.height {
                bottomPx = max(bottomPx, box.maxY - orientedPixelSize.height)
            }
        }

        return ExtendedCanvasInsets(
            top: ceil(topPx / scale),
            left: ceil(leftPx / scale),
            bottom: ceil(bottomPx / scale),
            right: ceil(rightPx / scale)
        )
    }

    // MARK: - Helpers Delegating to Tools (With Safe Fallbacks for Stubs)

    private func rotateImage(_ image: CGImage, by rotation: DocumentRotation) throws -> CGImage {
        switch rotation {
        case .deg0:
            return image
        case .deg90:
            do {
                return try imageProcessing.rotate90(image, clockwise: true)
            } catch JiestError.notImplemented {
                return try CanvasGeometry.rotateCGImage(image, by: .deg90)
            }
        case .deg180:
            do {
                let first = try imageProcessing.rotate90(image, clockwise: true)
                return try imageProcessing.rotate90(first, clockwise: true)
            } catch JiestError.notImplemented {
                return try CanvasGeometry.rotateCGImage(image, by: .deg180)
            }
        case .deg270:
            do {
                return try imageProcessing.rotate90(image, clockwise: false)
            } catch JiestError.notImplemented {
                return try CanvasGeometry.rotateCGImage(image, by: .deg270)
            }
        }
    }

    private func downscaleImageTo1x(_ image: CGImage, currentScaleFactor: CGFloat) throws -> CGImage {
        let expectedW = max(1, Int((CGFloat(image.width) / currentScaleFactor).rounded()))
        let expectedH = max(1, Int((CGFloat(image.height) / currentScaleFactor).rounded()))
        do {
            let result = try imageProcessing.downscaleTo1x(image, currentScaleFactor: currentScaleFactor)
            // If StubImageProcessingService returned the unscaled image unchanged when downscaling was expected, apply local downscale
            if result.width == image.width && expectedW < image.width {
                return try CanvasGeometry.resizeCGImage(image, width: expectedW, height: expectedH, interpolation: .highQuality)
            }
            return result
        } catch JiestError.notImplemented {
            return try CanvasGeometry.resizeCGImage(image, width: expectedW, height: expectedH, interpolation: .highQuality)
        }
    }
}
