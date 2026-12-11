import CoreGraphics
import Foundation

/// Content-aware object/text removal engine for `ImageProcessingServicing.applySmartErase` (`SPEC §5 #8`).
///
/// Pipeline:
/// 1. Extracts a tightly padded patch around the target rect/oval so untouched pixels never incur full-frame copies.
/// 2. Samples surrounding boundary ring pixels outside the mask, applying outlier-resistant median filtering to reject
///    stray glyphs or UI borders grazed by the erase selection.
/// 3. Classifies flat vs smooth/gradient vs textured backgrounds:
///    - Flat UI backgrounds: fills directly with robust border median color.
///    - Gradient / curved / multi-tone backgrounds: 4-way distance-weighted linear initialization (exact for any
///      horizontal, vertical, or diagonal linear gradient) refined with Successive Over-Relaxation (SOR) harmonic
///      Laplace diffusion (`∇²u = 0`) with Neumann image-border reflection.
///    - Textured backgrounds: transfers attenuated high-frequency border residuals via boundary reflection.
enum SmartEraseEngine {
    private struct Float4 {
        var r: Float
        var g: Float
        var b: Float
        var a: Float

        static let zero = Float4(r: 0, g: 0, b: 0, a: 0)

        init(r: Float, g: Float, b: Float, a: Float) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        init(_ px: ToolsRGBA8Pixel) {
            self.r = Float(px.r)
            self.g = Float(px.g)
            self.b = Float(px.b)
            self.a = Float(px.a)
        }

        static func + (lhs: Float4, rhs: Float4) -> Float4 {
            Float4(r: lhs.r + rhs.r, g: lhs.g + rhs.g, b: lhs.b + rhs.b, a: lhs.a + rhs.a)
        }

        static func - (lhs: Float4, rhs: Float4) -> Float4 {
            Float4(r: lhs.r - rhs.r, g: lhs.g - rhs.g, b: lhs.b - rhs.b, a: lhs.a - rhs.a)
        }

        static func * (lhs: Float4, rhs: Float) -> Float4 {
            Float4(r: lhs.r * rhs, g: lhs.g * rhs, b: lhs.b * rhs, a: lhs.a * rhs)
        }

        var clampedPremultipliedRGBA8: ToolsRGBA8Pixel {
            let aVal = min(255.0, max(0.0, a.rounded()))
            let rVal = min(aVal, max(0.0, r.rounded()))
            let gVal = min(aVal, max(0.0, g.rounded()))
            let bVal = min(aVal, max(0.0, b.rounded()))
            return ToolsRGBA8Pixel(r: UInt8(rVal), g: UInt8(gVal), b: UInt8(bVal), a: UInt8(aVal))
        }
    }

    static func apply(
        to image: CGImage,
        in rect: CGRect,
        shape: AnnotationShape
    ) throws -> CGImage {
        let fullBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clamped = rect.standardized.integral.intersection(fullBounds)
        guard !clamped.isEmpty, clamped.width >= 1, clamped.height >= 1 else {
            throw JiestError.invalidCaptureRect
        }

        let borderMargin: CGFloat = 10
        let patchRect = clamped.insetBy(dx: -borderMargin, dy: -borderMargin).intersection(fullBounds).integral
        guard var patch = ToolsPixelBuffer(cgImage: image, croppedTo: patchRect) else {
            throw JiestError.imageProcessingFailed("Unable to extract pixel patch for Smart Erase.")
        }

        let pw = patch.width
        let ph = patch.height
        let localMinX = Int(clamped.minX - patchRect.minX)
        let localMinY = Int(clamped.minY - patchRect.minY)
        let localW = Int(clamped.width)
        let localH = Int(clamped.height)
        let localMaxX = min(pw, localMinX + localW)
        let localMaxY = min(ph, localMinY + localH)

        // Build binary mask inside patch coordinates.
        var inMask = [Bool](repeating: false, count: pw * ph)
        let cx = Double(localMinX) + Double(localW) * 0.5
        let cy = Double(localMinY) + Double(localH) * 0.5
        let rx = max(0.5, Double(localW) * 0.5)
        let ry = max(0.5, Double(localH) * 0.5)

        var maskPixelCount = 0
        for y in localMinY..<localMaxY {
            for x in localMinX..<localMaxX {
                let inside: Bool
                switch shape {
                case .rectangle:
                    inside = true
                case .oval:
                    let dx = (Double(x) + 0.5 - cx) / rx
                    let dy = (Double(y) + 0.5 - cy) / ry
                    inside = (dx * dx + dy * dy) <= 1.0
                }
                if inside {
                    inMask[y * pw + x] = true
                    maskPixelCount += 1
                }
            }
        }
        guard maskPixelCount > 0 else { return image }

        // Gather surrounding ring pixels outside the mask (within 5px of mask boundary).
        var ringPixels: [(x: Int, y: Int, px: ToolsRGBA8Pixel)] = []
        ringPixels.reserveCapacity((localW + localH) * 8)

        for y in 0..<ph {
            for x in 0..<pw where !inMask[y * pw + x] {
                if isNearMask(x: x, y: y, pw: pw, ph: ph, inMask: inMask, radius: 5) {
                    ringPixels.append((x: x, y: y, px: patch.pixel(x: x, y: y)))
                }
            }
        }

        // Edge fallback: if the erase region covers the entire image, use its 1px outer perimeter as reference.
        if ringPixels.isEmpty {
            for y in localMinY..<localMaxY {
                for x in localMinX..<localMaxX {
                    if x == localMinX || x == localMaxX - 1 || y == localMinY || y == localMaxY - 1 {
                        ringPixels.append((x: x, y: y, px: patch.pixel(x: x, y: y)))
                    }
                }
            }
        }

        guard !ringPixels.isEmpty else { return image }

        // Classify flat vs gradient/textured background via robust inter-decile range on ring pixels.
        let flatStats = computeFlatnessStats(ringPixels.map(\.px))
        if flatStats.isFlat {
            let fill = flatStats.median
            for y in localMinY..<localMaxY {
                for x in localMinX..<localMaxX where inMask[y * pw + x] {
                    patch.setPixel(x: x, y: y, fill)
                }
            }
            return try compositePatch(patch, at: patchRect, onto: image)
        }

        // Smooth / gradient / textured path:
        // Build outlier-filtered boundary values for non-mask pixels using local 5x5 median over !inMask neighbors.
        let cleanedPatch = buildCleanedBoundaryField(patch: patch, inMask: inMask)

        // Solve smooth harmonic field (downsampled if very large for bounded latency).
        let maxDim = max(pw, ph)
        let solvedField: [Float4]
        if maxDim > 260 {
            let scale = max(2, Int(ceil(Double(maxDim) / 200.0)))
            solvedField = solveCoarseThenUpsample(
                cleanedPatch: cleanedPatch,
                inMask: inMask,
                pw: pw,
                ph: ph,
                scale: scale
            )
        } else {
            solvedField = solveHarmonicInpaint(
                boundaryField: cleanedPatch,
                inMask: inMask,
                width: pw,
                height: ph,
                iterations: 55
            )
        }

        // Measure high-frequency texture residual on the outer border ring.
        let textureRMS = estimateBorderTextureRMS(
            rawPatch: patch,
            smoothBoundary: cleanedPatch,
            ringPixels: ringPixels,
            pw: pw
        )
        let applyTexture = textureRMS > 4.5 && textureRMS < 55.0

        // Write inpainted pixels back into patch strictly inside `inMask`.
        for y in localMinY..<localMaxY {
            for x in localMinX..<localMaxX where inMask[y * pw + x] {
                var color = solvedField[y * pw + x]
                if applyTexture {
                    let residual = sampleReflectedResidual(
                        x: x,
                        y: y,
                        localMinX: localMinX,
                        localMinY: localMinY,
                        localMaxX: localMaxX,
                        localMaxY: localMaxY,
                        rawPatch: patch,
                        smoothBoundary: cleanedPatch,
                        inMask: inMask,
                        pw: pw,
                        ph: ph
                    )
                    color = color + residual * 0.65
                }
                patch.setPixel(x: x, y: y, color.clampedPremultipliedRGBA8)
            }
        }

        return try compositePatch(patch, at: patchRect, onto: image)
    }

    // MARK: - Helpers

    private static func isNearMask(
        x: Int,
        y: Int,
        pw: Int,
        ph: Int,
        inMask: [Bool],
        radius: Int
    ) -> Bool {
        let y0 = max(0, y - radius)
        let y1 = min(ph - 1, y + radius)
        let x0 = max(0, x - radius)
        let x1 = min(pw - 1, x + radius)
        // Quick 4-point perimeter check first, then stride check.
        if inMask[y0 * pw + x] || inMask[y1 * pw + x] || inMask[y * pw + x0] || inMask[y * pw + x1] {
            return true
        }
        var yy = y0
        while yy <= y1 {
            var xx = x0
            while xx <= x1 {
                if inMask[yy * pw + xx] { return true }
                xx += 2
            }
            yy += 2
        }
        return false
    }

    private static func computeFlatnessStats(_ pixels: [ToolsRGBA8Pixel]) -> (isFlat: Bool, median: ToolsRGBA8Pixel) {
        let count = pixels.count
        var rs = [UInt8](); rs.reserveCapacity(count)
        var gs = [UInt8](); gs.reserveCapacity(count)
        var bs = [UInt8](); bs.reserveCapacity(count)
        var alphas = [UInt8](); alphas.reserveCapacity(count)

        for p in pixels {
            rs.append(p.r)
            gs.append(p.g)
            bs.append(p.b)
            alphas.append(p.a)
        }

        rs.sort(); gs.sort(); bs.sort(); alphas.sort()
        let mid = count / 2
        let p10 = Int(Double(count - 1) * 0.10)
        let p90 = Int(Double(count - 1) * 0.90)

        let spreadR = Int(rs[p90]) - Int(rs[p10])
        let spreadG = Int(gs[p90]) - Int(gs[p10])
        let spreadB = Int(bs[p90]) - Int(bs[p10])
        let spreadA = Int(alphas[p90]) - Int(alphas[p10])
        let maxSpread = max(max(spreadR, spreadG), max(spreadB, spreadA))

        let medA = alphas[mid]
        let median = ToolsRGBA8Pixel(
            r: min(medA, rs[mid]),
            g: min(medA, gs[mid]),
            b: min(medA, bs[mid]),
            a: medA
        )
        return (isFlat: maxSpread <= 6, median: median)
    }

    /// Computes local median-filtered non-mask boundary colors to eliminate stray clipped glyph edges.
    private static func buildCleanedBoundaryField(patch: ToolsPixelBuffer, inMask: [Bool]) -> [Float4] {
        let pw = patch.width
        let ph = patch.height
        var field = [Float4](repeating: .zero, count: pw * ph)

        var rScratch: [UInt8] = []
        var gScratch: [UInt8] = []
        var bScratch: [UInt8] = []
        var aScratch: [UInt8] = []
        rScratch.reserveCapacity(25)
        gScratch.reserveCapacity(25)
        bScratch.reserveCapacity(25)
        aScratch.reserveCapacity(25)

        for y in 0..<ph {
            for x in 0..<pw {
                let idx = y * pw + x
                guard !inMask[idx] else { continue }

                // Only median-filter pixels near the mask boundary (distance <= 2); outer pixels keep raw values.
                if isNearMask(x: x, y: y, pw: pw, ph: ph, inMask: inMask, radius: 2) {
                    rScratch.removeAll(keepingCapacity: true)
                    gScratch.removeAll(keepingCapacity: true)
                    bScratch.removeAll(keepingCapacity: true)
                    aScratch.removeAll(keepingCapacity: true)

                    let y0 = max(0, y - 2), y1 = min(ph - 1, y + 2)
                    let x0 = max(0, x - 2), x1 = min(pw - 1, x + 2)
                    for ny in y0...y1 {
                        for nx in x0...x1 where !inMask[ny * pw + nx] {
                            let p = patch.pixel(x: nx, y: ny)
                            rScratch.append(p.r)
                            gScratch.append(p.g)
                            bScratch.append(p.b)
                            aScratch.append(p.a)
                        }
                    }

                    if !rScratch.isEmpty {
                        rScratch.sort(); gScratch.sort(); bScratch.sort(); aScratch.sort()
                        let m = rScratch.count / 2
                        field[idx] = Float4(
                            r: Float(rScratch[m]),
                            g: Float(gScratch[m]),
                            b: Float(bScratch[m]),
                            a: Float(aScratch[m])
                        )
                    } else {
                        field[idx] = Float4(patch.pixel(x: x, y: y))
                    }
                } else {
                    field[idx] = Float4(patch.pixel(x: x, y: y))
                }
            }
        }
        return field
    }

    /// 4-way distance-weighted directional initialization + Successive Over-Relaxation (SOR) Laplace solver.
    private static func solveHarmonicInpaint(
        boundaryField: [Float4],
        inMask: [Bool],
        width w: Int,
        height h: Int,
        iterations: Int
    ) -> [Float4] {
        var u = boundaryField

        // Precompute horizontal nearest non-mask boundary indices per row.
        var leftBound = [Int](repeating: -1, count: w * h)
        var rightBound = [Int](repeating: -1, count: w * h)
        for y in 0..<h {
            let rowOff = y * w
            var lastValid = -1
            for x in 0..<w {
                if !inMask[rowOff + x] { lastValid = x }
                leftBound[rowOff + x] = lastValid
            }
            lastValid = -1
            for x in stride(from: w - 1, through: 0, by: -1) {
                if !inMask[rowOff + x] { lastValid = x }
                rightBound[rowOff + x] = lastValid
            }
        }

        // Precompute vertical nearest non-mask boundary indices per column.
        var topBound = [Int](repeating: -1, count: w * h)
        var bottomBound = [Int](repeating: -1, count: w * h)
        for x in 0..<w {
            var lastValid = -1
            for y in 0..<h {
                if !inMask[y * w + x] { lastValid = y }
                topBound[y * w + x] = lastValid
            }
            lastValid = -1
            for y in stride(from: h - 1, through: 0, by: -1) {
                if !inMask[y * w + x] { lastValid = y }
                bottomBound[y * w + x] = lastValid
            }
        }

        // Fallback average color of boundary in case a row/col has no boundary on either side.
        var fallbackSum = Float4.zero
        var fallbackCount: Float = 0
        for i in 0..<(w * h) where !inMask[i] {
            fallbackSum = fallbackSum + boundaryField[i]
            fallbackCount += 1
        }
        let fallbackColor = fallbackCount > 0 ? fallbackSum * (1.0 / fallbackCount) : .zero

        // Initialize every masked pixel via bidirectional linear interpolation (exact for any 2D linear gradient!).
        var maskedIndices: [Int] = []
        maskedIndices.reserveCapacity(w * h / 2)

        for y in 0..<h {
            let rowOff = y * w
            for x in 0..<w {
                let idx = rowOff + x
                guard inMask[idx] else { continue }
                maskedIndices.append(idx)

                let lx = leftBound[idx]
                let rx = rightBound[idx]
                let ty = topBound[idx]
                let by = bottomBound[idx]

                var accum = Float4.zero
                var totalWeight: Float = 0

                if lx >= 0 && rx >= 0 {
                    let dl = Float(x - lx)
                    let dr = Float(rx - x)
                    let span = max(1.0, dl + dr)
                    let hInterp = u[rowOff + lx] * (dr / span) + u[rowOff + rx] * (dl / span)
                    let weight = 1.0 / max(1.0, min(dl, dr))
                    accum = accum + hInterp * weight
                    totalWeight += weight
                } else if lx >= 0 {
                    let dl = Float(x - lx)
                    let weight = 1.0 / max(1.0, dl)
                    accum = accum + u[rowOff + lx] * weight
                    totalWeight += weight
                } else if rx >= 0 {
                    let dr = Float(rx - x)
                    let weight = 1.0 / max(1.0, dr)
                    accum = accum + u[rowOff + rx] * weight
                    totalWeight += weight
                }

                if ty >= 0 && by >= 0 {
                    let dt = Float(y - ty)
                    let db = Float(by - y)
                    let span = max(1.0, dt + db)
                    let vInterp = u[ty * w + x] * (db / span) + u[by * w + x] * (dt / span)
                    let weight = 1.0 / max(1.0, min(dt, db))
                    accum = accum + vInterp * weight
                    totalWeight += weight
                } else if ty >= 0 {
                    let dt = Float(y - ty)
                    let weight = 1.0 / max(1.0, dt)
                    accum = accum + u[ty * w + x] * weight
                    totalWeight += weight
                } else if by >= 0 {
                    let db = Float(by - y)
                    let weight = 1.0 / max(1.0, db)
                    accum = accum + u[by * w + x] * weight
                    totalWeight += weight
                }

                u[idx] = totalWeight > 0 ? accum * (1.0 / totalWeight) : fallbackColor
            }
        }

        // Refine via Successive Over-Relaxation (SOR) harmonic smoothing.
        let omega: Float = 1.65
        let oneMinusOmega: Float = 1.0 - omega

        for _ in 0..<iterations {
            for idx in maskedIndices {
                let y = idx / w
                let x = idx - y * w

                let left = x > 0 ? u[idx - 1] : u[min(w - 1, x + 1) + y * w]
                let right = x + 1 < w ? u[idx + 1] : u[max(0, x - 1) + y * w]
                let up = y > 0 ? u[idx - w] : u[min(h - 1, y + 1) * w + x]
                let down = y + 1 < h ? u[idx + w] : u[max(0, y - 1) * w + x]

                let avg = (left + right + up + down) * 0.25
                let cur = u[idx]
                u[idx] = Float4(
                    r: cur.r * oneMinusOmega + avg.r * omega,
                    g: cur.g * oneMinusOmega + avg.g * omega,
                    b: cur.b * oneMinusOmega + avg.b * omega,
                    a: cur.a * oneMinusOmega + avg.a * omega
                )
            }
        }

        return u
    }

    private static func solveCoarseThenUpsample(
        cleanedPatch: [Float4],
        inMask: [Bool],
        pw: Int,
        ph: Int,
        scale: Int
    ) -> [Float4] {
        let cw = max(2, (pw + scale - 1) / scale)
        let ch = max(2, (ph + scale - 1) / scale)
        var coarseBoundary = [Float4](repeating: .zero, count: cw * ch)
        var coarseMask = [Bool](repeating: true, count: cw * ch)

        for cy in 0..<ch {
            let y0 = cy * scale
            let y1 = min(ph, y0 + scale)
            for cx in 0..<cw {
                let x0 = cx * scale
                let x1 = min(pw, x0 + scale)
                var sum = Float4.zero
                var nonMaskCount: Float = 0
                for y in y0..<y1 {
                    for x in x0..<x1 where !inMask[y * pw + x] {
                        sum = sum + cleanedPatch[y * pw + x]
                        nonMaskCount += 1
                    }
                }
                if nonMaskCount > 0 {
                    coarseMask[cy * cw + cx] = false
                    coarseBoundary[cy * cw + cx] = sum * (1.0 / nonMaskCount)
                }
            }
        }

        let coarseSolved = solveHarmonicInpaint(
            boundaryField: coarseBoundary,
            inMask: coarseMask,
            width: cw,
            height: ch,
            iterations: 60
        )

        var upsampled = cleanedPatch
        let invScale = 1.0 / Float(scale)
        for y in 0..<ph {
            let fy = max(0.0, min(Float(ch - 1), (Float(y) + 0.5) * invScale - 0.5))
            let y0 = Int(floor(fy))
            let y1 = min(ch - 1, y0 + 1)
            let wy = fy - Float(y0)
            for x in 0..<pw where inMask[y * pw + x] {
                let fx = max(0.0, min(Float(cw - 1), (Float(x) + 0.5) * invScale - 0.5))
                let x0 = Int(floor(fx))
                let x1 = min(cw - 1, x0 + 1)
                let wx = fx - Float(x0)

                let c00 = coarseSolved[y0 * cw + x0]
                let c10 = coarseSolved[y0 * cw + x1]
                let c01 = coarseSolved[y1 * cw + x0]
                let c11 = coarseSolved[y1 * cw + x1]
                let top = c00 * (1.0 - wx) + c10 * wx
                let bot = c01 * (1.0 - wx) + c11 * wx
                upsampled[y * pw + x] = top * (1.0 - wy) + bot * wy
            }
        }
        return upsampled
    }

    private static func estimateBorderTextureRMS(
        rawPatch: ToolsPixelBuffer,
        smoothBoundary: [Float4],
        ringPixels: [(x: Int, y: Int, px: ToolsRGBA8Pixel)],
        pw: Int
    ) -> Double {
        guard !ringPixels.isEmpty else { return 0 }
        var sumSq: Double = 0
        var count: Double = 0
        for item in ringPixels {
            let s = smoothBoundary[item.y * pw + item.x]
            let dr = Double(item.px.r) - Double(s.r)
            let dg = Double(item.px.g) - Double(s.g)
            let db = Double(item.px.b) - Double(s.b)
            sumSq += (dr * dr + dg * dg + db * db) / 3.0
            count += 1
        }
        return count > 0 ? sqrt(sumSq / count) : 0
    }

    private static func sampleReflectedResidual(
        x: Int,
        y: Int,
        localMinX: Int,
        localMinY: Int,
        localMaxX: Int,
        localMaxY: Int,
        rawPatch: ToolsPixelBuffer,
        smoothBoundary: [Float4],
        inMask: [Bool],
        pw: Int,
        ph: Int
    ) -> Float4 {
        let dLeft = x - localMinX
        let dRight = (localMaxX - 1) - x
        let dTop = y - localMinY
        let dBottom = (localMaxY - 1) - y

        let minDist = min(min(dLeft, dRight), min(dTop, dBottom))
        var sx = x
        var sy = y
        let ringOffset = 2 + (minDist % 4)
        if minDist == dTop {
            sy = max(0, localMinY - ringOffset)
        } else if minDist == dBottom {
            sy = min(ph - 1, localMaxY - 1 + ringOffset)
        } else if minDist == dLeft {
            sx = max(0, localMinX - ringOffset)
        } else {
            sx = min(pw - 1, localMaxX - 1 + ringOffset)
        }

        let sIdx = sy * pw + sx
        guard !inMask[sIdx] else { return .zero }
        let raw = Float4(rawPatch.pixel(x: sx, y: sy))
        let smooth = smoothBoundary[sIdx]
        return Float4(r: raw.r - smooth.r, g: raw.g - smooth.g, b: raw.b - smooth.b, a: 0)
    }

    private static func compositePatch(_ patch: ToolsPixelBuffer, at patchRect: CGRect, onto baseImage: CGImage) throws -> CGImage {
        guard let patchImage = patch.makeCGImage() else {
            throw JiestError.imageProcessingFailed("Could not materialize Smart Erase patch.")
        }

        let w = baseImage.width
        let h = baseImage.height
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: ToolsPixelBuffer.sRGBColorSpace,
            bitmapInfo: ToolsPixelBuffer.bitmapInfo
        ) else {
            throw JiestError.imageProcessingFailed("Could not allocate Smart Erase output context.")
        }

        ctx.setBlendMode(.copy)
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let cgPatchRect = ToolsPixelBuffer.topLeftToBottomLeft(patchRect, imageHeight: h)
        ctx.draw(patchImage, in: cgPatchRect)

        guard let result = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Could not produce Smart Erase output image.")
        }
        return result
    }
}
