import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Rendered backdrop output paired with exact top-left pixel geometry of the source content.
public struct BackdropRenderResult: Sendable {
    public let image: CGImage
    /// Origin of the uncropped input image's `(0, 0)` inside `image` (top-left pixel coordinates).
    public let contentOrigin: CGPoint
    /// Pixel size of the uncropped input image (`image.width × image.height`).
    public let contentSize: CGSize
    /// Visible (possibly auto-cropped) content rectangle inside `image` (top-left pixel coordinates).
    public let visibleContentRect: CGRect

    public init(
        image: CGImage,
        contentOrigin: CGPoint,
        contentSize: CGSize,
        visibleContentRect: CGRect
    ) {
        self.image = image
        self.contentOrigin = contentOrigin
        self.contentSize = contentSize
        self.visibleContentRect = visibleContentRect
    }
}

/// Pure `Sendable` renderer for Jiest's non-destructive Backdrop / Beautifier (SPEC §6).
struct BackdropRenderer: Sendable {
    let imageProcessing: any ImageProcessingServicing
    let imageEncoding: any ImageEncodingServicing

    static let builtInPresetIDs: [String] = [
        "aurora",
        "sunset",
        "ocean",
        "sonoma",
        "sequoia",
        "lavender",
        "amber",
        "monochrome"
    ]

    init(
        imageProcessing: any ImageProcessingServicing,
        imageEncoding: any ImageEncodingServicing
    ) {
        self.imageProcessing = imageProcessing
        self.imageEncoding = imageEncoding
    }

    func render(
        around image: CGImage,
        backdrop: BackdropConfig,
        scaleFactor: CGFloat
    ) throws -> CGImage {
        try renderWithLayout(around: image, backdrop: backdrop, scaleFactor: scaleFactor).image
    }

    func renderWithLayout(
        around image: CGImage,
        backdrop: BackdropConfig,
        scaleFactor: CGFloat
    ) throws -> BackdropRenderResult {
        let scale = max(1.0, scaleFactor)
        let originalSize = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))

        // 1. Optional Auto-Crop uniform outer borders (SPEC §6.1)
        let croppedImage: CGImage
        let autoCropOrigin: CGPoint
        if backdrop.autoCrop {
            if let detected = imageProcessing.detectAutoCropRect(in: image) ?? Self.detectUniformBorderRect(in: image),
               let cropped = try? CanvasGeometry.cropCGImage(image, to: detected) {
                croppedImage = cropped
                let std = detected.standardized
                autoCropOrigin = CGPoint(x: std.minX.rounded(.down), y: std.minY.rounded(.down))
            } else {
                croppedImage = image
                autoCropOrigin = .zero
            }
        } else {
            croppedImage = image
            autoCropOrigin = .zero
        }

        // 1.5 Optional macOS / Browser Window Mockup Frame
        let sourceImage: CGImage
        let chromeOffset: CGPoint
        if backdrop.frameStyle != .none,
           let framed = try? CollageCompositor.renderWindowMockupFrame(around: croppedImage, style: backdrop.frameStyle) {
            sourceImage = framed
            chromeOffset = CollageCompositor.windowFrameContentOffset(for: backdrop.frameStyle)
        } else {
            sourceImage = croppedImage
            chromeOffset = .zero
        }

        let imgW = CGFloat(sourceImage.width)
        let imgH = CGFloat(sourceImage.height)

        // 2. Compute exact geometry from the 5 Backdrop sliders (0...20)
        let insetPx = (CGFloat(backdrop.inset) * 2.0 * scale).rounded()
        let cardW = imgW + insetPx * 2.0
        let cardH = imgH + insetPx * 2.0

        let minCardDim = min(cardW, cardH)
        let innerRadiusPx = min(CGFloat(backdrop.innerRadius) * 1.6 * scale, minCardDim * 0.48)

        let padUnit = max(3.0 * scale, minCardDim * 0.012)
        let padPx = backdrop.padding > 0 ? (CGFloat(backdrop.padding) * padUnit).rounded() : 0

        let baseCanvasW = cardW + padPx * 2.0
        let baseCanvasH = cardH + padPx * 2.0

        // 3. Apply Aspect Ratio Preset (all 10 presets; never clips the screenshot card)
        let finalW: CGFloat
        let finalH: CGFloat
        if let targetRatio = backdrop.aspectRatio.numericRatio, targetRatio > 0 {
            let currentRatio = baseCanvasW / max(baseCanvasH, 1)
            if currentRatio < targetRatio {
                finalW = ceil(baseCanvasH * targetRatio)
                finalH = ceil(baseCanvasH)
            } else {
                finalW = ceil(baseCanvasW)
                finalH = ceil(baseCanvasW / targetRatio)
            }
        } else {
            finalW = ceil(baseCanvasW)
            finalH = ceil(baseCanvasH)
        }

        let canvasW = max(1, Int(finalW))
        let canvasH = max(1, Int(finalH))
        let canvasRect = CGRect(x: 0, y: 0, width: canvasW, height: canvasH)
        let outerRadiusPx = min(CGFloat(backdrop.outerRadius) * 1.8 * scale, CGFloat(min(canvasW, canvasH)) * 0.48)

        guard let ctx = CanvasGeometry.makeRGBAContext(width: canvasW, height: canvasH) else {
            throw JiestError.imageProcessingFailed("Failed to allocate backdrop graphics context.")
        }

        // 4. Clip outer backdrop rounded rectangle (leaves corners outside outerRadius transparent)
        ctx.saveGState()
        let outerPath = CGPath(roundedRect: canvasRect, cornerWidth: outerRadiusPx, cornerHeight: outerRadiusPx, transform: nil)
        ctx.addPath(outerPath)
        ctx.clip()

        // 5. Render selected background mode (Solid / Colormix / Image)
        renderBackground(mode: backdrop.mode, config: backdrop, in: canvasRect, scale: scale, ctx: ctx)

        // 6. Center card inside backdrop
        let cardRect = CGRect(
            x: ((CGFloat(canvasW) - cardW) * 0.5).rounded(),
            y: ((CGFloat(canvasH) - cardH) * 0.5).rounded(),
            width: cardW,
            height: cardH
        )
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: innerRadiusPx, cornerHeight: innerRadiusPx, transform: nil)

        // 7. Rich multi-layer drop shadow beneath card (sliderShadow 0...20)
        if backdrop.shadow > 0.01 {
            let strength = CGFloat(backdrop.shadow / 20.0)
            let ambientBlur = (8.0 + strength * 42.0) * scale
            let ambientYOffset = -(4.0 + strength * 16.0) * scale
            let ambientAlpha = 0.14 + strength * 0.34

            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: ambientYOffset),
                blur: ambientBlur,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: ambientAlpha)
            )
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            ctx.addPath(cardPath)
            ctx.fillPath()
            ctx.restoreGState()

            // Crisp contact shadow
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -(1.5 + strength * 3.0) * scale),
                blur: (2.0 + strength * 8.0) * scale,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.12 + strength * 0.16)
            )
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            ctx.addPath(cardPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // 8. Draw screenshot card (edge-matched inset bezel + inner rounded corners)
        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()

        if insetPx > 0 {
            let edgeColor = sampleDominantEdgeColor(of: sourceImage)
            ctx.setFillColor(edgeColor.cgColor)
            ctx.fill(cardRect)
        }

        let imageRect = CGRect(
            x: cardRect.minX + insetPx,
            y: cardRect.minY + insetPx,
            width: imgW,
            height: imgH
        )
        ctx.interpolationQuality = .high
        ctx.draw(sourceImage, in: imageRect)
        ctx.restoreGState()

        // Subtle crisp glass rim around card for polish
        if innerRadiusPx > 0.5 || backdrop.shadow > 0.5 {
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
            ctx.setLineWidth(max(1.0, 0.75 * scale))
            ctx.addPath(cardPath)
            ctx.strokePath()
            ctx.restoreGState()
        }

        ctx.restoreGState()

        guard let output = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Failed to finalize backdrop image.")
        }

        // Convert imageRect from CG bottom-left coordinates into top-left pixel coordinates of `output`
        let sourceOriginTopLeft = CGPoint(
            x: imageRect.minX,
            y: CGFloat(canvasH) - imageRect.maxY
        )
        let visibleOrigin = CGPoint(
            x: sourceOriginTopLeft.x + chromeOffset.x,
            y: sourceOriginTopLeft.y + chromeOffset.y
        )
        let visibleRect = CGRect(
            origin: visibleOrigin,
            size: CGSize(width: CGFloat(croppedImage.width), height: CGFloat(croppedImage.height))
        )
        let contentOrigin = CGPoint(
            x: visibleOrigin.x - autoCropOrigin.x,
            y: visibleOrigin.y - autoCropOrigin.y
        )
        return BackdropRenderResult(
            image: output,
            contentOrigin: contentOrigin,
            contentSize: originalSize,
            visibleContentRect: visibleRect
        )
    }

    // MARK: - Background Modes

    private func renderBackground(
        mode: BackdropMode,
        config: BackdropConfig,
        in rect: CGRect,
        scale: CGFloat,
        ctx: CGContext
    ) {
        switch mode {
        case .solid:
            ctx.setFillColor(config.solidColor.cgColor)
            ctx.fill(rect)
        case .colormix:
            renderColormix(
                type: config.gradientType,
                from: config.gradientFrom,
                to: config.gradientTo,
                seed: config.gradientSeed,
                in: rect,
                ctx: ctx
            )
        case .image:
            renderWallpaperBackground(config: config, in: rect, scale: scale, ctx: ctx)
        }
    }

    private func renderColormix(
        type: BackdropGradientType,
        from: BSColor,
        to: BSColor,
        seed: UInt64,
        in rect: CGRect,
        ctx: CGContext
    ) {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        switch type {
        case .vertical:
            let colors = [from.cgColor, to.cgColor] as CFArray
            if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: rect.midX, y: rect.maxY),
                    end: CGPoint(x: rect.midX, y: rect.minY),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
        case .diagonal:
            let colors = [from.cgColor, to.cgColor] as CFArray
            if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: rect.minX, y: rect.maxY),
                    end: CGPoint(x: rect.maxX, y: rect.minY),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
        case .radial:
            let colors = [from.cgColor, to.cgColor] as CFArray
            if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
                let center = CGPoint(x: rect.midX, y: rect.midY)
                let radius = hypot(rect.width, rect.height) * 0.55
                ctx.drawRadialGradient(
                    grad,
                    startCenter: center,
                    startRadius: 0,
                    endCenter: center,
                    endRadius: radius,
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
        case .mesh:
            renderMeshGradient(from: from, to: to, seed: seed, in: rect, colorSpace: colorSpace, ctx: ctx)
        }
    }

    /// Multi-point smooth procedural mesh gradient seeded deterministically by `seed`.
    private func renderMeshGradient(
        from: BSColor,
        to: BSColor,
        seed: UInt64,
        in rect: CGRect,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        var prng = SplitMix64(seed: seed)

        // Base diagonal foundation
        let midBlend = BSColor(
            red: (from.red + to.red) * 0.5,
            green: (from.green + to.green) * 0.5,
            blue: (from.blue + to.blue) * 0.5,
            alpha: 1.0
        )
        let baseColors = [from.cgColor, midBlend.cgColor, to.cgColor] as CFArray
        if let baseGrad = CGGradient(colorsSpace: colorSpace, colors: baseColors, locations: [0.0, 0.5, 1.0]) {
            let angle = prng.nextCGFloat(in: 0...(2.0 * .pi))
            let diag = hypot(rect.width, rect.height) * 0.5
            let cx = rect.midX
            let cy = rect.midY
            let start = CGPoint(x: cx - cos(angle) * diag, y: cy - sin(angle) * diag)
            let end = CGPoint(x: cx + cos(angle) * diag, y: cy + sin(angle) * diag)
            ctx.drawLinearGradient(baseGrad, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        // Layer 5 smooth soft-falloff mesh control blobs for organic macOS mesh aesthetics
        let palette: [BSColor] = [
            from,
            to,
            shiftColor(from, dr: 0.14, dg: -0.06, db: 0.18),
            shiftColor(to, dr: -0.10, dg: 0.16, db: 0.08),
            BSColor(
                red: min(1.0, midBlend.red * 1.18 + 0.08),
                green: min(1.0, midBlend.green * 1.12 + 0.05),
                blue: min(1.0, midBlend.blue * 1.18 + 0.10),
                alpha: 1.0
            )
        ]

        let maxDim = max(rect.width, rect.height)
        for blobColor in palette {
            let bx = rect.minX + prng.nextCGFloat(in: 0.05...0.95) * rect.width
            let by = rect.minY + prng.nextCGFloat(in: 0.05...0.95) * rect.height
            let radius = maxDim * prng.nextCGFloat(in: 0.45...0.85)
            let center = CGPoint(x: bx, y: by)

            let blobStops = [
                blobColor.withAlpha(0.78).cgColor,
                blobColor.withAlpha(0.32).cgColor,
                blobColor.withAlpha(0.0).cgColor
            ] as CFArray
            if let blobGrad = CGGradient(colorsSpace: colorSpace, colors: blobStops, locations: [0.0, 0.48, 1.0]) {
                ctx.drawRadialGradient(
                    blobGrad,
                    startCenter: center,
                    startRadius: 0,
                    endCenter: center,
                    endRadius: radius,
                    options: []
                )
            }
        }
    }

    private func renderWallpaperBackground(
        config: BackdropConfig,
        in rect: CGRect,
        scale: CGFloat,
        ctx: CGContext
    ) {
        let wallpaperCG: CGImage?
        if let customURL = config.customImageURL {
            wallpaperCG = loadCustomWallpaper(from: customURL)
        } else {
            wallpaperCG = renderBuiltinWallpaper(
                presetID: config.wallpaperPresetID ?? "aurora",
                width: max(1, Int(rect.width)),
                height: max(1, Int(rect.height))
            )
        }

        guard let rawWallpaper = wallpaperCG else {
            renderColormix(
                type: .mesh,
                from: config.gradientFrom,
                to: config.gradientTo,
                seed: config.gradientSeed,
                in: rect,
                ctx: ctx
            )
            return
        }

        // Aspect-fill wallpaper into backdrop rect
        let finalWallpaper: CGImage
        if config.imageBlur > 0.01 {
            finalWallpaper = applyGaussianBlur(to: rawWallpaper, level: config.imageBlur, scale: scale) ?? rawWallpaper
        } else {
            finalWallpaper = rawWallpaper
        }

        let imgW = CGFloat(finalWallpaper.width)
        let imgH = CGFloat(finalWallpaper.height)
        let fillScale = max(rect.width / max(imgW, 1), rect.height / max(imgH, 1))
        let drawW = imgW * fillScale
        let drawH = imgH * fillScale
        let drawRect = CGRect(
            x: rect.midX - drawW * 0.5,
            y: rect.midY - drawH * 0.5,
            width: drawW,
            height: drawH
        )
        ctx.interpolationQuality = .high
        ctx.draw(finalWallpaper, in: drawRect)
    }

    private func loadCustomWallpaper(from url: URL) -> CGImage? {
        if let decoded = try? imageEncoding.decodeImage(from: url) {
            return decoded.image
        }
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        return nil
    }

    /// Generates lush procedural macOS-inspired abstract wallpapers for all built-in preset IDs.
    private func renderBuiltinWallpaper(presetID: String, width: Int, height: Int) -> CGImage? {
        // Render at capped internal resolution for crisp smooth performance even on massive scrolling shots
        let maxSide = 1200
        let scaleDown = min(1.0, Double(maxSide) / Double(max(width, height)))
        let rw = max(16, Int((Double(width) * scaleDown).rounded()))
        let rh = max(16, Int((Double(height) * scaleDown).rounded()))

        guard let ctx = CanvasGeometry.makeRGBAContext(width: rw, height: rh) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: rw, height: rh)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let (c1, c2, c3, seed): (BSColor, BSColor, BSColor, UInt64)
        switch presetID.lowercased() {
        case "sunset":
            (c1, c2, c3, seed) = (
                BSColor(r8: 255, g8: 94, b8: 98),
                BSColor(r8: 255, g8: 153, b8: 102),
                BSColor(r8: 112, g8: 40, b8: 228),
                101
            )
        case "ocean":
            (c1, c2, c3, seed) = (
                BSColor(r8: 15, g8: 76, b8: 129),
                BSColor(r8: 0, g8: 180, b8: 216),
                BSColor(r8: 144, g8: 224, b8: 239),
                202
            )
        case "sonoma":
            (c1, c2, c3, seed) = (
                BSColor(r8: 26, g8: 83, b8: 92),
                BSColor(r8: 78, g8: 205, b8: 196),
                BSColor(r8: 255, g8: 107, b8: 107),
                303
            )
        case "sequoia":
            (c1, c2, c3, seed) = (
                BSColor(r8: 20, g8: 54, b8: 66),
                BSColor(r8: 44, g8: 110, b8: 73),
                BSColor(r8: 214, g8: 140, b8: 69),
                404
            )
        case "lavender":
            (c1, c2, c3, seed) = (
                BSColor(r8: 142, g8: 158, b8: 255),
                BSColor(r8: 218, g8: 162, b8: 255),
                BSColor(r8: 255, g8: 195, b8: 225),
                505
            )
        case "amber":
            (c1, c2, c3, seed) = (
                BSColor(r8: 245, g8: 158, b8: 11),
                BSColor(r8: 239, g8: 68, b8: 68),
                BSColor(r8: 124, g8: 45, b8: 18),
                606
            )
        case "monochrome":
            (c1, c2, c3, seed) = (
                BSColor(r8: 32, g8: 34, b8: 40),
                BSColor(r8: 78, g8: 82, b8: 92),
                BSColor(r8: 180, g8: 186, b8: 196),
                707
            )
        default: // "aurora"
            (c1, c2, c3, seed) = (
                BSColor(r8: 49, g8: 46, b8: 129),
                BSColor(r8: 139, g8: 92, b8: 246),
                BSColor(r8: 56, g8: 189, b8: 248),
                808
            )
        }

        renderMeshGradient(from: c1, to: c2, seed: seed, in: bounds, colorSpace: colorSpace, ctx: ctx)

        // Add sweeping luminous ribbon waves characteristic of macOS abstract wallpapers
        ctx.saveGState()
        for waveIdx in 0..<3 {
            let phase = CGFloat(waveIdx) * 0.3
            let ribbon = CGMutablePath()
            let baseY = bounds.height * (0.22 + phase)
            ribbon.move(to: CGPoint(x: -20, y: baseY))
            ribbon.addCurve(
                to: CGPoint(x: bounds.width + 20, y: baseY + bounds.height * 0.14),
                control1: CGPoint(x: bounds.width * 0.33, y: baseY + bounds.height * 0.32),
                control2: CGPoint(x: bounds.width * 0.66, y: baseY - bounds.height * 0.22)
            )
            ribbon.addLine(to: CGPoint(x: bounds.width + 20, y: -20))
            ribbon.addLine(to: CGPoint(x: -20, y: -20))
            ribbon.closeSubpath()

            ctx.saveGState()
            ctx.addPath(ribbon)
            ctx.clip()
            let waveColors = [c3.withAlpha(0.32).cgColor, c1.withAlpha(0.05).cgColor] as CFArray
            if let waveGrad = CGGradient(colorsSpace: colorSpace, colors: waveColors, locations: [0, 1]) {
                ctx.drawLinearGradient(
                    waveGrad,
                    start: CGPoint(x: bounds.midX, y: baseY + bounds.height * 0.25),
                    end: CGPoint(x: bounds.midX, y: 0),
                    options: []
                )
            }
            ctx.restoreGState()
        }
        ctx.restoreGState()
        return ctx.makeImage()
    }

    private func applyGaussianBlur(to image: CGImage, level: Double, scale: CGFloat) -> CGImage? {
        let ciImage = CIImage(cgImage: image)
        let sigma = max(0.5, level * 5.0 * Double(scale))
        let blurred = ciImage
            .clampedToExtent()
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: ciImage.extent)
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        return ciContext.createCGImage(blurred, from: ciImage.extent)
    }

    // MARK: - Edge Color Sampling & Fallback Auto-Crop

    /// Samples border pixels around the screenshot perimeter to color-match the `inset` bezel (SPEC §6.2).
    private func sampleDominantEdgeColor(of image: CGImage) -> BSColor {
        let w = image.width
        let h = image.height
        guard w > 0 && h > 0,
              let ctx = CanvasGeometry.makeRGBAContext(width: w, height: h),
              let data = ctx.data else {
            return .white
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        let bpr = ctx.bytesPerRow

        var rSum = 0.0
        var gSum = 0.0
        var bSum = 0.0
        var count = 0.0

        func sample(x: Int, y: Int) {
            let offset = y * bpr + x * 4
            let a = Double(ptr[offset + 3])
            guard a > 20 else { return }
            let unpremul = 255.0 / a
            rSum += min(255.0, Double(ptr[offset]) * unpremul)
            gSum += min(255.0, Double(ptr[offset + 1]) * unpremul)
            bSum += min(255.0, Double(ptr[offset + 2]) * unpremul)
            count += 1
        }

        let stepX = max(1, w / 32)
        let stepY = max(1, h / 32)
        for x in stride(from: 0, to: w, by: stepX) {
            sample(x: x, y: 0)
            sample(x: x, y: h - 1)
        }
        for y in stride(from: 0, to: h, by: stepY) {
            sample(x: 0, y: y)
            sample(x: w - 1, y: y)
        }

        guard count > 0 else { return .white }
        return BSColor(
            red: (rSum / count) / 255.0,
            green: (gSum / count) / 255.0,
            blue: (bSum / count) / 255.0,
            alpha: 1.0
        )
    }

    /// Detects and returns the inner content rectangle after trimming uniform solid-color borders around all 4 edges.
    /// Returns `nil` if no uniform border exists or the image is too small.
    static func detectUniformBorderRect(in image: CGImage, tolerance: Int = 10) -> CGRect? {
        let w = image.width
        let h = image.height
        guard w > 8 && h > 8,
              let ctx = CanvasGeometry.makeRGBAContext(width: w, height: h),
              let data = ctx.data else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        let bpr = ctx.bytesPerRow

        let refR = Int(ptr[0])
        let refG = Int(ptr[1])
        let refB = Int(ptr[2])
        let refA = Int(ptr[3])
        let threshold = max(0, tolerance)

        func matchesRef(x: Int, y: Int) -> Bool {
            let o = y * bpr + x * 4
            return abs(Int(ptr[o]) - refR) <= threshold
                && abs(Int(ptr[o + 1]) - refG) <= threshold
                && abs(Int(ptr[o + 2]) - refB) <= threshold
                && abs(Int(ptr[o + 3]) - refA) <= threshold
        }

        var top = 0
        while top < h - 2 && (0..<w).allSatisfy({ matchesRef(x: $0, y: top) }) { top += 1 }
        var bottom = h - 1
        while bottom > top + 1 && (0..<w).allSatisfy({ matchesRef(x: $0, y: bottom) }) { bottom -= 1 }
        var left = 0
        while left < w - 2 && (top...bottom).allSatisfy({ matchesRef(x: left, y: $0) }) { left += 1 }
        var right = w - 1
        while right > left + 1 && (top...bottom).allSatisfy({ matchesRef(x: right, y: $0) }) { right -= 1 }

        if top == 0 && left == 0 && right == w - 1 && bottom == h - 1 {
            return nil
        }
        return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }

    private func shiftColor(_ color: BSColor, dr: Double, dg: Double, db: Double) -> BSColor {
        BSColor(
            red: min(1.0, max(0.0, color.red + dr)),
            green: min(1.0, max(0.0, color.green + dg)),
            blue: min(1.0, max(0.0, color.blue + db)),
            alpha: color.alpha
        )
    }
}
