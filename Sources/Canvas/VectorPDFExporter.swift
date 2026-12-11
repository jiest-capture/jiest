import CoreGraphics
import CoreText
import Foundation

/// Exports a `ScreenshotDocument` into a crisp vector PDF via `CGPDFContext`.
/// The cropped/rotated base image (plus any pixel-level conceal effects) is embedded as a lossless
/// raster layer while vector shapes, arrows, counters, rulers, and CoreText text remain scalable vectors.
struct VectorPDFExporter: Sendable {
    let renderer: CanvasRenderer

    func exportPDF(
        _ document: ScreenshotDocument,
        includeBackdrop: Bool,
        downscaleTo1x: Bool
    ) throws -> Data {
        let scale = max(1.0, document.scaleFactor)
        let effectiveScale: CGFloat = (downscaleTo1x && scale > 1.0) ? 1.0 : scale

        // Split annotations into raster-dependent layers (conceal, spotlight, magnifier, imageOverlay)
        // and crisp vector layers (line, arrow, rectangle, oval, text, freehand, highlighter, counter, ruler).
        var rasterOnlyDoc = document
        let vectorAnnotations = document.annotations.filter { Self.isVectorEligible($0) }
        let rasterAnnotations = document.annotations.filter { !Self.isVectorEligible($0) }

        // If backdrop is enabled, render the full document cleanly when backdrop geometry offsets the card,
        // otherwise keep base + raster annotations on the bottom PDF layer and vector annotations sharp on top.
        if includeBackdrop && document.backdrop.isEnabled {
            let fullImage = try renderer.renderDocument(
                document,
                includeBackdrop: true,
                downscaleTo1x: downscaleTo1x
            )
            return try writeSingleLayerPDF(image: fullImage, scale: effectiveScale)
        }

        rasterOnlyDoc.annotations = rasterAnnotations
        let insets = renderer.computeExtendedCanvasInsets(for: document)
        rasterOnlyDoc.extendedCanvas = insets
        let baseRaster = try renderer.renderDocument(
            rasterOnlyDoc,
            includeBackdrop: false,
            downscaleTo1x: false
        )

        let pageWidthPt = max(1.0, CGFloat(baseRaster.width) / scale)
        let pageHeightPt = max(1.0, CGFloat(baseRaster.height) / scale)
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidthPt, height: pageHeightPt)

        let outputData = NSMutableData()
        guard let consumer = CGDataConsumer(data: outputData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw JiestError.imageEncodingFailed("Could not allocate vector PDF graphics context.")
        }

        ctx.beginPDFPage(nil)
        ctx.interpolationQuality = .high

        // 1. Draw base screenshot + raster-only annotations (blur/mosaic/erase/spotlight)
        ctx.draw(baseRaster, in: mediaBox)

        // 2. Overlay crisp vector annotations in document coordinate space scaled into PDF points
        let originOffsetPx = CGPoint(
            x: (insets.left * scale).rounded(),
            y: (insets.top * scale).rounded()
        )
        ctx.saveGState()
        // Map physical pixel coordinates (top-left origin) -> PDF point coordinates (bottom-left origin)
        ctx.scaleBy(x: 1.0 / scale, y: 1.0 / scale)
        let canvasHeightPx = CGFloat(baseRaster.height)

        for annotation in vectorAnnotations.sorted(by: { $0.zIndex < $1.zIndex }) {
            drawVectorAnnotation(
                annotation,
                in: ctx,
                canvasHeightPx: canvasHeightPx,
                originOffset: originOffsetPx,
                scale: scale
            )
        }
        ctx.restoreGState()

        ctx.endPDFPage()
        ctx.closePDF()
        return outputData as Data
    }

    private func writeSingleLayerPDF(image: CGImage, scale: CGFloat) throws -> Data {
        let pageW = max(1.0, CGFloat(image.width) / scale)
        let pageH = max(1.0, CGFloat(image.height) / scale)
        var mediaBox = CGRect(x: 0, y: 0, width: pageW, height: pageH)
        let out = NSMutableData()
        guard let consumer = CGDataConsumer(data: out),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw JiestError.imageEncodingFailed("Could not allocate PDF graphics context.")
        }
        ctx.beginPDFPage(nil)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: mediaBox)
        ctx.endPDFPage()
        ctx.closePDF()
        return out as Data
    }

    private static func isVectorEligible(_ annotation: Annotation) -> Bool {
        switch annotation.kind {
        case .line, .arrow, .rectangle, .oval, .text, .freehand, .highlighter, .counter, .ruler:
            return true
        case .conceal, .spotlight, .magnifier, .imageOverlay:
            return false
        }
    }

    private func drawVectorAnnotation(
        _ annotation: Annotation,
        in ctx: CGContext,
        canvasHeightPx: CGFloat,
        originOffset: CGPoint,
        scale: CGFloat
    ) {
        func pt(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x + originOffset.x, y: canvasHeightPx - (p.y + originOffset.y))
        }
        func rect(_ r: CGRect) -> CGRect {
            let s = r.standardized
            return CGRect(
                x: s.minX + originOffset.x,
                y: canvasHeightPx - (s.maxY + originOffset.y),
                width: s.width,
                height: s.height
            )
        }

        let style = annotation.style
        let strokeW = style.resolvedStrokeWidth * scale
        let cgColor = style.strokeColor.cgColor

        ctx.saveGState()
        ctx.setAlpha(style.opacity)
        ctx.setStrokeColor(cgColor)
        ctx.setFillColor(cgColor)
        ctx.setLineWidth(strokeW)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        if style.lineStyle == .dashed {
            ctx.setLineDash(phase: 0, lengths: [strokeW * 3.0, strokeW * 2.0])
        }

        switch annotation.kind {
        case .line(let s, let e):
            ctx.move(to: pt(s))
            ctx.addLine(to: pt(e))
            ctx.strokePath()

        case .arrow(let s, let e, let c):
            let p0 = pt(s)
            let p2 = pt(e)
            ctx.move(to: p0)
            let tangentFrom: CGPoint
            if let c {
                let pc = pt(c)
                ctx.addQuadCurve(to: p2, control: pc)
                tangentFrom = pc
            } else {
                ctx.addLine(to: p2)
                tangentFrom = p0
            }
            ctx.strokePath()
            drawArrowHead(in: ctx, tip: p2, from: tangentFrom, strokeW: strokeW)
            if style.arrowType == .double {
                drawArrowHead(in: ctx, tip: p0, from: c.map(pt) ?? p2, strokeW: strokeW)
            }

        case .rectangle(let r):
            let cgR = rect(r)
            let radius = min(style.cornerRadius * scale, min(cgR.width, cgR.height) * 0.5)
            let path = CGPath(roundedRect: cgR, cornerWidth: radius, cornerHeight: radius, transform: nil)
            fillAndStroke(path: path, style: style, cgColor: cgColor, in: ctx)

        case .oval(let r):
            let path = CGPath(ellipseIn: rect(r), transform: nil)
            fillAndStroke(path: path, style: style, cgColor: cgColor, in: ctx)

        case .freehand(let points):
            guard points.count >= 2 else { break }
            ctx.move(to: pt(points[0]))
            for p in points.dropFirst() { ctx.addLine(to: pt(p)) }
            ctx.strokePath()

        case .highlighter(let points):
            guard points.count >= 2 else { break }
            ctx.setAlpha(style.opacity * 0.35)
            ctx.setLineWidth(strokeW * 3.0)
            ctx.move(to: pt(points[0]))
            for p in points.dropFirst() { ctx.addLine(to: pt(p)) }
            ctx.strokePath()

        case .text(let origin, let boxSize, let content):
            let fgColor: CGColor = (style.fillMode == .opaque)
                ? CGColor(red: 1, green: 1, blue: 1, alpha: 1)
                : cgColor
            let layout = CanvasGeometry.layoutText(
                origin: origin,
                boxSize: boxSize,
                content: content,
                style: style,
                scaleFactor: scale,
                foregroundColor: fgColor
            )
            let bgCG = rect(layout.bgRect)
            if style.fillMode != .transparent {
                let fillAlpha: CGFloat = (style.fillMode == .opaque) ? 1.0 : 0.22
                let radius = min(style.cornerRadius * scale, min(bgCG.width, bgCG.height) * 0.5)
                let bgPath = CGPath(roundedRect: bgCG, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.saveGState()
                ctx.setFillColor(cgColor.copy(alpha: fillAlpha) ?? cgColor)
                ctx.addPath(bgPath)
                ctx.fillPath()
                ctx.restoreGState()
            }
            let textCG = rect(layout.textRect)
            let framePath = CGPath(rect: textCG, transform: nil)
            let ctFrame = CTFramesetterCreateFrame(layout.framesetter, CFRange(location: 0, length: 0), framePath, nil)
            ctx.textMatrix = .identity
            CTFrameDraw(ctFrame, ctx)

        case .counter(let position, let label, _, _):
            let center = pt(position)
            let radius = max(style.resolvedFontSize * 0.72, 14) * scale
            let circleRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            ctx.fillEllipse(in: circleRect)
            let font = CanvasGeometry.resolveCTFont(style: style, size: radius * 1.1)
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)
            ]
            let attrStr = CFAttributedStringCreate(nil, label as CFString, attrs as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attrStr)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: center.x - bounds.midX, y: center.y - bounds.midY)
            CTLineDraw(line, ctx)

        case .ruler(let s, let e, let unit):
            let p0 = pt(s)
            let p1 = pt(e)
            ctx.move(to: p0)
            ctx.addLine(to: p1)
            ctx.strokePath()
            let distPx = hypot(e.x - s.x, e.y - s.y)
            let val = (unit == .pixels) ? Int(distPx.rounded()) : Int((distPx / scale).rounded())
            let label = "\(val) \(unit.shortLabel.lowercased())"
            let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            let font = CanvasGeometry.resolveCTFont(style: style, size: 11 * scale)
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: cgColor
            ]
            let attrStr = CFAttributedStringCreate(nil, label as CFString, attrs as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: mid.x + 4 * scale, y: mid.y + 4 * scale)
            CTLineDraw(line, ctx)

        case .conceal, .spotlight, .magnifier, .imageOverlay:
            break
        }

        ctx.restoreGState()
    }

    private func fillAndStroke(path: CGPath, style: AnnotationStyle, cgColor: CGColor, in ctx: CGContext) {
        if style.fillMode != .transparent {
            let alpha: CGFloat = (style.fillMode == .opaque) ? 1.0 : 0.22
            ctx.saveGState()
            ctx.setFillColor(cgColor.copy(alpha: alpha) ?? cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.restoreGState()
        }
        ctx.addPath(path)
        ctx.strokePath()
    }

    private func drawArrowHead(in ctx: CGContext, tip: CGPoint, from: CGPoint, strokeW: CGFloat) {
        let angle = atan2(tip.y - from.y, tip.x - from.x)
        let headLen = max(strokeW * 3.2, 12.0)
        let spread: CGFloat = .pi / 6.5
        let pA = CGPoint(x: tip.x - headLen * cos(angle - spread), y: tip.y - headLen * sin(angle - spread))
        let pB = CGPoint(x: tip.x - headLen * cos(angle + spread), y: tip.y - headLen * sin(angle + spread))
        ctx.move(to: tip)
        ctx.addLine(to: pA)
        ctx.addLine(to: pB)
        ctx.closePath()
        ctx.fillPath()
    }
}
