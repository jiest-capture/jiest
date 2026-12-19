import AppKit
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO

/// Compatible text outline toggle backed by existing `AnnotationStyle` fields (no `Core/Models` schema change required).
public extension AnnotationStyle {
    /// Enables high-contrast outer text stroke when `fillMode == .transparent`.
    var hasTextOutline: Bool {
        get { arrowAlternateStyle }
        set { arrowAlternateStyle = newValue }
    }
}

/// Pure `Sendable` renderer for all 13 Jiest annotation types (SPEC §5).
struct AnnotationRenderer: Sendable {
    let imageProcessing: any ImageProcessingServicing
    let imageEncoding: any ImageEncodingServicing

    init(
        imageProcessing: any ImageProcessingServicing,
        imageEncoding: any ImageEncodingServicing
    ) {
        self.imageProcessing = imageProcessing
        self.imageEncoding = imageEncoding
    }

    // MARK: - Full Multi-Layer Annotation Compositor

    /// Composites `annotations` onto `baseImage` (in canonical top-left pixel coordinates shifted by `originOffset`).
    func render(
        annotations: [Annotation],
        onto baseImage: CGImage,
        scaleFactor: CGFloat,
        originOffset: CGPoint = .zero
    ) throws -> CGImage {
        guard !annotations.isEmpty else { return baseImage }

        // Stable sort by zIndex preserving insertion order for ties. Hidden layers stay out of the bitmap.
        let ordered = annotations.enumerated()
            .filter { !$0.element.isHidden }
            .sorted { lhs, rhs in
                if lhs.element.zIndex != rhs.element.zIndex {
                    return lhs.element.zIndex < rhs.element.zIndex
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        let allSpotlights = ordered.filter {
            if case .spotlight = $0.kind { return true }
            return false
        }

        var workingImage = baseImage
        var pendingBatch: [Annotation] = []
        var spotlightMaskRendered = false

        func flushBatch() throws {
            guard !pendingBatch.isEmpty else { return }
            let batch = pendingBatch
            pendingBatch.removeAll(keepingCapacity: true)
            workingImage = try renderVectorBatch(
                batch,
                onto: workingImage,
                scaleFactor: scaleFactor,
                originOffset: originOffset,
                allSpotlights: allSpotlights,
                spotlightMaskRendered: &spotlightMaskRendered
            )
        }

        for annotation in ordered {
            switch annotation.kind {
            case .conceal(let rect, let mode, let shape, let textBoxes):
                try flushBatch()
                workingImage = try applyConceal(
                    to: workingImage,
                    rect: rect.offsetBy(dx: originOffset.x, dy: originOffset.y),
                    mode: mode,
                    shape: shape,
                    textBoxes: textBoxes?.map { $0.offsetBy(dx: originOffset.x, dy: originOffset.y) },
                    intensity: annotation.style.concealIntensity,
                    granularity: annotation.style.mosaicGranularity
                )
            case .magnifier:
                try flushBatch()
                workingImage = try renderMagnifier(
                    annotation,
                    onto: workingImage,
                    scaleFactor: scaleFactor,
                    originOffset: originOffset
                )
            default:
                pendingBatch.append(annotation)
            }
        }

        try flushBatch()
        return workingImage
    }

    // MARK: - Vector & Overlay Batch Renderer

    private func renderVectorBatch(
        _ batch: [Annotation],
        onto baseImage: CGImage,
        scaleFactor: CGFloat,
        originOffset: CGPoint,
        allSpotlights: [Annotation],
        spotlightMaskRendered: inout Bool
    ) throws -> CGImage {
        let width = baseImage.width
        let height = baseImage.height
        guard let ctx = CanvasGeometry.makeRGBAContext(width: width, height: height) else {
            throw JiestError.imageProcessingFailed("Could not create annotation graphics context.")
        }

        // Draw underlying base bitmap upright (CG bottom-left space)
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Flip to canonical top-left-origin pixel coordinates
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        let canvasBounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))

        for annotation in batch {
            if case .spotlight = annotation.kind, !spotlightMaskRendered {
                drawUnifiedSpotlightDimMask(
                    spotlights: allSpotlights,
                    canvasBounds: canvasBounds,
                    originOffset: originOffset,
                    in: ctx
                )
                spotlightMaskRendered = true
            }
            drawSingleAnnotation(
                annotation,
                in: ctx,
                scaleFactor: scaleFactor,
                originOffset: originOffset,
                sourceImageForMagnifier: baseImage,
                canvasBounds: canvasBounds
            )
        }

        ctx.restoreGState()
        guard let output = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Could not materialize annotated CGImage.")
        }
        return output
    }

    // MARK: - Public Single-Annotation Draw Entry Point (Also Used For Live Preview)

    /// Draws a single annotation into a top-left-origin (`isFlipped`) `CGContext`.
    func drawSingleAnnotation(
        _ annotation: Annotation,
        in ctx: CGContext,
        scaleFactor: CGFloat,
        originOffset: CGPoint = .zero,
        sourceImageForMagnifier: CGImage? = nil,
        canvasBounds: CGRect = .null
    ) {
        let scale = max(1.0, scaleFactor)
        ctx.saveGState()
        ctx.translateBy(x: originOffset.x, y: originOffset.y)

        switch annotation.kind {
        case .arrow(let start, let end, let control):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawArrow(start: start, end: end, controlPoint: control, style: annotation.style, scale: scale, in: ctx)
            }
        case .line(let start, let end):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawLine(start: start, end: end, style: annotation.style, scale: scale, in: ctx)
            }
        case .rectangle(let rect):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawRectangle(rect: rect.standardized, style: annotation.style, scale: scale, in: ctx)
            }
        case .oval(let rect):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawOval(rect: rect.standardized, style: annotation.style, scale: scale, in: ctx)
            }
        case .text(let origin, let boxSize, let content):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawText(origin: origin, boxSize: boxSize, content: content, style: annotation.style, scale: scale, in: ctx)
            }
        case .freehand(let points):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawFreehand(points: points, style: annotation.style, scale: scale, in: ctx)
            }
        case .highlighter(let points):
            drawHighlighter(points: points, style: annotation.style, scale: scale, in: ctx)
        case .conceal(let rect, let mode, let shape, _):
            drawConcealPreview(
                rect: rect.standardized,
                mode: mode,
                shape: shape,
                style: annotation.style,
                scale: scale,
                originOffset: originOffset,
                sourceImage: sourceImageForMagnifier,
                in: ctx
            )
        case .spotlight(let rect, let shape):
            drawSpotlightBorder(rect: rect.standardized, shape: shape, style: annotation.style, scale: scale, in: ctx)
        case .counter(let position, let label, let angle, let visible):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawCounter(position: position, label: label, pointerAngle: angle, pointerVisible: visible, style: annotation.style, scale: scale, in: ctx)
            }
        case .magnifier(let srcCenter, let srcRadius, let calloutCenter, let calloutRadius):
            drawMagnifierInContext(
                sourceCenter: srcCenter,
                sourceRadius: srcRadius,
                calloutCenter: calloutCenter,
                calloutRadius: calloutRadius,
                style: annotation.style,
                scale: scale,
                originOffset: originOffset,
                sourceImage: sourceImageForMagnifier,
                in: ctx
            )
        case .ruler(let start, let end, let unit):
            drawRuler(start: start, end: end, unit: unit, style: annotation.style, scaleFactor: scale, in: ctx)
        case .imageOverlay(let rect, let pngData, let isSemiTransparent, let cornerRadius):
            drawImageOverlay(
                rect: rect.standardized,
                pngData: pngData,
                isSemiTransparent: isSemiTransparent,
                cornerRadius: cornerRadius,
                style: annotation.style,
                scale: scale,
                in: ctx
            )
        case .callout(let rect, let tailTip, let content):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawCallout(rect: rect, tailTip: tailTip, content: content, style: annotation.style, scale: scale, in: ctx)
            }
        case .keycap(let position, let keys):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawKeycap(position: position, keys: keys, style: annotation.style, scale: scale, in: ctx)
            }
        case .watermark(let text, let tiled, let angleDegrees, let opacity, let fontSize):
            drawWatermark(
                text: text,
                tiled: tiled,
                angleDegrees: angleDegrees,
                opacity: opacity,
                fontSize: fontSize,
                style: annotation.style,
                scale: scale,
                canvasBounds: canvasBounds,
                in: ctx
            )
        case .polyline(let points, let hasArrowhead):
            withOpacityLayer(opacity: annotation.style.opacity, in: ctx) {
                drawPolyline(points: points, hasArrowhead: hasArrowhead, style: annotation.style, scale: scale, in: ctx)
            }
        }

        ctx.restoreGState()
    }

    /// Renders a vector annotation inside a single CoreGraphics transparency layer whenever `opacity < 0.999`
    /// so overlapping sub-parts (e.g. arrow shaft + arrowhead, shape border + fill, text glyphs + pill) composite
    /// seamlessly with zero dark overlap seams.
    private func withOpacityLayer(
        opacity: CGFloat,
        in ctx: CGContext,
        draw: () -> Void
    ) {
        let clamped = min(max(opacity, 0.0), 1.0)
        guard clamped > 0.001 else { return }
        if clamped < 0.999 {
            ctx.saveGState()
            ctx.setAlpha(clamped)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            draw()
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        } else {
            draw()
        }
    }

    // MARK: - 1. Arrow (Shape / Line / Double + Curved Arch + Hand-Drawn)

    private func drawArrow(
        start: CGPoint,
        end: CGPoint,
        controlPoint: CGPoint?,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        let totalLen = hypot(end.x - start.x, end.y - start.y)
        guard totalLen > 1.0 else { return }

        let strokeW = style.resolvedStrokeWidth * scale
        let color = style.strokeColor.cgColor
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)

        let endTangentAngle: CGFloat
        let startTangentAngle: CGFloat
        if let ctrl = controlPoint {
            endTangentAngle = atan2(end.y - ctrl.y, end.x - ctrl.x)
            startTangentAngle = atan2(start.y - ctrl.y, start.x - ctrl.x)
        } else {
            endTangentAngle = atan2(end.y - start.y, end.x - start.x)
            startTangentAngle = endTangentAngle + .pi
        }

        switch style.arrowType {
        case .shape:
            drawTaperedShapeArrow(
                start: start,
                end: end,
                controlPoint: controlPoint,
                endAngle: endTangentAngle,
                strokeW: strokeW,
                color: color,
                style: style,
                scale: scale,
                in: ctx
            )
        case .line:
            drawStrokedArrow(
                start: start,
                end: end,
                controlPoint: controlPoint,
                startAngle: startTangentAngle,
                endAngle: endTangentAngle,
                doubleHeaded: false,
                strokeW: strokeW,
                color: color,
                style: style,
                scale: scale,
                in: ctx
            )
        case .double:
            drawStrokedArrow(
                start: start,
                end: end,
                controlPoint: controlPoint,
                startAngle: startTangentAngle,
                endAngle: endTangentAngle,
                doubleHeaded: true,
                strokeW: strokeW,
                color: color,
                style: style,
                scale: scale,
                in: ctx
            )
        }
    }

    private func drawTaperedShapeArrow(
        start: CGPoint,
        end: CGPoint,
        controlPoint: CGPoint?,
        endAngle: CGFloat,
        strokeW: CGFloat,
        color: CGColor,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        let totalLen = hypot(end.x - start.x, end.y - start.y)
        let headLength = min(max(strokeW * 3.4, 16.0 * scale), max(8.0 * scale, totalLen * 0.65))
        let headHalfWidth = headLength * 0.56
        let neckHalfWidth = max(strokeW * 0.65, 2.5 * scale)
        let tailHalfWidth = max(strokeW * 0.22, 1.0 * scale)

        let neckPoint = CGPoint(
            x: end.x - cos(endAngle) * headLength * 0.78,
            y: end.y - sin(endAngle) * headLength * 0.78
        )
        let headBase = CGPoint(
            x: end.x - cos(endAngle) * headLength,
            y: end.y - sin(endAngle) * headLength
        )

        var prng = SplitMix64(seed: style.handDrawnSeed)
        let jitterAmp: CGFloat = style.isHandDrawn ? max(strokeW * 0.35, 1.8 * scale) : 0.0

        // Sample spine points from start to neckPoint
        let segments = controlPoint != nil || style.isHandDrawn ? 20 : 2
        var spine: [CGPoint] = []
        let ctrl = controlPoint ?? CGPoint(x: (start.x + neckPoint.x) * 0.5, y: (start.y + neckPoint.y) * 0.5)
        for i in 0...segments {
            let t = CGFloat(i) / CGFloat(segments)
            var pt = CanvasGeometry.quadraticBezierPoint(p0: start, p1: ctrl, p2: neckPoint, t: t)
            if style.isHandDrawn && i > 0 && i < segments {
                pt.x += prng.nextCGFloat(in: -jitterAmp...jitterAmp)
                pt.y += prng.nextCGFloat(in: -jitterAmp...jitterAmp)
            }
            spine.append(pt)
        }

        // Construct left and right edges of the tapered shaft
        var leftEdge: [CGPoint] = []
        var rightEdge: [CGPoint] = []
        for i in 0..<spine.count {
            let t = CGFloat(i) / CGFloat(max(1, spine.count - 1))
            let halfW = tailHalfWidth + (neckHalfWidth - tailHalfWidth) * t
            let prev = spine[max(0, i - 1)]
            let next = spine[min(spine.count - 1, i + 1)]
            let dx = next.x - prev.x
            let dy = next.y - prev.y
            let len = max(hypot(dx, dy), 0.001)
            let nx = -dy / len
            let ny = dx / len
            leftEdge.append(CGPoint(x: spine[i].x + nx * halfW, y: spine[i].y + ny * halfW))
            rightEdge.append(CGPoint(x: spine[i].x - nx * halfW, y: spine[i].y - ny * halfW))
        }

        let perpX = -sin(endAngle)
        let perpY = cos(endAngle)
        let barbLeft = CGPoint(x: headBase.x + perpX * headHalfWidth, y: headBase.y + perpY * headHalfWidth)
        let barbRight = CGPoint(x: headBase.x - perpX * headHalfWidth, y: headBase.y - perpY * headHalfWidth)

        let path = CGMutablePath()
        if let first = leftEdge.first {
            path.move(to: first)
            for pt in leftEdge.dropFirst() {
                path.addLine(to: pt)
            }
            path.addLine(to: barbLeft)
            path.addLine(to: end)
            path.addLine(to: barbRight)
            for pt in rightEdge.reversed() {
                path.addLine(to: pt)
            }
            path.closeSubpath()
        }

        ctx.setFillColor(color)
        ctx.addPath(path)
        ctx.fillPath()

        if style.arrowAlternateStyle {
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92))
            ctx.setLineWidth(max(1.5 * scale, strokeW * 0.25))
            ctx.setLineJoin(.round)
            ctx.addPath(path)
            ctx.strokePath()
        }
    }

    private func drawStrokedArrow(
        start: CGPoint,
        end: CGPoint,
        controlPoint: CGPoint?,
        startAngle: CGFloat,
        endAngle: CGFloat,
        doubleHeaded: Bool,
        strokeW: CGFloat,
        color: CGColor,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        let totalLen = hypot(end.x - start.x, end.y - start.y)
        let headLength = min(max(strokeW * 3.0, 14.0 * scale), max(8.0 * scale, totalLen * 0.55))
        let headAngleSpread: CGFloat = 0.52 // ~30°

        // Shorten shaft slightly when using filled heads so stroke cap doesn't poke past apex
        let trim = style.arrowAlternateStyle ? headLength * 0.65 : strokeW * 0.4
        let shaftEnd = CGPoint(x: end.x - cos(endAngle) * trim, y: end.y - sin(endAngle) * trim)
        let shaftStart = doubleHeaded
            ? CGPoint(x: start.x - cos(startAngle) * trim, y: start.y - sin(startAngle) * trim)
            : start

        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(strokeW)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        var prng = SplitMix64(seed: style.handDrawnSeed)

        func headWings(tip: CGPoint, directionAngle: CGFloat) -> (left: CGPoint, right: CGPoint) {
            let leftWing = CGPoint(
                x: tip.x - cos(directionAngle - headAngleSpread) * headLength,
                y: tip.y - sin(directionAngle - headAngleSpread) * headLength
            )
            let rightWing = CGPoint(
                x: tip.x - cos(directionAngle + headAngleSpread) * headLength,
                y: tip.y - sin(directionAngle + headAngleSpread) * headLength
            )
            return (leftWing, rightWing)
        }

        if !style.arrowAlternateStyle {
            // Stroke shaft and open chevron head(s) in a single path so there is zero overlap or self-shadow at the joint.
            let combined = CGMutablePath()
            if style.isHandDrawn {
                let jitter = max(strokeW * 0.32, 1.6 * scale)
                let shaftPath = makeSketchyCurvePath(
                    start: shaftStart,
                    end: shaftEnd,
                    control: controlPoint,
                    jitter: jitter,
                    prng: &prng
                )
                combined.addPath(shaftPath)
            } else {
                combined.move(to: shaftStart)
                if let ctrl = controlPoint {
                    combined.addQuadCurve(to: shaftEnd, control: ctrl)
                } else {
                    combined.addLine(to: shaftEnd)
                }
            }

            let endWings = headWings(tip: end, directionAngle: endAngle)
            combined.move(to: endWings.left)
            combined.addLine(to: end)
            combined.addLine(to: endWings.right)

            if doubleHeaded {
                let startWings = headWings(tip: start, directionAngle: startAngle)
                combined.move(to: startWings.left)
                combined.addLine(to: start)
                combined.addLine(to: startWings.right)
            }

            ctx.addPath(combined)
            ctx.strokePath()
        } else {
            if style.isHandDrawn {
                let jitter = max(strokeW * 0.32, 1.6 * scale)
                let shaftPath = makeSketchyCurvePath(
                    start: shaftStart,
                    end: shaftEnd,
                    control: controlPoint,
                    jitter: jitter,
                    prng: &prng
                )
                ctx.addPath(shaftPath)
                ctx.strokePath()
            } else {
                ctx.beginPath()
                ctx.move(to: shaftStart)
                if let ctrl = controlPoint {
                    ctx.addQuadCurve(to: shaftEnd, control: ctrl)
                } else {
                    ctx.addLine(to: shaftEnd)
                }
                ctx.strokePath()
            }

            func drawFilledHead(tip: CGPoint, directionAngle: CGFloat) {
                let wings = headWings(tip: tip, directionAngle: directionAngle)
                let tri = CGMutablePath()
                tri.move(to: tip)
                tri.addLine(to: wings.left)
                tri.addLine(to: wings.right)
                tri.closeSubpath()
                ctx.addPath(tri)
                ctx.fillPath()
            }

            drawFilledHead(tip: end, directionAngle: endAngle)
            if doubleHeaded {
                drawFilledHead(tip: start, directionAngle: startAngle)
            }
        }
    }

    // MARK: - 2. Line (Solid / Dashed + Hand-Drawn)

    private func drawLine(
        start: CGPoint,
        end: CGPoint,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        let strokeW = style.resolvedStrokeWidth * scale
        let color = style.strokeColor.cgColor
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)

        ctx.setStrokeColor(color)
        ctx.setLineWidth(strokeW)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        if style.lineStyle == .dashed {
            ctx.setLineDash(phase: 0, lengths: [strokeW * 3.0, strokeW * 2.2])
        }

        if style.isHandDrawn {
            var prng = SplitMix64(seed: style.handDrawnSeed)
            let path = makeSketchyCurvePath(
                start: start,
                end: end,
                control: nil,
                jitter: max(strokeW * 0.35, 1.5 * scale),
                prng: &prng
            )
            ctx.addPath(path)
            ctx.strokePath()
        } else {
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()
        }
    }

    // MARK: - 3. Rectangle (Fill Modes + Corner Radius + Hand-Drawn)

    private func drawRectangle(
        rect: CGRect,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        guard rect.width > 0.5 || rect.height > 0.5 else { return }
        let strokeW = style.resolvedStrokeWidth * scale
        let radius = min(style.cornerRadius * scale, min(rect.width, rect.height) * 0.5)
        let strokeColor = style.strokeColor.cgColor
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)

        let shapePath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        switch style.fillMode {
        case .transparent:
            break
        case .translucent:
            let fill = style.strokeColor.withAlpha(style.strokeColor.alpha * 0.24).cgColor
            ctx.setFillColor(fill)
            ctx.addPath(shapePath)
            ctx.fillPath()
        case .opaque:
            ctx.setFillColor(strokeColor)
            ctx.addPath(shapePath)
            ctx.fillPath()
        }

        if style.isHandDrawn {
            var prng = SplitMix64(seed: style.handDrawnSeed)
            let jitter = max(strokeW * 0.32, 1.6 * scale)
            let p1 = makeSketchyRectPath(rect: rect, jitter: jitter, prng: &prng)
            let p2 = makeSketchyRectPath(rect: rect.insetBy(dx: -jitter * 0.25, dy: -jitter * 0.25), jitter: jitter * 0.8, prng: &prng)
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(strokeW)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(p1)
            ctx.strokePath()
            ctx.setLineWidth(strokeW * 0.65)
            ctx.addPath(p2)
            ctx.strokePath()
        } else if style.fillMode != .opaque {
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(strokeW)
            ctx.setLineJoin(.round)
            ctx.addPath(shapePath)
            ctx.strokePath()
        }
    }

    // MARK: - 4. Oval / Ellipse (Fill Modes + Hand-Drawn)

    private func drawOval(
        rect: CGRect,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        guard rect.width > 0.5 || rect.height > 0.5 else { return }
        let strokeW = style.resolvedStrokeWidth * scale
        let strokeColor = style.strokeColor.cgColor
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)

        let ovalPath = CGPath(ellipseIn: rect, transform: nil)

        switch style.fillMode {
        case .transparent:
            break
        case .translucent:
            ctx.setFillColor(style.strokeColor.withAlpha(style.strokeColor.alpha * 0.24).cgColor)
            ctx.addPath(ovalPath)
            ctx.fillPath()
        case .opaque:
            ctx.setFillColor(strokeColor)
            ctx.addPath(ovalPath)
            ctx.fillPath()
        }

        if style.isHandDrawn {
            var prng = SplitMix64(seed: style.handDrawnSeed)
            let jitter = max(strokeW * 0.3, 1.5 * scale)
            let p1 = makeSketchyOvalPath(rect: rect, jitter: jitter, prng: &prng)
            let p2 = makeSketchyOvalPath(rect: rect, jitter: jitter * 0.85, prng: &prng)
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(strokeW)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(p1)
            ctx.strokePath()
            ctx.setLineWidth(strokeW * 0.6)
            ctx.addPath(p2)
            ctx.strokePath()
        } else if style.fillMode != .opaque {
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(strokeW)
            ctx.addPath(ovalPath)
            ctx.strokePath()
        }
    }

    // MARK: - 5. Text (Scale 0..7, Fill Pill, Hand-Drawn Font, Multi-Line Wrapping & Shadow)

    private func drawText(
        origin: CGPoint,
        boxSize: CGSize?,
        content: String,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        let textColor: BSColor
        switch style.fillMode {
        case .transparent:
            textColor = style.strokeColor
        case .translucent, .opaque:
            textColor = contrastingForeground(for: style.strokeColor)
        }

        let layout = CanvasGeometry.layoutText(
            origin: origin,
            boxSize: boxSize,
            content: content,
            style: style,
            scaleFactor: scale,
            foregroundColor: textColor.cgColor
        )
        let framesetter = layout.framesetter
        let bgRect = layout.bgRect

        // Draw pill/box background for translucent & opaque modes
        if style.fillMode != .transparent {
            ctx.saveGState()
            applyShadowIfNeeded(style: style, scale: scale, in: ctx)
            let bgAlpha: Double = (style.fillMode == .opaque) ? style.strokeColor.alpha : (style.strokeColor.alpha * 0.72)
            let pillRadius = min(max(style.cornerRadius * scale, 6.0 * scale), min(bgRect.width, bgRect.height) * 0.45)
            let pillPath = CGPath(roundedRect: bgRect, cornerWidth: pillRadius, cornerHeight: pillRadius, transform: nil)
            ctx.setFillColor(style.strokeColor.withAlpha(bgAlpha).cgColor)
            ctx.addPath(pillPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Draw text using CoreText in local unflipped coordinates
        let textRect = layout.textRect
        let framePath = CGPath(rect: CGRect(origin: .zero, size: CGSize(width: max(1, textRect.width), height: max(1, textRect.height))), transform: nil)
        let shouldDrawOutline = style.fillMode == .transparent && (style.hasTextOutline || style.customBorderWidth != nil)
        let ctmScale = max(0.1, hypot(ctx.ctm.a, ctx.ctm.b))
        let effectiveShadowScale = scale * ctmScale

        ctx.saveGState()
        ctx.translateBy(x: textRect.minX, y: textRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity

        if shouldDrawOutline {
            let fontSize = max(1.0, style.resolvedFontSize * scale)
            let outlineWidthPx = style.customBorderWidth.map { max(1.5, $0) * scale } ?? max(2.2 * scale, fontSize * 0.09)
            let strokePercent = min(max((outlineWidthPx / fontSize) * 200.0, 4.0), 32.0)
            let outlineColor = contrastingForeground(for: textColor)
            let strokeLayout = CanvasGeometry.layoutText(
                origin: origin,
                boxSize: boxSize,
                content: content,
                style: style,
                scaleFactor: scale,
                foregroundColor: textColor.cgColor,
                strokeColor: outlineColor.cgColor,
                strokeWidthPercent: strokePercent
            )
            ctx.saveGState()
            if style.hasShadow {
                let shadowLum = textColor.relativeLuminance > 0.5 ? 0.0 : 1.0
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -1.5 * effectiveShadowScale),
                    blur: 3.0 * effectiveShadowScale,
                    color: CGColor(srgbRed: shadowLum, green: shadowLum, blue: shadowLum, alpha: 0.45)
                )
            }
            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            let strokeFrame = CTFramesetterCreateFrame(strokeLayout.framesetter, CFRange(location: 0, length: 0), framePath, nil)
            CTFrameDraw(strokeFrame, ctx)
            ctx.restoreGState()
        } else if style.fillMode == .transparent && style.hasShadow {
            let shadowLum = textColor.relativeLuminance > 0.5 ? 0.0 : 1.0
            ctx.setShadow(
                offset: CGSize(width: 0, height: -1.5 * effectiveShadowScale),
                blur: 3.0 * effectiveShadowScale,
                color: CGColor(srgbRed: shadowLum, green: shadowLum, blue: shadowLum, alpha: 0.45)
            )
        }

        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), framePath, nil)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }

    // MARK: - 6. Freehand (Smooth Spline + Single-Click Dot + Shape Correction)

    private func drawFreehand(
        points: [CGPoint],
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        guard !points.isEmpty else { return }

        // Honor stored shape correction if not already snapped to a rect/oval annotation
        if style.shapeCorrection != .none && points.count >= 4 {
            let corrected = FreehandShapeDetector.processStroke(points: points, mode: style.shapeCorrection)
            switch corrected {
            case .rectangle(let rect):
                drawRectangle(rect: rect, style: style, scale: scale, in: ctx)
                return
            case .oval(let rect):
                drawOval(rect: rect, style: style, scale: scale, in: ctx)
                return
            case .freehand:
                break
            }
        }

        let strokeW = style.resolvedStrokeWidth * scale
        let color = style.strokeColor.cgColor
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)

        let bounds = CanvasGeometry.rectFromPoints(points)
        // Single-click dot support (v1.9.1)
        if points.count == 1 || (bounds.width < 2.0 && bounds.height < 2.0) {
            let center = points[0]
            let r = max(strokeW * 0.55, 2.0 * scale)
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            return
        }

        let smoothPath = makeSmoothQuadraticPath(through: points)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(strokeW)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(smoothPath)
        ctx.strokePath()
    }

    // MARK: - 7. Highlighter (Wide Translucent Marker Stroke)

    private func drawHighlighter(
        points: [CGPoint],
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        guard !points.isEmpty else { return }
        let width = max(style.resolvedStrokeWidth * 3.0 * scale, 12.0 * scale)
        let alpha = min(style.strokeColor.alpha, 0.42) * Double(style.opacity)
        let color = style.strokeColor.withAlpha(alpha).cgColor

        ctx.saveGState()
        // Multiply blend keeps dark underlying text crisp while glowing brightly on light backgrounds
        ctx.setBlendMode(style.strokeColor.relativeLuminance > 0.35 ? .multiply : .normal)
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        if points.count == 1 {
            let r = width * 0.5
            ctx.fillEllipse(in: CGRect(x: points[0].x - r, y: points[0].y - r, width: r * 2, height: r * 2))
        } else {
            ctx.addPath(makeSmoothQuadraticPath(through: points))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    // MARK: - 8. Conceal (Blur, Mosaic, Blur Text, Erase, Erase Text via Tools)

    private func applyConceal(
        to image: CGImage,
        rect: CGRect,
        mode: ConcealMode,
        shape: AnnotationShape,
        textBoxes: [CGRect]?,
        intensity: Int,
        granularity: Int
    ) throws -> CGImage {
        let clampedIntensity = min(max(intensity, 1), 9)
        let clampedGranularity = min(max(granularity, 4), 48)
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clipped = rect.standardized.intersection(imageBounds)
        guard !clipped.isEmpty, clipped.width >= 1, clipped.height >= 1 else { return image }

        switch mode {
        case .blur:
            do {
                return try imageProcessing.applyBlur(to: image, in: clipped, shape: shape, intensity: clampedIntensity)
            } catch JiestError.notImplemented {
                return try fallbackApplyBlur(to: image, in: clipped, shape: shape, intensity: clampedIntensity)
            }
        case .mosaic:
            do {
                return try imageProcessing.applyMosaic(
                    to: image,
                    in: clipped,
                    shape: shape,
                    granularity: clampedGranularity
                )
            } catch JiestError.notImplemented {
                return try fallbackApplyMosaic(to: image, in: clipped, shape: shape, granularity: clampedGranularity)
            }
        case .erase:
            do {
                return try imageProcessing.applySmartErase(to: image, in: clipped, shape: shape)
            } catch JiestError.notImplemented {
                return try fallbackApplySmartErase(to: image, in: clipped, shape: shape)
            }
        case .blurText, .eraseText:
            let boxes: [CGRect]
            if let textBoxes {
                if textBoxes.isEmpty { return image }
                boxes = textBoxes.compactMap {
                    let b = $0.standardized.intersection(imageBounds)
                    return (!b.isEmpty && b.width >= 1 && b.height >= 1) ? b : nil
                }
            } else {
                boxes = [clipped]
            }
            guard !boxes.isEmpty else { return image }
            do {
                return try imageProcessing.applyTextConceal(to: image, textBoxes: boxes, mode: mode, intensity: clampedIntensity)
            } catch JiestError.notImplemented {
                var result = image
                for box in boxes {
                    result = try (mode == .blurText)
                        ? fallbackApplyBlur(to: result, in: box, shape: .rectangle, intensity: clampedIntensity)
                        : fallbackApplySmartErase(to: result, in: box, shape: .rectangle)
                }
                return result
            }
        }
    }

    /// Preview placeholder drawn during active drag before mouseUp rasterization.
    /// For `.mosaic`, renders a real-time live mosaic preview of the underlying screenshot region at
    /// `style.mosaicGranularity` (falling back to a crisp pixel-grid tile pattern when `sourceImage` is unavailable).
    private func drawConcealPreview(
        rect: CGRect,
        mode: ConcealMode,
        shape: AnnotationShape,
        style: AnnotationStyle,
        scale: CGFloat,
        originOffset: CGPoint,
        sourceImage: CGImage?,
        in ctx: CGContext
    ) {
        guard rect.width > 1 && rect.height > 1 else { return }
        let path: CGPath = (shape == .oval) ? CGPath(ellipseIn: rect, transform: nil) : CGPath(rect: rect, transform: nil)

        if mode == .mosaic {
            let blockSize = min(max(style.mosaicGranularity, 4), 48)
            var drewLiveMosaic = false

            if let sourceImage {
                let imageBounds = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
                let srcRect = rect
                    .offsetBy(dx: originOffset.x, dy: originOffset.y)
                    .standardized
                    .integral
                    .intersection(imageBounds)
                if !srcRect.isEmpty && srcRect.width >= 1 && srcRect.height >= 1,
                   let cropped = sourceImage.cropping(to: srcRect) {
                    let localRect = CGRect(origin: .zero, size: srcRect.size)
                    let mosaicked: CGImage?
                    do {
                        mosaicked = try imageProcessing.applyMosaic(
                            to: cropped,
                            in: localRect,
                            shape: shape,
                            granularity: blockSize
                        )
                    } catch JiestError.notImplemented {
                        mosaicked = fallbackApplyMosaicPatch(cropped, shape: shape, granularity: blockSize)
                    } catch {
                        mosaicked = nil
                    }

                    if let mosaicked {
                        let drawRect = srcRect.offsetBy(dx: -originOffset.x, dy: -originOffset.y)
                        ctx.saveGState()
                        ctx.addPath(path)
                        ctx.clip()
                        ctx.interpolationQuality = .none
                        ctx.translateBy(x: drawRect.minX, y: drawRect.maxY)
                        ctx.scaleBy(x: 1, y: -1)
                        ctx.draw(mosaicked, in: CGRect(origin: .zero, size: drawRect.size))
                        ctx.restoreGState()
                        drewLiveMosaic = true
                    }
                }
            }

            if !drewLiveMosaic {
                // Crisp fallback pixel-grid indicator reflecting the exact granularity block size
                ctx.saveGState()
                ctx.addPath(path)
                ctx.clip()
                let cell = CGFloat(blockSize)
                let cols = Int(ceil(rect.width / cell))
                let rows = Int(ceil(rect.height / cell))
                let lightCell = CGColor(srgbRed: 0.78, green: 0.78, blue: 0.82, alpha: 0.45)
                let darkCell = CGColor(srgbRed: 0.30, green: 0.30, blue: 0.35, alpha: 0.45)
                for row in 0..<rows {
                    for col in 0..<cols {
                        ctx.setFillColor((row + col).isMultiple(of: 2) ? lightCell : darkCell)
                        ctx.fill(CGRect(
                            x: rect.minX + CGFloat(col) * cell,
                            y: rect.minY + CGFloat(row) * cell,
                            width: cell,
                            height: cell
                        ))
                    }
                }
                ctx.restoreGState()
            }

            // Double-contrast crisp dashed boundary so the dragged mosaic edge stays legible on any background
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.55))
            ctx.setLineWidth(2.0 * scale)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92))
            ctx.setLineWidth(1.25 * scale)
            ctx.setLineDash(phase: 0, lengths: [5 * scale, 3 * scale])
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()
            return
        }

        ctx.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.55, alpha: 0.35))
        ctx.addPath(path)
        ctx.fillPath()
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85))
        ctx.setLineWidth(1.5 * scale)
        ctx.setLineDash(phase: 0, lengths: [5 * scale, 3 * scale])
        ctx.addPath(path)
        ctx.strokePath()
    }

    private func fallbackApplyMosaic(
        to image: CGImage,
        in rect: CGRect,
        shape: AnnotationShape,
        granularity: Int
    ) throws -> CGImage {
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clamped = rect.standardized.integral.intersection(imageBounds)
        guard !clamped.isEmpty, clamped.width >= 1, clamped.height >= 1,
              let patch = image.cropping(to: clamped),
              let mosaickedPatch = fallbackApplyMosaicPatch(patch, shape: shape, granularity: granularity),
              let ctx = CanvasGeometry.makeRGBAContext(width: image.width, height: image.height) else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let cgPatchRect = CGRect(
            x: clamped.minX,
            y: CGFloat(image.height) - clamped.maxY,
            width: clamped.width,
            height: clamped.height
        )
        ctx.draw(mosaickedPatch, in: cgPatchRect)
        guard let rendered = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        return rendered
    }

    private func fallbackApplyMosaicPatch(
        _ patch: CGImage,
        shape: AnnotationShape,
        granularity: Int
    ) -> CGImage? {
        let pw = patch.width
        let ph = patch.height
        guard pw > 0, ph > 0,
              let ctx = CanvasGeometry.makeRGBAContext(width: pw, height: ph),
              let rawData = ctx.data else {
            return nil
        }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        let bytesPerRow = ctx.bytesPerRow
        let ptr = rawData.assumingMemoryBound(to: UInt8.self)
        let blockSize = min(max(granularity, 4), 48)
        let cx = Double(pw) * 0.5
        let cy = Double(ph) * 0.5
        let rx = max(0.5, Double(pw) * 0.5)
        let ry = max(0.5, Double(ph) * 0.5)

        func isInside(x: Int, y: Int) -> Bool {
            guard shape == .oval else { return true }
            let dx = (Double(x) + 0.5 - cx) / rx
            let dy = (Double(y) + 0.5 - cy) / ry
            return (dx * dx + dy * dy) <= 1.0
        }

        var by = 0
        while by < ph {
            let yEnd = min(by + blockSize, ph)
            var bx = 0
            while bx < pw {
                let xEnd = min(bx + blockSize, pw)
                var sumR = 0, sumG = 0, sumB = 0, sumA = 0, count = 0
                for y in by..<yEnd {
                    for x in bx..<xEnd where isInside(x: x, y: y) {
                        let o = y * bytesPerRow + x * 4
                        sumR += Int(ptr[o])
                        sumG += Int(ptr[o + 1])
                        sumB += Int(ptr[o + 2])
                        sumA += Int(ptr[o + 3])
                        count += 1
                    }
                }
                if count > 0 {
                    let half = count / 2
                    let avgA = UInt8(min(255, (sumA + half) / count))
                    let avgR = UInt8(min(Int(avgA), (sumR + half) / count))
                    let avgG = UInt8(min(Int(avgA), (sumG + half) / count))
                    let avgB = UInt8(min(Int(avgA), (sumB + half) / count))
                    for y in by..<yEnd {
                        for x in bx..<xEnd where isInside(x: x, y: y) {
                            let o = y * bytesPerRow + x * 4
                            ptr[o] = avgR
                            ptr[o + 1] = avgG
                            ptr[o + 2] = avgB
                            ptr[o + 3] = avgA
                        }
                    }
                }
                bx = xEnd
            }
            by = yEnd
        }
        return ctx.makeImage()
    }

    // Clean CoreImage fallbacks used ONLY when Tools stub throws `notImplemented`
    private func fallbackApplyBlur(to image: CGImage, in rect: CGRect, shape: AnnotationShape, intensity: Int) throws -> CGImage {
        let ciImage = CIImage(cgImage: image)
        let imgHeight = CGFloat(image.height)
        // Convert top-left rect to CI bottom-left rect
        let ciRect = CGRect(
            x: rect.minX,
            y: imgHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        let pixelScale = max(4.0, CGFloat(intensity) * 3.5)
        let blurred: CIImage
        if let pix = CIFilter(name: "CIPixellate") {
            pix.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
            pix.setValue(pixelScale, forKey: kCIInputScaleKey)
            guard let output = pix.outputImage else {
                throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
            }
            blurred = output.cropped(to: ciImage.extent)
        } else {
            blurred = ciImage.clampedToExtent().applyingGaussianBlur(sigma: Double(intensity) * 3.0).cropped(to: ciImage.extent)
        }

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        guard let blurredCG = ciContext.createCGImage(blurred, from: ciImage.extent),
              let ctx = CanvasGeometry.makeRGBAContext(width: image.width, height: image.height) else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.saveGState()
        if shape == .oval {
            ctx.addEllipse(in: ciRect)
        } else {
            ctx.addRect(ciRect)
        }
        ctx.clip()
        ctx.draw(blurredCG, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.restoreGState()
        guard let rendered = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        return rendered
    }

    private func fallbackApplySmartErase(to image: CGImage, in rect: CGRect, shape: AnnotationShape) throws -> CGImage {
        let fillColor = sampleBorderAverageColor(around: rect, in: image)
        guard let ctx = CanvasGeometry.makeRGBAContext(width: image.width, height: image.height) else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let cgRect = CGRect(
            x: rect.minX,
            y: CGFloat(image.height) - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        ctx.setFillColor(fillColor.cgColor)
        if shape == .oval {
            ctx.fillEllipse(in: cgRect)
        } else {
            ctx.fill(cgRect)
        }
        guard let rendered = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        return rendered
    }

    // MARK: - 9. Spotlight (Unified Multi-Cutout Dimming + Optional Border)

    private func drawUnifiedSpotlightDimMask(
        spotlights: [Annotation],
        canvasBounds: CGRect,
        originOffset: CGPoint,
        in ctx: CGContext
    ) {
        guard !spotlights.isEmpty else { return }
        let dimOpacity = spotlights.map(\.style.resolvedSpotlightDimOpacity).max() ?? 0.5

        let path = CGMutablePath()
        path.addRect(canvasBounds)

        for spot in spotlights {
            guard case .spotlight(let rect, let shape) = spot.kind else { continue }
            let r = rect.standardized.offsetBy(dx: originOffset.x, dy: originOffset.y)
            guard r.width > 0.5 && r.height > 0.5 else { continue }
            switch shape {
            case .rectangle:
                let radius = min(spot.style.cornerRadius, min(r.width, r.height) * 0.5)
                path.addRoundedRect(in: r, cornerWidth: radius, cornerHeight: radius)
            case .oval:
                path.addEllipse(in: r)
            }
        }

        ctx.saveGState()
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: dimOpacity))
        ctx.addPath(path)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
    }

    private func drawSpotlightBorder(
        rect: CGRect,
        shape: AnnotationShape,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        guard style.sizeLevel > 0, rect.width > 0.5, rect.height > 0.5 else { return }
        let borderWidth = max(1.5 * scale, style.sizeLevel * 1.5 * scale)
        ctx.setStrokeColor(style.strokeColor.withAlpha(Double(style.opacity)).cgColor)
        ctx.setLineWidth(borderWidth)
        switch shape {
        case .rectangle:
            let radius = min(style.cornerRadius * scale, min(rect.width, rect.height) * 0.5)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.strokePath()
        case .oval:
            ctx.strokeEllipse(in: rect)
        }
    }

    // MARK: - 10. Counter (Numbered Badge + Rotatable Pointer Nub)

    private func drawCounter(
        position: CGPoint,
        label: String,
        pointerAngle: CGFloat?,
        pointerVisible: Bool,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        let radius = max(style.resolvedFontSize * 0.72, 14.0) * scale
        let fillColor = style.strokeColor
        let textColor = contrastingForeground(for: style.strokeColor)

        let badgePath = CGMutablePath()
        if pointerVisible, let angle = pointerAngle {
            // Teardrop speech-pin silhouette: circle + smooth pointer nub pointing along `angle`
            let tipDist = radius * 1.62
            let tip = CGPoint(x: position.x + cos(angle) * tipDist, y: position.y + sin(angle) * tipDist)
            let spread: CGFloat = 0.48
            let rightTangent = CGPoint(x: position.x + cos(angle + spread) * radius, y: position.y + sin(angle + spread) * radius)

            badgePath.move(to: tip)
            badgePath.addLine(to: rightTangent)
            badgePath.addArc(
                center: position,
                radius: radius,
                startAngle: angle + spread,
                endAngle: angle - spread + 2.0 * .pi,
                clockwise: false
            )
            badgePath.addLine(to: tip)
            badgePath.closeSubpath()
        } else {
            badgePath.addEllipse(in: CGRect(x: position.x - radius, y: position.y - radius, width: radius * 2, height: radius * 2))
        }

        ctx.saveGState()
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)
        ctx.setFillColor(fillColor.cgColor)
        ctx.addPath(badgePath)
        ctx.fillPath()
        ctx.restoreGState()

        // Crisp subtle rim around badge
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.78))
        ctx.setLineWidth(max(1.2 * scale, radius * 0.08))
        ctx.addPath(badgePath)
        ctx.strokePath()
        ctx.restoreGState()

        // Draw centered numeral/alphabetic label via CoreText with adaptive fit for multi-char badges
        let displayLabel = label.isEmpty ? "1" : label
        let baseFontRatio: CGFloat
        switch displayLabel.count {
        case ...1:
            baseFontRatio = 1.15
        case 2:
            baseFontRatio = 0.90
        default:
            baseFontRatio = 0.72
        }
        var fontSize = radius * baseFontRatio
        var font = CTFontCreateWithName("SFProRounded-Bold" as CFString, fontSize, nil)
        var attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor.cgColor
        ]
        var attrStr = CFAttributedStringCreate(nil, displayLabel as CFString, attrs as CFDictionary)!
        var line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        var lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let maxLabelWidth = radius * 1.56
        if lineWidth > maxLabelWidth && lineWidth > 0 {
            fontSize = max(6.0 * scale, fontSize * (maxLabelWidth / lineWidth))
            font = CTFontCreateWithName("SFProRounded-Bold" as CFString, fontSize, nil)
            attrs[kCTFontAttributeName] = font
            attrStr = CFAttributedStringCreate(nil, displayLabel as CFString, attrs as CFDictionary)!
            line = CTLineCreateWithAttributedString(attrStr)
            lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        }

        ctx.saveGState()
        ctx.translateBy(x: position.x, y: position.y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: -lineWidth * 0.5, y: -(ascent - descent) * 0.48)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: - 11. Magnifier / Zoom Callout Lens

    private func renderMagnifier(
        _ annotation: Annotation,
        onto baseImage: CGImage,
        scaleFactor: CGFloat,
        originOffset: CGPoint
    ) throws -> CGImage {
        let width = baseImage.width
        let height = baseImage.height
        guard let ctx = CanvasGeometry.makeRGBAContext(width: width, height: height) else {
            throw JiestError.imageProcessingFailed("Failed to create magnifier context.")
        }
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        drawSingleAnnotation(
            annotation,
            in: ctx,
            scaleFactor: scaleFactor,
            originOffset: originOffset,
            sourceImageForMagnifier: baseImage
        )
        ctx.restoreGState()

        guard let out = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Failed to finalize magnifier image.")
        }
        return out
    }

    private func drawMagnifierInContext(
        sourceCenter: CGPoint,
        sourceRadius: CGFloat,
        calloutCenter: CGPoint,
        calloutRadius: CGFloat,
        style: AnnotationStyle,
        scale: CGFloat,
        originOffset: CGPoint,
        sourceImage: CGImage?,
        in ctx: CGContext
    ) {
        let outR = max(10, calloutRadius)
        let effectiveSrcR: CGFloat
        if abs(sourceRadius - outR) < 0.5 {
            effectiveSrcR = max(4, outR / max(1.2, style.magnifierZoomFactor))
        } else {
            effectiveSrcR = max(4, sourceRadius)
        }

        let offsetDist = hypot(calloutCenter.x - sourceCenter.x, calloutCenter.y - sourceCenter.y)
        let isOffsetCallout = offsetDist > 2.0

        // Draw source reticle & connecting leader line when callout is offset from source
        if isOffsetCallout {
            let angle = atan2(calloutCenter.y - sourceCenter.y, calloutCenter.x - sourceCenter.x)
            let p1 = CGPoint(x: sourceCenter.x + cos(angle) * effectiveSrcR, y: sourceCenter.y + sin(angle) * effectiveSrcR)
            let p2 = CGPoint(x: calloutCenter.x - cos(angle) * outR, y: calloutCenter.y - sin(angle) * outR)

            ctx.saveGState()
            ctx.setStrokeColor(style.strokeColor.withAlpha(0.85).cgColor)
            ctx.setLineWidth(max(1.5 * scale, style.resolvedStrokeWidth * 0.45 * scale))
            ctx.strokeEllipse(in: CGRect(x: sourceCenter.x - effectiveSrcR, y: sourceCenter.y - effectiveSrcR, width: effectiveSrcR * 2, height: effectiveSrcR * 2))
            if offsetDist > effectiveSrcR + outR {
                ctx.beginPath()
                ctx.move(to: p1)
                ctx.addLine(to: p2)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        let calloutRect = CGRect(x: calloutCenter.x - outR, y: calloutCenter.y - outR, width: outR * 2, height: outR * 2)

        // Drop shadow under lens
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4.0 * scale),
            blur: 10.0 * scale,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35)
        )
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: calloutRect)
        ctx.restoreGState()

        // Magnified pixel content clipped to lens circle
        if let sourceImage {
            let sampleCenterX = sourceCenter.x + originOffset.x
            let sampleCenterY = sourceCenter.y + originOffset.y
            let srcRect = CGRect(
                x: sampleCenterX - effectiveSrcR,
                y: sampleCenterY - effectiveSrcR,
                width: effectiveSrcR * 2,
                height: effectiveSrcR * 2
            )

            ctx.saveGState()
            ctx.addEllipse(in: calloutRect)
            ctx.clip()

            let imageBounds = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
            let clampedSrc = srcRect.intersection(imageBounds)
            if !clampedSrc.isEmpty, let cropped = sourceImage.cropping(to: clampedSrc) {
                // Map clampedSrc cleanly into calloutRect even if source touches canvas edge
                let scaleX = calloutRect.width / max(srcRect.width, 1)
                let scaleY = calloutRect.height / max(srcRect.height, 1)
                let destRect = CGRect(
                    x: calloutRect.minX + (clampedSrc.minX - srcRect.minX) * scaleX,
                    y: calloutRect.minY + (clampedSrc.minY - srcRect.minY) * scaleY,
                    width: clampedSrc.width * scaleX,
                    height: clampedSrc.height * scaleY
                )
                ctx.interpolationQuality = (scaleX >= 3.0) ? .none : .high
                ctx.translateBy(x: destRect.minX, y: destRect.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(cropped, in: CGRect(origin: .zero, size: destRect.size))
            }
            ctx.restoreGState()
        }

        // Crisp outer lens border & inner glass highlight
        let borderW = max(2.5 * scale, style.resolvedStrokeWidth * 0.65 * scale)
        ctx.saveGState()
        ctx.setStrokeColor(style.strokeColor.withAlpha(Double(style.opacity)).cgColor)
        ctx.setLineWidth(borderW)
        ctx.strokeEllipse(in: calloutRect)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55))
        ctx.setLineWidth(max(1.0 * scale, borderW * 0.25))
        ctx.strokeEllipse(in: calloutRect.insetBy(dx: borderW * 0.55, dy: borderW * 0.55))
        ctx.restoreGState()
    }

    // MARK: - 12. Ruler (Measurement Line + End Ticks + PX/PT Pill)

    private func drawRuler(
        start: CGPoint,
        end: CGPoint,
        unit: MeasurementUnit,
        style: AnnotationStyle,
        scaleFactor: CGFloat,
        in ctx: CGContext
    ) {
        let scale = max(1.0, scaleFactor)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let pixelDist = hypot(dx, dy)
        guard pixelDist > 0.5 else { return }

        let strokeColor = style.strokeColor.withAlpha(Double(style.opacity))
        let lineW = max(1.5 * scale, min(style.resolvedStrokeWidth * 0.5 * scale, 4.0 * scale))
        let tickHalfLen = max(6.0 * scale, lineW * 3.0)

        let ux = dx / pixelDist
        let uy = dy / pixelDist
        let px = -uy
        let py = ux

        ctx.saveGState()
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(lineW)
        ctx.setLineCap(.round)

        // Main measurement shaft
        ctx.beginPath()
        ctx.move(to: start)
        ctx.addLine(to: end)
        // Start end-tick
        ctx.move(to: CGPoint(x: start.x - px * tickHalfLen, y: start.y - py * tickHalfLen))
        ctx.addLine(to: CGPoint(x: start.x + px * tickHalfLen, y: start.y + py * tickHalfLen))
        // End end-tick
        ctx.move(to: CGPoint(x: end.x - px * tickHalfLen, y: end.y - py * tickHalfLen))
        ctx.addLine(to: CGPoint(x: end.x + px * tickHalfLen, y: end.y + py * tickHalfLen))
        ctx.strokePath()
        ctx.restoreGState()

        // Pill label with exact PX or PT distance
        let value: Int
        switch unit {
        case .pixels:
            value = Int(pixelDist.rounded())
        case .points:
            value = Int((pixelDist / scale).rounded())
        }
        let label = "\(value) \(unit.shortLabel.lowercased())"

        let fontSize = max(11.0 * scale, min(style.resolvedFontSize * 0.65 * scale, 16.0 * scale))
        let font = CTFontCreateWithName("SFMono-Semibold" as CFString, fontSize, nil)
        let textColor = contrastingForeground(for: style.strokeColor)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor.cgColor
        ]
        let attrStr = CFAttributedStringCreate(nil, label as CFString, attrs as CFDictionary)!
        let ctLine = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textW = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
        let textH = ascent + descent

        let padX = 6.0 * scale
        let padY = 3.0 * scale
        let pillW = textW + padX * 2
        let pillH = textH + padY * 2
        let mid = CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
        let pillRect = CGRect(x: mid.x - pillW * 0.5, y: mid.y - pillH * 0.5, width: pillW, height: pillH)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)

        ctx.saveGState()
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)
        ctx.setFillColor(strokeColor.cgColor)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.translateBy(x: mid.x, y: mid.y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: -textW * 0.5, y: -(ascent - descent) * 0.45)
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()
    }

    // MARK: - 13. Image Overlay

    private func drawImageOverlay(
        rect: CGRect,
        pngData: Data,
        isSemiTransparent: Bool,
        cornerRadius: CGFloat,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        guard rect.width > 0.5 && rect.height > 0.5 else { return }
        let decoded: CGImage?
        if let img = try? imageEncoding.decodeImage(from: pngData) {
            decoded = img
        } else if let src = CGImageSourceCreateWithData(pngData as CFData, nil) {
            decoded = CGImageSourceCreateImageAtIndex(src, 0, nil)
        } else {
            decoded = nil
        }
        guard let cgImage = decoded else { return }

        let alpha = isSemiTransparent ? 0.5 : style.opacity
        let radius = min(cornerRadius * scale, min(rect.width, rect.height) * 0.5)

        ctx.saveGState()
        ctx.setAlpha(alpha)
        if radius > 0.5 {
            let clipPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(clipPath)
            ctx.clip()
        }
        ctx.interpolationQuality = .high
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cgImage, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    // MARK: - Sketchy / Hand-Drawn Path Generators & Helpers

    private func makeSketchyCurvePath(
        start: CGPoint,
        end: CGPoint,
        control: CGPoint?,
        jitter: CGFloat,
        prng: inout SplitMix64
    ) -> CGPath {
        let len = hypot(end.x - start.x, end.y - start.y)
        let steps = max(6, min(32, Int(len / 14.0)))
        let ctrl = control ?? CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)

        var pts: [CGPoint] = []
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            var pt = CanvasGeometry.quadraticBezierPoint(p0: start, p1: ctrl, p2: end, t: t)
            if i > 0 && i < steps {
                pt.x += prng.nextCGFloat(in: -jitter...jitter)
                pt.y += prng.nextCGFloat(in: -jitter...jitter)
            }
            pts.append(pt)
        }
        return makeSmoothQuadraticPath(through: pts)
    }

    private func makeSketchyRectPath(rect: CGRect, jitter: CGFloat, prng: inout SplitMix64) -> CGPath {
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY)
        ]
        let path = CGMutablePath()
        for i in 0..<4 {
            let a = corners[i]
            let b = corners[(i + 1) % 4]
            let mid = CGPoint(
                x: (a.x + b.x) * 0.5 + prng.nextCGFloat(in: -jitter...jitter),
                y: (a.y + b.y) * 0.5 + prng.nextCGFloat(in: -jitter...jitter)
            )
            let startJittered = CGPoint(
                x: a.x + prng.nextCGFloat(in: -jitter * 0.6...jitter * 0.6),
                y: a.y + prng.nextCGFloat(in: -jitter * 0.6...jitter * 0.6)
            )
            let endJittered = CGPoint(
                x: b.x + prng.nextCGFloat(in: -jitter * 0.6...jitter * 0.6),
                y: b.y + prng.nextCGFloat(in: -jitter * 0.6...jitter * 0.6)
            )
            path.move(to: startJittered)
            path.addQuadCurve(to: endJittered, control: mid)
        }
        return path
    }

    private func makeSketchyOvalPath(rect: CGRect, jitter: CGFloat, prng: inout SplitMix64) -> CGPath {
        let cx = rect.midX
        let cy = rect.midY
        let rx = rect.width * 0.5
        let ry = rect.height * 0.5
        let segments = 24
        var pts: [CGPoint] = []
        for i in 0...segments {
            let angle = (CGFloat(i) / CGFloat(segments)) * 2.0 * .pi
            let rJitterX = prng.nextCGFloat(in: -jitter...jitter)
            let rJitterY = prng.nextCGFloat(in: -jitter...jitter)
            pts.append(CGPoint(
                x: cx + cos(angle) * rx + rJitterX,
                y: cy + sin(angle) * ry + rJitterY
            ))
        }
        return makeSmoothQuadraticPath(through: pts)
    }

    private func makeSmoothQuadraticPath(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<(points.count - 1) {
            let curr = points[i]
            let next = points[i + 1]
            let mid = CGPoint(x: (curr.x + next.x) * 0.5, y: (curr.y + next.y) * 0.5)
            path.addQuadCurve(to: mid, control: curr)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    private func applyShadowIfNeeded(style: AnnotationStyle, scale: CGFloat, in ctx: CGContext) {
        guard style.hasShadow else { return }
        let ctmScale = max(0.1, hypot(ctx.ctm.a, ctx.ctm.b))
        let effectiveScale = scale * ctmScale
        ctx.setShadow(
            offset: CGSize(width: 0, height: -2.0 * effectiveScale),
            blur: 4.0 * effectiveScale,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28)
        )
    }

    private func contrastingForeground(for background: BSColor) -> BSColor {
        background.relativeLuminance > 0.42 ? .black : .white
    }

    private func resolveCTFont(style: AnnotationStyle, size: CGFloat) -> CTFont {
        CanvasGeometry.resolveCTFont(style: style, size: size)
    }

    private func sampleBorderAverageColor(around rect: CGRect, in image: CGImage) -> BSColor {
        let w = image.width
        let h = image.height
        guard w > 0 && h > 0,
              let ctx = CanvasGeometry.makeRGBAContext(width: w, height: h),
              let data = ctx.data else {
            return .white
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytesPerRow = ctx.bytesPerRow
        let ptr = data.assumingMemoryBound(to: UInt8.self)

        let minX = max(0, Int(rect.minX) - 2)
        let maxX = min(w - 1, Int(rect.maxX) + 2)
        let minY = max(0, Int(rect.minY) - 2)
        let maxY = min(h - 1, Int(rect.maxY) + 2)

        var rSum = 0.0
        var gSum = 0.0
        var bSum = 0.0
        var count = 0.0

        func accumulate(x: Int, y: Int) {
            let offset = y * bytesPerRow + x * 4
            let a = Double(ptr[offset + 3])
            guard a > 10 else { return }
            let scale = 255.0 / a
            rSum += min(255.0, Double(ptr[offset]) * scale)
            gSum += min(255.0, Double(ptr[offset + 1]) * scale)
            bSum += min(255.0, Double(ptr[offset + 2]) * scale)
            count += 1
        }

        let stepX = max(1, (maxX - minX) / 24)
        let stepY = max(1, (maxY - minY) / 24)
        for x in stride(from: minX, through: maxX, by: stepX) {
            accumulate(x: x, y: minY)
            accumulate(x: x, y: maxY)
        }
        for y in stride(from: minY, through: maxY, by: stepY) {
            accumulate(x: minX, y: y)
            accumulate(x: maxX, y: y)
        }

        guard count > 0 else { return .white }
        return BSColor(
            red: (rSum / count) / 255.0,
            green: (gSum / count) / 255.0,
            blue: (bSum / count) / 255.0,
            alpha: 1.0
        )
    }

    // MARK: - Callout, Keycap, Watermark, Polyline

    private func drawCallout(
        rect: CGRect,
        tailTip: CGPoint,
        content: String,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        let box = rect.standardized
        guard box.width > 2, box.height > 2 else { return }
        let radius = min(max(8, style.cornerRadius), min(box.width, box.height) / 2)
        let fill = style.fillMode == .transparent
            ? style.strokeColor.cgColor.copy(alpha: 0.16) ?? style.strokeColor.cgColor
            : style.strokeColor.cgColor.copy(alpha: style.fillMode == .opaque ? 0.92 : 0.55) ?? style.strokeColor.cgColor
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)
        let bubble = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.setFillColor(fill)
        ctx.addPath(bubble)
        ctx.fillPath()

        let anchor = CGPoint(
            x: min(max(tailTip.x, box.minX), box.maxX),
            y: min(max(tailTip.y, box.minY), box.maxY)
        )
        if hypot(tailTip.x - anchor.x, tailTip.y - anchor.y) > 4 {
            ctx.beginPath()
            ctx.move(to: tailTip)
            ctx.addLine(to: CGPoint(x: anchor.x - 8, y: anchor.y))
            ctx.addLine(to: CGPoint(x: anchor.x + 8, y: anchor.y))
            ctx.closePath()
            ctx.setFillColor(fill)
            ctx.fillPath()
        }
        ctx.setStrokeColor(style.strokeColor.cgColor)
        ctx.setLineWidth(max(1.5, style.resolvedStrokeWidth * scale * 0.35))
        ctx.addPath(bubble)
        ctx.strokePath()

        let text = content.isEmpty ? " " : content
        let fontSize = max(12, style.resolvedFontSize) * scale
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
        let inset = box.insetBy(dx: 8 * scale, dy: 6 * scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        (text as NSString).draw(with: inset, options: [.usesLineFragmentOrigin], attributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawKeycap(
        position: CGPoint,
        keys: [String],
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        let labels = keys.isEmpty ? ["⌘"] : keys
        let fontSize = max(12, style.resolvedFontSize) * scale
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold)
        let gap = 6 * scale
        var x = position.x
        let height = fontSize * 1.7
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)
        for label in labels {
            let textWidth = (label as NSString).size(withAttributes: [.font: font]).width
            let width = max(height, textWidth + 16 * scale)
            let keyRect = CGRect(x: x, y: position.y, width: width, height: height)
            let path = CGPath(roundedRect: keyRect, cornerWidth: 6 * scale, cornerHeight: 6 * scale, transform: nil)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.94).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(style.strokeColor.cgColor)
            ctx.setLineWidth(max(1, style.resolvedStrokeWidth * scale * 0.25))
            ctx.addPath(path)
            ctx.strokePath()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.black
            ]
            let size = (label as NSString).size(withAttributes: attrs)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            (label as NSString).draw(
                at: CGPoint(x: keyRect.midX - size.width / 2, y: keyRect.midY - size.height / 2),
                withAttributes: attrs
            )
            NSGraphicsContext.restoreGraphicsState()
            x += width + gap
        }
    }

    private func drawWatermark(
        text: String,
        tiled: Bool,
        angleDegrees: CGFloat,
        opacity: CGFloat,
        fontSize: CGFloat,
        style: AnnotationStyle,
        scale: CGFloat,
        canvasBounds: CGRect,
        in ctx: CGContext
    ) {
        let label = text.isEmpty ? "CONFIDENTIAL" : text
        let bounds = canvasBounds.isNull || canvasBounds.isEmpty
            ? CGRect(x: 0, y: 0, width: 1600, height: 1200)
            : canvasBounds
        let size = max(14, fontSize) * scale
        let font = NSFont.systemFont(ofSize: size, weight: .bold)
        let color = style.strokeColor.nsColor.withAlphaComponent(min(max(opacity, 0.05), 0.85))
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        let textSize = (label as NSString).size(withAttributes: attrs)
        ctx.saveGState()
        if tiled {
            ctx.translateBy(x: bounds.midX, y: bounds.midY)
            ctx.rotate(by: angleDegrees * .pi / 180)
            let stepX = textSize.width + 80 * scale
            let stepY = textSize.height + 64 * scale
            let span = max(bounds.width, bounds.height) * 1.6
            var y = -span
            while y < span {
                var x = -span
                while x < span {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                    (label as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
                    NSGraphicsContext.restoreGraphicsState()
                    x += stepX
                }
                y += stepY
            }
        } else {
            let origin = CGPoint(
                x: bounds.maxX - textSize.width - 18 * scale,
                y: bounds.maxY - textSize.height - 16 * scale
            )
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            (label as NSString).draw(at: origin, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }
        ctx.restoreGState()
    }

    private func drawPolyline(
        points: [CGPoint],
        hasArrowhead: Bool,
        style: AnnotationStyle,
        scale: CGFloat,
        in ctx: CGContext
    ) {
        guard points.count >= 2 else { return }
        applyShadowIfNeeded(style: style, scale: scale, in: ctx)
        ctx.setStrokeColor(style.strokeColor.cgColor)
        ctx.setLineWidth(style.resolvedStrokeWidth * scale)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        if style.lineStyle == .dashed {
            let dash = style.resolvedStrokeWidth * scale * 2.2
            ctx.setLineDash(phase: 0, lengths: [dash, dash * 0.7])
        }
        ctx.beginPath()
        ctx.move(to: points[0])
        for point in points.dropFirst() {
            ctx.addLine(to: point)
        }
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
        guard hasArrowhead, let start = points.dropLast().last, let end = points.last else { return }
        let angle = atan2(end.y - start.y, end.x - start.x)
        let head = max(10, style.resolvedStrokeWidth * scale * 3.2)
        let p1 = CGPoint(x: end.x - cos(angle - 0.45) * head, y: end.y - sin(angle - 0.45) * head)
        let p2 = CGPoint(x: end.x - cos(angle + 0.45) * head, y: end.y - sin(angle + 0.45) * head)
        ctx.beginPath()
        ctx.move(to: end)
        ctx.addLine(to: p1)
        ctx.addLine(to: p2)
        ctx.closePath()
        ctx.setFillColor(style.strokeColor.cgColor)
        ctx.fillPath()
    }
}
