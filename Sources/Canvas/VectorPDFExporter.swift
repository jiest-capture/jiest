import CoreGraphics
import CoreText
import Foundation

/// Exports a `ScreenshotDocument` into a crisp vector PDF via `CGPDFContext`.
/// The cropped/rotated base image (plus optional backdrop and pixel-level conceal/spotlight/magnifier layers)
/// is embedded as the raster layer while vector shapes, hand-drawn paths, tapered arrows, counters with
/// pointer tips, shadows, rulers, and CoreText text remain scalable vectors aligned to `contentOrigin`.
struct VectorPDFExporter: Sendable {
    let renderer: CanvasRenderer

    func exportPDF(
        _ document: ScreenshotDocument,
        includeBackdrop: Bool,
        downscaleTo1x: Bool
    ) throws -> Data {
        let scale = max(1.0, document.scaleFactor)
        let shouldApplyBackdrop = includeBackdrop && document.backdrop.isEnabled

        // Split annotations into raster-dependent layers (conceal, spotlight, magnifier, imageOverlay)
        // and crisp vector layers (line, arrow, rectangle, oval, text, freehand, highlighter, counter, ruler).
        var rasterOnlyDoc = document
        try document.requireOutputReady()
        // Never embed readable text or paths beneath a redaction in the exported PDF.
        let flatten = document.annotations.contains {
            if case .conceal = $0.kind { return true }
            return false
        }
        let vectorAnnotations = flatten ? [] : document.annotations.filter { Self.isVectorEligible($0) }
        let rasterAnnotations = flatten ? document.annotations : document.annotations.filter { !Self.isVectorEligible($0) }

        let insets = renderer.computeExtendedCanvasInsets(for: document)
        rasterOnlyDoc.annotations = rasterAnnotations
        rasterOnlyDoc.extendedCanvas = insets

        // Render base + raster annotations (+ backdrop chrome/gradient when enabled) at full scale
        // so layout.contentOrigin and layout.visibleContentRect are exact in top-left pixel coordinates.
        let layout = try renderer.renderDocumentWithLayout(
            rasterOnlyDoc,
            includeBackdrop: shouldApplyBackdrop,
            downscaleTo1x: false,
            excludingAnnotationIDs: []
        )

        let pageWidthPt = max(1.0, CGFloat(layout.image.width) / scale)
        let pageHeightPt = max(1.0, CGFloat(layout.image.height) / scale)
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidthPt, height: pageHeightPt)

        // Optional 1x downscale of the embedded raster layer to reduce PDF file size while keeping vectors crisp.
        let backgroundRaster: CGImage
        if downscaleTo1x && scale > 1.0 {
            let targetW = max(1, Int(pageWidthPt.rounded()))
            let targetH = max(1, Int(pageHeightPt.rounded()))
            backgroundRaster = (try? CanvasGeometry.resizeCGImage(
                layout.image,
                width: targetW,
                height: targetH,
                interpolation: .highQuality
            )) ?? layout.image
        } else {
            backgroundRaster = layout.image
        }

        let outputData = NSMutableData()
        guard let consumer = CGDataConsumer(data: outputData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw JiestError.imageEncodingFailed("Could not allocate vector PDF graphics context.")
        }

        ctx.beginPDFPage(nil)
        ctx.interpolationQuality = .high

        // 1. Draw base screenshot + raster-only annotations (+ optional backdrop & window chrome)
        ctx.draw(backgroundRaster, in: mediaBox)

        // 2. Overlay crisp vector annotations in top-left canonical pixel space mapped to PDF points
        if !vectorAnnotations.isEmpty {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: pageHeightPt)
            ctx.scaleBy(x: 1.0 / scale, y: -1.0 / scale)

            if shouldApplyBackdrop, let visibleClip = layout.visibleContentRect {
                ctx.clip(to: visibleClip)
            }

            for annotation in vectorAnnotations.sorted(by: { $0.zIndex < $1.zIndex }) {
                renderer.annotationRenderer.drawSingleAnnotation(
                    annotation,
                    in: ctx,
                    scaleFactor: scale,
                    originOffset: layout.contentOrigin
                )
            }
            ctx.restoreGState()
        }

        ctx.endPDFPage()
        ctx.closePDF()
        return outputData as Data
    }

    private static func isVectorEligible(_ annotation: Annotation) -> Bool {
        switch annotation.kind {
        case .line, .arrow, .rectangle, .oval, .text, .freehand, .highlighter, .counter, .ruler:
            return true
        case .conceal, .spotlight, .magnifier, .imageOverlay, .callout, .keycap, .watermark, .polyline:
            return false
        }
    }
}
