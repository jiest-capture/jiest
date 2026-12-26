import CoreGraphics
import Foundation

extension SensitiveEntityScanner {
    /// Detects chat avatar icons (square-rounded or circular) in left and right
    /// message gutters using deterministic, offline CoreGraphics image analysis.
    ///
    /// Supports both dark-mode and light-mode desktop/cropped chat screenshots
    /// (e.g. WeChat, Slack, Telegram, Feishu, Discord) while rejecting wide
    /// video/image thumbnails, flat chat-bubble corners, and short outgoing
    /// green text bubbles.
    ///
    /// Returned bounding boxes use **top-left pixel coordinates** in the
    /// original `CGImage` coordinate space (`image.width` × `image.height`).
    static func detectChatAvatarRegions(in image: CGImage) -> [SensitiveRegion] {
        let origWidth = image.width
        let origHeight = image.height
        guard origWidth >= 32, origHeight >= 32 else { return [] }

        guard let buffer = ChatVisualRaster.render(image: image, maxDimension: 960) else {
            return []
        }

        let dw = buffer.width
        let dh = buffer.height
        let background = estimateBackgroundColor(in: buffer)

        // Foreground mask: Euclidean RGB distance from dominant background > 22.0
        let foreground = buildForegroundMask(in: buffer, background: background, threshold: 22.0)

        let minSide = max(12, Int((Double(dw) * 0.015).rounded()))
        let maxSide = max(minSide + 4, Int((Double(dw) * 0.14).rounded()))
        let minComponentArea = max(4, (minSide * minSide) / 32)

        let components = extractConnectedComponents(
            mask: foreground,
            width: dw,
            height: dh,
            minArea: minComponentArea
        )

        var leftCandidates: [AvatarCandidate] = []
        var rightCandidates: [AvatarCandidate] = []

        let squares = components.filter {
            (minSide...maxSide).contains($0.height) && abs($0.width - $0.height) <= max(2, $0.height / 10)
                && $0.area * 100 >= $0.width * $0.height * 58
        }
        for var comp in components {
            let bh = comp.height
            guard (minSide...maxSide).contains(bh) else { continue }
            if comp.width > bh * 3 / 2 {
                guard let avatar = splitJoinedAvatar(comp, references: squares, mask: foreground, width: dw)
                else { continue }
                comp = avatar
            }
            let bw = comp.width
            guard (minSide...maxSide).contains(bw) else { continue }

            let aspect = Double(bw) / Double(bh)
            // Only an image boundary can truncate the outer side of an avatar.
            let touchesSide = comp.minX == 0 || comp.maxX == dw - 1
            guard aspect >= (touchesSide ? 0.45 : 0.72), aspect <= 1.38 else {
                continue
            }

            let boxArea = bw * bh
            guard boxArea > 0 else { continue }
            let fillRatio = Double(comp.area) / Double(boxArea)
            guard fillRatio >= 0.58 else {
                continue
            }

            let normMinX = Double(comp.minX) / Double(dw)
            let normMaxX = Double(comp.maxX + 1) / Double(dw)
            let normCenterX = (normMinX + normMaxX) * 0.5

            let side: AvatarSide
            if normMinX <= 0.18 && normCenterX <= 0.22 {
                side = .left
            } else if normMaxX >= 0.82 && normCenterX >= 0.78 {
                side = .right
            } else {
                continue
            }

            // Also reject tiny noise when the original image is high-resolution
            let scaleX = Double(origWidth) / Double(dw)
            let scaleY = Double(origHeight) / Double(dh)
            let origBW = Double(bw) * scaleX
            let origBH = Double(bh) * scaleY
            if origWidth >= 400 && (origBW < 22.0 || origBH < 22.0) {
                continue
            }

            let stats = computeBoxAppearance(
                in: buffer,
                minX: comp.minX,
                minY: comp.minY,
                width: bw,
                height: bh
            )

            // Reject flat monochrome squares, blank placeholders, and plain bubble corners
            let isFlatMonochrome = stats.lumStd < 8.0 && stats.colorStd < 8.0 && stats.meanSaturation < 0.12
            if isFlatMonochrome {
                continue
            }

            // Reject flat/short WeChat-style outgoing green bubbles on the right side
            // (e.g. "OK", "1", "好") while preserving pastel-green left avatars
            if side == .right && stats.outgoingGreenFraction >= 0.55 && stats.edgeDensity < 0.25
                && (stats.colorStd < 38.0 || stats.edgeDensity < 0.12) {
                continue
            }

            let confidence = scoreAvatarCandidate(
                aspect: aspect,
                fillRatio: fillRatio,
                stats: stats,
                side: side,
                normMinX: normMinX,
                normMaxX: normMaxX
            )

            let candidate = AvatarCandidate(
                minX: comp.minX,
                minY: comp.minY,
                width: bw,
                height: bh,
                side: side,
                aspect: aspect,
                fillRatio: fillRatio,
                stats: stats,
                normMinX: normMinX,
                normMaxX: normMaxX,
                confidence: confidence
            )

            if side == .left {
                leftCandidates.append(candidate)
            } else {
                rightCandidates.append(candidate)
            }
        }

        let acceptedLeft = selectColumnCandidates(
            leftCandidates,
            side: .left,
            imageWidth: dw
        )
        let acceptedRight = selectColumnCandidates(
            rightCandidates,
            side: .right,
            imageWidth: dw
        )

        let references = acceptedLeft + acceptedRight
        let logos = fragmentedAvatars(components, references: references, in: buffer)
        let merged = deduplicateAvatarCandidates(references + logos, iouThreshold: 0.35)
        let sorted = merged.sorted { lhs, rhs in
            if abs(lhs.minY - rhs.minY) > 6 {
                return lhs.minY < rhs.minY
            }
            return lhs.minX < rhs.minX
        }

        let scaleX = Double(origWidth) / Double(dw)
        let scaleY = Double(origHeight) / Double(dh)
        let padding = max(2.0, max(scaleX, scaleY))

        return sorted.map { candidate in
            let rawX = Double(candidate.minX) * scaleX - padding
            let rawY = Double(candidate.minY) * scaleY - padding
            let rawMaxX = Double(candidate.minX + candidate.width) * scaleX + padding
            let rawMaxY = Double(candidate.minY + candidate.height) * scaleY + padding

            let clampedX = max(0.0, rawX).rounded(.down)
            let clampedY = max(0.0, rawY).rounded(.down)
            let clampedMaxX = min(Double(origWidth), rawMaxX).rounded(.up)
            let clampedMaxY = min(Double(origHeight), rawMaxY).rounded(.up)

            let rect = CGRect(
                x: clampedX,
                y: clampedY,
                width: max(0.0, clampedMaxX - clampedX),
                height: max(0.0, clampedMaxY - clampedY)
            )

            return SensitiveRegion(
                kind: .chatAvatars,
                imageBoundingBox: rect,
                matchedPreview: nil,
                confidence: candidate.confidence
            )
        }
    }

    // MARK: - Private Types

    private struct ChatVisualRaster {
        let width: Int
        let height: Int
        let pixels: [UInt8] // RGBA, 4 bytes per pixel, top-left origin

        static func render(image: CGImage, maxDimension: Int) -> ChatVisualRaster? {
            let srcW = image.width
            let srcH = image.height
            let maxSrc = max(srcW, srcH)
            let scale = maxSrc > maxDimension ? Double(maxDimension) / Double(maxSrc) : 1.0

            let dstW = max(1, Int((Double(srcW) * scale).rounded()))
            let dstH = max(1, Int((Double(srcH) * scale).rounded()))
            let bytesPerRow = dstW * 4

            var pixels = [UInt8](repeating: 0, count: dstH * bytesPerRow)
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
                return nil
            }

            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let rendered: Bool = pixels.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return false }
                guard let context = CGContext(
                    data: baseAddress,
                    width: dstW,
                    height: dstH,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ) else {
                    return false
                }

                // Blending across narrow gaps joins avatars to labels and turns text into solid boxes.
                context.interpolationQuality = .none
                context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: dstW, height: dstH))
                context.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
                return true
            }

            guard rendered else { return nil }
            return ChatVisualRaster(width: dstW, height: dstH, pixels: pixels)
        }
    }

    private struct RGBColor {
        let r: Double
        let g: Double
        let b: Double
    }

    private struct ComponentBounds {
        var minX: Int
        var minY: Int
        var maxX: Int
        var maxY: Int
        var area: Int
        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }
    }

    private struct BoxAppearance {
        let lumStd: Double
        let colorStd: Double
        let meanSaturation: Double
        let edgeDensity: Double
        let outgoingGreenFraction: Double
    }

    private enum AvatarSide {
        case left
        case right
    }

    private struct AvatarCandidate {
        let minX: Int
        let minY: Int
        let width: Int
        let height: Int
        let side: AvatarSide
        let aspect: Double
        let fillRatio: Double
        let stats: BoxAppearance
        let normMinX: Double
        let normMaxX: Double
        let confidence: Float

        var maxX: Int { minX + width }
        var maxY: Int { minY + height }
        var maxSide: Int { max(width, height) }
        var rect: CGRect {
            CGRect(x: minX, y: minY, width: width, height: height)
        }
    }

    // MARK: - Background & Foreground Mask

    private static func estimateBackgroundColor(in raster: ChatVisualRaster) -> RGBColor {
        let w = raster.width
        let h = raster.height
        let pixels = raster.pixels

        // Quantize RGB into 32×32×32 histogram bins (shift by 3)
        var bins: [Int: (count: Int, sumR: Int, sumG: Int, sumB: Int)] = [:]
        bins.reserveCapacity(128)

        @inline(__always)
        func sample(_ x: Int, _ y: Int) {
            let idx = (y * w + x) * 4
            let r = Int(pixels[idx])
            let g = Int(pixels[idx + 1])
            let b = Int(pixels[idx + 2])
            let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
            if var entry = bins[key] {
                entry.count += 1
                entry.sumR += r
                entry.sumG += g
                entry.sumB += b
                bins[key] = entry
            } else {
                bins[key] = (1, r, g, b)
            }
        }

        // Left & right vertical gutter strips
        let leftStart = max(0, Int(Double(w) * 0.01))
        let leftEnd = min(w - 1, max(leftStart, Int(Double(w) * 0.09)))
        let rightStart = max(0, Int(Double(w) * 0.91))
        let rightEnd = min(w - 1, max(rightStart, Int(Double(w) * 0.99)))
        let yStep = max(1, h / 120)
        let xStep = max(1, w / 240)

        var y = 0
        while y < h {
            var lx = leftStart
            while lx <= leftEnd {
                sample(lx, y)
                lx += xStep
            }
            var rx = rightStart
            while rx <= rightEnd {
                sample(rx, y)
                rx += xStep
            }
            y += yStep
        }

        // Top and bottom horizontal interior strips (avoiding menu bar & composer edge)
        let topYStart = max(0, Int(Double(h) * 0.08))
        let topYEnd = min(h - 1, max(topYStart, Int(Double(h) * 0.14)))
        let botYStart = max(0, Int(Double(h) * 0.78))
        let botYEnd = min(h - 1, max(botYStart, Int(Double(h) * 0.86)))
        let hYStep = max(1, h / 180)
        let hXStep = max(1, w / 160)

        var hy = topYStart
        while hy <= topYEnd {
            var hx = 0
            while hx < w {
                sample(hx, hy)
                hx += hXStep
            }
            hy += hYStep
        }

        hy = botYStart
        while hy <= botYEnd {
            var hx = 0
            while hx < w {
                sample(hx, hy)
                hx += hXStep
            }
            hy += hYStep
        }

        // Center column sparse sampling (often pure chat background between bubbles)
        let centerStart = max(0, Int(Double(w) * 0.35))
        let centerEnd = min(w - 1, max(centerStart, Int(Double(w) * 0.65)))
        let cyStep = max(2, h / 80)
        let cxStep = max(2, w / 80)

        var cy = topYStart
        while cy < botYEnd {
            var cx = centerStart
            while cx <= centerEnd {
                sample(cx, cy)
                cx += cxStep
            }
            cy += cyStep
        }

        guard let mode = bins.values.max(by: { $0.count < $1.count }), mode.count > 0 else {
            return RGBColor(r: 25, g: 25, b: 25)
        }

        let inv = 1.0 / Double(mode.count)
        return RGBColor(
            r: Double(mode.sumR) * inv,
            g: Double(mode.sumG) * inv,
            b: Double(mode.sumB) * inv
        )
    }

    private static func buildForegroundMask(
        in raster: ChatVisualRaster,
        background: RGBColor,
        threshold: Double
    ) -> [UInt8] {
        let count = raster.width * raster.height
        let pixels = raster.pixels
        let thresholdSq = threshold * threshold
        let bgR = background.r
        let bgG = background.g
        let bgB = background.b

        var mask = [UInt8](repeating: 0, count: count)
        mask.withUnsafeMutableBufferPointer { maskBuf in
            pixels.withUnsafeBufferPointer { pixBuf in
                guard let m = maskBuf.baseAddress, let p = pixBuf.baseAddress else { return }
                var i = 0
                var pi = 0
                while i < count {
                    let dr = Double(p[pi]) - bgR
                    let dg = Double(p[pi + 1]) - bgG
                    let db = Double(p[pi + 2]) - bgB
                    if (dr * dr + dg * dg + db * db) >= thresholdSq {
                        m[i] = 1
                    }
                    i += 1
                    pi += 4
                }
            }
        }
        return mask
    }

    // MARK: - Iterative Connected Components (4-connected)

    private static func extractConnectedComponents(
        mask: [UInt8],
        width w: Int,
        height h: Int,
        minArea: Int
    ) -> [ComponentBounds] {
        let total = w * h
        var visited = [UInt8](repeating: 0, count: total)
        var stack: [Int] = []
        stack.reserveCapacity(1024)

        var components: [ComponentBounds] = []
        components.reserveCapacity(64)

        var idx = 0
        while idx < total {
            if mask[idx] == 1 && visited[idx] == 0 {
                visited[idx] = 1
                stack.append(idx)

                let startX = idx % w
                let startY = idx / w
                var minX = startX
                var maxX = startX
                var minY = startY
                var maxY = startY
                var area = 0

                while let cur = stack.popLast() {
                    let cx = cur % w
                    let cy = cur / w
                    area += 1

                    if cx < minX { minX = cx }
                    if cx > maxX { maxX = cx }
                    if cy < minY { minY = cy }
                    if cy > maxY { maxY = cy }

                    if cx > 0 {
                        let left = cur - 1
                        if mask[left] == 1 && visited[left] == 0 {
                            visited[left] = 1
                            stack.append(left)
                        }
                    }
                    if cx + 1 < w {
                        let right = cur + 1
                        if mask[right] == 1 && visited[right] == 0 {
                            visited[right] = 1
                            stack.append(right)
                        }
                    }
                    if cy > 0 {
                        let up = cur - w
                        if mask[up] == 1 && visited[up] == 0 {
                            visited[up] = 1
                            stack.append(up)
                        }
                    }
                    if cy + 1 < h {
                        let down = cur + w
                        if mask[down] == 1 && visited[down] == 0 {
                            visited[down] = 1
                            stack.append(down)
                        }
                    }
                }

                if area >= minArea {
                    components.append(
                        ComponentBounds(
                            minX: minX,
                            minY: minY,
                            maxX: maxX,
                            maxY: maxY,
                            area: area
                        )
                    )
                }
            }
            idx += 1
        }

        return components
    }

    // MARK: - Appearance & Scoring

    // Transparent logos can consist entirely of disconnected colored strokes.
    private static func fragmentedAvatars(
        _ components: [ComponentBounds], references: [AvatarCandidate], in raster: ChatVisualRaster
    ) -> [AvatarCandidate] {
        let w = raster.width
        let gap = max(4, w / 45)
        var groups: [(rect: CGRect, area: Int, count: Int, tallest: Int)] = []
        for piece in components {
            guard piece.maxX < w / 5 || piece.minX >= w * 4 / 5,
                  piece.height <= w / 25, piece.width <= w / 7,
                  piece.area * 2 >= piece.width * piece.height else { continue }
            let x = (piece.minX + piece.maxX) / 2
            let y = (piece.minY + piece.maxY) / 2
            let i = (y * w + x) * 4
            let r = raster.pixels[i], g = raster.pixels[i + 1], b = raster.pixels[i + 2]
            guard max(r, g, b) - min(r, g, b) >= 48 else { continue }
            let rect = CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: piece.height)
            let nearby = rect.insetBy(dx: -CGFloat(gap), dy: -CGFloat(gap))
            if let j = groups.lastIndex(where: { $0.rect.intersects(nearby) }) {
                groups[j].rect = groups[j].rect.union(rect)
                groups[j].area += piece.area
                groups[j].count += 1
                groups[j].tallest = max(groups[j].tallest, piece.height)
            } else {
                groups.append((rect, piece.area, 1, piece.height))
            }
        }
        return groups.compactMap { group in
            let rect = group.rect
            let extent = Int(max(rect.width, rect.height))
            let fill = Double(group.area) / (rect.width * rect.height)
            guard group.count >= 3, extent >= max(12, w / 40), extent <= w / 5,
                  rect.height >= CGFloat(group.tallest * 3),
                  (0.6...1.6).contains(rect.width / rect.height), (0.15...0.8).contains(fill) else { return nil }
            let side: AvatarSide = rect.midX < CGFloat(w) / 2 ? .left : .right
            let anchor = references.first {
                $0.side == side && abs($0.rect.midX - rect.midX) <= $0.rect.width / 5
                    && abs($0.height - extent) <= $0.height / 3
            }
            let clipped = rect.minX == 0 || rect.maxX == CGFloat(w)
            guard anchor != nil || (group.count >= 4 && (clipped || extent <= w / 8)) else { return nil }
            let size = max(extent, anchor?.height ?? (clipped ? extent * 5 / 4 : extent))
            let x = anchor?.rect.minX ?? (rect.midX - CGFloat(size) / 2)
            let y = rect.midY - CGFloat(size) / 2
            let box = CGRect(x: x, y: y, width: CGFloat(size), height: CGFloat(size)).union(rect).integral
                .intersection(CGRect(x: 0, y: 0, width: w, height: raster.height))
            let stats = computeBoxAppearance(in: raster, minX: Int(box.minX), minY: Int(box.minY),
                                            width: Int(box.width), height: Int(box.height))
            return AvatarCandidate(
                minX: Int(box.minX), minY: Int(box.minY), width: Int(box.width), height: Int(box.height),
                side: side, aspect: box.width / box.height, fillRatio: fill, stats: stats,
                normMinX: box.minX / CGFloat(w), normMaxX: box.maxX / CGFloat(w),
                confidence: anchor == nil ? 0.8 : 0.9
            )
        }
    }

    // A downscaled label can touch an avatar. Split only at an established column
    // boundary where foreground coverage drops, never through a solid media card.
    private static func splitJoinedAvatar(
        _ block: ComponentBounds, references: [ComponentBounds], mask: [UInt8], width: Int
    ) -> ComponentBounds? {
        let side = block.height
        let left = block.minX <= width * 18 / 100
        guard left || block.maxX >= width * 82 / 100 else { return nil }
        let tolerance = max(2, side / 10)
        guard references.contains(where: { other in
            let delta = left ? other.minX - block.minX : other.maxX - block.maxX
            return abs(delta) <= tolerance && abs(other.height - side) <= tolerance
        }) else { return nil }

        let x = left ? block.minX : block.maxX - side + 1
        let edge = left ? x + side : x - 1
        var area = 0
        var outside = 0
        for y in block.minY...block.maxY {
            let row = y * width
            for col in x..<(x + side) { area += Int(mask[row + col]) }
            outside += Int(mask[row + edge])
        }
        guard outside * 3 < side * 2 else { return nil }
        return ComponentBounds(minX: x, minY: block.minY, maxX: x + side - 1, maxY: block.maxY, area: area)
    }

    private static func computeBoxAppearance(
        in raster: ChatVisualRaster,
        minX: Int,
        minY: Int,
        width bw: Int,
        height bh: Int
    ) -> BoxAppearance {
        let imgW = raster.width
        let pixels = raster.pixels

        // Inset by 1px when possible to avoid rounded-corner background bleed
        let x0 = bw > 4 ? minX + 1 : minX
        let y0 = bh > 4 ? minY + 1 : minY
        let x1 = bw > 4 ? minX + bw - 2 : minX + bw - 1
        let y1 = bh > 4 ? minY + bh - 2 : minY + bh - 1

        let innerW = max(1, x1 - x0 + 1)
        let innerH = max(1, y1 - y0 + 1)
        let count = innerW * innerH

        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var sumLum = 0.0
        var sumLumSq = 0.0
        var sumSat = 0.0
        var greenCount = 0

        var y = y0
        while y <= y1 {
            var rowIdx = (y * imgW + x0) * 4
            var x = x0
            while x <= x1 {
                let r = Double(pixels[rowIdx])
                let g = Double(pixels[rowIdx + 1])
                let b = Double(pixels[rowIdx + 2])

                sumR += r
                sumG += g
                sumB += b

                let lum = 0.299 * r + 0.587 * g + 0.114 * b
                sumLum += lum
                sumLumSq += lum * lum

                let maxC = max(r, max(g, b))
                let minC = min(r, min(g, b))
                if maxC > 0.0 {
                    sumSat += (maxC - minC) / maxC
                }

                // WeChat outgoing green bubbles (#2BA245 - #3EB575 dark mode, #95EC69 light mode)
                if g >= 135.0 && (g - r) >= 60.0 && (g - b) >= 25.0 {
                    greenCount += 1
                }

                rowIdx += 4
                x += 1
            }
            y += 1
        }

        let invCount = 1.0 / Double(count)
        let meanR = sumR * invCount
        let meanG = sumG * invCount
        let meanB = sumB * invCount
        let meanLum = sumLum * invCount
        let lumVar = max(0.0, sumLumSq * invCount - meanLum * meanLum)
        let lumStd = lumVar.squareRoot()
        let meanSat = sumSat * invCount
        let outgoingGreenFraction = Double(greenCount) * invCount

        // Second pass: color distance stddev from box mean + interior edge density
        var colorDistSqSum = 0.0
        var edgeHits = 0
        var edgePairs = 0

        y = y0
        while y <= y1 {
            var rowIdx = (y * imgW + x0) * 4
            var x = x0
            while x <= x1 {
                let r = Double(pixels[rowIdx])
                let g = Double(pixels[rowIdx + 1])
                let b = Double(pixels[rowIdx + 2])
                let dr = r - meanR
                let dg = g - meanG
                let db = b - meanB
                colorDistSqSum += dr * dr + dg * dg + db * db

                let lum = 0.299 * r + 0.587 * g + 0.114 * b
                if x < x1 {
                    let nr = Double(pixels[rowIdx + 4])
                    let ng = Double(pixels[rowIdx + 5])
                    let nb = Double(pixels[rowIdx + 6])
                    let nLum = 0.299 * nr + 0.587 * ng + 0.114 * nb
                    if abs(lum - nLum) > 18.0 {
                        edgeHits += 1
                    }
                    edgePairs += 1
                }
                if y < y1 {
                    let downIdx = rowIdx + imgW * 4
                    let nr = Double(pixels[downIdx])
                    let ng = Double(pixels[downIdx + 1])
                    let nb = Double(pixels[downIdx + 2])
                    let nLum = 0.299 * nr + 0.587 * ng + 0.114 * nb
                    if abs(lum - nLum) > 18.0 {
                        edgeHits += 1
                    }
                    edgePairs += 1
                }

                rowIdx += 4
                x += 1
            }
            y += 1
        }

        let colorStd = (colorDistSqSum * invCount / 3.0).squareRoot()
        let edgeDensity = edgePairs > 0 ? Double(edgeHits) / Double(edgePairs) : 0.0

        return BoxAppearance(
            lumStd: lumStd,
            colorStd: colorStd,
            meanSaturation: meanSat,
            edgeDensity: edgeDensity,
            outgoingGreenFraction: outgoingGreenFraction
        )
    }

    private static func scoreAvatarCandidate(
        aspect: Double,
        fillRatio: Double,
        stats: BoxAppearance,
        side: AvatarSide,
        normMinX: Double,
        normMaxX: Double
    ) -> Float {
        // Aspect closeness to 1:1
        let aspectScore = max(0.0, 1.0 - abs(aspect - 1.0) / 0.38)
        // Fill ratio score (0.58 -> 0.0, 0.92+ -> 1.0)
        let fillScore = min(1.0, max(0.0, (fillRatio - 0.58) / 0.34))
        // Texture/color richness score
        let textureScore = min(1.0, max(stats.lumStd / 40.0, stats.colorStd / 35.0) * 0.7 + min(1.0, stats.meanSaturation / 0.35) * 0.3)
        // Edge-gutter proximity score
        let gutterScore: Double
        if side == .left {
            gutterScore = max(0.0, 1.0 - normMinX / 0.18)
        } else {
            gutterScore = max(0.0, (normMaxX - 0.82) / 0.18)
        }

        let raw = 0.28 * aspectScore + 0.26 * fillScore + 0.28 * textureScore + 0.18 * gutterScore
        return Float(min(1.0, max(0.5, 0.5 + raw * 0.5)))
    }

    // MARK: - Column Alignment & Deduplication

    private static func selectColumnCandidates(
        _ candidates: [AvatarCandidate],
        side: AvatarSide,
        imageWidth: Int
    ) -> [AvatarCandidate] {
        guard !candidates.isEmpty else { return [] }

        let anchorTolerance = max(8.0, Double(imageWidth) * 0.025)
        let sorted = candidates.sorted { lhs, rhs in
            if side == .left {
                return lhs.minX < rhs.minX
            } else {
                return lhs.maxX > rhs.maxX
            }
        }

        // Cluster by consistent X-column anchor (minX for left, maxX for right)
        var clusters: [[AvatarCandidate]] = []
        for candidate in sorted {
            let anchor = Double(side == .left ? candidate.minX : candidate.maxX)
            var matchedIndex: Int?
            var bestDelta = Double.greatestFiniteMagnitude

            for (index, cluster) in clusters.enumerated() {
                let clusterAnchor = clusterAnchorValue(cluster, side: side)
                let delta = abs(anchor - clusterAnchor)
                if delta <= anchorTolerance && delta < bestDelta {
                    bestDelta = delta
                    matchedIndex = index
                }
            }

            if let idx = matchedIndex {
                clusters[idx].append(candidate)
            } else {
                clusters.append([candidate])
            }
        }

        // Refine each cluster to keep candidates with compatible sizes (within 1.45× median)
        var accepted: [AvatarCandidate] = []
        for cluster in clusters {
            let sizes = cluster.map { Double($0.maxSide) }.sorted()
            let medianSize = sizes[sizes.count / 2]
            let sizeFiltered = cluster.filter { candidate in
                let ratio = Double(candidate.maxSide) / max(1.0, medianSize)
                return ratio >= 0.68 && ratio <= 1.45
            }

            if sizeFiltered.count >= 2 {
                accepted.append(contentsOf: sizeFiltered)
            } else if let solo = sizeFiltered.first, isStrongSoloAvatar(solo) {
                accepted.append(solo)
            }
        }

        // A square message beside an established avatar column can be an emoji bubble.
        if let outer = accepted.first {
            let column = accepted.filter { abs($0.minX - outer.minX) < outer.width / 3 }
            guard column.count >= 2 else { return accepted }
            accepted.removeAll { candidate in
                let inward = side == .left ? candidate.minX > outer.maxX : candidate.maxX < outer.minX
                return inward && (candidate.height * 2 < outer.height || column.contains {
                    $0.minY < candidate.maxY && candidate.minY < $0.maxY
                })
            }
        }
        return accepted
    }

    private static func clusterAnchorValue(_ cluster: [AvatarCandidate], side: AvatarSide) -> Double {
        let anchors = cluster.map { Double(side == .left ? $0.minX : $0.maxX) }.sorted()
        return anchors[anchors.count / 2]
    }

    private static func isStrongSoloAvatar(_ candidate: AvatarCandidate) -> Bool {
        let touchesSide = candidate.normMinX == 0 || candidate.normMaxX == 1
        let squareEnough = candidate.aspect >= (touchesSide ? 0.60 : 0.85) && candidate.aspect <= 1.18
        let solidFill = candidate.fillRatio >= 0.72
        let richTexture = candidate.stats.lumStd >= 18.0 || candidate.stats.colorStd >= 16.0
        let inOuterGutter = (candidate.side == .left && candidate.normMinX <= 0.14)
            || (candidate.side == .right && candidate.normMaxX >= 0.86)
        return squareEnough && solidFill && richTexture && inOuterGutter
    }

    private static func deduplicateAvatarCandidates(
        _ candidates: [AvatarCandidate],
        iouThreshold: Double
    ) -> [AvatarCandidate] {
        var kept: [AvatarCandidate] = []
        for candidate in candidates.sorted(by: { $0.confidence > $1.confidence }) {
            let rect = candidate.rect
            let overlaps = kept.contains { existing in
                let exRect = existing.rect
                let intersection = rect.intersection(exRect)
                guard !intersection.isNull, !intersection.isEmpty else { return false }
                let interArea = Double(intersection.width * intersection.height)
                let unionArea = Double(rect.width * rect.height + exRect.width * exRect.height) - interArea
                return unionArea > 0 && (interArea / unionArea) >= iouThreshold
            }
            if !overlaps {
                kept.append(candidate)
            }
        }
        return kept
    }
}
