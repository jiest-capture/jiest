import CoreGraphics
import Foundation
import Vision

/// Production Apple Vision OCR & QR/barcode recognition service (`SPEC §7`).
struct VisionOCRService: OCRServicing {
    /// Common barcode symbologies prioritized with `.qr` first.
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

    func recognizeText(
        in image: CGImage,
        regionOfInterest: CGRect?,
        primaryLanguage: String,
        removeLineBreaks: Bool,
        detectQRCodes: Bool
    ) async throws -> OCRResult {
        try await Task.detached(priority: .userInitiated) {
            try Self.performRecognitionSync(
                in: image,
                regionOfInterest: regionOfInterest,
                primaryLanguage: primaryLanguage,
                removeLineBreaks: removeLineBreaks,
                detectQRCodes: detectQRCodes
            )
        }.value
    }

    func detectQRCodes(
        in image: CGImage,
        regionOfInterest: CGRect?
    ) async throws -> [QRCodePayload] {
        try await Task.detached(priority: .userInitiated) {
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
        try await Task.detached(priority: .userInitiated) {
            try SensitiveEntityScanner.scan(
                in: image,
                config: config,
                primaryLanguage: primaryLanguage
            )
        }.value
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
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        do {
            let langs = try request.supportedRecognitionLanguages()
            return langs.isEmpty ? ["en-US"] : langs
        } catch {
            BSLog.tools.error("Failed to query Vision OCR supported languages: \(error.localizedDescription, privacy: .public)")
            return ["en-US"]
        }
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
            detectQRCodes: false
        )
        return result.blocks.map(\.imageBoundingBox)
    }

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

    private static func configureLanguage(on request: VNRecognizeTextRequest, primaryLanguage: String) -> [String] {
        let trimmed = primaryLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let supported = querySupportedLanguages()

        if trimmed.isEmpty || lower == "auto" || lower == "automatic" {
            request.automaticallyDetectsLanguage = true
            return supported
        }

        // Match exact BCP-47 code or language prefix against Vision's supported list.
        let matched = supported.first { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
            ?? supported.first { $0.lowercased().hasPrefix(lower + "-") || lower.hasPrefix($0.lowercased() + "-") }

        if let matched {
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

    private static func performRecognitionSync(
        in image: CGImage,
        regionOfInterest: CGRect?,
        primaryLanguage: String,
        removeLineBreaks: Bool,
        detectQRCodes: Bool
    ) throws -> OCRResult {
        guard let prepared = prepareTargetImage(image, regionOfInterest: regionOfInterest) else {
            return OCRResult(fullText: "", blocks: [], qrCodes: [], languages: [])
        }

        let textRequest = VNRecognizeTextRequest()
        textRequest.recognitionLevel = .accurate
        textRequest.usesLanguageCorrection = true
        let configuredLanguages = configureLanguage(on: textRequest, primaryLanguage: primaryLanguage)

        var requests: [VNRequest] = [textRequest]
        var barcodeRequest: VNDetectBarcodesRequest?
        if detectQRCodes {
            let bReq = makeBarcodeRequest()
            barcodeRequest = bReq
            requests.append(bReq)
        }

        let handler = VNImageRequestHandler(cgImage: prepared.targetImage, orientation: .up, options: [:])
        do {
            try handler.perform(requests)
        } catch {
            throw JiestError.ocrFailed(error.localizedDescription)
        }

        let cropWidth = CGFloat(prepared.targetImage.width)
        let cropHeight = CGFloat(prepared.targetImage.height)
        let fullWidth = prepared.fullSize.width
        let fullHeight = prepared.fullSize.height
        let origin = prepared.cropOrigin

        var rawBlocks: [OCRTextBlock] = []
        if let observations = textRequest.results {
            rawBlocks.reserveCapacity(observations.count)
            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }

                let vb = observation.boundingBox // normalized bottom-left inside prepared.targetImage
                let imageBox = CGRect(
                    x: origin.x + vb.minX * cropWidth,
                    y: origin.y + (1.0 - vb.maxY) * cropHeight,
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
                cropOrigin: origin,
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

    private static func performBarcodeDetectionSync(
        in image: CGImage,
        regionOfInterest: CGRect?
    ) throws -> [QRCodePayload] {
        guard let prepared = prepareTargetImage(image, regionOfInterest: regionOfInterest) else {
            return []
        }

        let barcodeRequest = makeBarcodeRequest()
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

    private static func makeBarcodeRequest() -> VNDetectBarcodesRequest {
        let request = VNDetectBarcodesRequest()
        let supported = (try? request.supportedSymbologies()) ?? []
        let filtered = defaultBarcodeSymbologies.filter { supported.contains($0) }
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

    // MARK: - Visual Line Ordering & Smart Paragraph Joining

    /// Groups observations that share the same visual line (top-left coordinates) and sorts lines top-to-bottom, items left-to-right.
    static func groupAndSortVisualLines(_ blocks: [OCRTextBlock]) -> [[OCRTextBlock]] {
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
