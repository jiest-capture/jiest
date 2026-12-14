import CoreGraphics
import CoreText
import Foundation

/// Multi-image Collage, Before/After Split Comparison, and macOS/Browser Window Mockup compositor (M4-9).
public enum CollageCompositor {

    /// Composes `images` into a single high-resolution `CGImage` using `config.layout`.
    public static func compose(
        images: [CGImage],
        config: CollageConfig = CollageConfig()
    ) throws -> CGImage {
        guard !images.isEmpty else {
            throw JiestError.imageProcessingFailed("Collage requires at least one image.")
        }
        if images.count == 1 {
            return images[0]
        }

        switch config.layout {
        case .horizontal:
            return try composeHorizontal(images: images, config: config)
        case .vertical:
            return try composeVertical(images: images, config: config)
        case .grid2x2:
            return try composeGrid(images: images, columns: 2, config: config)
        case .beforeAfterSplit:
            return try composeBeforeAfterSplit(before: images[0], after: images[1], config: config)
        }
    }

    /// Returns the top-left pixel offset of the inner screenshot content inside a window mockup chrome frame.
    public static func windowFrameContentOffset(for style: BackdropFrameStyle) -> CGPoint {
        switch style {
        case .none:
            return .zero
        case .macOSWindow:
            return CGPoint(x: 0, y: 38)
        case .browserWindow:
            return CGPoint(x: 0, y: 44)
        }
    }

    /// Wraps a screenshot inside a realistic macOS or Browser window mockup chrome frame (M4-9).
    public static func renderWindowMockupFrame(
        around image: CGImage,
        style: BackdropFrameStyle
    ) throws -> CGImage {
        let titleBarHeight = windowFrameContentOffset(for: style).y
        switch style {
        case .none:
            return image

        case .macOSWindow(let title, let isDark):
            return try renderChrome(
                image: image,
                titleBarHeight: titleBarHeight,
                title: title,
                isBrowser: false,
                isDark: isDark
            )

        case .browserWindow(let urlText, let isDark):
            return try renderChrome(
                image: image,
                titleBarHeight: titleBarHeight,
                title: urlText,
                isBrowser: true,
                isDark: isDark
            )
        }
    }

    // MARK: - Collage Layouts

    private static func composeHorizontal(images: [CGImage], config: CollageConfig) throws -> CGImage {
        let targetH = CGFloat(images.map(\.height).max() ?? 1)
        let scaledSizes: [CGSize] = images.map { img in
            let ratio = targetH / max(1, CGFloat(img.height))
            return CGSize(width: (CGFloat(img.width) * ratio).rounded(), height: targetH)
        }
        let totalW = scaledSizes.map(\.width).reduce(0, +)
            + config.spacing * CGFloat(images.count - 1)
            + config.padding * 2
        let totalH = targetH + config.padding * 2

        guard let ctx = CanvasGeometry.makeRGBAContext(
            width: max(1, Int(totalW.rounded())),
            height: max(1, Int(totalH.rounded())),
            colorSpace: images.first?.colorSpace
        ) else {
            throw JiestError.imageProcessingFailed("Could not allocate horizontal collage context.")
        }

        fillBackground(ctx: ctx, size: CGSize(width: totalW, height: totalH), color: config.backgroundColor)

        var cursorX = config.padding
        for (idx, img) in images.enumerated() {
            let size = scaledSizes[idx]
            let rect = CGRect(x: cursorX, y: config.padding, width: size.width, height: size.height)
            drawRoundedImage(img, in: rect, cornerRadius: config.cornerRadius, ctx: ctx, canvasHeight: totalH)
            if config.showIndexBadges {
                drawIndexBadge(number: idx + 1, topLeftInTopOrigin: CGPoint(x: rect.minX + 12, y: rect.minY + 12), ctx: ctx, canvasHeight: totalH)
            }
            cursorX += size.width + config.spacing
        }

        guard let result = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Failed to finalize horizontal collage.")
        }
        return result
    }

    private static func composeVertical(images: [CGImage], config: CollageConfig) throws -> CGImage {
        let targetW = CGFloat(images.map(\.width).max() ?? 1)
        let scaledSizes: [CGSize] = images.map { img in
            let ratio = targetW / max(1, CGFloat(img.width))
            return CGSize(width: targetW, height: (CGFloat(img.height) * ratio).rounded())
        }
        let totalW = targetW + config.padding * 2
        let totalH = scaledSizes.map(\.height).reduce(0, +)
            + config.spacing * CGFloat(images.count - 1)
            + config.padding * 2

        guard let ctx = CanvasGeometry.makeRGBAContext(
            width: max(1, Int(totalW.rounded())),
            height: max(1, Int(totalH.rounded())),
            colorSpace: images.first?.colorSpace
        ) else {
            throw JiestError.imageProcessingFailed("Could not allocate vertical collage context.")
        }

        fillBackground(ctx: ctx, size: CGSize(width: totalW, height: totalH), color: config.backgroundColor)

        var cursorY = config.padding
        for (idx, img) in images.enumerated() {
            let size = scaledSizes[idx]
            let rect = CGRect(x: config.padding, y: cursorY, width: size.width, height: size.height)
            drawRoundedImage(img, in: rect, cornerRadius: config.cornerRadius, ctx: ctx, canvasHeight: totalH)
            if config.showIndexBadges {
                drawIndexBadge(number: idx + 1, topLeftInTopOrigin: CGPoint(x: rect.minX + 12, y: rect.minY + 12), ctx: ctx, canvasHeight: totalH)
            }
            cursorY += size.height + config.spacing
        }

        guard let result = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Failed to finalize vertical collage.")
        }
        return result
    }

    private static func composeGrid(images: [CGImage], columns: Int, config: CollageConfig) throws -> CGImage {
        let cols = max(1, columns)
        let rows = Int(ceil(Double(images.count) / Double(cols)))
        let cellW = CGFloat(images.map(\.width).max() ?? 1)
        let cellH = CGFloat(images.map(\.height).max() ?? 1)

        let totalW = cellW * CGFloat(cols) + config.spacing * CGFloat(cols - 1) + config.padding * 2
        let totalH = cellH * CGFloat(rows) + config.spacing * CGFloat(rows - 1) + config.padding * 2

        guard let ctx = CanvasGeometry.makeRGBAContext(
            width: max(1, Int(totalW.rounded())),
            height: max(1, Int(totalH.rounded())),
            colorSpace: images.first?.colorSpace
        ) else {
            throw JiestError.imageProcessingFailed("Could not allocate grid collage context.")
        }

        fillBackground(ctx: ctx, size: CGSize(width: totalW, height: totalH), color: config.backgroundColor)

        for (idx, img) in images.enumerated() {
            let row = idx / cols
            let col = idx % cols
            let cellRect = CGRect(
                x: config.padding + CGFloat(col) * (cellW + config.spacing),
                y: config.padding + CGFloat(row) * (cellH + config.spacing),
                width: cellW,
                height: cellH
            )
            let fit = aspectFitRect(imageSize: CGSize(width: img.width, height: img.height), in: cellRect)
            drawRoundedImage(img, in: fit, cornerRadius: config.cornerRadius, ctx: ctx, canvasHeight: totalH)
            if config.showIndexBadges {
                drawIndexBadge(number: idx + 1, topLeftInTopOrigin: CGPoint(x: fit.minX + 12, y: fit.minY + 12), ctx: ctx, canvasHeight: totalH)
            }
        }

        guard let result = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Failed to finalize grid collage.")
        }
        return result
    }

    private static func composeBeforeAfterSplit(
        before: CGImage,
        after: CGImage,
        config: CollageConfig
    ) throws -> CGImage {
        let w = CGFloat(max(before.width, after.width))
        let h = CGFloat(max(before.height, after.height))
        let totalW = w + config.padding * 2
        let totalH = h + config.padding * 2

        guard let ctx = CanvasGeometry.makeRGBAContext(
            width: max(1, Int(totalW.rounded())),
            height: max(1, Int(totalH.rounded())),
            colorSpace: before.colorSpace
        ) else {
            throw JiestError.imageProcessingFailed("Could not allocate before/after split context.")
        }

        fillBackground(ctx: ctx, size: CGSize(width: totalW, height: totalH), color: config.backgroundColor)

        let frame = CGRect(x: config.padding, y: config.padding, width: w, height: h)
        let cgFrame = CGRect(x: frame.minX, y: totalH - frame.maxY, width: frame.width, height: frame.height)
        let leftHalf = CGRect(x: cgFrame.minX, y: cgFrame.minY, width: cgFrame.width * 0.5, height: cgFrame.height)
        let rightHalf = CGRect(x: cgFrame.midX, y: cgFrame.minY, width: cgFrame.width * 0.5, height: cgFrame.height)

        ctx.saveGState()
        let clipPath = CGPath(roundedRect: cgFrame, cornerWidth: config.cornerRadius, cornerHeight: config.cornerRadius, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()

        ctx.saveGState()
        ctx.clip(to: leftHalf)
        ctx.draw(before, in: cgFrame)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.clip(to: rightHalf)
        ctx.draw(after, in: cgFrame)
        ctx.restoreGState()

        if config.showDividerLine {
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
            ctx.setLineWidth(3.0)
            ctx.move(to: CGPoint(x: cgFrame.midX, y: cgFrame.minY))
            ctx.addLine(to: CGPoint(x: cgFrame.midX, y: cgFrame.maxY))
            ctx.strokePath()
        }
        ctx.restoreGState()

        guard let result = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Failed to finalize before/after split image.")
        }
        return result
    }

    // MARK: - Window Mockup Chrome

    private static func renderChrome(
        image: CGImage,
        titleBarHeight: CGFloat,
        title: String,
        isBrowser: Bool,
        isDark: Bool
    ) throws -> CGImage {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let totalH = h + titleBarHeight
        let cornerRadius: CGFloat = 12

        guard let ctx = CanvasGeometry.makeRGBAContext(
            width: max(1, Int(w.rounded())),
            height: max(1, Int(totalH.rounded())),
            colorSpace: image.colorSpace
        ) else {
            throw JiestError.imageProcessingFailed("Could not allocate mockup window context.")
        }

        let fullRect = CGRect(x: 0, y: 0, width: w, height: totalH)
        let clipPath = CGPath(roundedRect: fullRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()

        // Title bar background (top in CG bottom-left coordinates is y = h ... totalH)
        let barRect = CGRect(x: 0, y: h, width: w, height: titleBarHeight)
        let barColor = isDark
            ? CGColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1.0)
            : CGColor(red: 0.93, green: 0.93, blue: 0.95, alpha: 1.0)
        ctx.setFillColor(barColor)
        ctx.fill(barRect)

        // macOS traffic-light buttons
        let lightColors: [CGColor] = [
            CGColor(red: 1.0, green: 0.37, blue: 0.34, alpha: 1.0),
            CGColor(red: 1.0, green: 0.74, blue: 0.18, alpha: 1.0),
            CGColor(red: 0.15, green: 0.79, blue: 0.25, alpha: 1.0)
        ]
        let dotDiameter: CGFloat = 12
        let dotY = h + (titleBarHeight - dotDiameter) * 0.5
        for (idx, color) in lightColors.enumerated() {
            let dotX = 14 + CGFloat(idx) * 20
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: dotX, y: dotY, width: dotDiameter, height: dotDiameter))
        }

        // Browser address pill or centered window title
        if isBrowser {
            let pillW = min(max(180, w * 0.45), w - 160)
            let pillH: CGFloat = 24
            let pillRect = CGRect(x: (w - pillW) * 0.5, y: h + (titleBarHeight - pillH) * 0.5, width: pillW, height: pillH)
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            ctx.setFillColor(isDark
                ? CGColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1.0)
                : CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92))
            ctx.addPath(pillPath)
            ctx.fillPath()
        }

        if !title.isEmpty {
            let textColor = isDark
                ? CGColor(red: 0.88, green: 0.88, blue: 0.90, alpha: 1.0)
                : CGColor(red: 0.25, green: 0.25, blue: 0.28, alpha: 1.0)
            let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 13, nil)
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: textColor
            ]
            if let attrStr = CFAttributedStringCreate(nil, title as CFString, attrs as CFDictionary) {
                let line = CTLineCreateWithAttributedString(attrStr)
                let bounds = CTLineGetBoundsWithOptions(line, [])
                ctx.textPosition = CGPoint(
                    x: (w - bounds.width) * 0.5,
                    y: h + (titleBarHeight - bounds.height) * 0.5 + 1
                )
                CTLineDraw(line, ctx)
            }
        }

        // Subtle separator line
        ctx.setFillColor(isDark
            ? CGColor(red: 1, green: 1, blue: 1, alpha: 0.08)
            : CGColor(red: 0, green: 0, blue: 0, alpha: 0.10))
        ctx.fill(CGRect(x: 0, y: h, width: w, height: 1))

        // Main screenshot content below title bar
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        guard let result = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Failed to finalize mockup window frame.")
        }
        return result
    }

    // MARK: - Helpers

    private static func fillBackground(ctx: CGContext, size: CGSize, color: BSColor) {
        ctx.setFillColor(CGColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha))
        ctx.fill(CGRect(origin: .zero, size: size))
    }

    private static func drawRoundedImage(
        _ image: CGImage,
        in topOriginRect: CGRect,
        cornerRadius: CGFloat,
        ctx: CGContext,
        canvasHeight: CGFloat
    ) {
        let cgRect = CGRect(
            x: topOriginRect.minX,
            y: canvasHeight - topOriginRect.maxY,
            width: topOriginRect.width,
            height: topOriginRect.height
        )
        ctx.saveGState()
        if cornerRadius > 0 {
            let path = CGPath(roundedRect: cgRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            ctx.addPath(path)
            ctx.clip()
        }
        ctx.draw(image, in: cgRect)
        ctx.restoreGState()
    }

    private static func drawIndexBadge(
        number: Int,
        topLeftInTopOrigin: CGPoint,
        ctx: CGContext,
        canvasHeight: CGFloat
    ) {
        let diameter: CGFloat = 28
        let cgRect = CGRect(
            x: topLeftInTopOrigin.x,
            y: canvasHeight - topLeftInTopOrigin.y - diameter,
            width: diameter,
            height: diameter
        )
        ctx.saveGState()
        ctx.setFillColor(CGColor(red: 0.10, green: 0.45, blue: 0.96, alpha: 0.95))
        ctx.fillEllipse(in: cgRect)

        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 14, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        ]
        if let attrStr = CFAttributedStringCreate(nil, "\(number)" as CFString, attrs as CFDictionary) {
            let line = CTLineCreateWithAttributedString(attrStr)
            let bounds = CTLineGetBoundsWithOptions(line, [])
            ctx.textPosition = CGPoint(
                x: cgRect.midX - bounds.width * 0.5,
                y: cgRect.midY - bounds.height * 0.4
            )
            CTLineDraw(line, ctx)
        }
        ctx.restoreGState()
    }

    private static func aspectFitRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        let scale = min(bounds.width / max(1, imageSize.width), bounds.height / max(1, imageSize.height))
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: bounds.midX - w * 0.5,
            y: bounds.midY - h * 0.5,
            width: w,
            height: h
        )
    }
}
