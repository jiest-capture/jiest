import Combine
import Compression
import CoreGraphics
import Foundation
import os
import Vision

/// Recheck live preferences after Vision work and before returning a capture for automatic export.
final class ChineseAIActivation: @unchecked Sendable {
    private struct State {
        var mask: UInt8 = 0
        weak var engine: PresidioKernelEngine?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let observation: AnyCancellable

    @MainActor
    init(preferencesStore: PreferencesStore) {
        observation = preferencesStore.$preferences
            .map(\.autoRedactionConfig.chineseAIMask)
            .removeDuplicates()
            .sink { [state] mask in
                state.withLock {
                    $0.mask = mask
                    if mask == 0 { $0.engine?.releaseChineseAI() }
                }
            }
    }

    func validate(_ mask: UInt8, using engine: PresidioKernelEngine? = nil) throws {
        try state.withLock {
            guard $0.mask == mask else {
                if $0.mask == 0 { $0.engine?.releaseChineseAI() }
                throw JiestError.ocrFailed(L10n.tr("redact.output_changed"))
            }
            if let engine, mask != 0 { $0.engine = engine }
        }
    }
}

/// Production Apple Vision OCR & QR/barcode recognition service (`SPEC §7`).
/// Upgraded with 2D adaptive tiling for tall/scrolling & ultra-wide screenshots, Rev 3 cached language capabilities,
/// locale-seeded automatic language detection, multi-column reading order, and LZFSE compact layout encoding.
struct VisionOCRService: OCRServicing {
    private let activation: ChineseAIActivation?

    init() {
        activation = nil
    }

    @MainActor
    init(preferencesStore: PreferencesStore) {
        activation = ChineseAIActivation(preferencesStore: preferencesStore)
    }

    /// Common barcode symbologies prioritized with `.qr` first (for interactive QR detection).
    static let defaultBarcodeSymbologies: [VNBarcodeSymbology] = [
        .qr,
        .aztec,
        .code128,
        .code39,
        .code93,
        .dataMatrix,
        .ean8,
        .ean13,
        .pdf417,
        .upce,
        .itf14
    ]

    /// Narrowed 2D symbologies for background indexing (avoids 1D barcode false positives on UI borders).
    static let indexingBarcodeSymbologies: [VNBarcodeSymbology] = [
        .qr,
        .aztec,
        .pdf417,
        .dataMatrix
    ]

    /// Cached Vision Rev 3 supported languages to avoid repeated Vision request allocations.
    private static let cachedSupportedLanguages: [String] = {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = .accurate
        do {
            let langs = try request.supportedRecognitionLanguages()
            return langs.isEmpty ? ["en-US"] : langs
        } catch {
            BSLog.tools.error("Failed to query Vision OCR supported languages: \(error.localizedDescription, privacy: .public)")
            return ["en-US"]
        }
    }()

    private static let tileThresholdHeight = 3000
    private static let tileThresholdWidth = 3200
    private static let tileThresholdAspectRatio: Double = 2.5
    private static let tileThresholdWideAspectRatio: Double = 2.8
    private static let tileHeight = 2000
    private static let tileWidth = 2400
    private static let tileOverlap = 200
    private static let indexingMinConfidence: Float = 0.30

    func recognizeText(
        in image: CGImage,
        regionOfInterest: CGRect?,
        primaryLanguage: String,
        removeLineBreaks: Bool,
        detectQRCodes: Bool
    ) async throws -> OCRResult {
        let priority = Task.currentPriority
        return try await Task.detached(priority: priority) {
            try Self.performRecognitionSync(
                in: image,
                regionOfInterest: regionOfInterest,
                primaryLanguage: primaryLanguage,
                removeLineBreaks: removeLineBreaks,
                detectQRCodes: detectQRCodes,
                profile: .interactive
            )
        }.value
    }

    func recognizeForIndexing(
        in image: CGImage,
        primaryLanguage: String,
        detectQRCodes: Bool
    ) async throws -> (result: OCRResult, compactLayoutData: Data?) {
        let priority = Task.currentPriority
        return try await Task.detached(priority: priority) {
            let result = try Self.performRecognitionSync(
                in: image,
                regionOfInterest: nil,
                primaryLanguage: primaryLanguage,
                removeLineBreaks: false,
                detectQRCodes: detectQRCodes,
                profile: .indexing
            )
            let layoutData = Self.encodeCompactBoxes(
                from: result.blocks,
                inText: result.fullText,
                imageWidth: image.width,
                imageHeight: image.height
            )
            return (result, layoutData)
        }.value
    }

    func detectQRCodes(
        in image: CGImage,
        regionOfInterest: CGRect?
    ) async throws -> [QRCodePayload] {
        let priority = Task.currentPriority
        return try await Task.detached(priority: priority) {
            try Self.performBarcodeDetectionSync(in: image, regionOfInterest: regionOfInterest)
        }.value
    }

    func supportedLanguages() -> [String] {
        Self.querySupportedLanguages()
    }

    func detectSensitiveRegions(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String
    ) async throws -> [SensitiveRegion] {
        try await detectSensitiveRegions(
            in: image,
            config: config,
            primaryLanguage: primaryLanguage,
            customRegexPatterns: [],
            customKeywords: []
        )
    }

    public func detectSensitiveRegions(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String,
        customRegexPatterns: [String],
        customKeywords: [String] = []
    ) async throws -> [SensitiveRegion] {
        let priority = Task.currentPriority
        let scan = Task.detached(priority: priority) {
            try Task.checkCancellation()
            try activation?.validate(config.chineseAIMask)
            let regions = try SensitiveEntityScanner.scan(
                in: image,
                config: config,
                primaryLanguage: primaryLanguage,
                customRegexPatterns: customRegexPatterns,
                customKeywords: customKeywords,
                activation: activation
            )
            try activation?.validate(config.chineseAIMask)
            try Task.checkCancellation()
            return regions
        }
        return try await withTaskCancellationHandler {
            try await scan.value
        } onCancel: {
            scan.cancel()
        }
    }

    func recognizeStructuredText(
        in image: CGImage,
        regionOfInterest: CGRect?,
        mode: StructuredOCRMode,
        primaryLanguage: String
    ) async throws -> StructuredOCRResult {
        let raw = try await recognizeText(
            in: image,
            regionOfInterest: regionOfInterest,
            primaryLanguage: primaryLanguage,
            removeLineBreaks: false,
            detectQRCodes: false
        )
        return StructuredOCRFormatter.format(raw, mode: mode)
    }

    // MARK: - Synchronous Helpers (Shared with Text Conceal)

    static func querySupportedLanguages() -> [String] {
        cachedSupportedLanguages
    }

    /// Synchronous text-box detector used by `ImageProcessingServicing.applyTextConceal`.
    static func detectTextBoxesSync(
        in image: CGImage,
        regionOfInterest: CGRect?,
        primaryLanguage: String = "auto"
    ) throws -> [CGRect] {
        let result = try performRecognitionSync(
            in: image,
            regionOfInterest: regionOfInterest,
            primaryLanguage: primaryLanguage,
            removeLineBreaks: false,
            detectQRCodes: false,
            profile: .interactive
        )
        return result.blocks.map(\.imageBoundingBox)
    }

    // MARK: - Core Recognition & 2D Adaptive Tiling

    private static func prepareTargetImage(
        _ image: CGImage,
        regionOfInterest: CGRect?
    ) -> (targetImage: CGImage, cropOrigin: CGPoint, fullSize: CGSize)? {
        let fullSize = CGSize(width: image.width, height: image.height)
        guard fullSize.width > 0, fullSize.height > 0 else { return nil }

        guard let roi = regionOfInterest else {
            return (image, .zero, fullSize)
        }

        let fullRect = CGRect(origin: .zero, size: fullSize)
        let clamped = roi.standardized.integral.intersection(fullRect)
        guard !clamped.isEmpty, clamped.width >= 1, clamped.height >= 1 else {
            return nil
        }

        if clamped == fullRect {
            return (image, .zero, fullSize)
        }

        guard let cropped = image.cropping(to: clamped) else {
            return nil
        }
        return (cropped, clamped.origin, fullSize)
    }

    private static func configureLanguage(
        on request: VNRecognizeTextRequest,
        primaryLanguage: String,
        profile: OCRProfile
    ) -> [String] {
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = (profile == .interactive)

        let trimmed = primaryLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let supported = querySupportedLanguages()

        if trimmed.isEmpty || lower == "auto" || lower == "automatic" || profile == .indexing {
            request.automaticallyDetectsLanguage = true
            var preferred: [String] = []
            if !trimmed.isEmpty, lower != "auto", lower != "automatic",
               let matched = matchSupportedLanguage(trimmed, in: supported) {
                preferred.append(matched)
            }
            for localeLang in Locale.preferredLanguages.prefix(3) {
                if let matched = matchSupportedLanguage(localeLang, in: supported), !preferred.contains(matched) {
                    preferred.append(matched)
                }
            }
            for fallback in ["zh-Hans", "en-US"] where supported.contains(fallback) && !preferred.contains(fallback) {
                preferred.append(fallback)
            }
            if !preferred.isEmpty {
                request.recognitionLanguages = preferred
            }
            return preferred.isEmpty ? supported : preferred
        }

        if let matched = matchSupportedLanguage(trimmed, in: supported) {
            var langs = [matched]
            if matched.lowercased() != "en-us", supported.contains("en-US") {
                langs.append("en-US")
            }
            request.recognitionLanguages = langs
            request.automaticallyDetectsLanguage = false
            return langs
        }

        request.automaticallyDetectsLanguage = true
        return supported
    }

    private static func matchSupportedLanguage(_ candidate: String, in supported: [String]) -> String? {
        let lower = candidate.lowercased()
        if let exact = supported.first(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
            return exact
        }
        let prefix = lower.split(separator: "-").first.map(String.init) ?? lower
        return supported.first { lang in
            let l = lang.lowercased()
            return l == prefix || l.hasPrefix(prefix + "-") || lower.hasPrefix(l + "-")
        }
    }

    private static func performRecognitionSync(
        in image: CGImage,
        regionOfInterest: CGRect?,
        primaryLanguage: String,
        removeLineBreaks: Bool,
        detectQRCodes: Bool,
        profile: OCRProfile
    ) throws -> OCRResult {
        guard let prepared = prepareTargetImage(image, regionOfInterest: regionOfInterest) else {
            return OCRResult(fullText: "", blocks: [], qrCodes: [], languages: [])
        }

        let targetW = prepared.targetImage.width
        let targetH = prepared.targetImage.height
        let tallRatio = targetW > 0 ? Double(targetH) / Double(targetW) : 1.0
        let wideRatio = targetH > 0 ? Double(targetW) / Double(targetH) : 1.0
        let shouldTileVertical = targetH > tileThresholdHeight || (targetH > 1800 && tallRatio > tileThresholdAspectRatio)
        let shouldTileHorizontal = targetW > tileThresholdWidth || (targetW > 2000 && wideRatio > tileThresholdWideAspectRatio)

        if shouldTileVertical || shouldTileHorizontal {
            return try performTiledRecognitionSync(
                targetImage: prepared.targetImage,
                cropOrigin: prepared.cropOrigin,
                fullSize: prepared.fullSize,
                tileVertical: shouldTileVertical,
                tileHorizontal: shouldTileHorizontal,
                primaryLanguage: primaryLanguage,
                removeLineBreaks: removeLineBreaks,
                detectQRCodes: detectQRCodes,
                profile: profile
            )
        }

        return try performSinglePassRecognitionSync(
            targetImage: prepared.targetImage,
            cropOrigin: prepared.cropOrigin,
            fullSize: prepared.fullSize,
            primaryLanguage: primaryLanguage,
            removeLineBreaks: removeLineBreaks,
            detectQRCodes: detectQRCodes,
            profile: profile
        )
    }

    private static func performTiledRecognitionSync(
        targetImage: CGImage,
        cropOrigin: CGPoint,
        fullSize: CGSize,
        tileVertical: Bool,
        tileHorizontal: Bool,
        primaryLanguage: String,
        removeLineBreaks: Bool,
        detectQRCodes: Bool,
        profile: OCRProfile
    ) throws -> OCRResult {
        let width = targetImage.width
        let height = targetImage.height

        let yStep = max(400, tileHeight - tileOverlap)
        let xStep = max(600, tileWidth - tileOverlap)

        var yStarts: [Int] = [0]
        if tileVertical {
            var y = yStep
            while y < height {
                yStarts.append(y)
                if y + tileHeight >= height { break }
                y += yStep
            }
        }

        var xStarts: [Int] = [0]
        if tileHorizontal {
            var x = xStep
            while x < width {
                xStarts.append(x)
                if x + tileWidth >= width { break }
                x += xStep
            }
        }

        var taggedBlocks: [(tileID: Int, block: OCRTextBlock)] = []
        var allQRs: [QRCodePayload] = []
        var configuredLanguages: [String] = []
        var tileIndex = 0

        for y in yStarts {
            let currentH = tileVertical ? min(tileHeight, height - y) : height
            for x in xStarts {
                let currentW = tileHorizontal ? min(tileWidth, width - x) : width
                let tileRect = CGRect(x: x, y: y, width: currentW, height: currentH)
                let tileOrigin = CGPoint(x: cropOrigin.x + CGFloat(x), y: cropOrigin.y + CGFloat(y))
                let currentTileID = tileIndex
                tileIndex += 1

                // Strided barcode detection for very large tile grids (> 8 tiles) to keep indexing snappy
                let runBarcodesOnTile = detectQRCodes && (yStarts.count * xStarts.count <= 8 || currentTileID % 2 == 0)

                try autoreleasepool {
                    guard let tileImage = targetImage.cropping(to: tileRect) else { return }
                    let tileResult = try performSinglePassRecognitionSync(
                        targetImage: tileImage,
                        cropOrigin: tileOrigin,
                        fullSize: fullSize,
                        primaryLanguage: primaryLanguage,
                        removeLineBreaks: false,
                        detectQRCodes: runBarcodesOnTile,
                        profile: profile
                    )
                    if configuredLanguages.isEmpty {
                        configuredLanguages = tileResult.languages
                    }
                    for block in tileResult.blocks {
                        taggedBlocks.append((currentTileID, block))
                    }
                    allQRs.append(contentsOf: tileResult.qrCodes)
                }
            }
        }

        let dedupedBlocks = deduplicateSeamBlocks(taggedBlocks)
        let dedupedQRs = deduplicateQRCodes(allQRs)
        let orderedLines = groupAndSortVisualLines(dedupedBlocks)
        let orderedBlocks = orderedLines.flatMap { $0 }
        let assembledText = assembleText(from: orderedLines, removeLineBreaks: removeLineBreaks)

        return OCRResult(
            fullText: assembledText,
            blocks: orderedBlocks,
            qrCodes: dedupedQRs,
            languages: configuredLanguages
        )
    }

    private static func performSinglePassRecognitionSync(
        targetImage: CGImage,
        cropOrigin: CGPoint,
        fullSize: CGSize,
        primaryLanguage: String,
        removeLineBreaks: Bool,
        detectQRCodes: Bool,
        profile: OCRProfile
    ) throws -> OCRResult {
        let textRequest = VNRecognizeTextRequest()
        let configuredLanguages = configureLanguage(
            on: textRequest,
            primaryLanguage: primaryLanguage,
            profile: profile
        )

        var requests: [VNRequest] = [textRequest]
        var barcodeRequest: VNDetectBarcodesRequest?
        if detectQRCodes {
            let bReq = makeBarcodeRequest(profile: profile)
            barcodeRequest = bReq
            requests.append(bReq)
        }

        let handler = VNImageRequestHandler(cgImage: targetImage, orientation: .up, options: [:])
        do {
            try handler.perform(requests)
        } catch {
            throw JiestError.ocrFailed(error.localizedDescription)
        }

        let cropWidth = CGFloat(targetImage.width)
        let cropHeight = CGFloat(targetImage.height)
        let fullWidth = fullSize.width
        let fullHeight = fullSize.height
        let minConfidence: Float = (profile == .indexing) ? indexingMinConfidence : 0.0

        var rawBlocks: [OCRTextBlock] = []
        if let observations = textRequest.results {
            rawBlocks.reserveCapacity(observations.count)
            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                guard candidate.confidence >= minConfidence else { continue }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }

                let vb = observation.boundingBox // normalized bottom-left inside targetImage
                let imageBox = CGRect(
                    x: cropOrigin.x + vb.minX * cropWidth,
                    y: cropOrigin.y + (1.0 - vb.maxY) * cropHeight,
                    width: vb.width * cropWidth,
                    height: vb.height * cropHeight
                )
                let normalizedFullBox = CGRect(
                    x: imageBox.minX / fullWidth,
                    y: (fullHeight - imageBox.maxY) / fullHeight,
                    width: imageBox.width / fullWidth,
                    height: imageBox.height / fullHeight
                )

                rawBlocks.append(
                    OCRTextBlock(
                        text: text,
                        normalizedBoundingBox: normalizedFullBox,
                        imageBoundingBox: imageBox,
                        confidence: candidate.confidence
                    )
                )
            }
        }

        let orderedLines = groupAndSortVisualLines(rawBlocks)
        let orderedBlocks = orderedLines.flatMap { $0 }
        let assembledText = assembleText(from: orderedLines, removeLineBreaks: removeLineBreaks)

        let qrPayloads: [QRCodePayload]
        if let barcodeRequest {
            qrPayloads = extractBarcodePayloads(
                from: barcodeRequest.results ?? [],
                cropOrigin: cropOrigin,
                cropWidth: cropWidth,
                cropHeight: cropHeight
            )
        } else {
            qrPayloads = []
        }

        return OCRResult(
            fullText: assembledText,
            blocks: orderedBlocks,
            qrCodes: qrPayloads,
            languages: configuredLanguages
        )
    }

    /// Removes duplicate text blocks captured across overlapping tile seams ONLY across distinct tiles
    /// (so legitimate repeated lines inside the same tile are never dropped).
    private static func deduplicateSeamBlocks(_ taggedBlocks: [(tileID: Int, block: OCRTextBlock)]) -> [OCRTextBlock] {
        var kept: [(tileID: Int, block: OCRTextBlock)] = []
        kept.reserveCapacity(taggedBlocks.count)

        for candidate in taggedBlocks {
            var isDuplicate = false
            for idx in kept.indices {
                // Only deduplicate across different tiles (seam overlap)
                if kept[idx].tileID == candidate.tileID { continue }
                let existing = kept[idx].block
                // Quick vertical/horizontal reject before IoU calculation
                if abs(existing.imageBoundingBox.midY - candidate.block.imageBoundingBox.midY) > max(existing.imageBoundingBox.height, candidate.block.imageBoundingBox.height) * 1.5 {
                    continue
                }
                let iou = intersectionOverUnion(existing.imageBoundingBox, candidate.block.imageBoundingBox)
                if iou > 0.45 {
                    let normA = existing.text.lowercased()
                    let normB = candidate.block.text.lowercased()
                    if normA == normB || normA.contains(normB) || normB.contains(normA) {
                        if candidate.block.confidence > existing.confidence && candidate.block.text.count >= existing.text.count {
                            kept[idx] = candidate
                        }
                        isDuplicate = true
                        break
                    }
                }
            }
            if !isDuplicate {
                kept.append(candidate)
            }
        }
        return kept.map(\.block)
    }

    private static func deduplicateQRCodes(_ qrs: [QRCodePayload]) -> [QRCodePayload] {
        var seen: Set<String> = []
        return qrs.filter { qr in
            let key = "\(qr.symbology)|\(qr.payload)"
            return seen.insert(key).inserted
        }
    }

    private static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, !inter.isEmpty else { return 0 }
        let interArea = inter.width * inter.height
        let unionArea = (a.width * a.height) + (b.width * b.height) - interArea
        guard unionArea > 0 else { return 0 }
        return interArea / unionArea
    }

    // MARK: - Compact LZFSE Layout Encoding (15-byte Packed Boxes)

    /// Encodes `OCRResult.blocks` into a compact LZFSE-compressed binary blob for search-hit highlighting.
    static func encodeCompactBoxes(
        from result: OCRResult,
        imageWidth: Int,
        imageHeight: Int
    ) -> Data? {
        encodeCompactBoxes(
            from: result.blocks,
            inText: result.fullText,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )
    }

    /// Encodes an explicit (e.g. privacy-sanitized) block array against `inText` into a compact LZFSE binary blob.
    static func encodeCompactBoxes(
        from blocks: [OCRTextBlock],
        inText fullText: String,
        imageWidth: Int,
        imageHeight: Int
    ) -> Data? {
        guard !blocks.isEmpty, imageWidth > 0, imageHeight > 0 else { return nil }
        let w = Double(imageWidth)
        let h = Double(imageHeight)

        var boxes: [CompactOCRBox] = []
        boxes.reserveCapacity(blocks.count)

        var searchStart = fullText.startIndex
        for block in blocks {
            let rect = block.imageBoundingBox
            let nx = max(0.0, min(1.0, Double(rect.minX) / w))
            let ny = max(0.0, min(1.0, Double(rect.minY) / h))
            let nw = max(0.0, min(1.0, Double(rect.width) / w))
            let nh = max(0.0, min(1.0, Double(rect.height) / h))

            var utf8Offset: UInt32 = 0
            var utf8Length: UInt16 = 0
            if let range = fullText.range(of: block.text, range: searchStart..<fullText.endIndex)
                ?? fullText.range(of: block.text) {
                let offset = fullText.utf8.distance(from: fullText.utf8.startIndex, to: range.lowerBound)
                let length = fullText.utf8.distance(from: range.lowerBound, to: range.upperBound)
                utf8Offset = UInt32(clamping: offset)
                utf8Length = UInt16(clamping: length)
                searchStart = range.upperBound
            }

            let confByte = UInt8(clamping: Int((max(0, min(1, block.confidence)) * 255.0).rounded()))
            boxes.append(
                CompactOCRBox(
                    minX: UInt16((nx * Double(UInt16.max)).rounded()),
                    minY: UInt16((ny * Double(UInt16.max)).rounded()),
                    width: UInt16((nw * Double(UInt16.max)).rounded()),
                    height: UInt16((nh * Double(UInt16.max)).rounded()),
                    utf8Offset: utf8Offset,
                    utf8Length: utf8Length,
                    confidenceByte: confByte
                )
            )
        }

        // Pack 15 bytes per box + 4-byte count header
        var raw = Data(capacity: 4 + boxes.count * 15)
        var countLE = UInt32(boxes.count).littleEndian
        withUnsafeBytes(of: &countLE) { raw.append(contentsOf: $0) }
        for box in boxes {
            var x = box.minX.littleEndian
            var y = box.minY.littleEndian
            var bw = box.width.littleEndian
            var bh = box.height.littleEndian
            var off = box.utf8Offset.littleEndian
            var len = box.utf8Length.littleEndian
            var conf = box.confidenceByte
            withUnsafeBytes(of: &x) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &y) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &bw) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &bh) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &off) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &len) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &conf) { raw.append(contentsOf: $0) }
        }

        return (try? (raw as NSData).compressed(using: .lzfse) as Data) ?? raw
    }

    static func decodeCompactBoxes(from data: Data) -> [CompactOCRBox] {
        let raw = (try? (data as NSData).decompressed(using: .lzfse) as Data) ?? data
        guard raw.count >= 4 else { return [] }
        let count = raw.withUnsafeBytes { ptr -> Int in
            Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self)))
        }
        guard count > 0, raw.count >= 4 + count * 15 else { return [] }

        var boxes: [CompactOCRBox] = []
        boxes.reserveCapacity(count)
        raw.withUnsafeBytes { ptr in
            for i in 0..<count {
                let base = 4 + i * 15
                let x = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: base, as: UInt16.self))
                let y = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: base + 2, as: UInt16.self))
                let w = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: base + 4, as: UInt16.self))
                let h = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: base + 6, as: UInt16.self))
                let off = UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: base + 8, as: UInt32.self))
                let len = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: base + 12, as: UInt16.self))
                let conf = ptr.loadUnaligned(fromByteOffset: base + 14, as: UInt8.self)
                boxes.append(
                    CompactOCRBox(
                        minX: x,
                        minY: y,
                        width: w,
                        height: h,
                        utf8Offset: off,
                        utf8Length: len,
                        confidenceByte: conf
                    )
                )
            }
        }
        return boxes
    }

    private static func performBarcodeDetectionSync(
        in image: CGImage,
        regionOfInterest: CGRect?
    ) throws -> [QRCodePayload] {
        guard let prepared = prepareTargetImage(image, regionOfInterest: regionOfInterest) else {
            return []
        }

        let barcodeRequest = makeBarcodeRequest(profile: .interactive)
        let handler = VNImageRequestHandler(cgImage: prepared.targetImage, orientation: .up, options: [:])
        do {
            try handler.perform([barcodeRequest])
        } catch {
            throw JiestError.ocrFailed(error.localizedDescription)
        }

        return extractBarcodePayloads(
            from: barcodeRequest.results ?? [],
            cropOrigin: prepared.cropOrigin,
            cropWidth: CGFloat(prepared.targetImage.width),
            cropHeight: CGFloat(prepared.targetImage.height)
        )
    }

    private static func makeBarcodeRequest(profile: OCRProfile) -> VNDetectBarcodesRequest {
        let request = VNDetectBarcodesRequest()
        let supported = (try? request.supportedSymbologies()) ?? []
        let preferred = (profile == .indexing) ? indexingBarcodeSymbologies : defaultBarcodeSymbologies
        let filtered = preferred.filter { supported.contains($0) }
        if !filtered.isEmpty {
            request.symbologies = filtered
        }
        return request
    }

    private static func extractBarcodePayloads(
        from observations: [VNBarcodeObservation],
        cropOrigin: CGPoint,
        cropWidth: CGFloat,
        cropHeight: CGFloat
    ) -> [QRCodePayload] {
        var seen: Set<String> = []
        var payloads: [QRCodePayload] = []

        // Sort QR codes before other barcodes, then top-to-bottom, left-to-right.
        let sorted = observations.sorted { lhs, rhs in
            let lQR = lhs.symbology == .qr
            let rQR = rhs.symbology == .qr
            if lQR != rQR { return lQR }
            let lTop = 1.0 - lhs.boundingBox.maxY
            let rTop = 1.0 - rhs.boundingBox.maxY
            if abs(lTop - rTop) > 0.02 { return lTop < rTop }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }

        for obs in sorted {
            guard let value = obs.payloadStringValue, !value.isEmpty else { continue }
            let vb = obs.boundingBox
            let imageBox = CGRect(
                x: cropOrigin.x + vb.minX * cropWidth,
                y: cropOrigin.y + (1.0 - vb.maxY) * cropHeight,
                width: vb.width * cropWidth,
                height: vb.height * cropHeight
            )
            let dedupeKey = "\(obs.symbology.rawValue)|\(value)|\(Int(imageBox.minX.rounded()))|\(Int(imageBox.minY.rounded()))"
            guard seen.insert(dedupeKey).inserted else { continue }

            payloads.append(
                QRCodePayload(
                    payload: value,
                    symbology: obs.symbology.rawValue,
                    imageBoundingBox: imageBox
                )
            )
        }
        return payloads
    }

    // MARK: - Visual Line Ordering, Multi-Column Split & Smart Paragraph Joining

    /// Groups observations that share the same visual line (top-left coordinates) and sorts lines top-to-bottom,
    /// splitting clean two-column layouts (e.g. sidebar + editor) into column reading order.
    static func groupAndSortVisualLines(_ blocks: [OCRTextBlock]) -> [[OCRTextBlock]] {
        guard !blocks.isEmpty else { return [] }

        if let splitX = detectTwoColumnSplitX(blocks) {
            let left = blocks.filter { $0.imageBoundingBox.maxX <= splitX + 12 }
            let right = blocks.filter { $0.imageBoundingBox.minX >= splitX - 12 }
            if left.count >= 4 && right.count >= 4 && (left.count + right.count == blocks.count) {
                return groupSingleColumnVisualLines(left) + groupSingleColumnVisualLines(right)
            }
        }

        return groupSingleColumnVisualLines(blocks)
    }

    private static func detectTwoColumnSplitX(_ blocks: [OCRTextBlock]) -> CGFloat? {
        guard blocks.count >= 10 else { return nil }
        let minX = blocks.map { $0.imageBoundingBox.minX }.min() ?? 0
        let maxX = blocks.map { $0.imageBoundingBox.maxX }.max() ?? 0
        let span = maxX - minX
        guard span > 400 else { return nil }

        // Probe candidate vertical gutter lines between 20% and 70% of horizontal span
        let step: CGFloat = 24
        let startX = minX + span * 0.20
        let endX = minX + span * 0.70
        var bestX: CGFloat?
        var bestClearance: CGFloat = 0

        var x = startX
        while x <= endX {
            var crossed = false
            var leftMax: CGFloat = minX
            var rightMin: CGFloat = maxX
            var leftCount = 0
            var rightCount = 0

            for block in blocks {
                let box = block.imageBoundingBox
                if box.minX < x && box.maxX > x {
                    crossed = true
                    break
                } else if box.maxX <= x {
                    leftCount += 1
                    leftMax = max(leftMax, box.maxX)
                } else {
                    rightCount += 1
                    rightMin = min(rightMin, box.minX)
                }
            }

            if !crossed && leftCount >= 4 && rightCount >= 4 {
                let gutter = rightMin - leftMax
                if gutter >= 48 && gutter > bestClearance {
                    bestClearance = gutter
                    bestX = (leftMax + rightMin) * 0.5
                }
            }
            x += step
        }

        return bestX
    }

    private static func groupSingleColumnVisualLines(_ blocks: [OCRTextBlock]) -> [[OCRTextBlock]] {
        guard !blocks.isEmpty else { return [] }

        let ySorted = blocks.sorted { lhs, rhs in
            let ly = lhs.imageBoundingBox.midY
            let ry = rhs.imageBoundingBox.midY
            if abs(ly - ry) > 1.0 { return ly < ry }
            return lhs.imageBoundingBox.minX < rhs.imageBoundingBox.minX
        }

        var lines: [[OCRTextBlock]] = []
        for block in ySorted {
            if var lastLine = lines.last {
                let refRect = lastLine.reduce(lastLine[0].imageBoundingBox) { $0.union($1.imageBoundingBox) }
                let overlapTop = max(refRect.minY, block.imageBoundingBox.minY)
                let overlapBottom = min(refRect.maxY, block.imageBoundingBox.maxY)
                let verticalOverlap = max(0, overlapBottom - overlapTop)
                let minHeight = max(1.0, min(refRect.height, block.imageBoundingBox.height))
                let centerDelta = abs(refRect.midY - block.imageBoundingBox.midY)

                if verticalOverlap >= minHeight * 0.45 || centerDelta <= minHeight * 0.40 {
                    lastLine.append(block)
                    lines[lines.count - 1] = lastLine
                    continue
                }
            }
            lines.append([block])
        }

        return lines.map { line in
            line.sorted { $0.imageBoundingBox.minX < $1.imageBoundingBox.minX }
        }
    }

    /// Assembles visual lines into final string, optionally merging soft line wraps while preserving true paragraph breaks.
    static func assembleText(from visualLines: [[OCRTextBlock]], removeLineBreaks: Bool) -> String {
        guard !visualLines.isEmpty else { return "" }

        struct VisualLine {
            let text: String
            let boundingBox: CGRect
        }

        let mergedLines: [VisualLine] = visualLines.compactMap { lineBlocks in
            guard let first = lineBlocks.first else { return nil }
            let box = lineBlocks.dropFirst().reduce(first.imageBoundingBox) { $0.union($1.imageBoundingBox) }
            let text = lineBlocks.map(\.text).joined(separator: " ")
            return VisualLine(text: text, boundingBox: box)
        }

        guard !mergedLines.isEmpty else { return "" }
        if !removeLineBreaks {
            return mergedLines.map(\.text).joined(separator: "\n")
        }

        var output = mergedLines[0].text
        for i in 1..<mergedLines.count {
            let prev = mergedLines[i - 1]
            let curr = mergedLines[i]

            let refHeight = max(1.0, min(prev.boundingBox.height, curr.boundingBox.height))
            let verticalGap = curr.boundingBox.minY - prev.boundingBox.maxY

            // True paragraph break: large vertical spacing or explicit list item start.
            let isLargeVerticalGap = verticalGap > refHeight * 0.85
            let isListItem = Self.looksLikeListItem(curr.text)

            if isLargeVerticalGap {
                output += "\n\n" + curr.text
            } else if isListItem {
                output += "\n" + curr.text
            } else if prev.text.hasSuffix("-"),
                      let firstScalar = curr.text.unicodeScalars.first,
                      CharacterSet.lowercaseLetters.contains(firstScalar),
                      !prev.text.hasSuffix(" -") {
                // Rejoin hyphenated word wrap cleanly.
                output.removeLast()
                output += curr.text
            } else if Self.shouldOmitJoinSpace(previous: prev.text, next: curr.text) {
                output += curr.text
            } else {
                output += " " + curr.text
            }
        }
        return output
    }

    private static func looksLikeListItem(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("•") || trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("– ") || trimmed.hasPrefix("— ") {
            return true
        }
        // Matches numbered list markers like "1. " or "2) "
        if let dotIdx = trimmed.firstIndex(where: { $0 == "." || $0 == ")" }) {
            let prefix = trimmed[..<dotIdx]
            let afterIdx = trimmed.index(after: dotIdx)
            if !prefix.isEmpty, prefix.count <= 3, prefix.allSatisfy(\.isNumber),
               afterIdx < trimmed.endIndex, trimmed[afterIdx] == " " {
                return true
            }
        }
        return false
    }

    /// Avoid inserting extra ASCII spaces when joining CJK characters across wrapped lines.
    private static func shouldOmitJoinSpace(previous: String, next: String) -> Bool {
        guard let lastScalar = previous.unicodeScalars.last,
              let firstScalar = next.unicodeScalars.first else {
            return false
        }
        return isCJKScalar(lastScalar) && isCJKScalar(firstScalar)
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F, // CJK Symbols and Punctuation
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0x3400...0x4DBF, // CJK Extension A
             0xFF00...0xFFEF: // Halfwidth and Fullwidth Forms
            return true
        default:
            return false
        }
    }
}
