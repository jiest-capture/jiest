import Accelerate
import CoreGraphics
import Foundation

internal enum ScrollingStitchError: Error, Equatable {
    case timedOut
}

/// Outcome of feeding a sequential frame into `ScrollingImageStitcher`.
internal enum ScrollingStitchStepResult: Sendable, Equatable {
    /// First frame accepted as the initial canvas.
    case initialized(height: Int)
    /// Frame aligned and stitched by `shiftPixels` newly revealed rows.
    case stitched(shiftPixels: Int, totalHeight: Int)
    /// Frame was visually identical to the previous frame (bottom/top reached or no scroll yet).
    case unchanged
    /// Frame could not be reliably aligned with the previous frame (e.g., jumped past overlap).
    case noOverlapFound
    /// Stitching reached `maxHeight` (possibly after clamping the final slice).
    case reachedMaxHeight(totalHeight: Int)
}

/// Fast, deterministic vertical image stitcher supporting both downward (`ScrollDirection.down`)
/// and upward/reverse (`ScrollDirection.up`) scrolling capture, with multi-frame sticky header &
/// sticky footer isolation, active-column sidebar/scrollbar immunity, coarse-to-fine SAD + NCC
/// core alignment, identical-frame detection, and exact `maxHeight` clamping (SPEC §2.6).
internal struct ScrollingImageStitcher: Sendable {
    private struct Budget {
        let deadline: ContinuousClock.Instant?

        @inline(__always)
        func check() throws {
            try Task.checkCancellation()
            if let deadline, ContinuousClock.now >= deadline { throw ScrollingStitchError.timedOut }
        }
    }

    /// Compact horizontal RGB row signature used for overlap matching.
    private struct RowSignature: Sendable {
        let width: Int
        let height: Int
        let sampleCount: Int
        /// Packed RGB bytes (`height * sampleCount * 3`).
        let rgb: [UInt8]
        /// Per-row horizontal mean intensity (`0...255`).
        let rowMean: [Float]
        /// Per-row horizontal contrast (mean absolute deviation from the row's RGB mean).
        let rowDetail: [Float]

        init?(cgImage: CGImage, budget: Budget) throws {
            guard let buffer = CapturePixelBuffer(cgImage: cgImage) else { return nil }
            let w = buffer.width
            let h = buffer.height
            guard w >= 4, h >= 4 else { return nil }

            // Exclude potential right-side macOS overlay/classic Retina scrollbar and outer borders.
            let rightMargin = w > 140 ? min(44, max(16, w / 10)) : 0
            let leftMargin = w > 140 ? min(8, max(4, w / 40)) : 0
            let usableWidth = max(4, w - leftMargin - rightMargin)

            // Sample up to 128 evenly spaced columns across the interior width.
            let targetSamples = min(usableWidth, 128)
            var sampleXs = [Int](repeating: 0, count: targetSamples)
            if targetSamples == usableWidth {
                for i in 0..<targetSamples {
                    sampleXs[i] = leftMargin + i
                }
            } else {
                let denom = Double(max(1, targetSamples - 1))
                for i in 0..<targetSamples {
                    let frac = Double(i) / denom
                    sampleXs[i] = leftMargin + Int((frac * Double(usableWidth - 1)).rounded())
                }
            }

            var rgbBytes = [UInt8](repeating: 0, count: h * targetSamples * 3)
            var means = [Float](repeating: 0, count: h)
            var details = [Float](repeating: 0, count: h)

            for y in 0..<h {
                if y.isMultiple(of: 64) { try budget.check() }
                let rowOffset = y * buffer.bytesPerRow
                let dstRowOffset = y * targetSamples * 3
                var sumR: Float = 0
                var sumG: Float = 0
                var sumB: Float = 0
                for i in 0..<targetSamples {
                    let srcIdx = rowOffset + sampleXs[i] * 4
                    let r = buffer.bytes[srcIdx]
                    let g = buffer.bytes[srcIdx + 1]
                    let b = buffer.bytes[srcIdx + 2]
                    let dstIdx = dstRowOffset + i * 3
                    rgbBytes[dstIdx] = r
                    rgbBytes[dstIdx + 1] = g
                    rgbBytes[dstIdx + 2] = b
                    sumR += Float(r)
                    sumG += Float(g)
                    sumB += Float(b)
                }
                let invCount = 1.0 / Float(targetSamples)
                let meanR = sumR * invCount
                let meanG = sumG * invCount
                let meanB = sumB * invCount
                means[y] = (meanR + meanG + meanB) / 3.0

                var devSum: Float = 0
                for i in 0..<targetSamples {
                    let dstIdx = dstRowOffset + i * 3
                    devSum += abs(Float(rgbBytes[dstIdx]) - meanR)
                    devSum += abs(Float(rgbBytes[dstIdx + 1]) - meanG)
                    devSum += abs(Float(rgbBytes[dstIdx + 2]) - meanB)
                }
                details[y] = devSum / Float(targetSamples * 3)
            }

            self.width = w
            self.height = h
            self.sampleCount = targetSamples
            self.rgb = rgbBytes
            self.rowMean = means
            self.rowDetail = details
        }

        func packedRGB(columns: [Int]?, budget: Budget) throws -> [UInt8] {
            guard let columns, !columns.isEmpty, columns.count < sampleCount else { return rgb }
            let srcStride = sampleCount * 3
            let dstStride = columns.count * 3
            // Active columns generally form a few contiguous runs beside the static sidebars.
            var runs: [(start: Int, length: Int)] = []
            for col in columns {
                if let last = runs.last, last.start + last.length == col * 3 {
                    runs[runs.count - 1].length += 3
                } else {
                    runs.append((col * 3, 3))
                }
            }
            var packed = [UInt8](repeating: 0, count: height * dstStride)
            try rgb.withUnsafeBufferPointer { source in
                try packed.withUnsafeMutableBufferPointer { dst in
                    var target = dst.baseAddress!
                    for y in 0..<height {
                        if y.isMultiple(of: 64) { try budget.check() }
                        let row = source.baseAddress! + y * srcStride
                        for run in runs {
                            target.update(from: row + run.start, count: run.length)
                            target += run.length
                        }
                    }
                }
            }
            return packed
        }

        func projected(columns: [Int]?, budget: Budget) throws -> ProjectedSignature {
            guard let columns, !columns.isEmpty, columns.count < sampleCount else {
                return ProjectedSignature(height: height, rgb: rgb, rowMean: rowMean, rowDetail: rowDetail)
            }
            let packed = try packedRGB(columns: columns, budget: budget)
            let count = columns.count
            let stride = count * 3
            let inv = 1.0 / Float(count)
            var means = [Float](repeating: 0, count: height)
            var details = [Float](repeating: 0, count: height)
            for y in 0..<height {
                if y.isMultiple(of: 64) { try budget.check() }
                let base = y * stride
                var sumR: Float = 0
                var sumG: Float = 0
                var sumB: Float = 0
                for col in 0..<count {
                    let i = base + col * 3
                    sumR += Float(packed[i])
                    sumG += Float(packed[i + 1])
                    sumB += Float(packed[i + 2])
                }
                let mR = sumR * inv
                let mG = sumG * inv
                let mB = sumB * inv
                means[y] = (mR + mG + mB) / 3.0
                var devSum: Float = 0
                for col in 0..<count {
                    let i = base + col * 3
                    devSum += abs(Float(packed[i]) - mR)
                    devSum += abs(Float(packed[i + 1]) - mG)
                    devSum += abs(Float(packed[i + 2]) - mB)
                }
                details[y] = devSum / Float(stride)
            }
            return ProjectedSignature(height: height, rgb: packed, rowMean: means, rowDetail: details)
        }

        @inline(__always)
        func rowMAD(row yA: Int, to other: RowSignature, row yB: Int) -> Float {
            let stride = sampleCount * 3
            let baseA = yA * stride
            let baseB = yB * stride
            var sum = 0
            for i in 0..<stride {
                sum += abs(Int(rgb[baseA + i]) - Int(other.rgb[baseB + i]))
            }
            return Float(sum) / Float(stride)
        }

        func bandMAD(startRow: Int, count: Int, to other: RowSignature) -> Float {
            guard count > 0, startRow >= 0, startRow + count <= height, other.height == height else {
                return Float.greatestFiniteMagnitude
            }
            var sum: Float = 0
            for y in startRow..<(startRow + count) {
                sum += rowMAD(row: y, to: other, row: y)
            }
            return sum / Float(count)
        }
    }

    private struct ProjectedSignature: Sendable {
        let height: Int
        let rgb: [UInt8]
        let rowMean: [Float]
        let rowDetail: [Float]
    }

    /// Temporary aligned RGB rows, shared by all windows of a frame pair.
    private struct RowComparison {
        let previous: UnsafePointer<Float>
        let current: UnsafePointer<Float>
        let stride: Int
        let scratch: UnsafeMutablePointer<Float>

        static func withRows<T>(
            _ a: [UInt8], _ b: [UInt8], height: Int, _ body: (RowComparison) throws -> T
        ) rethrows -> T {
            precondition(a.count == b.count && a.count.isMultiple(of: height))
            let stride = a.count / height
            return try withUnsafeTemporaryAllocation(of: Float.self, capacity: a.count + b.count + stride) { buffer in
                let left = buffer.baseAddress!
                let right = left + a.count
                vDSP_vfltu8(a, 1, left, 1, vDSP_Length(a.count))
                vDSP_vfltu8(b, 1, right, 1, vDSP_Length(b.count))
                return try body(RowComparison(previous: left, current: right, stride: stride, scratch: right + b.count))
            }
        }

        func withSmoothedRows<T>(height: Int, _ body: (RowComparison) throws -> T) rethrows -> T {
            guard height >= 140 else { return try body(self) }
            let count = stride * height
            let last = count - stride
            func smooth(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>) {
                // Match integer (a + b + 1) >> 1, including odd-valued sums.
                var scale: Float = 0.5
                var bias: Float = 0.5
                var length = Int32(last)
                vDSP_vadd(input, 1, input + stride, 1, output, 1, vDSP_Length(last))
                vDSP_vsmsa(output, 1, &scale, &bias, output, 1, vDSP_Length(last))
                vvfloorf(output, output, &length)
                (output + last).initialize(from: input + last, count: stride)
            }
            return try withUnsafeTemporaryAllocation(of: Float.self, capacity: count * 2) { buffer in
                let left = buffer.baseAddress!
                let right = left + count
                smooth(previous, left)
                smooth(current, right)
                return try body(RowComparison(previous: left, current: right, stride: stride, scratch: scratch))
            }
        }

        static func changedRows(_ a: [UInt8], _ b: [UInt8], height: Int, budget: Budget) throws -> [Float]? {
            try withRows(a, b, height: height) { rows in
                var diffs = [Float](repeating: 0, count: height)
                var sum: Float = 0
                var changed = 0
                for y in 0..<height {
                    if y.isMultiple(of: 64) { try budget.check() }
                    let d = rows.mad(y, y)
                    diffs[y] = d
                    sum += d
                    if d >= 1.5 { changed += 1 }
                }
                try budget.check()
                if sum / Float(height) < 1.0 && Float(changed) / Float(height) < 0.015 { return nil }
                return diffs
            }
        }

        @inline(__always)
        func mad(_ yA: Int, _ yB: Int) -> Float {
            let count = vDSP_Length(stride)
            vDSP_vsub(previous + yA * stride, 1, current + yB * stride, 1, scratch, 1, count)
            var total: Float = 0
            vDSP_svemg(scratch, 1, &total, count)
            return total / Float(stride)
        }

        // Up to 256 products of two RGB bytes fit exactly in a Float. Sum the blocks as Doubles.
        @inline(__always)
        func dot(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>) -> Double {
            var first: Float = 0
            vDSP_dotpr(a, 1, b, 1, &first, vDSP_Length(min(256, stride)))
            guard stride > 256 else { return Double(first) }
            var last: Float = 0
            vDSP_dotpr(a + 256, 1, b + 256, 1, &last, vDSP_Length(stride - 256))
            return Double(first) + Double(last)
        }
    }

    private struct ShiftCandidate {
        let shift: Int
        let mad: Float
        let ncc: Float
        let overlapRows: Int
        let isTextured: Bool
        let coreTopInCurr: Int
        let coreBotInCurr: Int
    }

    private struct AcceptedFrame: Sendable {
        let image: CGImage
        let signature: RowSignature
        /// True measured scroll shift in pixels relative to the preceding accepted frame (`0` for frame 0).
        let fullShiftFromPrevious: Int
        /// Added height budget contributed by this frame after `maxHeight` clamping.
        let clampedShiftFromPrevious: Int
        /// Sticky header height observed on the transition producing this frame (`0` for frame 0).
        let observedTopSticky: Int
        /// Sticky footer height observed on the transition producing this frame (`0` for frame 0).
        let observedBottomSticky: Int
    }

    let direction: ScrollDirection
    let maxHeight: Int

    private(set) var frameCount: Int = 0
    private(set) var width: Int = 0
    private(set) var frameHeight: Int = 0

    private var acceptedFrames: [AcceptedFrame] = []
    private var accumulatedHeight: Int = 0
    private var latestEstimatedTopSticky: Int = 0
    private var latestEstimatedBottomSticky: Int = 0

    /// Total stitched output height in physical pixels.
    var currentHeight: Int {
        accumulatedHeight
    }

    /// Whether at least one stitched frame beyond the initial anchor frame can be undone.
    var canUndo: Bool {
        acceptedFrames.count > 1
    }

    /// Removes the most recently accepted stitched frame so the user can re-align and re-stitch.
    /// Preserves the initial anchor frame (returns `false` when fewer than 2 frames exist).
    @discardableResult
    mutating func undoLastAcceptedFrame() -> Bool {
        guard acceptedFrames.count > 1, let removed = acceptedFrames.popLast() else {
            return false
        }
        accumulatedHeight = max(0, accumulatedHeight - removed.clampedShiftFromPrevious)
        frameCount = acceptedFrames.count
        latestEstimatedTopSticky = acceptedFrames.reduce(0) { max($0, $1.observedTopSticky) }
        latestEstimatedBottomSticky = acceptedFrames.reduce(0) { max($0, $1.observedBottomSticky) }
        return true
    }

    /// Fraction of viewport height (`0.2 ... 1.0`) belonging to the inner scrollable body
    /// after excluding detected sticky header and sticky footer bands.
    var effectiveScrollableBodyRatio: CGFloat {
        guard frameHeight > 0 else { return 1.0 }
        let maxExcluded = max(0, frameHeight - 24)
        let excluded = min(maxExcluded, latestEstimatedTopSticky + latestEstimatedBottomSticky)
        let bodyH = max(24, frameHeight - excluded)
        return min(1.0, max(0.2, CGFloat(bodyH) / CGFloat(frameHeight)))
    }

    init(direction: ScrollDirection, maxHeight: Int = 20_000) {
        self.direction = direction
        self.maxHeight = max(64, maxHeight)
    }

    /// Feeds the next sequential captured frame into the stitcher.
    mutating func append(frame: CGImage) -> ScrollingStitchStepResult {
        (try? append(frame: frame, deadline: nil)) ?? .noOverlapFound
    }

    mutating func append(frame: CGImage, deadline: ContinuousClock.Instant?) throws -> ScrollingStitchStepResult {
        let budget = Budget(deadline: deadline)
        try budget.check()
        guard frame.width > 0, frame.height > 0 else {
            return .noOverlapFound
        }

        // First frame initializes the stitcher.
        if acceptedFrames.isEmpty {
            guard let sig = try RowSignature(cgImage: frame, budget: budget) else {
                return .noOverlapFound
            }
            try budget.check()
            self.width = frame.width
            self.frameHeight = frame.height
            self.frameCount = 1

            let initialHeight = min(frame.height, maxHeight)
            self.accumulatedHeight = initialHeight
            self.acceptedFrames = [
                AcceptedFrame(
                    image: frame,
                    signature: sig,
                    fullShiftFromPrevious: 0,
                    clampedShiftFromPrevious: 0,
                    observedTopSticky: 0,
                    observedBottomSticky: 0
                )
            ]

            if frame.height > maxHeight {
                return .reachedMaxHeight(totalHeight: accumulatedHeight)
            }
            return .initialized(height: accumulatedHeight)
        }

        guard accumulatedHeight < maxHeight else {
            return .reachedMaxHeight(totalHeight: accumulatedHeight)
        }

        guard frame.width == width,
              frame.height == frameHeight,
              let prevAccepted = acceptedFrames.last,
              let currSig = try RowSignature(cgImage: frame, budget: budget) else {
            return .noOverlapFound
        }
        let prevSig = prevAccepted.signature
        let h = frame.height

        // Step 1: Full-width identical-frame check before active-column filtering.
        guard var activeRowDiffs = try RowComparison.changedRows(prevSig.rgb, currSig.rgb, height: h, budget: budget)
        else { return .unchanged }

        // Step 2: Project only moving columns, and recheck for changes if the projection differs.
        let activeCols = try detectActiveScrollingColumns(prev: prevSig, curr: currSig, budget: budget)
        let prevActive = try prevSig.projected(columns: activeCols, budget: budget)
        let currActive = try currSig.projected(columns: activeCols, budget: budget)
        if activeCols != nil {
            guard let diffs = try RowComparison.changedRows(prevActive.rgb, currActive.rgb, height: h, budget: budget)
            else { return .unchanged }
            activeRowDiffs = diffs
        }

        // Step 3: Preliminary noise-tolerant static band estimate + sticky-immune core shift search.
        let maxBand = max(0, min(Int(Double(h) * 0.46), h - 36))
        let (prelimTop, prelimBot) = detectPreliminaryStaticBands(rowDiffs: activeRowDiffs, maxBand: maxBand)

        guard let initialShiftMatch = try findBestShift(
            budget: budget,
            prev: prevActive,
            curr: currActive,
            unshiftedRowDiffs: activeRowDiffs,
            prelimTop: prelimTop,
            prelimBottom: prelimBot,
            priorTop: latestEstimatedTopSticky,
            priorBottom: latestEstimatedBottomSticky,
            maxBand: maxBand
        ) else {
            return .noOverlapFound
        }

        // Step 4: Using the verified body shift, extract exact sticky header & sticky footer heights
        // by solving the stationary-vs-scrolled boundary cost optimization across non-sidebar columns.
        try budget.check()
        let stage2Cols = filterOutNonScrollingSidebarColumns(
            prev: prevSig,
            curr: currSig,
            shift: initialShiftMatch.shift,
            coreTopInCurr: initialShiftMatch.coreTopInCurr,
            coreBotInCurr: initialShiftMatch.coreBotInCurr
        )
        let prevStage2 = try stage2Cols == activeCols ? prevActive.rgb : prevSig.packedRGB(columns: stage2Cols, budget: budget)
        let currStage2 = try stage2Cols == activeCols ? currActive.rgb : currSig.packedRGB(columns: stage2Cols, budget: budget)

        var (exactTop, exactBot) = extractExactStickyBands(
            prev: prevStage2,
            curr: currStage2,
            shift: initialShiftMatch.shift,
            maxBand: maxBand
        )

        // Refine shift by ±2px on the isolated scrollable body [exactTop ..< h - exactBot] for 1px precision.
        var finalShift = initialShiftMatch.shift
        if exactTop > 0 || exactBot > 0 {
            if let refined = try refineShiftOnIsolatedBody(
                budget: budget,
                prev: prevActive,
                curr: currActive,
                centerShift: initialShiftMatch.shift,
                topSticky: exactTop,
                bottomSticky: exactBot
            ) {
                if refined != finalShift {
                    finalShift = refined
                    (exactTop, exactBot) = extractExactStickyBands(
                        prev: prevStage2,
                        curr: currStage2,
                        shift: finalShift,
                        maxBand: maxBand
                    )
                }
            }
        }

        // No cancellation points between this check and committing the accepted frame.
        try budget.check()
        guard finalShift > 0 else {
            return .unchanged
        }

        // Update running sticky estimates for scroll-delta adaptation and subsequent frame hints.
        if exactTop > 0 {
            latestEstimatedTopSticky = max(latestEstimatedTopSticky, exactTop)
        }
        if exactBot > 0 {
            latestEstimatedBottomSticky = max(latestEstimatedBottomSticky, exactBot)
        }

        // Step 5: Record accepted frame and clamp cleanly to `maxHeight`.
        let remainingAllowance = maxHeight - accumulatedHeight
        guard remainingAllowance > 0 else {
            return .reachedMaxHeight(totalHeight: accumulatedHeight)
        }

        let clampedShift = min(finalShift, remainingAllowance)
        let hitMax = (accumulatedHeight + finalShift) >= maxHeight

        acceptedFrames.append(
            AcceptedFrame(
                image: frame,
                signature: currSig,
                fullShiftFromPrevious: finalShift,
                clampedShiftFromPrevious: clampedShift,
                observedTopSticky: exactTop,
                observedBottomSticky: exactBot
            )
        )
        accumulatedHeight += clampedShift
        frameCount += 1

        if hitMax || accumulatedHeight >= maxHeight {
            return .reachedMaxHeight(totalHeight: accumulatedHeight)
        }
        return .stitched(shiftPixels: clampedShift, totalHeight: accumulatedHeight)
    }

    /// Assembles all accumulated frames into the final continuous `CGImage` with multi-frame
    /// sticky header and sticky footer consensus stripping.
    func buildStitchedImage() -> CGImage? {
        try? buildStitchedImage(deadline: nil)
    }

    func buildStitchedImage(deadline: ContinuousClock.Instant?) throws -> CGImage? {
        try renderSlices(maxDimension: nil, budget: Budget(deadline: deadline))
    }

    func buildPreview(maxDimension: Int, deadline: ContinuousClock.Instant? = nil) throws -> CGImage? {
        guard maxDimension > 0 else { return nil }
        return try renderSlices(maxDimension: maxDimension, budget: Budget(deadline: deadline))
    }

    private func renderSlices(maxDimension: Int?, budget: Budget) throws -> CGImage? {
        try budget.check()
        guard width > 0, frameHeight > 0, !acceptedFrames.isEmpty else { return nil }

        let slices: [CGImage]
        if acceptedFrames.count == 1 {
            let only = acceptedFrames[0].image
            if only.height > maxHeight {
                let y = direction == .down ? 0 : only.height - maxHeight
                let rect = CGRect(x: 0, y: y, width: width, height: maxHeight)
                slices = [only.cropping(to: rect) ?? only]
            } else {
                slices = [only]
            }
        } else {
            let (top, bottom) = try resolveMultiFrameStickyBands(budget: budget)
            slices = try buildOrderedSlices(resolvedTop: top, resolvedBot: bottom, budget: budget)
        }

        try budget.check()
        let totalHeight = slices.reduce(0) { $0 + $1.height }
        guard totalHeight > 0 else { return nil }
        let scale = maxDimension.map { min(1, Double($0) / Double(max(width, totalHeight))) } ?? 1
        if scale == 1, slices.count == 1 { return slices[0] }
        let outputWidth = max(1, Int((Double(width) * scale).rounded()))
        let outputHeight = max(1, Int((Double(totalHeight) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: outputWidth,
                height: outputHeight,
                bitsPerComponent: 8,
                bytesPerRow: outputWidth * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else { return nil }

        ctx.interpolationQuality = scale == 1 ? .none : .low
        ctx.setBlendMode(.copy)
        // Round cumulative edges so thin slices cannot leave gaps in the preview.
        var sourceY = 0
        var outputY = 0
        for slice in slices {
            try budget.check()
            sourceY += slice.height
            let nextY = Int((Double(sourceY) * Double(outputHeight) / Double(totalHeight)).rounded())
            if nextY > outputY {
                ctx.draw(slice, in: CGRect(x: 0, y: outputHeight - nextY, width: outputWidth, height: nextY - outputY))
                outputY = nextY
            }
        }
        try budget.check()
        let image = ctx.makeImage()
        try budget.check()
        return image
    }

    // MARK: - Multi-Frame Sticky Consensus & Slice Assembly

    private func resolveMultiFrameStickyBands(budget: Budget) throws -> (top: [Int], bottom: [Int]) {
        let n = acceptedFrames.count
        let h = frameHeight
        var top = [Int](repeating: 0, count: n)
        var bot = [Int](repeating: 0, count: n)
        guard n >= 2 else { return (top, bot) }

        // 1. Direct transition adjacency: transition `i` (between `i-1` and `i`) proves both frames share that band.
        for i in 0..<n {
            try budget.check()
            let fromPrevTop = i >= 1 ? acceptedFrames[i].observedTopSticky : 0
            let fromNextTop = (i + 1 < n) ? acceptedFrames[i + 1].observedTopSticky : 0
            top[i] = max(fromPrevTop, fromNextTop)

            let fromPrevBot = i >= 1 ? acceptedFrames[i].observedBottomSticky : 0
            let fromNextBot = (i + 1 < n) ? acceptedFrames[i + 1].observedBottomSticky : 0
            bot[i] = max(fromPrevBot, fromNextBot)
        }

        // 2. Backward propagation when frame `i`'s header/footer already matched frame `i+1`.
        for i in stride(from: n - 2, through: 0, by: -1) {
            try budget.check()
            if top[i + 1] > top[i] {
                let cand = top[i + 1]
                if h - cand - bot[i] >= 24 {
                    let mad = acceptedFrames[i].signature.bandMAD(
                        startRow: 0,
                        count: cand,
                        to: acceptedFrames[i + 1].signature
                    )
                    if mad <= 5.5 {
                        top[i] = cand
                    }
                }
            }
            if bot[i + 1] > bot[i] {
                let cand = bot[i + 1]
                if h - top[i] - cand >= 24 {
                    let mad = acceptedFrames[i].signature.bandMAD(
                        startRow: h - cand,
                        count: cand,
                        to: acceptedFrames[i + 1].signature
                    )
                    if mad <= 5.5 {
                        bot[i] = cand
                    }
                }
            }
        }

        // 3. Forward propagation through trailing frames when visually matching.
        for i in 1..<n {
            try budget.check()
            if top[i - 1] > top[i] {
                let cand = top[i - 1]
                if h - cand - bot[i] >= 24 {
                    let mad = acceptedFrames[i].signature.bandMAD(
                        startRow: 0,
                        count: cand,
                        to: acceptedFrames[i - 1].signature
                    )
                    if mad <= 5.5 {
                        top[i] = cand
                    }
                }
            }
            if bot[i - 1] > bot[i] {
                let cand = bot[i - 1]
                if h - top[i] - cand >= 24 {
                    let mad = acceptedFrames[i].signature.bandMAD(
                        startRow: h - cand,
                        count: cand,
                        to: acceptedFrames[i - 1].signature
                    )
                    if mad <= 5.5 {
                        bot[i] = cand
                    }
                }
            }
        }

        return (top, bot)
    }

    private func buildOrderedSlices(resolvedTop: [Int], resolvedBot: [Int], budget: Budget) throws -> [CGImage] {
        let n = acceptedFrames.count
        let h = frameHeight
        let targetTotalHeight = accumulatedHeight

        switch direction {
        case .down, .right:
            var slices: [CGImage] = []
            slices.reserveCapacity(n + 1)

            let finalFooterH = min(max(0, resolvedBot[n - 1]), max(0, targetTotalHeight - 1))
            let totalBodyAndHeaderBudget = targetTotalHeight - finalFooterH
            var usedBudget = 0

            // Frame 0 contributes single top header + initial scrollable body: [0 ..< h - bot_0]
            let f0EndY = max(1, h - resolvedBot[0])
            let f0H = min(f0EndY, totalBodyAndHeaderBudget)
            if f0H > 0, let s0 = acceptedFrames[0].image.cropping(
                to: CGRect(x: 0, y: 0, width: width, height: f0H)
            ) {
                slices.append(s0)
                usedBudget += s0.height
            }

            var frontierY = f0H

            for i in 1..<n {
                try budget.check()
                let remainingBodyBudget = totalBodyAndHeaderBudget - usedBudget
                if remainingBodyBudget <= 0 { break }

                let stepShift = acceptedFrames[i].fullShiftFromPrevious
                let frontierInCurr = frontierY - stepShift
                let bodyTopY = resolvedTop[i]
                let bodyBotY = h - resolvedBot[i]

                let startY = max(bodyTopY, max(0, frontierInCurr))
                if bodyBotY > startY {
                    let rawH = bodyBotY - startY
                    let clampedH = min(rawH, remainingBodyBudget)
                    if clampedH > 0, let slice = acceptedFrames[i].image.cropping(
                        to: CGRect(x: 0, y: startY, width: width, height: clampedH)
                    ) {
                        slices.append(slice)
                        usedBudget += slice.height
                    }
                    frontierY = startY + clampedH
                } else {
                    frontierY = frontierInCurr
                }
            }

            let remainingForFooter = targetTotalHeight - usedBudget
            if finalFooterH > 0, remainingForFooter > 0 {
                let actualFooterH = min(finalFooterH, remainingForFooter)
                let footerStartY = h - finalFooterH
                if let footerSlice = acceptedFrames[n - 1].image.cropping(
                    to: CGRect(x: 0, y: footerStartY, width: width, height: actualFooterH)
                ) {
                    slices.append(footerSlice)
                }
            }

            return slices

        case .up:
            var bottomToTopSlices: [CGImage] = []
            bottomToTopSlices.reserveCapacity(n + 1)

            let finalHeaderH = min(max(0, resolvedTop[n - 1]), max(0, targetTotalHeight - 1))
            let totalBodyAndFooterBudget = targetTotalHeight - finalHeaderH
            var usedBudget = 0

            let f0StartY = min(h - 1, max(0, resolvedTop[0]))
            let f0Available = h - f0StartY
            let f0H = min(f0Available, totalBodyAndFooterBudget)
            let f0ActualStart = h - f0H
            if f0H > 0, let s0 = acceptedFrames[0].image.cropping(
                to: CGRect(x: 0, y: f0ActualStart, width: width, height: f0H)
            ) {
                bottomToTopSlices.append(s0)
                usedBudget += s0.height
            }

            var frontierY = f0ActualStart

            for i in 1..<n {
                try budget.check()
                let remainingBodyBudget = totalBodyAndFooterBudget - usedBudget
                if remainingBodyBudget <= 0 { break }

                let stepShift = acceptedFrames[i].fullShiftFromPrevious
                let frontierInCurr = frontierY + stepShift
                let bodyTopY = resolvedTop[i]
                let bodyBotY = h - resolvedBot[i]

                let endY = min(bodyBotY, min(h, frontierInCurr))
                if endY > bodyTopY {
                    let rawH = endY - bodyTopY
                    let clampedH = min(rawH, remainingBodyBudget)
                    let startY = endY - clampedH
                    if clampedH > 0, let slice = acceptedFrames[i].image.cropping(
                        to: CGRect(x: 0, y: startY, width: width, height: clampedH)
                    ) {
                        bottomToTopSlices.append(slice)
                        usedBudget += slice.height
                    }
                    frontierY = startY
                } else {
                    frontierY = frontierInCurr
                }
            }

            var ordered: [CGImage] = []
            ordered.reserveCapacity(bottomToTopSlices.count + 1)

            let remainingForHeader = targetTotalHeight - usedBudget
            if finalHeaderH > 0, remainingForHeader > 0 {
                let actualHeaderH = min(finalHeaderH, remainingForHeader)
                let headerStartY = finalHeaderH - actualHeaderH
                if let headerSlice = acceptedFrames[n - 1].image.cropping(
                    to: CGRect(x: 0, y: headerStartY, width: width, height: actualHeaderH)
                ) {
                    ordered.append(headerSlice)
                }
            }

            ordered.append(contentsOf: bottomToTopSlices.reversed())
            return ordered
        }
    }

    // MARK: - Active Column & Sidebar Filtering

    private func detectActiveScrollingColumns(prev: RowSignature, curr: RowSignature, budget: Budget) throws -> [Int]? {
        let cols = prev.sampleCount
        let h = prev.height
        guard cols >= 16, h >= 16 else { return nil }

        let stride = cols * 3
        var colChangedCounts = [Int](repeating: 0, count: cols)

        for y in 0..<h {
            if y.isMultiple(of: 64) { try budget.check() }
            let base = y * stride
            for c in 0..<cols {
                let idx = base + c * 3
                let diff = abs(Int(prev.rgb[idx]) - Int(curr.rgb[idx]))
                    + abs(Int(prev.rgb[idx + 1]) - Int(curr.rgb[idx + 1]))
                    + abs(Int(prev.rgb[idx + 2]) - Int(curr.rgb[idx + 2]))
                if diff >= 6 {
                    colChangedCounts[c] += 1
                }
            }
        }

        let invH = 1.0 / Float(h)
        let ratios = colChangedCounts.map { Float($0) * invH }
        let peak = ratios.max() ?? 0
        guard peak >= 0.05 else { return nil }

        let threshold = max(0.04, peak * 0.18)
        var active: [Int] = []
        active.reserveCapacity(cols)
        for c in 0..<cols where ratios[c] >= threshold {
            active.append(c)
        }

        if active.count >= max(8, cols / 6) && active.count < Int(Double(cols) * 0.88) {
            return active
        }
        return nil
    }

    private func filterOutNonScrollingSidebarColumns(
        prev: RowSignature,
        curr: RowSignature,
        shift: Int,
        coreTopInCurr: Int,
        coreBotInCurr: Int
    ) -> [Int]? {
        let cols = prev.sampleCount
        let coreRows = coreBotInCurr - coreTopInCurr
        guard cols >= 16, coreRows >= 12 else { return nil }

        let stride = cols * 3
        var shiftedColSum = [Float](repeating: 0, count: cols)
        var unshiftedColSum = [Float](repeating: 0, count: cols)
        var count = 0
        let step = max(1, coreRows / 64)

        var yCurr = coreTopInCurr
        while yCurr < coreBotInCurr {
            let yPrev: Int
            switch direction {
            case .down, .right: yPrev = yCurr + shift
            case .up: yPrev = yCurr - shift
            }
            if yPrev >= 0 && yPrev < prev.height {
                let basePrevShift = yPrev * stride
                let basePrevSame = yCurr * stride
                let baseCurr = yCurr * stride
                for c in 0..<cols {
                    let iPrevS = basePrevShift + c * 3
                    let iPrevU = basePrevSame + c * 3
                    let iCurr = baseCurr + c * 3

                    let sDiff = abs(Int(prev.rgb[iPrevS]) - Int(curr.rgb[iCurr]))
                        + abs(Int(prev.rgb[iPrevS + 1]) - Int(curr.rgb[iCurr + 1]))
                        + abs(Int(prev.rgb[iPrevS + 2]) - Int(curr.rgb[iCurr + 2]))
                    let uDiff = abs(Int(prev.rgb[iPrevU]) - Int(curr.rgb[iCurr]))
                        + abs(Int(prev.rgb[iPrevU + 1]) - Int(curr.rgb[iCurr + 1]))
                        + abs(Int(prev.rgb[iPrevU + 2]) - Int(curr.rgb[iCurr + 2]))

                    shiftedColSum[c] += Float(sDiff) / 3.0
                    unshiftedColSum[c] += Float(uDiff) / 3.0
                }
                count += 1
            }
            yCurr += step
        }

        guard count > 0 else { return nil }
        let inv = 1.0 / Float(count)

        var kept: [Int] = []
        kept.reserveCapacity(cols)
        for c in 0..<cols {
            let sMAD = shiftedColSum[c] * inv
            let uMAD = unshiftedColSum[c] * inv
            let isStaticSidebarOrScrollbar = (sMAD > 4.5 && sMAD > uMAD + 2.0)
            if !isStaticSidebarOrScrollbar {
                kept.append(c)
            }
        }

        if kept.count >= max(8, cols / 6) && kept.count < cols {
            return kept
        }
        return nil
    }

    // MARK: - Stage 1: Sticky-Immune Coarse-to-Fine Shift Search

    private func detectPreliminaryStaticBands(rowDiffs: [Float], maxBand: Int) -> (top: Int, bottom: Int) {
        let h = rowDiffs.count
        guard maxBand >= 4 else { return (0, 0) }
        let maxBridge = min(8, max(2, h / 60))

        var top = 0
        var y = 0
        while y < maxBand {
            if rowDiffs[y] < 2.0 {
                top = y + 1
                y += 1
            } else {
                var lookahead = y + 1
                while lookahead < min(maxBand, y + 1 + maxBridge) && rowDiffs[lookahead] >= 2.0 {
                    lookahead += 1
                }
                var staticRun = 0
                var check = lookahead
                while check < maxBand && rowDiffs[check] < 1.8 && staticRun < 6 {
                    staticRun += 1
                    check += 1
                }
                if staticRun >= 6 && lookahead <= y + maxBridge {
                    top = lookahead + staticRun
                    y = top
                } else {
                    break
                }
            }
        }

        let minBodyRemain = max(28, h / 5)
        let botLimit = min(maxBand, max(0, h - top - minBodyRemain))
        var bottom = 0
        var b = 0
        while b < botLimit {
            let row = h - 1 - b
            if rowDiffs[row] < 2.0 {
                bottom = b + 1
                b += 1
            } else {
                var lookahead = b + 1
                while lookahead < min(botLimit, b + 1 + maxBridge) && rowDiffs[h - 1 - lookahead] >= 2.0 {
                    lookahead += 1
                }
                var staticRun = 0
                var check = lookahead
                while check < botLimit && rowDiffs[h - 1 - check] < 1.8 && staticRun < 6 {
                    staticRun += 1
                    check += 1
                }
                if staticRun >= 6 && lookahead <= b + maxBridge {
                    bottom = lookahead + staticRun
                    b = bottom
                } else {
                    break
                }
            }
        }

        return (top, bottom)
    }

    private func findBestShift(
        budget: Budget,
        prev: ProjectedSignature,
        curr: ProjectedSignature,
        unshiftedRowDiffs: [Float],
        prelimTop: Int,
        prelimBottom: Int,
        priorTop: Int,
        priorBottom: Int,
        maxBand: Int
    ) throws -> ShiftCandidate? {
        var windows: [(top: Int, bot: Int, trimEdges: Bool)] = [
            (0, 0, true)
        ]

        func addWindow(_ t: Int, _ b: Int) {
            guard prev.height - t - b >= 24 else { return }
            if !windows.contains(where: { $0.top == t && $0.bot == b && !$0.trimEdges }) {
                windows.append((t, b, false))
            }
        }

        if priorTop > 0 || priorBottom > 0 {
            addWindow(priorTop, priorBottom)
        }
        if prelimTop > 0 || prelimBottom > 0 {
            addWindow(prelimTop, prelimBottom)
            if prelimTop > 0 && prelimBottom > 0 {
                addWindow(prelimTop, 0)
                addWindow(0, prelimBottom)
            }
        }

        return try RowComparison.withRows(prev.rgb, curr.rgb, height: prev.height) { sharp in
            try sharp.withSmoothedRows(height: prev.height) { smooth in
                var bestOverall: ShiftCandidate?
                for win in windows {
                    if let cand = try searchShiftInWindow(
                        budget: budget,
                        sharp: sharp,
                        smooth: smooth,
                        prev: prev,
                        curr: curr,
                        unshiftedRowDiffs: unshiftedRowDiffs,
                        topBand: win.top,
                        bottomBand: win.bot,
                        allowEdgeTrimming: win.trimEdges,
                        maxBand: maxBand
                    ) {
                        if let current = bestOverall {
                            if isBetterShiftCandidate(cand, than: current) {
                                bestOverall = cand
                            }
                        } else {
                            bestOverall = cand
                        }
                    }
                }

                return bestOverall
            }
        }
    }

    private func isBetterShiftCandidate(_ lhs: ShiftCandidate, than rhs: ShiftCandidate) -> Bool {
        // Textured content matches ALWAYS beat featureless solid-color margin matches.
        if lhs.isTextured != rhs.isTextured {
            return lhs.isTextured
        }

        if lhs.mad + 0.25 < rhs.mad {
            return true
        }
        if rhs.mad + 0.25 < lhs.mad {
            return false
        }

        if lhs.ncc > rhs.ncc + 0.01 {
            return true
        }
        if rhs.ncc > lhs.ncc + 0.01 {
            return false
        }

        if lhs.overlapRows != rhs.overlapRows {
            return lhs.overlapRows > rhs.overlapRows
        }
        return lhs.shift < rhs.shift
    }

    private func searchShiftInWindow(
        budget: Budget,
        sharp: RowComparison,
        smooth: RowComparison,
        prev: ProjectedSignature,
        curr: ProjectedSignature,
        unshiftedRowDiffs: [Float],
        topBand: Int,
        bottomBand: Int,
        allowEdgeTrimming: Bool,
        maxBand: Int
    ) throws -> ShiftCandidate? {
        let h = prev.height
        let bodyTop = topBand
        let bodyBottom = h - bottomBand
        let bodyHeight = bodyBottom - bodyTop
        guard bodyHeight >= 24 else { return nil }

        let minShift = 2
        let minOverlap = max(16, bodyHeight / 6)
        let maxShift = bodyHeight - minOverlap
        guard maxShift >= minShift else { return nil }

        // Stage 1A: Coarse scan with 2px step on vertically 2-row smoothed signature so 1px lines never alias.
        let coarseStep = bodyHeight >= 140 ? 2 : 1
        let coarseRows = coarseStep > 1 ? smooth : sharp
        // At stride max(1, overlap / 64), the largest sample count is 127.
        var samples = [Float](repeating: 0, count: allowEdgeTrimming ? 128 : 0)
        var coarseCandidates: [(shift: Int, score: Float)] = []
        coarseCandidates.reserveCapacity((maxShift - minShift) / coarseStep + 1)

        var s = minShift
        while s <= maxShift {
            if coarseCandidates.count.isMultiple(of: 8) { try budget.check() }
            let mad = coarseOverlapMAD(
                rows: coarseRows,
                samples: &samples,
                curr: curr,
                unshiftedRowDiffs: unshiftedRowDiffs,
                bodyTop: bodyTop,
                bodyBottom: bodyBottom,
                shift: s,
                allowEdgeTrimming: allowEdgeTrimming,
                maxBand: maxBand
            )
            coarseCandidates.append((s, mad))
            s += coarseStep
        }

        coarseCandidates.sort { $0.score < $1.score }

        // Select diverse local-minimum seeds separated by at least 8px (1D NMS)
        // so a single broad flat-background valley never starves the true textured shift.
        var topSeeds: [(shift: Int, score: Float)] = []
        topSeeds.reserveCapacity(12)
        for cand in coarseCandidates {
            if topSeeds.count >= 10 { break }
            if !topSeeds.contains(where: { abs($0.shift - cand.shift) < 8 }) {
                topSeeds.append(cand)
            }
        }
        for cand in coarseCandidates where topSeeds.count < 12 {
            if !topSeeds.contains(where: { $0.shift == cand.shift }) {
                topSeeds.append(cand)
            }
        }

        // Stage 1B: Fine 1px refinement around top coarse seeds on sharp unsmoothed RGB.
        var evaluated = [Bool](repeating: false, count: maxShift + 1)
        var rowDiffs = [Float](repeating: 0, count: allowEdgeTrimming ? h : 0)
        var bestMatch: ShiftCandidate?
        let radius = max(4, coarseStep + 2)

        for seed in topSeeds {
            let lo = max(minShift, seed.shift - radius)
            let hi = min(maxShift, seed.shift + radius)
            for candidateShift in lo...hi {
                guard !evaluated[candidateShift] else { continue }
                evaluated[candidateShift] = true
                try budget.check()
                guard let candidate = evaluateFineShift(
                    rows: sharp,
                    rowDiffs: &rowDiffs,
                    prev: prev,
                    curr: curr,
                    unshiftedRowDiffs: unshiftedRowDiffs,
                    bodyTop: bodyTop,
                    bodyBottom: bodyBottom,
                    shift: candidateShift,
                    allowEdgeTrimming: allowEdgeTrimming,
                    maxBand: maxBand
                ) else {
                    continue
                }

                if let currentBest = bestMatch {
                    if isBetterShiftCandidate(candidate, than: currentBest) {
                        bestMatch = candidate
                    }
                } else {
                    bestMatch = candidate
                }
            }
        }

        return bestMatch
    }

    private func coarseOverlapMAD(
        rows: RowComparison,
        samples: inout [Float],
        curr: ProjectedSignature,
        unshiftedRowDiffs: [Float],
        bodyTop: Int,
        bodyBottom: Int,
        shift: Int,
        allowEdgeTrimming: Bool,
        maxBand: Int
    ) -> Float {
        let overlap = bodyBottom - bodyTop - shift
        guard overlap > 0 else { return Float.greatestFiniteMagnitude }

        let prevStart: Int
        let currStart: Int
        switch direction {
        case .down, .right:
            prevStart = bodyTop + shift
            currStart = bodyTop
        case .up:
            prevStart = bodyTop
            currStart = bodyTop + shift
        }

        let rowStride = max(1, overlap / 64)
        if !allowEdgeTrimming {
            var sum: Float = 0
            var detailSum: Float = 0
            var count = 0
            var offset = 0
            while offset < overlap {
                let cRow = currStart + offset
                sum += rows.mad(prevStart + offset, cRow)
                detailSum += curr.rowDetail[cRow]
                count += 1
                offset += rowStride
            }
            guard count > 0 else { return Float.greatestFiniteMagnitude }
            let meanMAD = sum / Float(count)
            let flatPenalty: Float = (detailSum / Float(count)) < 0.5 ? 1.5 : 0.0
            return meanMAD + flatPenalty
        }

        // Collect strided overlap row errors and trim contaminated sticky prefix/suffix up to `maxBand`
        // using cumulative excess error (`shiftedDiff - unshiftedDiff`), which crosses white padding inside headers/footers.
        var count = 0
        var offset = 0
        while offset < overlap {
            samples[count] = rows.mad(prevStart + offset, currStart + offset)
            count += 1
            offset += rowStride
        }

        let minCoreSamples = max(4, count / 4)

        var bestLo = 0
        var bestTopExcess: Float = 0
        var runningTopExcess: Float = 0
        for idx in 0..<(count - minCoreSamples) {
            let off = idx * rowStride
            let topRefRow = (direction == .down) ? (currStart + off) : (prevStart + off)
            guard topRefRow < maxBand else { break }
            let uTop = unshiftedRowDiffs.isEmpty ? 0 : unshiftedRowDiffs[topRefRow]
            runningTopExcess += (samples[idx] - uTop) - 0.12
            if runningTopExcess > bestTopExcess && runningTopExcess >= 2.5 {
                bestTopExcess = runningTopExcess
                bestLo = idx + 1
            }
        }

        var bestHi = count - 1
        var bestBotExcess: Float = 0
        var runningBotExcess: Float = 0
        var idx = count - 1
        while idx - bestLo + 1 > minCoreSamples {
            let off = idx * rowStride
            let botRefRow = (direction == .down) ? (prevStart + off) : (currStart + off)
            let distFromBottom = curr.height - 1 - botRefRow
            guard distFromBottom < maxBand else { break }
            let uBot = unshiftedRowDiffs.isEmpty ? 0 : unshiftedRowDiffs[botRefRow]
            runningBotExcess += (samples[idx] - uBot) - 0.12
            if runningBotExcess > bestBotExcess && runningBotExcess >= 2.5 {
                bestBotExcess = runningBotExcess
                bestHi = idx - 1
            }
            idx -= 1
        }

        var sum: Float = 0
        var detailSum: Float = 0
        for i in bestLo...bestHi {
            sum += samples[i]
            let cRow = currStart + i * rowStride
            detailSum += curr.rowDetail[cRow]
        }
        let coreCount = Float(bestHi - bestLo + 1)
        let meanMAD = sum / coreCount
        let flatPenalty: Float = (detailSum / coreCount) < 0.5 ? 1.5 : 0.0
        return meanMAD + flatPenalty
    }

    private func evaluateFineShift(
        rows: RowComparison,
        rowDiffs: inout [Float],
        prev: ProjectedSignature,
        curr: ProjectedSignature,
        unshiftedRowDiffs: [Float],
        bodyTop: Int,
        bodyBottom: Int,
        shift: Int,
        allowEdgeTrimming: Bool,
        maxBand: Int
    ) -> ShiftCandidate? {
        let bodyHeight = bodyBottom - bodyTop
        let overlap = bodyHeight - shift
        guard overlap > 0 else { return nil }

        let prevStart: Int
        let currStart: Int
        switch direction {
        case .down, .right:
            prevStart = bodyTop + shift
            currStart = bodyTop
        case .up:
            prevStart = bodyTop
            currStart = bodyTop + shift
        }

        var trimStartOffset = 0
        var trimEndOffset = overlap
        var cachedPrefix = 0
        var cachedSuffix = overlap

        if allowEdgeTrimming && !unshiftedRowDiffs.isEmpty {
            let minCoreRows = max(16, min(64, bodyHeight / 6))

            let maxTopTrim = min(max(0, overlap - minCoreRows), maxBand)
            if maxTopTrim > 0 {
                var runningExcess: Float = 0
                var bestExcess: Float = 0
                var bestTrim = 0
                for off in 0..<maxTopTrim {
                    let cRow = currStart + off
                    let pRow = prevStart + off
                    let topRefRow = (direction == .down) ? cRow : pRow
                    guard topRefRow < maxBand else { break }
                    let sDiff = rows.mad(pRow, cRow)
                    rowDiffs[off] = sDiff
                    cachedPrefix = off + 1
                    let uDiff = unshiftedRowDiffs[topRefRow]
                    runningExcess += (sDiff - uDiff) - 0.10
                    if runningExcess > bestExcess && runningExcess >= 6.0 {
                        bestExcess = runningExcess
                        bestTrim = off + 1
                    }
                }
                trimStartOffset = bestTrim
            }

            let maxBotTrim = min(max(0, overlap - trimStartOffset - minCoreRows), maxBand)
            if maxBotTrim > 0 {
                var runningExcess: Float = 0
                var bestExcess: Float = 0
                var bestTrim = 0
                for step in 0..<maxBotTrim {
                    let off = overlap - 1 - step
                    let cRow = currStart + off
                    let pRow = prevStart + off
                    let botRefRow = (direction == .down) ? pRow : cRow
                    let distFromBottom = prev.height - 1 - botRefRow
                    guard distFromBottom < maxBand else { break }
                    if off >= cachedPrefix { rowDiffs[off] = rows.mad(pRow, cRow) }
                    cachedSuffix = off
                    let sDiff = rowDiffs[off]
                    let uDiff = unshiftedRowDiffs[botRefRow]
                    runningExcess += (sDiff - uDiff) - 0.10
                    if runningExcess > bestExcess && runningExcess >= 6.0 {
                        bestExcess = runningExcess
                        bestTrim = step + 1
                    }
                }
                trimEndOffset = overlap - bestTrim
            }
        }

        let coreOverlap = trimEndOffset - trimStartOffset
        guard coreOverlap >= 12 else { return nil }

        let evalStride = max(1, coreOverlap / 180)
        let rowCount = (coreOverlap + evalStride - 1) / evalStride
        let sampleTotal = rowCount * rows.stride
        var offset = trimStartOffset
        var madSum: Float = 0
        // Every acceptance path requires MAD <= 24. Reject impossible candidates before NCC.
        let limit = 24 * Float(rowCount)
        while offset < trimEndOffset {
            madSum += (offset < cachedPrefix || offset >= cachedSuffix)
                ? rowDiffs[offset] : rows.mad(prevStart + offset, currStart + offset)
            if madSum > limit { return nil }
            offset += evalStride
        }
        let mad = madSum / Float(rowCount)

        var sumA: Double = 0
        var sumB: Double = 0
        var sumAA: Double = 0
        var sumBB: Double = 0
        var sumAB: Double = 0
        var detailSum: Float = 0
        var verticalJumpSum: Float = 0
        offset = trimStartOffset
        while offset < trimEndOffset {
            let yA = prevStart + offset
            let yB = currStart + offset
            let a = rows.previous + yA * rows.stride
            let b = rows.current + yB * rows.stride
            var rowA: Float = 0
            var rowB: Float = 0
            vDSP_sve(a, 1, &rowA, vDSP_Length(rows.stride))
            vDSP_sve(b, 1, &rowB, vDSP_Length(rows.stride))
            sumA += Double(rowA)
            sumB += Double(rowB)
            sumAA += rows.dot(a, a)
            sumBB += rows.dot(b, b)
            sumAB += rows.dot(a, b)
            detailSum += 0.5 * (prev.rowDetail[yA] + curr.rowDetail[yB])
            if yB > 0 {
                verticalJumpSum += abs(curr.rowMean[yB] - curr.rowMean[yB - 1])
            }
            offset += evalStride
        }

        let meanDetail = detailSum / Float(rowCount)
        let meanVertJump = verticalJumpSum / Float(rowCount)

        let n = Double(sampleTotal)
        let meanA = sumA / n
        let meanB = sumB / n
        let varA = max(0, sumAA - n * meanA * meanA)
        let varB = max(0, sumBB - n * meanB * meanB)
        let spatialStdDev = Float(sqrt(max(varA, varB) / n))

        // Distinguish rich content overlaps from featureless flat solid-color margins.
        let isTextured = (spatialStdDev >= 2.0 && (meanDetail >= 0.8 || meanVertJump >= 0.35)) || meanVertJump >= 0.6

        let ncc: Float
        if varA < 1e-4 || varB < 1e-4 || !isTextured {
            ncc = 0.0
        } else {
            let cov = sumAB - n * meanA * meanB
            ncc = Float(cov / sqrt(varA * varB))
        }

        if isTextured {
            // Require genuine structural correlation whenever MAD is non-trivial so sparse white pages
            // cannot match unrelated paragraphs on shared white background pixels alone.
            let passesExact = (mad <= 2.5 && ncc >= 0.70)
            let passesClean = (mad <= 12.0 && ncc >= 0.80)
            let passesNoisy = (mad <= 24.0 && ncc >= 0.88)
            guard passesExact || passesClean || passesNoisy else { return nil }
        } else {
            // Flat solid-color frames are accepted only as a last resort when nearly exact across >= 1/3 body height.
            guard mad <= 1.5 && coreOverlap >= max(16, bodyHeight / 3) else { return nil }
        }

        return ShiftCandidate(
            shift: shift,
            mad: mad,
            ncc: ncc,
            overlapRows: coreOverlap,
            isTextured: isTextured,
            coreTopInCurr: currStart + trimStartOffset,
            coreBotInCurr: currStart + trimEndOffset
        )
    }

    private func refineShiftOnIsolatedBody(
        budget: Budget,
        prev: ProjectedSignature,
        curr: ProjectedSignature,
        centerShift: Int,
        topSticky: Int,
        bottomSticky: Int
    ) throws -> Int? {
        let bodyTop = topSticky
        let bodyBottom = prev.height - bottomSticky
        let bodyHeight = bodyBottom - bodyTop
        guard bodyHeight >= 24 else { return nil }

        let minShift = 2
        let maxShift = bodyHeight - 12
        guard maxShift >= minShift else { return nil }

        let lo = max(minShift, centerShift - 2)
        let hi = min(maxShift, centerShift + 2)
        guard lo <= hi else { return nil }

        return try RowComparison.withRows(prev.rgb, curr.rgb, height: prev.height) { rows in
            var unused: [Float] = []
            var best: ShiftCandidate?
            for s in lo...hi {
                try budget.check()
                if let cand = evaluateFineShift(
                    rows: rows,
                    rowDiffs: &unused,
                    prev: prev,
                    curr: curr,
                    unshiftedRowDiffs: [],
                    bodyTop: bodyTop,
                    bodyBottom: bodyBottom,
                    shift: s,
                    allowEdgeTrimming: false,
                    maxBand: 0
                ) {
                    if let cur = best {
                        if isBetterShiftCandidate(cand, than: cur) {
                            best = cand
                        }
                    } else {
                        best = cand
                    }
                }
            }
            return best?.shift
        }
    }

    // MARK: - Stage 2: Exact Sticky Header & Footer Boundary Solver

    private func extractExactStickyBands(
        prev: [UInt8],
        curr: [UInt8],
        shift: Int,
        maxBand: Int
    ) -> (top: Int, bottom: Int) {
        RowComparison.withRows(prev, curr, height: frameHeight) { rows in
            extractExactStickyBands(rows: rows, shift: shift, maxBand: maxBand)
        }
    }

    private func extractExactStickyBands(rows: RowComparison, shift: Int, maxBand: Int) -> (top: Int, bottom: Int) {
        let h = frameHeight
        let cap = min(maxBand, h - shift - 12)
        guard cap >= 4 else { return (0, 0) }
        let maxGap = max(12, h / 25)

        // 1. Top sticky profile (`y` from 0 downward)
        var topStat = [Float](repeating: 0, count: cap)
        var topScroll = [Float](repeating: 0, count: cap)
        for y in 0..<cap {
            topStat[y] = rows.mad(y, y)
            switch direction {
            case .down, .right:
                topScroll[y] = rows.mad(y + shift, y)
            case .up:
                topScroll[y] = rows.mad(y, y + shift)
            }
        }
        let topResult = solveStickyBoundary(statErr: topStat, scrollErr: topScroll, maxGap: maxGap)

        // 2. Bottom sticky profile (`b` from 0 upward, i.e., `y = h - 1 - b`)
        var botStat = [Float](repeating: 0, count: cap)
        var botScroll = [Float](repeating: 0, count: cap)
        for b in 0..<cap {
            let y = h - 1 - b
            botStat[b] = rows.mad(y, y)
            switch direction {
            case .down, .right:
                botScroll[b] = rows.mad(y, y - shift)
            case .up:
                botScroll[b] = rows.mad(y - shift, y)
            }
        }
        let botResult = solveStickyBoundary(statErr: botStat, scrollErr: botScroll, maxGap: maxGap)

        var topK = topResult.height
        var botK = botResult.height

        // Ensure remaining scrollable body viewport leaves room for `shift` plus overlap margin.
        let minRequiredBody = min(h - 8, max(24, shift + 8))
        if h - topK - botK < minRequiredBody {
            let budget = max(0, h - minRequiredBody)
            if topResult.gain >= botResult.gain {
                topK = min(topK, budget)
                botK = min(botK, max(0, budget - topK))
            } else {
                botK = min(botK, budget)
                topK = min(topK, max(0, budget - botK))
            }
        }

        return (topK, botK)
    }

    private func solveStickyBoundary(
        statErr: [Float],
        scrollErr: [Float],
        maxGap: Int
    ) -> (height: Int, gain: Float) {
        let cap = min(statErr.count, scrollErr.count)
        guard cap >= 4 else { return (0, 0) }

        let tiePenaltyPerRow: Float = 0.06
        var cumulativeDelta: Float = 0
        var bestK = 0
        var bestDelta: Float = 0
        var consecutiveScrolledBodyRows = 0

        for i in 0..<cap {
            let sErr = statErr[i]
            let mErr = scrollErr[i]

            // Stop scanning once we enter a sustained run of rows that clearly scrolled with the body.
            if mErr <= 2.5 && sErr > mErr + 3.0 {
                consecutiveScrolledBodyRows += 1
                if consecutiveScrolledBodyRows >= maxGap {
                    break
                }
            } else if sErr <= 3.0 && mErr > sErr + 1.5 {
                consecutiveScrolledBodyRows = 0
            }

            let effectiveStickyCost: Float
            if sErr <= 3.5 {
                effectiveStickyCost = sErr
            } else {
                effectiveStickyCost = 3.5 + (sErr - 3.5) * 1.4
            }

            cumulativeDelta += (effectiveStickyCost - mErr) + tiePenaltyPerRow
            let candidateK = i + 1
            if cumulativeDelta < bestDelta {
                bestDelta = cumulativeDelta
                bestK = candidateK
            }
        }

        guard bestK >= 4 else { return (0, 0) }
        let netGain = -bestDelta
        guard netGain >= 10.0 else { return (0, 0) }

        var statSum: Float = 0
        var scrollSum: Float = 0
        var stationaryRows = 0
        var activeStatSum: Float = 0
        var activeScrollSum: Float = 0
        var activeRows = 0

        for i in 0..<bestK {
            let s = statErr[i]
            let m = scrollErr[i]
            statSum += s
            scrollSum += m
            if s <= 4.5 {
                stationaryRows += 1
            }
            if max(s, m) >= 1.5 {
                activeStatSum += s
                activeScrollSum += m
                activeRows += 1
            }
        }

        guard activeRows > 0 else { return (0, 0) }
        let meanStat = statSum / Float(bestK)
        let meanScroll = scrollSum / Float(bestK)
        let stationaryRatio = Float(stationaryRows) / Float(bestK)
        let activeMeanStat = activeStatSum / Float(activeRows)
        let activeMeanScroll = activeScrollSum / Float(activeRows)

        let isOpaqueOrNoisySticky = (
            stationaryRatio >= 0.65
                && meanStat <= 5.0
                && activeMeanScroll >= activeMeanStat + 2.0
                && (scrollSum - statSum) >= 12.0
        )
        let isTranslucentOrTransitionSticky = (
            meanStat <= 11.5
                && meanScroll >= meanStat + 5.0
                && activeMeanScroll >= activeMeanStat + 5.0
        )

        guard isOpaqueOrNoisySticky || isTranslucentOrTransitionSticky else {
            return (0, 0)
        }

        return (bestK, netGain)
    }
}
