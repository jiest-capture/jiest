import CoreGraphics
import Foundation

/// Composites captured windows according to Jiest's 4 `WindowBackgroundStyle` modes (SPEC §2.4):
/// - `.transparent`: preserves window + native macOS drop shadow over transparent alpha channel.
/// - `.solidColor(hex:)`: composites window + shadow over a uniform solid color backdrop (default `#C4C6C8`).
/// - `.wallpaper`: composites window + shadow over the desktop wallpaper behind the window.
/// - `.trimShadow`: trims semi-transparent drop-shadow fringe tightly to the opaque window body,
///   preserving rounded window corners over transparency.
internal enum WindowBackgroundCompositor {
    /// Default backdrop padding in logical points applied for `.solidColor` and `.wallpaper` when
    /// the input window image has tight bounds without outer shadow margin.
    static let defaultSolidBackdropPaddingPoints: CGFloat = 20

    /// Alpha threshold (out of 255) above which a pixel is considered part of the window body
    /// rather than outer translucent drop shadow when trimming shadows.
    static let trimShadowAlphaThreshold: UInt8 = 200

    /// Applies the specified `WindowBackgroundStyle` to a captured window image.
    ///
    /// - Parameters:
    ///   - windowImage: Captured window `CGImage` (with shadow for `.transparent`/`.solidColor`/`.wallpaper`,
    ///     or shadow-free for `.trimShadow`).
    ///   - style: One of the 4 `WindowBackgroundStyle` modes.
    ///   - scaleFactor: Display backing scale factor (e.g., `2.0` on Retina).
    ///   - wallpaperImage: Optional cropped desktop wallpaper region matching the window backdrop for `.wallpaper`.
    ///   - extraPaddingPoints: Optional extra margin around the window for `.solidColor` / `.wallpaper`.
    static func composite(
        windowImage: CGImage,
        style: WindowBackgroundStyle,
        scaleFactor: CGFloat,
        wallpaperImage: CGImage? = nil,
        extraPaddingPoints: CGFloat = 0,
        includeShadow: Bool = true
    ) -> CGImage? {
        let safeScale = max(1.0, scaleFactor)
        let paddingPixels = Int((max(0, extraPaddingPoints) * safeScale).rounded())
        let effectiveWindowImage: CGImage
        if !includeShadow && style != .trimShadow {
            effectiveWindowImage = trimDropShadow(from: windowImage) ?? windowImage
        } else {
            effectiveWindowImage = windowImage
        }

        switch style {
        case .transparent:
            if paddingPixels > 0 {
                return padTransparent(windowImage: effectiveWindowImage, paddingPixels: paddingPixels)
            }
            return normalizeToSRGBRGBA(effectiveWindowImage)

        case .solidColor(let hex):
            let bgColor = BSColor(hex: hex) ?? BSColor.defaultWindowSolidGray
            return compositeOverSolidColor(
                windowImage: effectiveWindowImage,
                backgroundColor: bgColor,
                paddingPixels: paddingPixels
            )

        case .wallpaper:
            return compositeOverWallpaper(
                windowImage: effectiveWindowImage,
                wallpaperImage: wallpaperImage,
                paddingPixels: paddingPixels
            )

        case .trimShadow:
            guard let trimmed = trimDropShadow(from: windowImage) else {
                return nil
            }
            if paddingPixels > 0 {
                return padTransparent(windowImage: trimmed, paddingPixels: paddingPixels)
            }
            return trimmed
        }
    }

    private static func padTransparent(
        windowImage: CGImage,
        paddingPixels: Int
    ) -> CGImage? {
        let pad = max(0, paddingPixels)
        let outW = windowImage.width + pad * 2
        let outH = windowImage.height + pad * 2
        guard outW > 0, outH > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return normalizeToSRGBRGBA(windowImage)
        }
        ctx.clear(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.interpolationQuality = .high
        ctx.draw(
            windowImage,
            in: CGRect(x: pad, y: pad, width: windowImage.width, height: windowImage.height)
        )
        return ctx.makeImage()
    }

    /// Normalizes a `CGImage` into an sRGB premultiplied RGBA8 bitmap preserving full alpha transparency.
    static func normalizeToSRGBRGBA(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return image
        }

        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private static func compositeOverSolidColor(
        windowImage: CGImage,
        backgroundColor: BSColor,
        paddingPixels: Int
    ) -> CGImage? {
        let pad = max(0, paddingPixels)
        let outW = windowImage.width + pad * 2
        let outH = windowImage.height + pad * 2
        guard outW > 0, outH > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return nil
        }

        ctx.setFillColor(backgroundColor.withAlpha(1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))

        ctx.interpolationQuality = .high
        ctx.draw(
            windowImage,
            in: CGRect(x: pad, y: pad, width: windowImage.width, height: windowImage.height)
        )
        return ctx.makeImage()
    }

    private static func compositeOverWallpaper(
        windowImage: CGImage,
        wallpaperImage: CGImage?,
        paddingPixels: Int
    ) -> CGImage? {
        let pad = max(0, paddingPixels)
        let outW = windowImage.width + pad * 2
        let outH = windowImage.height + pad * 2
        guard outW > 0, outH > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        let fullRect = CGRect(x: 0, y: 0, width: outW, height: outH)

        if let wallpaperImage, wallpaperImage.width > 0, wallpaperImage.height > 0 {
            // Aspect-fill the wallpaper cleanly across the output bounds.
            let wpW = CGFloat(wallpaperImage.width)
            let wpH = CGFloat(wallpaperImage.height)
            let scale = max(CGFloat(outW) / wpW, CGFloat(outH) / wpH)
            let drawW = wpW * scale
            let drawH = wpH * scale
            let drawRect = CGRect(
                x: (CGFloat(outW) - drawW) / 2.0,
                y: (CGFloat(outH) - drawH) / 2.0,
                width: drawW,
                height: drawH
            )
            ctx.draw(wallpaperImage, in: drawRect)
        } else {
            // Graceful macOS-inspired desktop gradient fallback if wallpaper cannot be read.
            let colors = [
                BSColor(r8: 44, g8: 82, b8: 130).cgColor,
                BSColor(r8: 98, g8: 138, b8: 186).cgColor,
                BSColor(r8: 196, g8: 164, b8: 186).cgColor
            ] as CFArray
            let locations: [CGFloat] = [0.0, 0.55, 1.0]
            if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations) {
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: CGFloat(outH)),
                    end: CGPoint(x: CGFloat(outW), y: 0),
                    options: []
                )
            } else {
                ctx.setFillColor(BSColor.defaultWindowSolidGray.cgColor)
                ctx.fill(fullRect)
            }
        }

        ctx.draw(
            windowImage,
            in: CGRect(x: pad, y: pad, width: windowImage.width, height: windowImage.height)
        )
        return ctx.makeImage()
    }

    /// Computes the tight bounding box of the opaque window body (excluding outer semi-transparent
    /// drop-shadow pixels) and crops `windowImage` to that rect while preserving rounded corner alpha.
    static func trimDropShadow(
        from windowImage: CGImage,
        alphaThreshold: UInt8 = trimShadowAlphaThreshold
    ) -> CGImage? {
        guard let buffer = CapturePixelBuffer(cgImage: windowImage) else {
            return windowImage
        }

        let w = buffer.width
        let h = buffer.height
        var minX = w
        var minY = h
        var maxX = -1
        var maxY = -1

        for y in 0..<h {
            let rowStart = y * buffer.bytesPerRow
            for x in 0..<w {
                let alpha = buffer.bytes[rowStart + x * 4 + 3]
                if alpha >= alphaThreshold {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        // If the entire image is translucent (e.g. a translucent HUD window), fall back to any non-zero alpha.
        if maxX < minX || maxY < minY {
            for y in 0..<h {
                let rowStart = y * buffer.bytesPerRow
                for x in 0..<w {
                    let alpha = buffer.bytes[rowStart + x * 4 + 3]
                    if alpha > 0 {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else {
            return normalizeToSRGBRGBA(windowImage)
        }

        let tightRect = CGRect(
            x: minX,
            y: minY,
            width: maxX - minX + 1,
            height: maxY - minY + 1
        )
        guard let cropped = windowImage.cropping(to: tightRect) else {
            return normalizeToSRGBRGBA(windowImage)
        }
        return normalizeToSRGBRGBA(cropped)
    }

    static func sanitizeOversizedTransparentCanvas(
        _ windowImage: CGImage,
        owningDisplayPixelSize: CGSize?,
        isFullscreen: Bool
    ) -> CGImage {
        let w = windowImage.width
        let h = windowImage.height
        guard w > 2, h > 2 else {
            return windowImage
        }

        guard let buffer = CapturePixelBuffer(cgImage: windowImage),
              buffer.width == w,
              buffer.height == h else {
            return windowImage
        }

        let bytesPerRow = buffer.bytesPerRow
        let requiredBytes = (h - 1) * bytesPerRow + w * 4
        guard buffer.bytes.count >= requiredBytes else {
            return windowImage
        }

        let bounds: (maxX: Int, maxY: Int, touchesTopLeft: Bool)? = buffer.bytes.withUnsafeBufferPointer { ptr in
            var rightEdgeTransparent = true
            let rightEdgeOffset = (w - 1) * 4 + 3
            for y in 0..<h {
                if ptr[y * bytesPerRow + rightEdgeOffset] != 0 {
                    rightEdgeTransparent = false
                    break
                }
            }

            var bottomEdgeTransparent = true
            let bottomRowOffset = (h - 1) * bytesPerRow
            for x in 0..<w {
                if ptr[bottomRowOffset + x * 4 + 3] != 0 {
                    bottomEdgeTransparent = false
                    break
                }
            }

            if !rightEdgeTransparent && !bottomEdgeTransparent {
                return nil
            }

            var maxY = h - 1
            if bottomEdgeTransparent {
                maxY = -1
                outerY: for y in stride(from: h - 2, through: 0, by: -1) {
                    let rowOffset = y * bytesPerRow
                    for x in 0..<w {
                        if ptr[rowOffset + x * 4 + 3] != 0 {
                            maxY = y
                            break outerY
                        }
                    }
                }
            }

            guard maxY >= 0 else {
                return nil
            }

            var maxX = w - 1
            if rightEdgeTransparent {
                maxX = -1
                outerX: for x in stride(from: w - 2, through: 0, by: -1) {
                    let colAlphaOffset = x * 4 + 3
                    for y in 0...maxY {
                        if ptr[y * bytesPerRow + colAlphaOffset] != 0 {
                            maxX = x
                            break outerX
                        }
                    }
                }
            }

            guard maxX >= 0 else {
                return nil
            }

            let leftLimit = min(2, maxX)
            var touchesLeft = false
            outerLeft: for y in 0...maxY {
                let rowOffset = y * bytesPerRow
                for x in 0...leftLimit {
                    if ptr[rowOffset + x * 4 + 3] != 0 {
                        touchesLeft = true
                        break outerLeft
                    }
                }
            }

            guard touchesLeft else {
                return (maxX, maxY, false)
            }

            let topLimit = min(2, maxY)
            var touchesTop = false
            outerTop: for y in 0...topLimit {
                let rowOffset = y * bytesPerRow
                for x in 0...maxX {
                    if ptr[rowOffset + x * 4 + 3] != 0 {
                        touchesTop = true
                        break outerTop
                    }
                }
            }

            return (maxX, maxY, touchesTop)
        }

        guard let bounds else {
            return windowImage
        }

        let croppedW = bounds.maxX + 1
        let croppedH = bounds.maxY + 1
        let trailingW = w - croppedW
        let trailingH = h - croppedH

        guard (trailingW > 0 || trailingH > 0), bounds.touchesTopLeft else {
            return windowImage
        }

        let shouldCrop: Bool
        if isFullscreen {
            shouldCrop = trailingW >= 2 || trailingH >= 2
        } else {
            let significantTrailing = trailingW >= max(64, w / 8) || trailingH >= max(64, h / 8)
            if significantTrailing,
               let displaySize = owningDisplayPixelSize,
               displaySize.width > 0,
               displaySize.height > 0 {
                let tolerance: CGFloat = 4.0
                let croppedWidth = CGFloat(croppedW)
                let croppedHeight = CGFloat(croppedH)
                let matchesDisplayPixels =
                    abs(croppedWidth - displaySize.width) <= tolerance &&
                    abs(croppedHeight - displaySize.height) <= tolerance
                let matchesHalfDisplayPixels =
                    abs(croppedWidth - displaySize.width * 0.5) <= tolerance &&
                    abs(croppedHeight - displaySize.height * 0.5) <= tolerance
                let exceedsDisplayBounds =
                    CGFloat(w) > displaySize.width + tolerance ||
                    CGFloat(h) > displaySize.height + tolerance
                shouldCrop = matchesDisplayPixels || matchesHalfDisplayPixels || exceedsDisplayBounds
            } else {
                shouldCrop = false
            }
        }

        guard shouldCrop else {
            return windowImage
        }

        let cropRect = CGRect(x: 0, y: 0, width: croppedW, height: croppedH)
        return windowImage.cropping(to: cropRect) ?? windowImage
    }
}
