import Accelerate
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Production CoreImage / Accelerate / Vision-backed image processing service (`SPEC §3, §5, §6, §11`).
struct CoreImageProcessingService: ImageProcessingServicing {
    /// Shared thread-safe CoreImage context (Apple documents `CIContext` as thread-safe for concurrent renders).
    private static let ciContext: CIContext = CIContext(options: [
        .workingColorSpace: ToolsPixelBuffer.sRGBColorSpace,
        .outputColorSpace: ToolsPixelBuffer.sRGBColorSpace,
        .useSoftwareRenderer: false
    ])

    // MARK: - Conceal / Redaction (Blur, Mosaic, Smart Erase, Blur Text, Erase Text)

    func applyBlur(
        to image: CGImage,
        in rect: CGRect,
        shape: AnnotationShape,
        intensity: Int
    ) throws -> CGImage {
        let fullBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clamped = rect.standardized.intersection(fullBounds)
        guard !clamped.isEmpty, clamped.width >= 1, clamped.height >= 1 else {
            throw JiestError.invalidCaptureRect
        }

        let level = min(max(intensity, 1), 9)
        let ciSource = CIImage(cgImage: image)
        let extent = ciSource.extent

        // Low-pass Gaussian blur FIRST (clamped to extent so borders never bleed black) prevents Nyquist aliasing
        // on high-frequency patterns/text, then applies subtle mosaic pixelation + softening scaling monotonically 1...9.
        let preBlurRadius = Double(level) * 2.6
        let pixelScale = max(2.0, Double(level) * 1.6)
        let postBlurRadius = Double(level) * 1.1

        let blurred = ciSource
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [
                kCIInputRadiusKey: preBlurRadius
            ])
            .clampedToExtent()
            .applyingFilter("CIPixellate", parameters: [
                kCIInputScaleKey: pixelScale,
                kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY)
            ])
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [
                kCIInputRadiusKey: postBlurRadius
            ])
            .cropped(to: extent)

        guard let blurredCG = Self.ciContext.createCGImage(blurred, from: extent) else {
            throw JiestError.imageProcessingFailed("CoreImage blur render failed.")
        }

        let w = image.width
        let h = image.height
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: ToolsPixelBuffer.sRGBColorSpace,
            bitmapInfo: ToolsPixelBuffer.bitmapInfo
        ) else {
            throw JiestError.imageProcessingFailed("Could not allocate blur compositing context.")
        }

        // Draw untouched original first.
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Clip strictly to target rect or inscribed ellipse in CG bottom-left coordinates.
        let cgClipRect = ToolsPixelBuffer.topLeftToBottomLeft(clamped, imageHeight: h)
        ctx.saveGState()
        switch shape {
        case .rectangle:
            ctx.clip(to: cgClipRect)
        case .oval:
            ctx.addEllipse(in: cgClipRect)
            ctx.clip()
        }
        ctx.draw(blurredCG, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.restoreGState()

        guard let output = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Could not finalize blurred image.")
        }
        return output
    }

    func applyMosaic(
        to image: CGImage,
        in rect: CGRect,
        shape: AnnotationShape,
        granularity: Int
    ) throws -> CGImage {
        let fullBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clamped = rect.standardized.integral.intersection(fullBounds)
        guard !clamped.isEmpty, clamped.width >= 1, clamped.height >= 1 else {
            throw JiestError.invalidCaptureRect
        }

        let blockSize = min(max(granularity, 4), 48)
        guard var patch = ToolsPixelBuffer(cgImage: image, croppedTo: clamped) else {
            throw JiestError.imageProcessingFailed("Could not decode source pixels for mosaic.")
        }

        let pw = patch.width
        let ph = patch.height
        let cx = Double(pw) * 0.5
        let cy = Double(ph) * 0.5
        let rx = max(0.5, Double(pw) * 0.5)
        let ry = max(0.5, Double(ph) * 0.5)

        @inline(__always)
        func isInsideShape(x: Int, y: Int) -> Bool {
            switch shape {
            case .rectangle:
                return true
            case .oval:
                let dx = (Double(x) + 0.5 - cx) / rx
                let dy = (Double(y) + 0.5 - cy) / ry
                return (dx * dx + dy * dy) <= 1.0
            }
        }

        // Exact per-block RGBA averaging anchored at `clamped.origin` (patch local 0,0) for razor-sharp
        // uniform square tiles with zero blur softening and zero image-border bleed.
        var blockY = 0
        while blockY < ph {
            let yEnd = min(blockY + blockSize, ph)
            var blockX = 0
            while blockX < pw {
                let xEnd = min(blockX + blockSize, pw)

                var sumR = 0
                var sumG = 0
                var sumB = 0
                var sumA = 0
                var count = 0

                for y in blockY..<yEnd {
                    let rowOffset = y * pw
                    for x in blockX..<xEnd {
                        if shape == .oval && !isInsideShape(x: x, y: y) {
                            continue
                        }
                        let idx = (rowOffset + x) * 4
                        sumR += Int(patch.bytes[idx])
                        sumG += Int(patch.bytes[idx + 1])
                        sumB += Int(patch.bytes[idx + 2])
                        sumA += Int(patch.bytes[idx + 3])
                        count += 1
                    }
                }

                if count > 0 {
                    let half = count / 2
                    let avgA = min(255, (sumA + half) / count)
                    let avgR = min(avgA, (sumR + half) / count)
                    let avgG = min(avgA, (sumG + half) / count)
                    let avgB = min(avgA, (sumB + half) / count)
                    let tilePixel = ToolsRGBA8Pixel(
                        r: UInt8(avgR),
                        g: UInt8(avgG),
                        b: UInt8(avgB),
                        a: UInt8(avgA)
                    )

                    for y in blockY..<yEnd {
                        for x in blockX..<xEnd {
                            if shape == .oval && !isInsideShape(x: x, y: y) {
                                continue
                            }
                            patch.setPixel(x: x, y: y, tilePixel)
                        }
                    }
                }

                blockX = xEnd
            }
            blockY = yEnd
        }

        guard let patchImage = patch.makeCGImage() else {
            throw JiestError.imageProcessingFailed("Could not materialize mosaic patch.")
        }

        let w = image.width
        let h = image.height
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: ToolsPixelBuffer.sRGBColorSpace,
            bitmapInfo: ToolsPixelBuffer.bitmapInfo
        ) else {
            throw JiestError.imageProcessingFailed("Could not allocate mosaic compositing context.")
        }

        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let cgPatchRect = ToolsPixelBuffer.topLeftToBottomLeft(clamped, imageHeight: h)
        ctx.draw(patchImage, in: cgPatchRect)

        guard let output = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Could not finalize mosaic image.")
        }
        return output
    }

    func applySmartErase(
        to image: CGImage,
        in rect: CGRect,
        shape: AnnotationShape
    ) throws -> CGImage {
        try SmartEraseEngine.apply(to: image, in: rect, shape: shape)
    }

    func applyTextConceal(
        to image: CGImage,
        textBoxes: [CGRect],
        mode: ConcealMode,
        intensity: Int
    ) throws -> CGImage {
        guard !textBoxes.isEmpty else { return image }

        let fullBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let validInputs = textBoxes
            .map { $0.standardized.intersection(fullBounds) }
            .filter { !$0.isEmpty && $0.width >= 1 && $0.height >= 1 }
        guard !validInputs.isEmpty else { return image }

        let targetBoxes: [CGRect]
        switch mode {
        case .blur, .mosaic, .erase:
            targetBoxes = validInputs
        case .blurText, .eraseText:
            // Run Vision OCR over the padded union region to locate tight text boxes inside the target region(s),
            // preserving surrounding non-text UI graphics and icons.
            let unionRect = validInputs.dropFirst().reduce(validInputs[0]) { $0.union($1) }
            let paddedROI = unionRect.insetBy(dx: -16, dy: -16).intersection(fullBounds)
            let detected = try VisionOCRService.detectTextBoxesSync(
                in: image,
                regionOfInterest: paddedROI,
                primaryLanguage: "auto"
            )

            var matched: [CGRect] = []
            for box in detected {
                for region in validInputs {
                    let overlap = box.intersection(region)
                    guard !overlap.isEmpty else { continue }
                    let boxArea = max(1.0, box.width * box.height)
                    let overlapRatio = (overlap.width * overlap.height) / boxArea
                    if overlapRatio >= 0.25 || region.contains(CGPoint(x: box.midX, y: box.midY)) {
                        // Slight 2px padding for glyph descenders/antialiased fringes, clamped to target region.
                        let padded = overlap.insetBy(dx: -2, dy: -2).intersection(region).intersection(fullBounds)
                        if !padded.isEmpty, padded.width >= 1, padded.height >= 1 {
                            matched.append(padded)
                        }
                        break
                    }
                }
            }
            targetBoxes = matched
        }

        guard !targetBoxes.isEmpty else { return image }

        var current = image
        for box in targetBoxes {
            switch mode {
            case .blur, .blurText:
                current = try applyBlur(to: current, in: box, shape: .rectangle, intensity: intensity)
            case .mosaic:
                let granularity = intensity <= 9 ? min(max(intensity * 5, 4), 48) : min(max(intensity, 4), 48)
                current = try applyMosaic(to: current, in: box, shape: .rectangle, granularity: granularity)
            case .erase, .eraseText:
                current = try applySmartErase(to: current, in: box, shape: .rectangle)
            }
        }
        return current
    }

    // MARK: - Geometric Transforms

    func crop(_ image: CGImage, to rect: CGRect) throws -> CGImage {
        let fullBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clamped = rect.standardized.integral.intersection(fullBounds)
        guard !clamped.isEmpty, clamped.width >= 1, clamped.height >= 1,
              let cropped = image.cropping(to: clamped) else {
            throw JiestError.invalidCaptureRect
        }
        return cropped
    }

    func resize(_ image: CGImage, spec: CanvasResizeSpec) throws -> CGImage {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else {
            throw JiestError.imageProcessingFailed("Source image has zero dimensions.")
        }

        let reqW = max(1, spec.targetPixelWidth)
        let reqH = max(1, spec.targetPixelHeight)

        let targetW: Int
        let targetH: Int
        if spec.maintainAspectRatio {
            let scaleX = Double(reqW) / Double(srcW)
            let scaleY = Double(reqH) / Double(srcH)
            let expectedWAtScaleY = Int((Double(srcW) * scaleY).rounded())
            let expectedHAtScaleX = Int((Double(srcH) * scaleX).rounded())
            // Honor caller's exact rounded dimensions when already aspect-locked within 1px rounding tolerance.
            if abs(reqW - expectedWAtScaleY) <= 1 || abs(reqH - expectedHAtScaleX) <= 1 {
                targetW = reqW
                targetH = reqH
            } else {
                let fitScale = min(scaleX, scaleY)
                targetW = max(1, Int((Double(srcW) * fitScale).rounded()))
                targetH = max(1, Int((Double(srcH) * fitScale).rounded()))
            }
        } else {
            targetW = reqW
            targetH = reqH
        }

        if targetW == srcW && targetH == srcH {
            return image
        }

        switch spec.interpolation {
        case .nearestNeighbor:
            return try resizeNearestNeighbor(image, width: targetW, height: targetH)
        case .highQuality:
            return try resizeHighQualityVImage(image, width: targetW, height: targetH)
        }
    }

    private func resizeNearestNeighbor(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: ToolsPixelBuffer.sRGBColorSpace,
            bitmapInfo: ToolsPixelBuffer.bitmapInfo
        ) else {
            throw JiestError.imageProcessingFailed("Could not allocate nearest-neighbor resize context.")
        }
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let output = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Nearest-neighbor resize failed.")
        }
        return output
    }

    private func resizeHighQualityVImage(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        guard var srcBuffer = ToolsPixelBuffer(cgImage: image) else {
            throw JiestError.imageProcessingFailed("Could not decode source pixels for resize.")
        }

        let srcWidth = srcBuffer.width
        let srcHeight = srcBuffer.height
        let srcRowBytes = srcBuffer.bytesPerRow
        var dstBytes = [UInt8](repeating: 0, count: width * height * 4)
        let vError: vImage_Error = srcBuffer.bytes.withUnsafeMutableBytes { srcRaw in
            dstBytes.withUnsafeMutableBytes { dstRaw in
                var srcV = vImage_Buffer(
                    data: srcRaw.baseAddress,
                    height: vImagePixelCount(srcHeight),
                    width: vImagePixelCount(srcWidth),
                    rowBytes: srcRowBytes
                )
                var dstV = vImage_Buffer(
                    data: dstRaw.baseAddress,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width * 4
                )
                return vImageScale_ARGB8888(&srcV, &dstV, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }

        guard vError == kvImageNoError else {
            throw JiestError.imageProcessingFailed("vImage high-quality resize failed with code \(vError).")
        }

        // Guard against subtle Lanczos overshoot violating premultiplied alpha invariant (rgb <= a).
        var i = 0
        let totalBytes = dstBytes.count
        while i < totalBytes {
            let a = dstBytes[i + 3]
            if dstBytes[i] > a { dstBytes[i] = a }
            if dstBytes[i + 1] > a { dstBytes[i + 1] = a }
            if dstBytes[i + 2] > a { dstBytes[i + 2] = a }
            i += 4
        }

        let outBuffer = ToolsPixelBuffer(width: width, height: height, bytes: dstBytes)
        guard let result = outBuffer.makeCGImage() else {
            throw JiestError.imageProcessingFailed("Failed to create resized CGImage.")
        }
        return result
    }

    func downscaleTo1x(_ image: CGImage, currentScaleFactor: CGFloat) throws -> CGImage {
        guard currentScaleFactor > 1.01 else { return image }
        let targetW = max(1, Int((CGFloat(image.width) / currentScaleFactor).rounded()))
        let targetH = max(1, Int((CGFloat(image.height) / currentScaleFactor).rounded()))
        return try resize(
            image,
            spec: CanvasResizeSpec(
                targetPixelWidth: targetW,
                targetPixelHeight: targetH,
                maintainAspectRatio: false,
                interpolation: .highQuality
            )
        )
    }

    func rotate90(_ image: CGImage, clockwise: Bool) throws -> CGImage {
        guard let src = ToolsPixelBuffer(cgImage: image) else {
            throw JiestError.imageProcessingFailed("Unable to decode image for 90° rotation.")
        }
        let srcW = src.width
        let srcH = src.height
        let dstW = srcH
        let dstH = srcW
        var dstBytes = [UInt8](repeating: 0, count: dstW * dstH * 4)

        if clockwise {
            // Top-left (0, 0) -> top-right (dstW - 1, 0): x' = srcH - 1 - y, y' = x
            for y in 0..<srcH {
                let dstX = srcH - 1 - y
                let srcRowOff = y * srcW
                for x in 0..<srcW {
                    let srcIdx = (srcRowOff + x) * 4
                    let dstIdx = (x * dstW + dstX) * 4
                    dstBytes[dstIdx] = src.bytes[srcIdx]
                    dstBytes[dstIdx + 1] = src.bytes[srcIdx + 1]
                    dstBytes[dstIdx + 2] = src.bytes[srcIdx + 2]
                    dstBytes[dstIdx + 3] = src.bytes[srcIdx + 3]
                }
            }
        } else {
            // Counterclockwise: top-left (0, 0) -> bottom-left (0, dstH - 1): x' = y, y' = srcW - 1 - x
            for y in 0..<srcH {
                let srcRowOff = y * srcW
                for x in 0..<srcW {
                    let dstY = srcW - 1 - x
                    let srcIdx = (srcRowOff + x) * 4
                    let dstIdx = (dstY * dstW + y) * 4
                    dstBytes[dstIdx] = src.bytes[srcIdx]
                    dstBytes[dstIdx + 1] = src.bytes[srcIdx + 1]
                    dstBytes[dstIdx + 2] = src.bytes[srcIdx + 2]
                    dstBytes[dstIdx + 3] = src.bytes[srcIdx + 3]
                }
            }
        }

        let out = ToolsPixelBuffer(width: dstW, height: dstH, bytes: dstBytes)
        guard let rotated = out.makeCGImage() else {
            throw JiestError.imageProcessingFailed("Failed to build rotated CGImage.")
        }
        return rotated
    }

    // MARK: - Backdrop Auto-Crop & Screen Pixel Ruler Edge Detection

    func detectAutoCropRect(in image: CGImage) -> CGRect? {
        guard let buf = ToolsPixelBuffer(cgImage: image), buf.width >= 3, buf.height >= 3 else {
            return nil
        }

        let w = buf.width
        let h = buf.height

        // Inspect 4 corner pixels to establish consensus outer margin color (or transparency).
        let corners = [
            buf.pixel(x: 0, y: 0),
            buf.pixel(x: w - 1, y: 0),
            buf.pixel(x: 0, y: h - 1),
            buf.pixel(x: w - 1, y: h - 1)
        ]

        let transparentCornerCount = corners.filter { $0.a <= 8 }.count
        let isTransparentMargin = transparentCornerCount >= 3

        let referenceColor: ToolsRGBA8Pixel
        if isTransparentMargin {
            referenceColor = .clear
        } else {
            // Find the corner that agrees with the most other corners within tolerance.
            var bestCorner = corners[0]
            var bestAgreement = 0
            for candidate in corners {
                let agree = corners.filter { ToolsRGBA8Pixel.perceptualDistance($0, candidate) <= 12.0 }.count
                if agree > bestAgreement {
                    bestAgreement = agree
                    bestCorner = candidate
                }
            }
            guard bestAgreement >= 2 else { return nil }
            referenceColor = bestCorner
        }

        let colorTolerance: Double = 10.0

        func matchesMargin(_ px: ToolsRGBA8Pixel) -> Bool {
            if isTransparentMargin {
                return px.a <= 8
            }
            return ToolsRGBA8Pixel.perceptualDistance(px, referenceColor) <= colorTolerance
        }

        let maxRowOutliers = max(0, Int(Double(w) * 0.002))
        let maxColOutliers = max(0, Int(Double(h) * 0.002))

        func isMarginRow(_ y: Int) -> Bool {
            var outliers = 0
            for x in 0..<w {
                if !matchesMargin(buf.pixel(x: x, y: y)) {
                    outliers += 1
                    if outliers > maxRowOutliers { return false }
                }
            }
            return true
        }

        func isMarginCol(_ x: Int, yStart: Int, yEnd: Int) -> Bool {
            var outliers = 0
            for y in yStart...yEnd {
                if !matchesMargin(buf.pixel(x: x, y: y)) {
                    outliers += 1
                    if outliers > maxColOutliers { return false }
                }
            }
            return true
        }

        var top = 0
        while top < h && isMarginRow(top) { top += 1 }
        if top >= h { return nil } // Entire image is uniform background.

        var bottom = h - 1
        while bottom > top && isMarginRow(bottom) { bottom -= 1 }

        var left = 0
        while left < w && isMarginCol(left, yStart: top, yEnd: bottom) { left += 1 }
        if left >= w { return nil }

        var right = w - 1
        while right > left && isMarginCol(right, yStart: top, yEnd: bottom) { right -= 1 }

        // If no uniform margin was trimmed on any edge, return nil.
        if top == 0 && left == 0 && bottom == h - 1 && right == w - 1 {
            return nil
        }

        let cropWidth = right - left + 1
        let cropHeight = bottom - top + 1
        guard cropWidth >= 1, cropHeight >= 1 else { return nil }
        return CGRect(x: left, y: top, width: cropWidth, height: cropHeight)
    }

    func detectElementBounds(around point: CGPoint, in image: CGImage) -> CGRect? {
        let w = image.width
        let h = image.height
        let px = Int(point.x.rounded(.down))
        let py = Int(point.y.rounded(.down))
        guard w > 0, h > 0, px >= 0, px < w, py >= 0, py < h else {
            return nil
        }

        // Extract ONLY 1 horizontal row strip (W x 1) and 1 vertical column strip (1 x H) for 120fps interactivity!
        guard let rowBuf = ToolsPixelBuffer(cgImage: image, croppedTo: CGRect(x: 0, y: py, width: w, height: 1)),
              let colBuf = ToolsPixelBuffer(cgImage: image, croppedTo: CGRect(x: px, y: 0, width: 1, height: h)) else {
            return nil
        }

        let seed = rowBuf.pixel(x: px, y: 0)
        let stepThreshold: Double = 15.0
        let cumulativeThreshold: Double = 24.0

        func isEdge(current: ToolsRGBA8Pixel, previous: ToolsRGBA8Pixel, prev2: ToolsRGBA8Pixel) -> Bool {
            let step1 = ToolsRGBA8Pixel.perceptualDistance(current, previous)
            if step1 >= stepThreshold { return true }
            let step2 = ToolsRGBA8Pixel.perceptualDistance(current, prev2)
            if step2 >= stepThreshold * 1.25 { return true }
            let fromSeed = ToolsRGBA8Pixel.perceptualDistance(current, seed)
            return fromSeed >= cumulativeThreshold
        }

        // Ray Left
        var left = 0
        if px > 0 {
            var prev = seed
            var prev2 = seed
            for x in stride(from: px - 1, through: 0, by: -1) {
                let cur = rowBuf.pixel(x: x, y: 0)
                if isEdge(current: cur, previous: prev, prev2: prev2) {
                    left = x + 1
                    break
                }
                prev2 = prev
                prev = cur
            }
        }

        // Ray Right (exclusive bound)
        var right = w
        if px + 1 < w {
            var prev = seed
            var prev2 = seed
            for x in (px + 1)..<w {
                let cur = rowBuf.pixel(x: x, y: 0)
                if isEdge(current: cur, previous: prev, prev2: prev2) {
                    right = x
                    break
                }
                prev2 = prev
                prev = cur
            }
        }

        // Ray Up
        var top = 0
        if py > 0 {
            var prev = seed
            var prev2 = seed
            for y in stride(from: py - 1, through: 0, by: -1) {
                let cur = colBuf.pixel(x: 0, y: y)
                if isEdge(current: cur, previous: prev, prev2: prev2) {
                    top = y + 1
                    break
                }
                prev2 = prev
                prev = cur
            }
        }

        // Ray Down (exclusive bound)
        var bottom = h
        if py + 1 < h {
            var prev = seed
            var prev2 = seed
            for y in (py + 1)..<h {
                let cur = colBuf.pixel(x: 0, y: y)
                if isEdge(current: cur, previous: prev, prev2: prev2) {
                    bottom = y
                    break
                }
                prev2 = prev
                prev = cur
            }
        }

        return CGRect(
            x: left,
            y: top,
            width: max(1, right - left),
            height: max(1, bottom - top)
        )
    }

    // MARK: - Color Inspection Helpers (SPEC §3.2)

    func samplePixelColor(at point: CGPoint, in image: CGImage) -> BSColor? {
        let px = Int(point.x.rounded(.down))
        let py = Int(point.y.rounded(.down))
        guard px >= 0, px < image.width, py >= 0, py < image.height else {
            return nil
        }
        guard let buf = ToolsPixelBuffer(cgImage: image, croppedTo: CGRect(x: px, y: py, width: 1, height: 1)) else {
            return nil
        }
        return buf.pixel(x: 0, y: 0).bsColorFromPremultiplied
    }

    func sampleDarkestTextColor(around point: CGPoint, radius: Int, in image: CGImage) -> BSColor? {
        let px = Int(point.x.rounded(.down))
        let py = Int(point.y.rounded(.down))
        guard px >= 0, px < image.width, py >= 0, py < image.height else {
            return nil
        }

        let r = max(0, radius)
        let x0 = max(0, px - r)
        let y0 = max(0, py - r)
        let x1 = min(image.width - 1, px + r)
        let y1 = min(image.height - 1, py + r)
        let cropRect = CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)

        guard let buf = ToolsPixelBuffer(cgImage: image, croppedTo: cropRect) else {
            return nil
        }

        // Estimate the dominant local background color using quantized 5-bit RGB histogram buckets.
        struct BucketAcc {
            var count: Int = 0
            var sumR: Double = 0
            var sumG: Double = 0
            var sumB: Double = 0
        }

        var buckets: [Int: BucketAcc] = [:]
        var colors: [(color: BSColor, px: ToolsRGBA8Pixel, distSq: Int)] = []
        colors.reserveCapacity(buf.width * buf.height)

        let centerLocalX = px - x0
        let centerLocalY = py - y0

        for y in 0..<buf.height {
            for x in 0..<buf.width {
                let raw = buf.pixel(x: x, y: y)
                guard raw.a > 16 else { continue }
                let unp = raw.unpremultiplied
                let color = BSColor(r8: unp.r, g8: unp.g, b8: unp.b, a8: unp.a)
                let dx = x - centerLocalX
                let dy = y - centerLocalY
                colors.append((color: color, px: unp, distSq: dx * dx + dy * dy))

                let key = ((Int(unp.r) >> 3) << 10) | ((Int(unp.g) >> 3) << 5) | (Int(unp.b) >> 3)
                var acc = buckets[key] ?? BucketAcc()
                acc.count += 1
                acc.sumR += Double(unp.r)
                acc.sumG += Double(unp.g)
                acc.sumB += Double(unp.b)
                buckets[key] = acc
            }
        }

        guard !colors.isEmpty else {
            return samplePixelColor(at: point, in: image)
        }

        // Pick dominant bucket (prefer higher luminance on exact frequency ties so 50/50 split selects darker text).
        var bestBucket = BucketAcc()
        var bestBucketLum = -1.0
        for acc in buckets.values {
            let avgColor = BSColor(
                red: (acc.sumR / Double(acc.count)) / 255.0,
                green: (acc.sumG / Double(acc.count)) / 255.0,
                blue: (acc.sumB / Double(acc.count)) / 255.0
            )
            let lum = avgColor.relativeLuminance
            if acc.count > bestBucket.count || (acc.count == bestBucket.count && lum > bestBucketLum) {
                bestBucket = acc
                bestBucketLum = lum
            }
        }

        let bgR = UInt8((bestBucket.sumR / Double(bestBucket.count)).rounded())
        let bgG = UInt8((bestBucket.sumG / Double(bestBucket.count)).rounded())
        let bgB = UInt8((bestBucket.sumB / Double(bestBucket.count)).rounded())
        let bgPixel = ToolsRGBA8Pixel(r: bgR, g: bgG, b: bgB, a: 255)
        let bgColor = BSColor(r8: bgR, g8: bgG, b8: bgB)
        let bgLum = bgColor.relativeLuminance

        // Score every pixel by contrast relative to local background; prefer darkest foreground on light/neutral bg
        // and brightest/highest-contrast foreground on dark-mode bg.
        var bestColor = colors[0].color
        var bestScore = -Double.greatestFiniteMagnitude
        var bestLum = colors[0].color.relativeLuminance
        var bestDistSq = colors[0].distSq

        for item in colors {
            let lum = item.color.relativeLuminance
            let lumDelta = abs(lum - bgLum)
            let chromaDist = ToolsRGBA8Pixel.perceptualDistance(item.px, bgPixel) / 255.0

            // Strong luminance contrast weight + chromatic contrast; slight bias toward darker pixels on light bg.
            let darkerBonus = (bgLum >= 0.45 && lum < bgLum) ? 0.12 * (bgLum - lum) : 0.0
            let score = lumDelta * 0.75 + chromaDist * 0.25 + darkerBonus

            let isBetter: Bool
            if abs(score - bestScore) > 1e-4 {
                isBetter = score > bestScore
            } else if abs(lum - bestLum) > 1e-4 {
                isBetter = bgLum >= 0.45 ? (lum < bestLum) : (lum > bestLum)
            } else {
                isBetter = item.distSq < bestDistSq
            }

            if isBetter {
                bestScore = score
                bestColor = item.color
                bestLum = lum
                bestDistSq = item.distSq
            }
        }

        return bestColor
    }

    func sampleAverageColor(in rect: CGRect, of image: CGImage) -> BSColor? {
        let fullBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clamped = rect.standardized.integral.intersection(fullBounds)
        guard !clamped.isEmpty, clamped.width >= 1, clamped.height >= 1 else {
            return nil
        }
        guard let buf = ToolsPixelBuffer(cgImage: image, croppedTo: clamped) else {
            return nil
        }

        let pixelCount = buf.width * buf.height
        guard pixelCount > 0 else { return nil }

        var sumPremulR: Double = 0
        var sumPremulG: Double = 0
        var sumPremulB: Double = 0
        var sumAlpha: Double = 0

        let bytes = buf.bytes
        var idx = 0
        let totalBytes = bytes.count
        while idx < totalBytes {
            sumPremulR += Double(bytes[idx])
            sumPremulG += Double(bytes[idx + 1])
            sumPremulB += Double(bytes[idx + 2])
            sumAlpha += Double(bytes[idx + 3])
            idx += 4
        }

        let meanAlpha = (sumAlpha / Double(pixelCount)) / 255.0
        if sumAlpha < 1.0 {
            return .clear
        }
        // Alpha-weighted mean straight RGB (exact arithmetic mean for opaque regions).
        let avgR = sumPremulR / sumAlpha
        let avgG = sumPremulG / sumAlpha
        let avgB = sumPremulB / sumAlpha
        return BSColor(red: avgR, green: avgG, blue: avgB, alpha: meanAlpha)
    }

    // MARK: - Animated Compare GIF (SPEC §5 #13)

    func createCompareGIF(
        baseImage: CGImage,
        overlayImage: CGImage,
        overlayRect: CGRect,
        frameDelaySeconds: Double
    ) throws -> Data {
        let w = baseImage.width
        let h = baseImage.height
        guard w > 0, h > 0 else {
            throw JiestError.imageProcessingFailed("Base image has zero dimensions for Compare GIF.")
        }

        let holdDelay = max(0.1, min(frameDelaySeconds, 10.0))
        let transitionDelay = max(0.04, min(0.08, holdDelay * 0.12))

        // Build smooth looping before -> crossfade -> after -> crossfade sequence.
        let schedule: [(alpha: CGFloat, delay: Double)] = [
            (0.0, holdDelay),
            (0.33, transitionDelay),
            (0.67, transitionDelay),
            (1.0, holdDelay),
            (0.67, transitionDelay),
            (0.33, transitionDelay)
        ]

        let cgOverlayRect = ToolsPixelBuffer.topLeftToBottomLeft(overlayRect.standardized, imageHeight: h)

        var frames: [(image: CGImage, delay: Double)] = []
        frames.reserveCapacity(schedule.count)

        for step in schedule {
            if step.alpha <= 0.001 {
                frames.append((baseImage, step.delay))
                continue
            }
            guard let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: ToolsPixelBuffer.sRGBColorSpace,
                bitmapInfo: ToolsPixelBuffer.bitmapInfo
            ) else {
                throw JiestError.imageProcessingFailed("Could not allocate Compare GIF frame context.")
            }
            ctx.setBlendMode(.copy)
            ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setBlendMode(.normal)
            ctx.setAlpha(step.alpha)
            ctx.draw(overlayImage, in: cgOverlayRect)
            guard let composed = ctx.makeImage() else {
                throw JiestError.imageProcessingFailed("Failed to compose Compare GIF frame.")
            }
            frames.append((composed, step.delay))
        }

        let outputData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            outputData,
            UTType.gif.identifier as CFString,
            frames.count,
            nil
        ) else {
            throw JiestError.imageEncodingFailed("Failed to create GIF destination.")
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(dest, fileProperties as CFDictionary)

        for frame in frames {
            let frameProperties: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: frame.delay,
                    kCGImagePropertyGIFUnclampedDelayTime: frame.delay
                ]
            ]
            CGImageDestinationAddImage(dest, frame.image, frameProperties as CFDictionary)
        }

        guard CGImageDestinationFinalize(dest) else {
            throw JiestError.imageEncodingFailed("Failed to finalize Compare GIF.")
        }
        return outputData as Data
    }

    // MARK: - Smart Auto (PNG/JPEG) Format Heuristic (SPEC §11.2)

    func shouldPreferPNG(for image: CGImage) -> Bool {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return true }
        if w < 16 && h < 16 { return true }

        guard let buf = ToolsPixelBuffer(cgImage: image) else { return true }

        let canHaveAlpha: Bool = {
            switch image.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast: return false
            default: return true
            }
        }()

        // Stride-sample up to ~180x180 grid across the image for fast O(1) latency on 5K displays.
        let stepX = max(1, w / 180)
        let stepY = max(1, h / 180)

        var totalSamples = 0
        var adjacentPairs = 0
        var flatPairs = 0
        var colorCounts: [Int: Int] = [:]
        colorCounts.reserveCapacity(1024)

        var y = 0
        while y < h {
            var prevPixel: ToolsRGBA8Pixel?
            var x = 0
            while x < w {
                let px = buf.pixel(x: x, y: y)
                if canHaveAlpha && px.a < 252 {
                    // Preserve transparency — JPEG cannot encode alpha!
                    return true
                }

                totalSamples += 1
                let bucket = ((Int(px.r) >> 3) << 10) | ((Int(px.g) >> 3) << 5) | (Int(px.b) >> 3)
                colorCounts[bucket, default: 0] += 1

                if let prev = prevPixel {
                    adjacentPairs += 1
                    let maxDiff = max(
                        abs(Int(px.r) - Int(prev.r)),
                        max(abs(Int(px.g) - Int(prev.g)), abs(Int(px.b) - Int(prev.b)))
                    )
                    if maxDiff <= 2 {
                        flatPairs += 1
                    }
                }
                if y >= stepY {
                    let above = buf.pixel(x: x, y: y - stepY)
                    adjacentPairs += 1
                    let maxDiff = max(
                        abs(Int(px.r) - Int(above.r)),
                        max(abs(Int(px.g) - Int(above.g)), abs(Int(px.b) - Int(above.b)))
                    )
                    if maxDiff <= 2 {
                        flatPairs += 1
                    }
                }

                prevPixel = px
                x += stepX
            }
            y += stepY
        }

        guard totalSamples > 0 else { return true }

        let flatRatio = adjacentPairs > 0 ? Double(flatPairs) / Double(adjacentPairs) : 1.0
        let uniqueColors = colorCounts.count

        // Top-8 dominant 5-bit palette coverage.
        let top8Sum = colorCounts.values.sorted(by: >).prefix(8).reduce(0, +)
        let top8Coverage = Double(top8Sum) / Double(totalSamples)

        // Crisp UI / text / diagrams / flat color blocks -> PNG; photographic / noisy / dense gradients -> JPEG.
        if flatRatio >= 0.45 || top8Coverage >= 0.50 || uniqueColors <= 48 {
            return true
        }
        return false
    }

    func extractForegroundSubject(from image: CGImage) async throws -> CGImage {
        try await SubjectLiftEngine.extractForegroundSubject(from: image)
    }
}
