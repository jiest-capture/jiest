import CoreGraphics
import Foundation

/// Single captured window frame and geometry input for layout-preserving multi-window compositing.
internal struct CapturedWindowSlice: Sendable {
    let windowInfo: WindowInfo
    let image: CGImage
    let scaleFactor: CGFloat
    let displayID: CGDirectDisplayID?
    /// Screen Z-order index where `0` is frontmost (top) and higher values are further back.
    let zOrderIndex: Int
}

/// Output produced by `MultiWindowCompositor.composite(...)`.
internal struct MultiWindowCompositeOutput: Sendable {
    let image: CGImage
    let scaleFactor: CGFloat
    let unionWindowFrame: CGRect
    let canvasQuartzRect: CGRect
    let primaryDisplayID: CGDirectDisplayID?
}

/// Composites multiple independently captured windows onto a single image while preserving their
/// exact original screen coordinates, inter-window gaps, multi-monitor mixed-DPI layout, Z-order,
/// and configured `WindowBackgroundStyle`.
internal enum MultiWindowCompositor {
    private static let maxCanvasDimension: Int = 16_384
    private static let bodySizeToleranceRatio: CGFloat = 0.25
    private static let shadowOverhangPixelThreshold: Int = 2

    private struct PreparedSlice {
        let image: CGImage
        let visualRect: CGRect
        let zOrderIndex: Int
        let originalIndex: Int
    }

    /// Detects the tight pixel bounding box of the opaque window body inside a window image
    /// (excluding outer translucent macOS drop shadows).
    static func detectOpaqueBodyPixelRect(
        in image: CGImage,
        alphaThreshold: UInt8 = WindowBackgroundCompositor.trimShadowAlphaThreshold
    ) -> CGRect? {
        guard image.width > 0, image.height > 0,
              let buffer = CapturePixelBuffer(cgImage: image),
              buffer.width > 0, buffer.height > 0 else {
            return nil
        }

        let width = buffer.width
        let height = buffer.height
        let bytesPerRow = buffer.bytesPerRow
        let bytes = buffer.bytes

        guard bytesPerRow >= width * 4,
              bytes.count >= (height - 1) * bytesPerRow + width * 4 else {
            return nil
        }

        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1

        for y in 0..<height {
            let rowOffset = y * bytesPerRow
            for x in 0..<width {
                let alpha = bytes[rowOffset + x * 4 + 3]
                if alpha >= alphaThreshold {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else {
            return nil
        }

        return CGRect(
            x: CGFloat(minX),
            y: CGFloat(minY),
            width: CGFloat(maxX - minX + 1),
            height: CGFloat(maxY - minY + 1)
        )
    }

    static func composite(
        slices: [CapturedWindowSlice],
        style: WindowBackgroundStyle,
        wallpaperImage: CGImage? = nil,
        extraPaddingPoints: CGFloat = 0
    ) -> MultiWindowCompositeOutput? {
        let validSlices = slices.filter { slice in
            let frame = slice.windowInfo.frame.standardized
            return slice.image.width > 0
                && slice.image.height > 0
                && !frame.isNull
                && !frame.isInfinite
                && frame.width > 0
                && frame.height > 0
        }

        guard !validSlices.isEmpty else {
            return nil
        }

        let isTrimShadow: Bool
        if case .trimShadow = style {
            isTrimShadow = true
        } else {
            isTrimShadow = false
        }

        var unionWindowFrame = validSlices[0].windowInfo.frame.standardized
        for slice in validSlices.dropFirst() {
            unionWindowFrame = unionWindowFrame.union(slice.windowInfo.frame.standardized)
        }

        var preparedSlices: [PreparedSlice] = []
        preparedSlices.reserveCapacity(validSlices.count)

        for (index, slice) in validSlices.enumerated() {
            let frame = slice.windowInfo.frame.standardized
            let sliceScale = sanitizedScale(slice.scaleFactor)

            let effectiveImage: CGImage
            let visualRect: CGRect

            if isTrimShadow {
                effectiveImage = WindowBackgroundCompositor.trimDropShadow(from: slice.image) ?? slice.image
                visualRect = frame
            } else {
                effectiveImage = slice.image
                let imageWidthPts = CGFloat(effectiveImage.width) / sliceScale
                let imageHeightPts = CGFloat(effectiveImage.height) / sliceScale
                let expectedW = frame.width * sliceScale
                let expectedH = frame.height * sliceScale

                let hasShadowOverhang =
                    effectiveImage.width > Int(expectedW.rounded()) + shadowOverhangPixelThreshold
                    || effectiveImage.height > Int(expectedH.rounded()) + shadowOverhangPixelThreshold

                let leftInset: CGFloat
                let topInset: CGFloat

                if hasShadowOverhang,
                   let bodyRect = detectOpaqueBodyPixelRect(in: effectiveImage),
                   abs(bodyRect.width - expectedW) <= expectedW * bodySizeToleranceRatio,
                   abs(bodyRect.height - expectedH) <= expectedH * bodySizeToleranceRatio {
                    leftInset = bodyRect.minX / sliceScale
                    topInset = bodyRect.minY / sliceScale
                } else {
                    leftInset = max(0, (imageWidthPts - frame.width) / 2.0)
                    topInset = max(0, (imageHeightPts - frame.height) / 2.0)
                }

                visualRect = CGRect(
                    x: frame.minX - leftInset,
                    y: frame.minY - topInset,
                    width: imageWidthPts,
                    height: imageHeightPts
                )
            }

            preparedSlices.append(
                PreparedSlice(
                    image: effectiveImage,
                    visualRect: visualRect.standardized,
                    zOrderIndex: slice.zOrderIndex,
                    originalIndex: index
                )
            )
        }

        var canvasQuartzRect = preparedSlices[0].visualRect
        for prepared in preparedSlices.dropFirst() {
            canvasQuartzRect = canvasQuartzRect.union(prepared.visualRect)
        }
        canvasQuartzRect = canvasQuartzRect.standardized

        guard !canvasQuartzRect.isNull,
              !canvasQuartzRect.isInfinite,
              canvasQuartzRect.width > 0,
              canvasQuartzRect.height > 0 else {
            return nil
        }

        var outputScale = validSlices.map { sanitizedScale($0.scaleFactor) }.max() ?? 2.0
        let rawOutW = canvasQuartzRect.width * outputScale
        let rawOutH = canvasQuartzRect.height * outputScale
        let maxDim = CGFloat(maxCanvasDimension)

        if rawOutW > maxDim || rawOutH > maxDim {
            let downscale = min(maxDim / rawOutW, maxDim / rawOutH)
            outputScale *= downscale
        }

        let outW = max(1, min(maxCanvasDimension, Int((canvasQuartzRect.width * outputScale).rounded())))
        let outH = max(1, min(maxCanvasDimension, Int((canvasQuartzRect.height * outputScale).rounded())))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.interpolationQuality = .high

        // Draw backmost (highest zOrderIndex) first and frontmost (lowest zOrderIndex) last.
        let orderedSlices = preparedSlices.sorted { lhs, rhs in
            if lhs.zOrderIndex != rhs.zOrderIndex {
                return lhs.zOrderIndex > rhs.zOrderIndex
            }
            return lhs.originalIndex > rhs.originalIndex
        }

        for prepared in orderedSlices {
            let destX = (prepared.visualRect.minX - canvasQuartzRect.minX) * outputScale
            let destTopY = (prepared.visualRect.minY - canvasQuartzRect.minY) * outputScale
            let destW = prepared.visualRect.width * outputScale
            let destH = prepared.visualRect.height * outputScale
            let destBottomY = CGFloat(outH) - destTopY - destH

            ctx.draw(
                prepared.image,
                in: CGRect(x: destX, y: destBottomY, width: destW, height: destH)
            )
        }

        guard let unifiedTransparentImage = ctx.makeImage() else {
            return nil
        }

        let sanitizedPadding: CGFloat = extraPaddingPoints.isFinite ? max(0, extraPaddingPoints) : 0
        guard let finalImage = WindowBackgroundCompositor.composite(
            windowImage: unifiedTransparentImage,
            style: isTrimShadow ? .transparent : style,
            scaleFactor: outputScale,
            wallpaperImage: wallpaperImage,
            extraPaddingPoints: sanitizedPadding
        ) else {
            return nil
        }

        let primaryDisplayID = validSlices
            .filter { $0.displayID != nil }
            .max { lhs, rhs in
                let lhsFrame = lhs.windowInfo.frame.standardized
                let rhsFrame = rhs.windowInfo.frame.standardized
                return (lhsFrame.width * lhsFrame.height) < (rhsFrame.width * rhsFrame.height)
            }?
            .displayID

        return MultiWindowCompositeOutput(
            image: finalImage,
            scaleFactor: outputScale,
            unionWindowFrame: unionWindowFrame,
            canvasQuartzRect: canvasQuartzRect,
            primaryDisplayID: primaryDisplayID
        )
    }

    private static func sanitizedScale(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return 1.0 }
        return max(1.0, scale)
    }
}
