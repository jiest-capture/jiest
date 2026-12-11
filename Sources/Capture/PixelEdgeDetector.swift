import CoreGraphics
import Foundation

/// Detected horizontal and vertical visual boundaries surrounding a cursor point,
/// expressed in image physical pixels (top-left origin).
internal struct DetectedEdgeBounds: Sendable, Equatable {
    /// Inclusive left boundary pixel X.
    let leftX: Int
    /// Exclusive right boundary pixel X (`rightX >= leftX`).
    let rightX: Int
    /// Inclusive top boundary pixel Y.
    let topY: Int
    /// Exclusive bottom boundary pixel Y (`bottomY >= topY`).
    let bottomY: Int
    /// Origin cursor pixel coordinates.
    let originX: Int
    let originY: Int

    var horizontalSpanPixels: Int { max(0, rightX - leftX) }
    var verticalSpanPixels: Int { max(0, bottomY - topY) }

    var boundingRect: CGRect {
        CGRect(
            x: leftX,
            y: topY,
            width: horizontalSpanPixels,
            height: verticalSpanPixels
        )
    }

    /// Converts these detected bounds into a `PixelMeasurement` matching the requested axis and unit.
    func toPixelMeasurement(
        axis: RulerAxis,
        unit: MeasurementUnit,
        scaleFactor: CGFloat,
        displayOriginPixels: CGPoint = .zero
    ) -> PixelMeasurement {
        let ox = displayOriginPixels.x
        let oy = displayOriginPixels.y
        let start: CGPoint
        let end: CGPoint

        switch axis {
        case .horizontal:
            start = CGPoint(x: ox + CGFloat(leftX), y: oy + CGFloat(originY))
            end = CGPoint(x: ox + CGFloat(rightX), y: oy + CGFloat(originY))
        case .vertical:
            start = CGPoint(x: ox + CGFloat(originX), y: oy + CGFloat(topY))
            end = CGPoint(x: ox + CGFloat(originX), y: oy + CGFloat(bottomY))
        case .both:
            start = CGPoint(x: ox + CGFloat(leftX), y: oy + CGFloat(topY))
            end = CGPoint(x: ox + CGFloat(rightX), y: oy + CGFloat(bottomY))
        }

        let bounds = CGRect(
            x: ox + CGFloat(leftX),
            y: oy + CGFloat(topY),
            width: CGFloat(horizontalSpanPixels),
            height: CGFloat(verticalSpanPixels)
        )

        return PixelMeasurement(
            startPoint: start,
            endPoint: end,
            scaleFactor: scaleFactor,
            unit: unit,
            axis: axis,
            detectedBounds: bounds
        )
    }
}

/// Real-time visual edge ray-caster powering Jiest's on-screen Pixel Ruler (SPEC §3.1).
/// Casts 4 rays (left, right, up, down) from the cursor through a `CapturePixelBuffer` to locate
/// the nearest contrasting UI boundaries (solid edges, dividers, buttons, text blocks, margins).
internal enum PixelEdgeDetector {
    /// Default color distance threshold in RGB space (0...441).
    /// Tuned to catch crisp 1px macOS UI hairlines (e.g. `#E5E5E5` on `#FFFFFF`) while ignoring
    /// subtle 1–2 LSB gradient/compression jitter.
    static let defaultColorThreshold: Double = 18.0

    /// Default per-step adjacent pixel gradient threshold for catching subtle dividers over smooth gradients.
    static let defaultStepThreshold: Double = 14.0

    /// Detects horizontal and vertical visual boundaries from a physical pixel coordinate in a `CGImage`.
    static func detectBounds(
        in image: CGImage,
        at pixelPoint: CGPoint,
        colorThreshold: Double = defaultColorThreshold,
        stepThreshold: Double = defaultStepThreshold
    ) -> DetectedEdgeBounds? {
        guard let buffer = CapturePixelBuffer(cgImage: image) else { return nil }
        return detectBounds(
            in: buffer,
            atX: Int(pixelPoint.x.rounded()),
            y: Int(pixelPoint.y.rounded()),
            colorThreshold: colorThreshold,
            stepThreshold: stepThreshold
        )
    }

    /// Detects horizontal and vertical visual boundaries from a physical pixel coordinate in a pre-extracted `CapturePixelBuffer`.
    /// Runs in O(W + H) (~0.05 ms on 5K displays) for 120fps interactive ruler tracking.
    static func detectBounds(
        in buffer: CapturePixelBuffer,
        atX rawX: Int,
        y rawY: Int,
        colorThreshold: Double = defaultColorThreshold,
        stepThreshold: Double = defaultStepThreshold
    ) -> DetectedEdgeBounds {
        let w = buffer.width
        let h = buffer.height
        let x0 = min(max(0, rawX), w - 1)
        let y0 = min(max(0, rawY), h - 1)

        let seed = buffer.rawRGBA(atX: x0, y: y0)
        let colorThreshSq = colorThreshold * colorThreshold
        let stepThreshSq = stepThreshold * stepThreshold

        // Cast LEFT ray (x0 - 1 down to 0)
        var leftEdge = 0
        var prev = seed
        if x0 > 0 {
            var x = x0 - 1
            while x >= 0 {
                let curr = buffer.rawRGBA(atX: x, y: y0)
                if isEdge(curr: curr, seed: seed, prev: prev, colorThreshSq: colorThreshSq, stepThreshSq: stepThreshSq) {
                    leftEdge = x + 1
                    break
                }
                prev = curr
                x -= 1
            }
        }

        // Cast RIGHT ray (x0 + 1 up to w - 1)
        var rightEdge = w
        prev = seed
        if x0 + 1 < w {
            var x = x0 + 1
            while x < w {
                let curr = buffer.rawRGBA(atX: x, y: y0)
                if isEdge(curr: curr, seed: seed, prev: prev, colorThreshSq: colorThreshSq, stepThreshSq: stepThreshSq) {
                    rightEdge = x
                    break
                }
                prev = curr
                x += 1
            }
        }

        // Cast UP ray (y0 - 1 down to 0)
        var topEdge = 0
        prev = seed
        if y0 > 0 {
            var y = y0 - 1
            while y >= 0 {
                let curr = buffer.rawRGBA(atX: x0, y: y)
                if isEdge(curr: curr, seed: seed, prev: prev, colorThreshSq: colorThreshSq, stepThreshSq: stepThreshSq) {
                    topEdge = y + 1
                    break
                }
                prev = curr
                y -= 1
            }
        }

        // Cast DOWN ray (y0 + 1 up to h - 1)
        var bottomEdge = h
        prev = seed
        if y0 + 1 < h {
            var y = y0 + 1
            while y < h {
                let curr = buffer.rawRGBA(atX: x0, y: y)
                if isEdge(curr: curr, seed: seed, prev: prev, colorThreshSq: colorThreshSq, stepThreshSq: stepThreshSq) {
                    bottomEdge = y
                    break
                }
                prev = curr
                y += 1
            }
        }

        return DetectedEdgeBounds(
            leftX: leftEdge,
            rightX: max(leftEdge, rightEdge),
            topY: topEdge,
            bottomY: max(topEdge, bottomEdge),
            originX: x0,
            originY: y0
        )
    }

    @inline(__always)
    private static func isEdge(
        curr: (r: UInt8, g: UInt8, b: UInt8, a: UInt8),
        seed: (r: UInt8, g: UInt8, b: UInt8, a: UInt8),
        prev: (r: UInt8, g: UInt8, b: UInt8, a: UInt8),
        colorThreshSq: Double,
        stepThreshSq: Double
    ) -> Bool {
        let seedDistSq = colorDistanceSquared(curr, seed)
        if seedDistSq >= colorThreshSq {
            return true
        }
        let stepDistSq = colorDistanceSquared(curr, prev)
        return stepDistSq >= stepThreshSq
    }

    /// Weighted perceptual RGB squared distance (approximating redmean/luma sensitivity).
    @inline(__always)
    private static func colorDistanceSquared(
        _ a: (r: UInt8, g: UInt8, b: UInt8, a: UInt8),
        _ b: (r: UInt8, g: UInt8, b: UInt8, a: UInt8)
    ) -> Double {
        let dr = Double(Int(a.r) - Int(b.r))
        let dg = Double(Int(a.g) - Int(b.g))
        let db = Double(Int(a.b) - Int(b.b))
        let da = Double(Int(a.a) - Int(b.a))
        // Perceptual RGB weights (sum of weights normalized to match standard RGB Euclidean scale)
        return 0.90 * dr * dr + 1.25 * dg * dg + 0.85 * db * db + da * da
    }
}
