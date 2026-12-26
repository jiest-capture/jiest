import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Deterministic PRNG (Hand-Drawn Jitter & Procedural Mesh)

/// Fast, deterministic SplitMix64 generator used for repeatable hand-drawn strokes and mesh gradients.
struct SplitMix64: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Returns a uniform Double in `[0.0, 1.0)`.
    mutating func nextUnitDouble() -> Double {
        let upper53 = nextUInt64() >> 11
        return Double(upper53) * (1.0 / Double(1 << 53))
    }

    /// Returns a uniform CGFloat in `range`.
    mutating func nextCGFloat(in range: ClosedRange<CGFloat>) -> CGFloat {
        let t = CGFloat(nextUnitDouble())
        return range.lowerBound + t * (range.upperBound - range.lowerBound)
    }
}

// MARK: - Snap Guides

enum SnapGuideOrientation: Sendable, Equatable {
    case vertical
    case horizontal
}

struct SnapGuide: Sendable, Equatable {
    let orientation: SnapGuideOrientation
    /// Position in canonical document pixel coordinates (x for vertical, y for horizontal).
    let coordinate: CGFloat
    /// Extent along the perpendicular axis for crisp guide drawing.
    let start: CGFloat
    let end: CGFloat
}

struct SnapResult: Sendable, Equatable {
    let delta: CGSize
    let guides: [SnapGuide]
}

// MARK: - Canvas Geometry & Transformations

enum CanvasGeometry {

    // MARK: Point / Rect / Angle Rotation (Top-Left Origin Canonical Coordinates)

    /// Rotates a point 90° clockwise or counterclockwise inside an oriented canvas of `size` (top-left origin).
    static func rotatePoint(_ point: CGPoint, in size: CGSize, clockwise: Bool) -> CGPoint {
        if clockwise {
            return CGPoint(x: size.height - point.y, y: point.x)
        } else {
            return CGPoint(x: point.y, y: size.width - point.x)
        }
    }

    /// Rotates a rectangle 90° clockwise or counterclockwise inside an oriented canvas of `size` (top-left origin).
    static func rotateRect(_ rect: CGRect, in size: CGSize, clockwise: Bool) -> CGRect {
        let r = rect.standardized
        if clockwise {
            return CGRect(
                x: size.height - r.maxY,
                y: r.minX,
                width: r.height,
                height: r.width
            )
        } else {
            return CGRect(
                x: r.minY,
                y: size.width - r.maxX,
                width: r.height,
                height: r.width
            )
        }
    }

    /// Rotates a top-left-origin angle (0 = right, +pi/2 = down) by 90° CW or CCW, normalized to `(-pi, pi]`.
    static func rotateAngle(_ radians: CGFloat, clockwise: Bool) -> CGFloat {
        let shifted = radians + (clockwise ? (.pi / 2.0) : -(.pi / 2.0))
        return normalizeAngle(shifted)
    }

    static func normalizeAngle(_ radians: CGFloat) -> CGFloat {
        var angle = radians.truncatingRemainder(dividingBy: 2.0 * .pi)
        if angle <= -.pi { angle += 2.0 * .pi }
        if angle > .pi { angle -= 2.0 * .pi }
        return angle
    }

    /// Rotates extended canvas insets 90° CW or CCW.
    static func rotateInsets(_ insets: ExtendedCanvasInsets, clockwise: Bool) -> ExtendedCanvasInsets {
        if clockwise {
            return ExtendedCanvasInsets(
                top: insets.left,
                left: insets.bottom,
                bottom: insets.right,
                right: insets.top
            )
        } else {
            return ExtendedCanvasInsets(
                top: insets.right,
                left: insets.top,
                bottom: insets.left,
                right: insets.bottom
            )
        }
    }

    /// Applies `rotation` (0/90/180/270 CW) to a rect defined in unrotated `baseSize` pixel coordinates.
    static func transformRect(_ rect: CGRect, from baseSize: CGSize, by rotation: DocumentRotation) -> CGRect {
        var currentRect = rect.standardized
        var currentSize = baseSize
        let steps = (rotation.rawValue / 90) % 4
        for _ in 0..<steps {
            currentRect = rotateRect(currentRect, in: currentSize, clockwise: true)
            currentSize = CGSize(width: currentSize.height, height: currentSize.width)
        }
        return currentRect
    }

    /// Inverts `rotation` on a rect in `orientedSize` back to unrotated `baseImage` pixel coordinates.
    static func inverseTransformRect(_ rect: CGRect, in orientedSize: CGSize, from rotation: DocumentRotation) -> CGRect {
        var currentRect = rect.standardized
        var currentSize = orientedSize
        let steps = (rotation.rawValue / 90) % 4
        for _ in 0..<steps {
            currentRect = rotateRect(currentRect, in: currentSize, clockwise: false)
            currentSize = CGSize(width: currentSize.height, height: currentSize.width)
        }
        return currentRect
    }

    /// Rotates an `Annotation` 90° CW or CCW inside `canvasSize`, keeping every annotation type 100% vector-editable.
    /// Four consecutive CW (or CCW) rotations return exact original coordinates.
    static func rotateAnnotation(
        _ annotation: Annotation,
        in canvasSize: CGSize,
        clockwise: Bool
    ) -> Annotation {
        var copy = annotation
        switch annotation.kind {
        case .line(let start, let end):
            copy.kind = .line(
                start: rotatePoint(start, in: canvasSize, clockwise: clockwise),
                end: rotatePoint(end, in: canvasSize, clockwise: clockwise)
            )
        case .arrow(let start, let end, let control):
            copy.kind = .arrow(
                start: rotatePoint(start, in: canvasSize, clockwise: clockwise),
                end: rotatePoint(end, in: canvasSize, clockwise: clockwise),
                controlPoint: control.map { rotatePoint($0, in: canvasSize, clockwise: clockwise) }
            )
        case .rectangle(let rect):
            copy.kind = .rectangle(rect: rotateRect(rect, in: canvasSize, clockwise: clockwise))
        case .oval(let rect):
            copy.kind = .oval(rect: rotateRect(rect, in: canvasSize, clockwise: clockwise))
        case .text(let origin, let boxSize, let content):
            if let boxSize {
                let center = CGPoint(x: origin.x + boxSize.width * 0.5, y: origin.y + boxSize.height * 0.5)
                let rotatedCenter = rotatePoint(center, in: canvasSize, clockwise: clockwise)
                let newOrigin = CGPoint(x: rotatedCenter.x - boxSize.width * 0.5, y: rotatedCenter.y - boxSize.height * 0.5)
                copy.kind = .text(origin: newOrigin, boxSize: boxSize, content: content)
            } else {
                copy.kind = .text(
                    origin: rotatePoint(origin, in: canvasSize, clockwise: clockwise),
                    boxSize: nil,
                    content: content
                )
            }
        case .freehand(let points):
            copy.kind = .freehand(points: points.map { rotatePoint($0, in: canvasSize, clockwise: clockwise) })
        case .highlighter(let points):
            copy.kind = .highlighter(points: points.map { rotatePoint($0, in: canvasSize, clockwise: clockwise) })
        case .conceal(let rect, let mode, let shape, let textBoxes):
            let newRect = rotateRect(rect, in: canvasSize, clockwise: clockwise)
            let newBoxes = textBoxes?.map { rotateRect($0, in: canvasSize, clockwise: clockwise) }
            copy.kind = .conceal(rect: newRect, mode: mode, shape: shape, textBoxes: newBoxes)
        case .spotlight(let rect, let shape):
            copy.kind = .spotlight(rect: rotateRect(rect, in: canvasSize, clockwise: clockwise), shape: shape)
        case .counter(let position, let label, let angle, let visible):
            copy.kind = .counter(
                position: rotatePoint(position, in: canvasSize, clockwise: clockwise),
                label: label,
                pointerAngleRadians: angle.map { rotateAngle($0, clockwise: clockwise) },
                pointerVisible: visible
            )
        case .magnifier(let srcCenter, let srcRadius, let calloutCenter, let calloutRadius):
            copy.kind = .magnifier(
                sourceCenter: rotatePoint(srcCenter, in: canvasSize, clockwise: clockwise),
                sourceRadius: srcRadius,
                calloutCenter: rotatePoint(calloutCenter, in: canvasSize, clockwise: clockwise),
                calloutRadius: calloutRadius
            )
        case .ruler(let start, let end, let unit):
            copy.kind = .ruler(
                start: rotatePoint(start, in: canvasSize, clockwise: clockwise),
                end: rotatePoint(end, in: canvasSize, clockwise: clockwise),
                unit: unit
            )
        case .imageOverlay(let rect, let pngData, let isSemiTransparent, let cornerRadius):
            let newRect = rotateRect(rect, in: canvasSize, clockwise: clockwise)
            let rotatedData = rotatePNGData(pngData, clockwise: clockwise) ?? pngData
            copy.kind = .imageOverlay(
                rect: newRect,
                pngData: rotatedData,
                isSemiTransparent: isSemiTransparent,
                cornerRadius: cornerRadius
            )
        case .callout(let rect, let tailTip, let content):
            copy.kind = .callout(
                rect: rotateRect(rect, in: canvasSize, clockwise: clockwise),
                tailTip: rotatePoint(tailTip, in: canvasSize, clockwise: clockwise),
                content: content
            )
        case .keycap(let position, let keys):
            copy.kind = .keycap(
                position: rotatePoint(position, in: canvasSize, clockwise: clockwise),
                keys: keys
            )
        case .watermark:
            break
        case .polyline(let points, let hasArrowhead):
            copy.kind = .polyline(
                points: points.map { rotatePoint($0, in: canvasSize, clockwise: clockwise) },
                hasArrowhead: hasArrowhead
            )
        }
        return copy
    }

    // MARK: Annotation Translation & Scaling

    static func translateAnnotation(
        _ annotation: Annotation,
        dx: CGFloat,
        dy: CGFloat,
        invalidateTextConceal: Bool = true
    ) -> Annotation {
        guard dx != 0 || dy != 0 else { return annotation }
        var copy = annotation
        switch annotation.kind {
        case .line(let start, let end):
            copy.kind = .line(
                start: CGPoint(x: start.x + dx, y: start.y + dy),
                end: CGPoint(x: end.x + dx, y: end.y + dy)
            )
        case .arrow(let start, let end, let control):
            copy.kind = .arrow(
                start: CGPoint(x: start.x + dx, y: start.y + dy),
                end: CGPoint(x: end.x + dx, y: end.y + dy),
                controlPoint: control.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            )
        case .rectangle(let rect):
            copy.kind = .rectangle(rect: rect.offsetBy(dx: dx, dy: dy))
        case .oval(let rect):
            copy.kind = .oval(rect: rect.offsetBy(dx: dx, dy: dy))
        case .text(let origin, let boxSize, let content):
            copy.kind = .text(origin: CGPoint(x: origin.x + dx, y: origin.y + dy), boxSize: boxSize, content: content)
        case .freehand(let points):
            copy.kind = .freehand(points: points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) })
        case .highlighter(let points):
            copy.kind = .highlighter(points: points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) })
        case .conceal(let rect, let mode, let shape, let textBoxes):
            let updatedBoxes: [CGRect]?
            if invalidateTextConceal && (mode == .blurText || mode == .eraseText) {
                updatedBoxes = nil
            } else {
                updatedBoxes = textBoxes?.map { $0.offsetBy(dx: dx, dy: dy) }
            }
            copy.kind = .conceal(
                rect: rect.offsetBy(dx: dx, dy: dy),
                mode: mode,
                shape: shape,
                textBoxes: updatedBoxes
            )
        case .spotlight(let rect, let shape):
            copy.kind = .spotlight(rect: rect.offsetBy(dx: dx, dy: dy), shape: shape)
        case .counter(let position, let label, let angle, let visible):
            copy.kind = .counter(
                position: CGPoint(x: position.x + dx, y: position.y + dy),
                label: label,
                pointerAngleRadians: angle,
                pointerVisible: visible
            )
        case .magnifier(let srcCenter, let srcRadius, let calloutCenter, let calloutRadius):
            copy.kind = .magnifier(
                sourceCenter: CGPoint(x: srcCenter.x + dx, y: srcCenter.y + dy),
                sourceRadius: srcRadius,
                calloutCenter: CGPoint(x: calloutCenter.x + dx, y: calloutCenter.y + dy),
                calloutRadius: calloutRadius
            )
        case .ruler(let start, let end, let unit):
            copy.kind = .ruler(
                start: CGPoint(x: start.x + dx, y: start.y + dy),
                end: CGPoint(x: end.x + dx, y: end.y + dy),
                unit: unit
            )
        case .imageOverlay(let rect, let pngData, let isSemi, let radius):
            copy.kind = .imageOverlay(
                rect: rect.offsetBy(dx: dx, dy: dy),
                pngData: pngData,
                isSemiTransparent: isSemi,
                cornerRadius: radius
            )
        case .callout(let rect, let tailTip, let content):
            copy.kind = .callout(
                rect: rect.offsetBy(dx: dx, dy: dy),
                tailTip: CGPoint(x: tailTip.x + dx, y: tailTip.y + dy),
                content: content
            )
        case .keycap(let position, let keys):
            copy.kind = .keycap(
                position: CGPoint(x: position.x + dx, y: position.y + dy),
                keys: keys
            )
        case .watermark:
            break
        case .polyline(let points, let hasArrowhead):
            copy.kind = .polyline(
                points: points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                hasArrowhead: hasArrowhead
            )
        }
        return copy
    }

    static func scaleAnnotation(_ annotation: Annotation, scaleX: CGFloat, scaleY: CGFloat) -> Annotation {
        let uniform = (scaleX + scaleY) * 0.5
        func scalePoint(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x * scaleX, y: p.y * scaleY)
        }
        func scaleRect(_ r: CGRect) -> CGRect {
            CGRect(x: r.origin.x * scaleX, y: r.origin.y * scaleY, width: r.width * scaleX, height: r.height * scaleY)
        }

        var copy = annotation
        switch annotation.kind {
        case .line(let s, let e):
            copy.kind = .line(start: scalePoint(s), end: scalePoint(e))
        case .arrow(let s, let e, let c):
            copy.kind = .arrow(start: scalePoint(s), end: scalePoint(e), controlPoint: c.map(scalePoint))
        case .rectangle(let r):
            copy.kind = .rectangle(rect: scaleRect(r))
        case .oval(let r):
            copy.kind = .oval(rect: scaleRect(r))
        case .text(let origin, let boxSize, let content):
            copy.kind = .text(
                origin: scalePoint(origin),
                boxSize: boxSize.map { CGSize(width: $0.width * scaleX, height: $0.height * scaleY) },
                content: content
            )
        case .freehand(let pts):
            copy.kind = .freehand(points: pts.map(scalePoint))
        case .highlighter(let pts):
            copy.kind = .highlighter(points: pts.map(scalePoint))
        case .conceal(let r, let m, let sh, let boxes):
            copy.kind = .conceal(rect: scaleRect(r), mode: m, shape: sh, textBoxes: boxes?.map(scaleRect))
        case .spotlight(let r, let sh):
            copy.kind = .spotlight(rect: scaleRect(r), shape: sh)
        case .counter(let pos, let label, let angle, let vis):
            copy.kind = .counter(position: scalePoint(pos), label: label, pointerAngleRadians: angle, pointerVisible: vis)
        case .magnifier(let sc, let sr, let cc, let cr):
            copy.kind = .magnifier(
                sourceCenter: scalePoint(sc),
                sourceRadius: max(4, sr * uniform),
                calloutCenter: scalePoint(cc),
                calloutRadius: max(8, cr * uniform)
            )
        case .ruler(let s, let e, let u):
            copy.kind = .ruler(start: scalePoint(s), end: scalePoint(e), unit: u)
        case .imageOverlay(let r, let data, let semi, let radius):
            copy.kind = .imageOverlay(rect: scaleRect(r), pngData: data, isSemiTransparent: semi, cornerRadius: radius * uniform)
        case .callout(let r, let tailTip, let content):
            copy.kind = .callout(rect: scaleRect(r), tailTip: scalePoint(tailTip), content: content)
        case .keycap(let pos, let keys):
            copy.kind = .keycap(position: scalePoint(pos), keys: keys)
        case .watermark(let text, let tiled, let angle, let opacity, let fontSize):
            copy.kind = .watermark(text: text, tiled: tiled, angleDegrees: angle, opacity: opacity, fontSize: max(8, fontSize * uniform))
        case .polyline(let pts, let hasArrowhead):
            copy.kind = .polyline(points: pts.map(scalePoint), hasArrowhead: hasArrowhead)
        }
        return copy
    }

    static func resizeAnnotation(_ annotation: Annotation, to targetRect: CGRect) -> Annotation {
        let clamped = CGRect(
            x: targetRect.standardized.minX,
            y: targetRect.standardized.minY,
            width: max(4, targetRect.standardized.width),
            height: max(4, targetRect.standardized.height)
        )
        var copy = annotation
        switch annotation.kind {
        case .rectangle:
            copy.kind = .rectangle(rect: clamped)
        case .oval:
            copy.kind = .oval(rect: clamped)
        case .text(_, _, let content):
            copy.kind = .text(origin: clamped.origin, boxSize: clamped.size, content: content)
        case .conceal(_, let mode, let shape, _):
            copy.kind = .conceal(rect: clamped, mode: mode, shape: shape, textBoxes: nil)
        case .spotlight(_, let shape):
            copy.kind = .spotlight(rect: clamped, shape: shape)
        case .imageOverlay(_, let data, let semi, let radius):
            copy.kind = .imageOverlay(rect: clamped, pngData: data, isSemiTransparent: semi, cornerRadius: radius)
        case .freehand(let pts):
            let old = rectFromPoints(pts)
            copy.kind = .freehand(points: remapPoints(pts, from: old, to: clamped))
        case .highlighter(let pts):
            let old = rectFromPoints(pts)
            copy.kind = .highlighter(points: remapPoints(pts, from: old, to: clamped))
        case .magnifier(let srcCenter, let srcRadius, _, _):
            let newRadius = max(12, min(clamped.width, clamped.height) * 0.5)
            let newCenter = CGPoint(x: clamped.midX, y: clamped.midY)
            let newSrcRadius = max(6, min(srcRadius, newRadius))
            copy.kind = .magnifier(
                sourceCenter: srcCenter,
                sourceRadius: newSrcRadius,
                calloutCenter: newCenter,
                calloutRadius: newRadius
            )
        case .callout(_, let tailTip, let content):
            copy.kind = .callout(rect: clamped, tailTip: tailTip, content: content)
        case .polyline(let pts, let hasArrowhead):
            let old = rectFromPoints(pts)
            copy.kind = .polyline(points: remapPoints(pts, from: old, to: clamped), hasArrowhead: hasArrowhead)
        case .line, .arrow, .ruler, .counter, .keycap, .watermark:
            break
        }
        return copy
    }

    private static func remapPoints(_ pts: [CGPoint], from oldRect: CGRect, to newRect: CGRect) -> [CGPoint] {
        guard oldRect.width > 0.5 || oldRect.height > 0.5 else { return pts }
        let sx = oldRect.width > 0.5 ? newRect.width / oldRect.width : 1.0
        let sy = oldRect.height > 0.5 ? newRect.height / oldRect.height : 1.0
        return pts.map { pt in
            CGPoint(
                x: newRect.minX + (pt.x - oldRect.minX) * sx,
                y: newRect.minY + (pt.y - oldRect.minY) * sy
            )
        }
    }

    // MARK: CGImage Rotation & Cropping Primitives

    static func rotateCGImage(_ image: CGImage, by rotation: DocumentRotation) throws -> CGImage {
        if rotation == .deg0 { return image }

        let srcW = image.width
        let srcH = image.height
        let dstW = (rotation == .deg90 || rotation == .deg270) ? srcH : srcW
        let dstH = (rotation == .deg90 || rotation == .deg270) ? srcW : srcH

        guard let ctx = makeRGBAContext(width: dstW, height: dstH) else {
            throw JiestError.imageProcessingFailed("Failed to allocate rotation graphics context.")
        }

        switch rotation {
        case .deg0:
            break
        case .deg90:
            // 90° clockwise visual rotation in CG bottom-left coordinates
            ctx.translateBy(x: 0, y: CGFloat(dstH))
            ctx.rotate(by: -.pi / 2.0)
        case .deg180:
            ctx.translateBy(x: CGFloat(dstW), y: CGFloat(dstH))
            ctx.rotate(by: .pi)
        case .deg270:
            // 270° clockwise (90° CCW) visual rotation in CG bottom-left coordinates
            ctx.translateBy(x: CGFloat(dstW), y: 0)
            ctx.rotate(by: .pi / 2.0)
        }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        guard let output = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Failed to materialize rotated CGImage.")
        }
        return output
    }

    static func rotatePNGData(_ data: Data, clockwise: Bool) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let rot: DocumentRotation = clockwise ? .deg90 : .deg270
        guard let rotated = try? rotateCGImage(cgImage, by: rot) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, rotated, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    static func makeRGBAContext(
        width: Int,
        height: Int,
        colorSpace preferredColorSpace: CGColorSpace? = nil
    ) -> CGContext? {
        let w = max(1, width)
        let h = max(1, height)
        let resolvedColorSpace: CGColorSpace
        if let preferred = preferredColorSpace, preferred.model == .rgb {
            resolvedColorSpace = preferred
        } else {
            resolvedColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
                ?? CGColorSpaceCreateDeviceRGB()
        }
        return CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: resolvedColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    static func cropCGImage(_ image: CGImage, to rect: CGRect) throws -> CGImage {
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clamped = rect.standardized.integral.intersection(full)
        guard !clamped.isEmpty, let cropped = image.cropping(to: clamped) else {
            throw JiestError.invalidCaptureRect
        }
        return cropped
    }

    static func resizeCGImage(_ image: CGImage, width: Int, height: Int, interpolation: ResizeInterpolation) throws -> CGImage {
        let targetW = max(1, width)
        let targetH = max(1, height)
        guard let ctx = makeRGBAContext(width: targetW, height: targetH) else {
            throw JiestError.imageProcessingFailed("Failed to create resize context.")
        }
        ctx.interpolationQuality = (interpolation == .nearestNeighbor) ? .none : .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let out = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Failed to create resized image.")
        }
        return out
    }

    // MARK: Angle Snapping & Distance Math

    /// Snaps `end` relative to `start` to nearest multiple of `stepRadians` (e.g. `.pi / 4` for 45° Shift lock).
    static func snapEndpoint(from start: CGPoint, to end: CGPoint, stepRadians: CGFloat = .pi / 4.0) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let dist = hypot(dx, dy)
        guard dist > 0.001 else { return end }
        let angle = atan2(dy, dx)
        let snapped = (angle / stepRadians).rounded() * stepRadians
        return CGPoint(x: start.x + cos(snapped) * dist, y: start.y + sin(snapped) * dist)
    }

    /// Constrains a dragged rectangle from `anchor` to `current` into a 1:1 square.
    static func squareRect(from anchor: CGPoint, to current: CGPoint) -> CGRect {
        let dx = current.x - anchor.x
        let dy = current.y - anchor.y
        let side = max(abs(dx), abs(dy))
        let endX = anchor.x + (dx >= 0 ? side : -side)
        let endY = anchor.y + (dy >= 0 ? side : -side)
        return CGRect(
            x: min(anchor.x, endX),
            y: min(anchor.y, endY),
            width: side,
            height: side
        )
    }

    static func rectFromPoints(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for pt in points.dropFirst() {
            minX = min(minX, pt.x)
            maxX = max(maxX, pt.x)
            minY = min(minY, pt.y)
            maxY = max(maxY, pt.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Evaluates point on quadratic Bézier `(p0, p1, p2)` at parameter `t`.
    static func quadraticBezierPoint(p0: CGPoint, p1: CGPoint, p2: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1.0 - t
        return CGPoint(
            x: u * u * p0.x + 2.0 * u * t * p1.x + t * t * p2.x,
            y: u * u * p0.y + 2.0 * u * t * p1.y + t * t * p2.y
        )
    }

    /// Computes the quadratic Bézier control point `p1` so the curve passes exactly through `midHandle` at `t = 0.5`.
    static func controlPointForQuadraticMidpoint(start: CGPoint, end: CGPoint, midpointOnCurve: CGPoint) -> CGPoint {
        CGPoint(
            x: 2.0 * midpointOnCurve.x - 0.5 * (start.x + end.x),
            y: 2.0 * midpointOnCurve.y - 0.5 * (start.y + end.y)
        )
    }

    static func distanceFromPoint(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        if lenSq < 1e-6 {
            return hypot(p.x - a.x, p.y - a.y)
        }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let proj = CGPoint(x: a.x + t * dx, y: a.y + t * dy)
        return hypot(p.x - proj.x, p.y - proj.y)
    }

    static func distanceFromPoint(_ p: CGPoint, toQuadratic p0: CGPoint, control p1: CGPoint, end p2: CGPoint, steps: Int = 24) -> CGFloat {
        var best = CGFloat.greatestFiniteMagnitude
        var prev = p0
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let curr = quadraticBezierPoint(p0: p0, p1: p1, p2: p2, t: t)
            best = min(best, distanceFromPoint(p, toSegment: prev, curr))
            prev = curr
        }
        return best
    }

    // MARK: Shared CoreText Font & Multi-Line Text Layout

    static func resolveCTFont(style: AnnotationStyle, size: CGFloat) -> CTFont {
        if style.isHandDrawn {
            let handFont = CTFontCreateWithName("MarkerFelt-Wide" as CFString, size, nil)
            let postScriptName = CTFontCopyPostScriptName(handFont) as String
            if postScriptName.lowercased().contains("marker") {
                return handFont
            }
            return CTFontCreateWithName("Noteworthy-Bold" as CFString, size, nil)
        }
        if style.fontName == "SF Pro Text" || style.fontName.isEmpty {
            return CTFontCreateUIFontForLanguage(.system, size, nil)
                ?? CTFontCreateWithName("HelveticaNeue-Medium" as CFString, size, nil)
        }
        return CTFontCreateWithName(style.fontName as CFString, size, nil)
    }

    /// Computes exact CoreText framesetter and bounding rects used identically by `AnnotationRenderer.drawText`,
    /// `CanvasGeometry.visualBoundingBox`, selection chrome, hit-testing, and extended canvas sizing.
    static func layoutText(
        origin: CGPoint,
        boxSize: CGSize?,
        content: String,
        style: AnnotationStyle,
        scaleFactor: CGFloat,
        foregroundColor: CGColor,
        strokeColor: CGColor? = nil,
        strokeWidthPercent: CGFloat? = nil
    ) -> (framesetter: CTFramesetter, bgRect: CGRect, textRect: CGRect) {
        let scale = max(1.0, scaleFactor)
        let displayText = content.isEmpty ? " " : content
        let fontSize = style.resolvedFontSize * scale
        let font = resolveCTFont(style: style, size: fontSize)

        let ctAlignment: CTTextAlignment
        switch style.textAlignment {
        case .left: ctAlignment = .left
        case .center: ctAlignment = .center
        case .right: ctAlignment = .right
        }

        var align = ctAlignment
        var lineBreak = CTLineBreakMode.byWordWrapping
        let paragraphStyle = withUnsafeBytes(of: &align) { alignPtr in
            withUnsafeBytes(of: &lineBreak) { lbPtr in
                let settings = [
                    CTParagraphStyleSetting(
                        spec: .alignment,
                        valueSize: MemoryLayout<CTTextAlignment>.size,
                        value: alignPtr.baseAddress!
                    ),
                    CTParagraphStyleSetting(
                        spec: .lineBreakMode,
                        valueSize: MemoryLayout<CTLineBreakMode>.size,
                        value: lbPtr.baseAddress!
                    )
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }

        var attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: foregroundColor,
            kCTParagraphStyleAttributeName: paragraphStyle
        ]
        if let strokeColor, let strokeWidthPercent, strokeWidthPercent > 0 {
            attrs[kCTStrokeColorAttributeName] = strokeColor
            attrs[kCTStrokeWidthAttributeName] = NSNumber(value: Double(strokeWidthPercent))
        }
        let attrString = CFAttributedStringCreate(nil, displayText as CFString, attrs as CFDictionary)!
        let framesetter = CTFramesetterCreateWithAttributedString(attrString)

        let padX = (style.fillMode == .transparent) ? 4.0 * scale : 10.0 * scale
        let padY = (style.fillMode == .transparent) ? 2.0 * scale : 6.0 * scale

        let finalBoxSize: CGSize
        if let explicitSize = boxSize {
            let constraintWidth = max(20 * scale, explicitSize.width - padX * 2)
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: 0),
                nil,
                CGSize(width: constraintWidth, height: 100_000),
                nil
            )
            finalBoxSize = CGSize(
                width: max(explicitSize.width, ceil(suggested.width) + padX * 2),
                height: max(explicitSize.height, ceil(suggested.height) + padY * 2)
            )
        } else {
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: 0),
                nil,
                CGSize(width: 4000 * scale, height: 100_000),
                nil
            )
            finalBoxSize = CGSize(
                width: max(24 * scale, ceil(suggested.width) + padX * 2),
                height: max(fontSize * 1.3, ceil(suggested.height) + padY * 2)
            )
        }

        let bgRect = CGRect(origin: origin, size: finalBoxSize)
        let textRect = bgRect.insetBy(dx: padX, dy: padY)
        return (framesetter, bgRect, textRect)
    }

    static func measureTextBox(
        origin: CGPoint,
        boxSize: CGSize?,
        content: String,
        style: AnnotationStyle,
        scaleFactor: CGFloat
    ) -> CGRect {
        layoutText(
            origin: origin,
            boxSize: boxSize,
            content: content,
            style: style,
            scaleFactor: scaleFactor,
            foregroundColor: style.strokeColor.cgColor
        ).bgRect
    }

    // MARK: Visual Bounding Box (Accounts for ScaleFactor & Stroke)

    static func visualBoundingBox(for annotation: Annotation, scaleFactor: CGFloat) -> CGRect {
        let scale = max(1.0, scaleFactor)
        let stroke = annotation.style.resolvedStrokeWidth * scale
        switch annotation.kind {
        case .line(let s, let e):
            return rectFromPoints([s, e]).insetBy(dx: -stroke * 1.5, dy: -stroke * 1.5)
        case .arrow(let s, let e, let c):
            var pts = [s, e]
            if let c {
                pts.append(c)
                pts.append(quadraticBezierPoint(p0: s, p1: c, p2: e, t: 0.5))
            }
            let headPad = max(stroke * 3.0, 18.0 * scale)
            return rectFromPoints(pts).insetBy(dx: -headPad, dy: -headPad)
        case .rectangle(let r), .oval(let r):
            return r.standardized.insetBy(dx: -stroke, dy: -stroke)
        case .text(let origin, let boxSize, let content):
            return measureTextBox(
                origin: origin,
                boxSize: boxSize,
                content: content,
                style: annotation.style,
                scaleFactor: scale
            )
        case .freehand(let pts):
            return rectFromPoints(pts).insetBy(dx: -stroke * 1.2, dy: -stroke * 1.2)
        case .highlighter(let pts):
            let markerHalf = stroke * 2.0
            return rectFromPoints(pts).insetBy(dx: -markerHalf, dy: -markerHalf)
        case .conceal(let r, _, _, _):
            return r.standardized
        case .spotlight(let r, _), .imageOverlay(let r, _, _, _):
            return r.standardized.insetBy(dx: -stroke, dy: -stroke)
        case .counter(let pos, _, _, let pointerVisible):
            let radius = max(annotation.style.resolvedFontSize * 0.72, 14) * scale
            let nub = pointerVisible ? radius * 0.65 : 0
            let total = radius + nub + 4 * scale
            return CGRect(x: pos.x - total, y: pos.y - total, width: total * 2, height: total * 2)
        case .magnifier(let sc, let sr, let cc, let cr):
            let sRect = CGRect(x: sc.x - sr, y: sc.y - sr, width: sr * 2, height: sr * 2)
            let cRect = CGRect(x: cc.x - cr, y: cc.y - cr, width: cr * 2, height: cr * 2)
            return sRect.union(cRect).insetBy(dx: -stroke * 1.5, dy: -stroke * 1.5)
        case .ruler(let s, let e, _):
            return rectFromPoints([s, e]).insetBy(dx: -36 * scale, dy: -22 * scale)
        case .callout(let rect, let tailTip, _):
            return rect.standardized.union(CGRect(origin: tailTip, size: .zero)).insetBy(dx: -stroke, dy: -stroke)
        case .keycap(let pos, let keys):
            let fontSize = max(annotation.style.resolvedFontSize, 13) * scale
            let charCount = keys.reduce(0) { $0 + max($1.count, 1) } + max(0, keys.count - 1) * 2
            let w = max(44 * scale, CGFloat(charCount) * fontSize * 0.75 + CGFloat(max(keys.count, 1)) * 16 * scale)
            let h = fontSize * 1.9 + 8 * scale
            return CGRect(x: pos.x, y: pos.y, width: w, height: h)
        case .watermark:
            return .zero
        case .polyline(let pts, let hasArrowhead):
            let margin = hasArrowhead ? max(stroke * 3.0, 18.0 * scale) : stroke * 1.5
            return rectFromPoints(pts).insetBy(dx: -margin, dy: -margin)
        }
    }

    // MARK: Hit-Testing for All 13 Annotation Types

    static func hitTestAnnotation(
        _ annotation: Annotation,
        at point: CGPoint,
        scaleFactor: CGFloat,
        zoomLevel: CGFloat = 1.0,
        tolerance: CGFloat = 8.0
    ) -> Bool {
        let scale = max(1.0, scaleFactor)
        let effectiveZoom = max(zoomLevel, 0.1)
        let pointsPerPixel = effectiveZoom / scale
        let screenTolDocPx = tolerance / pointsPerPixel
        let stroke = annotation.style.resolvedStrokeWidth * scale
        let tol = max(screenTolDocPx, stroke * 0.5 + screenTolDocPx * 0.35)

        switch annotation.kind {
        case .line(let s, let e):
            return distanceFromPoint(point, toSegment: s, e) <= tol
        case .arrow(let s, let e, let c):
            if let c {
                return distanceFromPoint(point, toQuadratic: s, control: c, end: e) <= tol * 1.25
            }
            return distanceFromPoint(point, toSegment: s, e) <= tol * 1.25
        case .rectangle(let rect):
            let r = rect.standardized
            if annotation.style.fillMode != .transparent {
                return r.insetBy(dx: -tol * 0.5, dy: -tol * 0.5).contains(point)
            }
            let outer = r.insetBy(dx: -tol, dy: -tol)
            let inner = r.insetBy(dx: tol, dy: tol)
            return outer.contains(point) && (inner.isNull || inner.isEmpty || !inner.contains(point))
        case .oval(let rect):
            let r = rect.standardized
            guard r.width > 1 && r.height > 1 else { return r.insetBy(dx: -tol, dy: -tol).contains(point) }
            let rx = r.width * 0.5
            let ry = r.height * 0.5
            let dx = (point.x - r.midX) / rx
            let dy = (point.y - r.midY) / ry
            let normDist = hypot(dx, dy)
            if annotation.style.fillMode != .transparent {
                return normDist <= 1.0 + tol / max(1, min(rx, ry))
            }
            let radialTol = tol / max(1, min(rx, ry))
            return abs(normDist - 1.0) <= max(radialTol, 0.02)
        case .text:
            let pad = max(screenTolDocPx * 0.65, 4.0 / pointsPerPixel)
            return visualBoundingBox(for: annotation, scaleFactor: scaleFactor)
                .insetBy(dx: -pad, dy: -pad)
                .contains(point)
        case .freehand(let pts), .highlighter(let pts):
            guard !pts.isEmpty else { return false }
            let extra = (annotation.kind.isHighlighter) ? stroke * 1.5 : 0
            if pts.count == 1 {
                return hypot(point.x - pts[0].x, point.y - pts[0].y) <= tol + extra
            }
            for i in 0..<(pts.count - 1) {
                if distanceFromPoint(point, toSegment: pts[i], pts[i + 1]) <= tol + extra {
                    return true
                }
            }
            return false
        case .conceal(let rect, _, _, _), .spotlight(let rect, _), .imageOverlay(let rect, _, _, _):
            return rect.standardized.insetBy(dx: -tol * 0.4, dy: -tol * 0.4).contains(point)
        case .counter(let pos, _, _, _):
            let radius = max(annotation.style.resolvedFontSize * 0.72, 14) * scale
            return hypot(point.x - pos.x, point.y - pos.y) <= radius + tol * 0.8
        case .magnifier(let srcCenter, let srcRadius, let calloutCenter, let calloutRadius):
            let inCallout = hypot(point.x - calloutCenter.x, point.y - calloutCenter.y) <= calloutRadius + tol * 0.6
            let inSource = hypot(point.x - srcCenter.x, point.y - srcCenter.y) <= srcRadius + tol * 0.6
            return inCallout || inSource
        case .ruler(let s, let e, _):
            let nearLine = distanceFromPoint(point, toSegment: s, e) <= tol * 1.2
            let mid = CGPoint(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5)
            let nearPill = CGRect(x: mid.x - 36 * scale, y: mid.y - 14 * scale, width: 72 * scale, height: 28 * scale).contains(point)
            return nearLine || nearPill
        case .callout(let rect, let tailTip, _):
            let box = rect.standardized.insetBy(dx: -tol * 0.5, dy: -tol * 0.5)
            let nearTail = hypot(point.x - tailTip.x, point.y - tailTip.y) <= tol * 1.5
            return box.contains(point) || nearTail
        case .keycap:
            return visualBoundingBox(for: annotation, scaleFactor: scale).insetBy(dx: -tol * 0.5, dy: -tol * 0.5).contains(point)
        case .watermark:
            return false
        case .polyline(let pts, _):
            guard pts.count >= 2 else {
                return pts.first.map { hypot(point.x - $0.x, point.y - $0.y) <= tol } ?? false
            }
            for idx in 0..<(pts.count - 1) {
                if distanceFromPoint(point, toSegment: pts[idx], pts[idx + 1]) <= tol * 1.2 {
                    return true
                }
            }
            return false
        }
    }
}

private extension AnnotationKind {
    var isHighlighter: Bool {
        if case .highlighter = self { return true }
        return false
    }
}

// MARK: - Freehand Shape Correction & Smoothing

enum DetectedFreehandShape: Sendable, Equatable {
    case freehand([CGPoint])
    case rectangle(CGRect)
    case oval(CGRect)
}

enum FreehandShapeDetector {
    /// Applies `FreehandShapeCorrection` (`.none`, `.rectangle`, `.oval`) to a drawn stroke.
    static func processStroke(
        points: [CGPoint],
        mode: FreehandShapeCorrection,
        minShapeSize: CGFloat = 12.0
    ) -> DetectedFreehandShape {
        guard !points.isEmpty else { return .freehand([]) }

        // Single-click dot: keep single point regardless of shape correction
        let bounds = CanvasGeometry.rectFromPoints(points)
        if points.count == 1 || (bounds.width < 3.0 && bounds.height < 3.0) {
            return .freehand([points[0]])
        }

        switch mode {
        case .none:
            return .freehand(simplifyAndSmooth(points))
        case .rectangle:
            guard bounds.width >= minShapeSize || bounds.height >= minShapeSize else {
                return .freehand(simplifyAndSmooth(points))
            }
            let fitted = CGRect(
                x: bounds.minX,
                y: bounds.minY,
                width: max(bounds.width, 4),
                height: max(bounds.height, 4)
            )
            return .rectangle(fitted)
        case .oval:
            guard bounds.width >= minShapeSize || bounds.height >= minShapeSize else {
                return .freehand(simplifyAndSmooth(points))
            }
            let fitted = CGRect(
                x: bounds.minX,
                y: bounds.minY,
                width: max(bounds.width, 4),
                height: max(bounds.height, 4)
            )
            return .oval(fitted)
        }
    }

    /// Automatically classifies a closed-ish stroke into rectangle, oval, or raw freehand using radial-fit heuristics.
    static func autoClassify(points: [CGPoint]) -> DetectedFreehandShape {
        guard points.count >= 8 else { return .freehand(points) }
        let bounds = CanvasGeometry.rectFromPoints(points)
        guard bounds.width >= 16 && bounds.height >= 16 else { return .freehand(points) }

        let diag = hypot(bounds.width, bounds.height)
        guard let first = points.first, let last = points.last else { return .freehand(points) }
        let closureRatio = hypot(first.x - last.x, first.y - last.y) / max(diag, 1)
        // Must be approximately closed to snap automatically
        guard closureRatio < 0.35 else { return .freehand(simplifyAndSmooth(points)) }

        let cx = bounds.midX
        let cy = bounds.midY
        let rx = max(bounds.width * 0.5, 1)
        let ry = max(bounds.height * 0.5, 1)

        var ellipseErrorSum: CGFloat = 0
        var rectErrorSum: CGFloat = 0

        for pt in points {
            let nx = (pt.x - cx) / rx
            let ny = (pt.y - cy) / ry
            // Distance to unit circle (ellipse in normalized space)
            ellipseErrorSum += abs(hypot(nx, ny) - 1.0)
            // Distance to unit square perimeter (`max(|nx|, |ny|) == 1`)
            rectErrorSum += abs(max(abs(nx), abs(ny)) - 1.0)
        }

        let avgEllipseErr = ellipseErrorSum / CGFloat(points.count)
        let avgRectErr = rectErrorSum / CGFloat(points.count)

        if avgRectErr < 0.16 && avgRectErr < avgEllipseErr * 0.92 {
            return .rectangle(bounds)
        } else if avgEllipseErr < 0.16 {
            return .oval(bounds)
        }
        return .freehand(simplifyAndSmooth(points))
    }

    /// Reduces jitter while preserving smooth curve fidelity.
    static func simplifyAndSmooth(_ points: [CGPoint], minSpacing: CGFloat = 2.0) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var filtered: [CGPoint] = [points[0]]
        for pt in points.dropFirst().dropLast() {
            if let last = filtered.last, hypot(pt.x - last.x, pt.y - last.y) >= minSpacing {
                filtered.append(pt)
            }
        }
        if let lastPt = points.last {
            filtered.append(lastPt)
        }
        guard filtered.count > 3 else { return filtered }

        // One light Chaikin/Laplacian pass keeping endpoints pinned
        var smoothed: [CGPoint] = [filtered[0]]
        for i in 1..<(filtered.count - 1) {
            let prev = filtered[i - 1]
            let curr = filtered[i]
            let next = filtered[i + 1]
            smoothed.append(CGPoint(
                x: prev.x * 0.2 + curr.x * 0.6 + next.x * 0.2,
                y: prev.y * 0.2 + curr.y * 0.6 + next.y * 0.2
            ))
        }
        smoothed.append(filtered[filtered.count - 1])
        return smoothed
    }
}

// MARK: - Smart Object Snapping Engine

enum CanvasSnapEngine {
    /// Computes snapped delta and visible alignment guides for a dragged rect against canvas & sibling annotations.
    static func computeSnap(
        movingRect: CGRect,
        canvasSize: CGSize,
        otherRects: [CGRect],
        threshold: CGFloat = 8.0
    ) -> SnapResult {
        var xTargets: [(value: CGFloat, spanStart: CGFloat, spanEnd: CGFloat)] = [
            (0, 0, canvasSize.height),
            (canvasSize.width * 0.5, 0, canvasSize.height),
            (canvasSize.width, 0, canvasSize.height)
        ]
        var yTargets: [(value: CGFloat, spanStart: CGFloat, spanEnd: CGFloat)] = [
            (0, 0, canvasSize.width),
            (canvasSize.height * 0.5, 0, canvasSize.width),
            (canvasSize.height, 0, canvasSize.width)
        ]

        for rect in otherRects {
            let r = rect.standardized
            xTargets.append((r.minX, min(r.minY, movingRect.minY), max(r.maxY, movingRect.maxY)))
            xTargets.append((r.midX, min(r.minY, movingRect.minY), max(r.maxY, movingRect.maxY)))
            xTargets.append((r.maxX, min(r.minY, movingRect.minY), max(r.maxY, movingRect.maxY)))
            yTargets.append((r.minY, min(r.minX, movingRect.minX), max(r.maxX, movingRect.maxX)))
            yTargets.append((r.midY, min(r.minX, movingRect.minX), max(r.maxX, movingRect.maxX)))
            yTargets.append((r.maxY, min(r.minX, movingRect.minX), max(r.maxX, movingRect.maxX)))
        }

        let movingXs = [movingRect.minX, movingRect.midX, movingRect.maxX]
        let movingYs = [movingRect.minY, movingRect.midY, movingRect.maxY]

        var bestDX: CGFloat = 0
        var bestDistX = threshold + 0.001
        var bestGuideX: SnapGuide?

        for mx in movingXs {
            for target in xTargets {
                let diff = target.value - mx
                let dist = abs(diff)
                if dist < bestDistX {
                    bestDistX = dist
                    bestDX = diff
                    bestGuideX = SnapGuide(
                        orientation: .vertical,
                        coordinate: target.value,
                        start: min(target.spanStart, movingRect.minY),
                        end: max(target.spanEnd, movingRect.maxY)
                    )
                }
            }
        }

        var bestDY: CGFloat = 0
        var bestDistY = threshold + 0.001
        var bestGuideY: SnapGuide?

        for my in movingYs {
            for target in yTargets {
                let diff = target.value - my
                let dist = abs(diff)
                if dist < bestDistY {
                    bestDistY = dist
                    bestDY = diff
                    bestGuideY = SnapGuide(
                        orientation: .horizontal,
                        coordinate: target.value,
                        start: min(target.spanStart, movingRect.minX),
                        end: max(target.spanEnd, movingRect.maxX)
                    )
                }
            }
        }

        var guides: [SnapGuide] = []
        if let gx = bestGuideX { guides.append(gx) }
        if let gy = bestGuideY { guides.append(gy) }
        return SnapResult(delta: CGSize(width: bestDX, height: bestDY), guides: guides)
    }
}
