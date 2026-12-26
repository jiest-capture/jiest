import CoreGraphics
import Foundation
import Vision

/// High-precision sensitive entity scanner combining Apple Vision substring-level bounding boxes
/// (`VNRecognizedText.boundingBox(for:)`) and `VNDetectFaceRectanglesRequest` for one-click Auto-Redaction.
public enum SensitiveEntityScanner {
    private struct CompiledRule: Sendable {
        let kind: SensitiveEntityKind
        let regex: NSRegularExpression
        let requiresLuhn: Bool
    }

    private static let compiledRules: [CompiledRule] = {
        let specs: [(SensitiveEntityKind, String, NSRegularExpression.Options, Bool)] = [
            // JWT tokens (3 dot-separated base64url segments starting with eyJ)
            (.jwt, #"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#, [], false),
            // Database connection strings with embedded credentials
            (.apiKey, #"(?:postgres(?:ql)?|mysql|mongodb(?:\+srv)?|redis|amqp)://[^:\s/@]+:[^@\s]+@[^\s]+"#, [.caseInsensitive], false),
            // High-confidence API keys / secrets / Bearer tokens (including general sk-xxxx keys while excluding OpenSSH FIDO/SK algorithm identifiers)
            (.apiKey, #"\b(?:AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-(?!ssh-|ecdsa-)[A-Za-z0-9_-]{4,}|xox[baprs]-[A-Za-z0-9-]{10,}|(?:sk|pk)_(?:live|test)_[A-Za-z0-9]{16,}|AIza[0-9A-Za-z_-]{30,})\b"#, [], false),
            (.apiKey, #"\bBearer\s+(?!\[REDACTED_)[A-Za-z0-9._~+/=-]{16,}"#, [.caseInsensitive], false),
            // Explicit password / secret / token key-value assignments
            (.apiKey, #"\b(?:aws_secret_access_key|password|passwd|pwd|secret|api[_-]?key|access[_-]?token|refresh[_-]?token)\s*[:=]\s*['"]?(?!\[REDACTED_)[^\s'",;]{4,}['"]?"#, [.caseInsensitive], false),
            // Email addresses
            (.email, #"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b"#, [], false),
            // IPv4 addresses
            (.ipv4, #"\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\b"#, [], false),
            // IPv6 addresses (standard multi-group form)
            (.ipv6, #"\b(?:[0-9A-Fa-f]{1,4}:){3,7}[0-9A-Fa-f]{1,4}\b"#, [], false),
            // Mainland China Resident ID: 6 digits + YYYYMMDD birthday + 4 digits.
            // Boundaries are start / non-digit and non-digit / end, so a label glued to the number still matches.
            (.idCard, #"(?<!\d)\d{6}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{4}(?!\d)"#, [], false),
            // US SSN
            (.idCard, #"\b(?!000|666|9\d{2})\d{3}-(?!00)\d{2}-(?!0000)\d{4}\b"#, [], false),
            // Credit / debit card numbers (non-backtracking pattern + Luhn checksum)
            (.creditCard, #"(?<!\d)\d(?:[ -]?\d){12,18}(?!\d)"#, [], true),
            // Mainland China mobile: (start or non-digit) + 1[3-9] + 9 digits + (non-digit or end)
            (.phone, #"(?<!\d)1[3456789]\d{9}(?!\d)"#, [], false),
            // Birthdays / explicit calendar dates: YYYY-MM-DD, YYYY/MM/DD, YYYY.MM.DD, YYYY年M月D日
            (.birthday, #"(?<!\d)(?:19\d{2}|20\d{2})([-/.])(?:1[0-2]|0?[1-9])\1(?:3[01]|[12]\d|0?[1-9])(?!\d)(?!\.\d)"#, [], false),
            (.birthday, #"(?<!\d)(?:19\d{2}|20\d{2})年(?:1[0-2]|0?[1-9])月(?:3[01]|[12]\d|0?[1-9])(?!\d)[日号]?"#, [], false),
        ]

        return specs.compactMap { kind, pattern, options, luhn in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
                return nil
            }
            return CompiledRule(kind: kind, regex: regex, requiresLuhn: luhn)
        }
    }()

    private static func compileCustomRules(
        customRegexPatterns: [String],
        customKeywords: [String]
    ) -> [CompiledRule] {
        var rules: [CompiledRule] = []
        rules.reserveCapacity(customRegexPatterns.count + customKeywords.count)

        for rawPattern in customRegexPatterns {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let regex = try? NSRegularExpression(pattern: trimmed, options: []) else {
                continue
            }
            rules.append(CompiledRule(kind: .apiKey, regex: regex, requiresLuhn: false))
        }

        for rawKeyword in customKeywords {
            let trimmed = rawKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: trimmed)
            guard let regex = try? NSRegularExpression(pattern: escaped, options: [.caseInsensitive]) else {
                continue
            }
            rules.append(CompiledRule(kind: .apiKey, regex: regex, requiresLuhn: false))
        }

        return rules
    }

    private static let supportedRecognitionLanguages: [String] = {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = .accurate
        return (try? request.supportedRecognitionLanguages()) ?? ["en-US", "zh-Hans", "zh-Hant"]
    }()

    private static func matchSupportedLanguage(_ candidate: String, in supported: [String]) -> String? {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if let exact = supported.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return exact
        }
        let prefix = lower.split(separator: "-").first.map(String.init) ?? lower
        return supported.first { lang in
            let l = lang.lowercased()
            return l == prefix || l.hasPrefix(prefix + "-") || lower.hasPrefix(l + "-")
        }
    }

    public static func scan(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String,
        customRegexPatterns: [String] = [],
        customKeywords: [String] = []
    ) throws -> [SensitiveRegion] {
        try scan(
            in: image, config: config, primaryLanguage: primaryLanguage,
            customRegexPatterns: customRegexPatterns, customKeywords: customKeywords, activation: nil
        )
    }

    static func needsAddressRecovery(_ text: String) -> Bool {
        let site = ["园区", "工业园", "产业园", "基地", "厂房", "仓库", "车间"].contains(where: text.contains)
        let regional = text.contains(where: { "省市县镇乡村址".contains($0) })
        let numbered = text.contains(where: { $0.isNumber })
        if !regional && numbered && (site || text.hasSuffix("号") || text.hasSuffix("室")) {
            return true
        }
        return regional && (text.hasSuffix("村") || text.hasSuffix("组") ||
            (site && (text.hasSuffix("）") || text.hasSuffix(")") || text.hasSuffix("厂房"))))
    }

    static func mixedScriptCandidate(_ text: String) -> Bool {
        text.contains(where: { $0.isNumber }) && !text.contains(where: isHan)
            && text.contains(where: { !$0.isASCII && $0.isLetter })
            && text.contains(where: { $0.isPunctuation || $0.isSymbol })
    }

    // Automatic script detection can lose a CJK row or decode it in another script.
    // Recheck in full-image coordinates to preserve Vision's substring boxes.
    static func recoveringAddressRows(
        _ rows: [VNRecognizedTextObservation], in image: CGImage
    ) -> [VNRecognizedTextObservation] {
        var anchors: [CGRect] = []
        var ambiguous: [Int] = []
        var hasChinese = false
        for (index, row) in rows.enumerated() {
            guard let text = row.topCandidates(1).first?.string else { continue }
            if needsAddressRecovery(text) { anchors.append(row.boundingBox) }
            if text.contains(where: isHan) {
                hasChinese = true
            } else if mixedScriptCandidate(text) {
                ambiguous.append(index)
            }
        }
        guard hasChinese, !anchors.isEmpty || !ambiguous.isEmpty, !Task.isCancelled,
              let chinese = matchSupportedLanguage("zh-Hans", in: supportedRecognitionLanguages) else { return rows }
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = false
        request.recognitionLanguages = [chinese, "en-US"]
        do {
            try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]).perform([request])
        } catch {
            return rows
        }
        let aspect = CGFloat(image.width) / CGFloat(image.height)
        var result = rows
        for row in request.results ?? [] {
            let box = row.boundingBox
            guard let text = row.topCandidates(1).first?.string else { continue }
            // A replacement needs both a strong address cue and the same physical row.
            if !ambiguous.isEmpty, text.contains(where: { "乡镇村县街路区园".contains($0) }),
               text.contains("地址") || !DetailedAddressRules.ranges(in: text).isEmpty,
               let i = ambiguous.first(where: { index in
                   let original = rows[index].boundingBox
                   let overlap = box.intersection(original)
                   return !overlap.isNull && overlap.height > 0.6 * max(original.height, box.height)
                       && overlap.width > 0.7 * max(original.width, box.width)
               }) {
                result[i] = row
                ambiguous.removeAll { $0 == i }
                continue
            }
            guard text.contains(where: { "址省市县区镇村街路园厂楼室号仓组".contains($0) }) || needsAddressRecovery(text),
                  anchors.contains(where: { anchor in
                      let h = max(anchor.height, box.height)
                      return h > 0 && (0.55 * h...2.6 * h).contains(abs(box.midY - anchor.midY))
                          && abs(box.minX - anchor.minX) * aspect <= 5 * h
                  }),
                  !result.contains(where: {
                      let overlap = $0.boundingBox.intersection(box)
                      return !overlap.isNull && overlap.height > 0.5 * min(box.height, $0.boundingBox.height)
                          && overlap.width > 0.4 * min(box.width, $0.boundingBox.width)
                  }) else { continue }
            result.append(row)
        }
        return result
    }

    static func scan(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String,
        customRegexPatterns: [String],
        customKeywords: [String],
        activation: ChineseAIActivation?
    ) throws -> [SensitiveRegion] {
        let mask = config.chineseAIMask
        let customRules = compileCustomRules(
            customRegexPatterns: customRegexPatterns,
            customKeywords: customKeywords
        )
        guard (!config.enabledKinds.isEmpty || !customRules.isEmpty || mask != 0),
              image.width >= 3, image.height >= 3 else {
            return []
        }

        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        let wantFaces = config.enabledKinds.contains(.face)
        let wantVisual = config.enabledKinds.contains(.qrAndBarcode) || config.enabledKinds.contains(.officialSeals)
        let wantChatAvatars = config.enabledKinds.contains(.chatAvatars)
        let wantChatNicknames = config.enabledKinds.contains(.chatNicknames)
        let needChatAvatarBoxes = wantChatAvatars || wantChatNicknames
        let textKinds = config.enabledKinds.subtracting([.face, .qrAndBarcode, .officialSeals, .chatAvatars])

        var requests: [VNRequest] = []
        var textRequest: VNRecognizeTextRequest?
        var faceRequest: VNDetectFaceRectanglesRequest?

        if !textKinds.isEmpty || !customRules.isEmpty || mask != 0 {
            let req = VNRecognizeTextRequest()
            req.revision = VNRecognizeTextRequestRevision3
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            // Vision Rev 3 per-line script detection prevents CJK-first decoding from corrupting
            // dark-theme ASCII PEM headers while preserving accurate Chinese address recognition
            // in mixed English/Chinese screenshots regardless of primaryLanguage.
            req.automaticallyDetectsLanguage = true

            let supported = supportedRecognitionLanguages
            let trimmed = primaryLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            var langs: [String] = []
            if !trimmed.isEmpty, lower != "auto", lower != "automatic",
               let matched = matchSupportedLanguage(trimmed, in: supported) {
                langs.append(matched)
            }
            if !langs.contains(where: { $0.lowercased() == "en-us" }),
               let en = matchSupportedLanguage("en-US", in: supported) {
                langs.append(en)
            }
            if (mask != 0 || textKinds.contains(.address)
                || textKinds.contains(.chatNicknames)
                || textKinds.contains(.chatMentions)),
               !langs.contains(where: { $0.lowercased().hasPrefix("zh") }),
               let zh = matchSupportedLanguage("zh-Hans", in: supported) {
                langs.append(zh)
            }
            if !langs.isEmpty {
                req.recognitionLanguages = langs
            }
            textRequest = req
            requests.append(req)
        }

        if wantFaces {
            let req = VNDetectFaceRectanglesRequest()
            faceRequest = req
            requests.append(req)
        }

        if !requests.isEmpty {
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
            do {
                try handler.perform(requests)
            } catch {
                throw JiestError.ocrFailed(error.localizedDescription)
            }
        }

        var results: [SensitiveRegion] = []
        var kernelRegions: [SensitiveRegion] = []
        var avatars = needChatAvatarBoxes ? detectChatAvatarRegions(in: image) : []
        if !avatars.isEmpty {
            avatars += clippedChatAvatars(in: image, detected: avatars)
        }
        if wantChatAvatars {
            results.append(contentsOf: avatars)
        }

        if let original = textRequest?.results {
            let addressEnabled = textKinds.contains(.address) || (mask & 4 != 0)
            let observations = addressEnabled ? recoveringAddressRows(original, in: image) : original
            let activeRules = compiledRules.filter { textKinds.contains($0.kind) } + customRules
            var ocrLines: [OCRTextLine] = []
            ocrLines.reserveCapacity(observations.count)
            var extendedResults: [SensitiveRegion] = []
            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let text = candidate.string
                guard !text.isEmpty else { continue }
                ocrLines.append(OCRTextLine(text: text, candidate: candidate, observation: observation))
                let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)

                for rule in activeRules {
                    let matches = rule.regex.matches(in: text, options: [], range: nsRange)
                    for match in matches {
                        guard let swiftRange = Range(match.range, in: text) else { continue }
                        let matchedString = String(text[swiftRange])

                        if rule.requiresLuhn && !passesLuhnCheck(matchedString) {
                            continue
                        }
                        if rule.kind == .idCard && matchedString.count == 18 && !isValidIDCardBirthday(matchedString) {
                            continue
                        }
                        if rule.kind == .birthday && !isValidBirthdayDate(matchedString) {
                            continue
                        }
                        if rule.kind == .email && isOpenSSHAlgorithmIdentifier(matchedString) {
                            continue
                        }

                        let normBox: CGRect
                        if let subBox = try? candidate.boundingBox(for: swiftRange) {
                            normBox = subBox.boundingBox
                        } else {
                            normBox = observation.boundingBox
                        }

                        let pixelBox = pixelBox(fromNormalized: normBox, imageWidth: imageWidth, imageHeight: imageHeight)

                        guard pixelBox.width >= 4, pixelBox.height >= 4 else { continue }

                        results.append(
                            SensitiveRegion(
                                kind: rule.kind,
                                imageBoundingBox: pixelBox.integral,
                                matchedPreview: maskPreview(matchedString),
                                confidence: candidate.confidence
                            )
                        )
                    }
                }

                // Extended opt-in text matchers (only execute when at least one of their kinds is enabled)
                let extendedHits =
                    matchDevWebEntities(in: text, enabledKinds: textKinds)
                    + matchFinanceCryptoEntities(in: text, enabledKinds: textKinds)
                    + matchGlobalPIIEntities(in: text, enabledKinds: textKinds)
                    + matchTravelLogisticsEntities(in: text, enabledKinds: textKinds)

                for hit in extendedHits {
                    let normBox: CGRect
                    if let subBox = try? candidate.boundingBox(for: hit.range) {
                        normBox = subBox.boundingBox
                    } else {
                        normBox = observation.boundingBox
                    }

                    let pixelBox = pixelBox(fromNormalized: normBox, imageWidth: imageWidth, imageHeight: imageHeight)
                    guard pixelBox.width >= 4, pixelBox.height >= 4 else { continue }

                    extendedResults.append(
                        SensitiveRegion(
                            kind: hit.kind,
                            imageBoundingBox: pixelBox.integral,
                            matchedPreview: maskPreview(hit.match),
                            confidence: candidate.confidence
                        )
                    )
                }
            }

            appendStructuredRegions(
                &results,
                lines: ocrLines,
                in: image,
                enabledKinds: textKinds,
                imageWidth: imageWidth,
                imageHeight: imageHeight
            )

            results.append(contentsOf: extendedResults)

            if config.useRustPresidioKernel || mask != 0, !ocrLines.isEmpty,
               let request = PresidioEntityMapper.request(
                   enabledKinds: config.useRustPresidioKernel ? textKinds : [],
                   customKeywords: config.useRustPresidioKernel ? customKeywords : [],
                   chineseAIMask: mask
               ) {
                // ICU rules stay in Swift. Lookarounds and backreferences are not Rust regex syntax.
                try Task.checkCancellation()
                let kernel = try PresidioKernelEngine.shared
                try activation?.validate(mask, using: kernel)
                do {
                    kernelRegions = try rustRegions(
                        kernel: kernel, lines: ocrLines, request: request, imageWidth: imageWidth, imageHeight: imageHeight
                    )
                } catch {
                    // The capture coordinator blocks automatic outputs on a failed scan.
                    try activation?.validate(mask)
                    throw JiestError.ocrFailed(L10n.tr("redact.rust_failed"))
                }
            }

            if wantChatNicknames || textKinds.contains(.chatMentions) {
                results.append(contentsOf: chatTextRegions(
                    lines: ocrLines, avatarBoxes: avatars.map(\.imageBoundingBox),
                    enabledKinds: textKinds, image: image
                ))
            }
        }

        if let faces = faceRequest?.results {
            for face in faces {
                let vb = face.boundingBox
                let rawBox = CGRect(
                    x: vb.minX * imageWidth,
                    y: (1.0 - vb.maxY) * imageHeight,
                    width: vb.width * imageWidth,
                    height: vb.height * imageHeight
                )
                let padX = rawBox.width * 0.08
                let padY = rawBox.height * 0.08
                let padded = rawBox.insetBy(dx: -padX, dy: -padY)
                    .intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
                guard padded.width >= 8, padded.height >= 8 else { continue }
                results.append(
                    SensitiveRegion(
                        kind: .face,
                        imageBoundingBox: padded.integral,
                        matchedPreview: nil,
                        confidence: face.confidence
                    )
                )
            }
        }

        if wantVisual {
            results.append(
                contentsOf: detectVisualSensitiveRegions(in: image, enabledKinds: config.enabledKinds)
            )
        }

        return mergingKernelRegions(kernelRegions, into: deduplicate(results))
    }

    // MARK: - Helpers

    /// Text-only scanner for unit testing & validation, optionally augmented by the local Rust Presidio kernel.
    public static func matchTextEntities(
        in text: String,
        enabledKinds: Set<SensitiveEntityKind>,
        customRegexPatterns: [String] = [],
        customKeywords: [String] = [],
        useRustPresidioKernel: Bool = false,
        chineseAIMask: UInt8 = 0
    ) -> [(kind: SensitiveEntityKind, match: String)] {
        let customRules = compileCustomRules(
            customRegexPatterns: customRegexPatterns,
            customKeywords: customKeywords
        )
        let activeRules = compiledRules.filter { enabledKinds.contains($0.kind) } + customRules
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var hits: [(SensitiveEntityKind, String)] = []
        for rule in activeRules {
            for match in rule.regex.matches(in: text, options: [], range: nsRange) {
                guard let range = Range(match.range, in: text) else { continue }
                let str = String(text[range])
                if rule.requiresLuhn && !passesLuhnCheck(str) { continue }
                if rule.kind == .idCard && str.count == 18 && !isValidIDCardBirthday(str) { continue }
                if rule.kind == .birthday && !isValidBirthdayDate(str) { continue }
                if rule.kind == .email && isOpenSSHAlgorithmIdentifier(str) { continue }
                hits.append((rule.kind, str))
            }
        }
        if enabledKinds.contains(.cardSecurityCode) {
            for range in cardSecurityCodeRanges(in: text) {
                hits.append((.cardSecurityCode, String(text[range])))
            }
        }
        if enabledKinds.contains(.address) {
            for range in addressRanges(in: text) {
                hits.append((.address, String(text[range])))
            }
        }
        if enabledKinds.contains(.privateKey) {
            for range in privateKeyRanges(in: text) {
                let line = String(text[range])
                guard !line.isEmpty else { continue }
                hits.append((.privateKey, line))
            }
        }
        for hit in matchDevWebEntities(in: text, enabledKinds: enabledKinds) {
            hits.append((hit.kind, hit.match))
        }
        for hit in matchFinanceCryptoEntities(in: text, enabledKinds: enabledKinds) {
            hits.append((hit.kind, hit.match))
        }
        for hit in matchGlobalPIIEntities(in: text, enabledKinds: enabledKinds) {
            hits.append((hit.kind, hit.match))
        }
        for hit in matchTravelLogisticsEntities(in: text, enabledKinds: enabledKinds) {
            hits.append((hit.kind, hit.match))
        }
        for hit in matchChatTextEntities(in: text, enabledKinds: enabledKinds) {
            hits.append((hit.kind, hit.match))
        }

        if useRustPresidioKernel || chineseAIMask != 0,
           let request = PresidioEntityMapper.request(
               text: text, enabledKinds: useRustPresidioKernel ? enabledKinds : [],
               customKeywords: useRustPresidioKernel ? customKeywords : [], chineseAIMask: chineseAIMask
           ),
           let results = try? PresidioKernelEngine.shared.analyze(request) {
            let scalars = text.unicodeScalars
            let count = scalars.count
            for result in results {
                guard let kind = request.enabledKind(for: result.entityType),
                      result.start >= 0, result.end <= count, result.end > result.start else { continue }
                let lower = scalars.index(scalars.startIndex, offsetBy: result.start)
                let upper = scalars.index(lower, offsetBy: result.end - result.start)
                let value = String(scalars[lower..<upper])
                if !hits.contains(where: { $0.0 == kind && $0.1 == value }) {
                    hits.append((kind, value))
                }
            }
        }
        return hits
    }

    private static func rustRegions(
        kernel: PresidioKernelEngine, lines: [OCRTextLine], request: PresidioAnalyzeRequest,
        imageWidth: CGFloat, imageHeight: CGFloat
    ) throws -> [SensitiveRegion] {
        let inputs = lines.map { line in
            PresidioOcrLineInput(
                text: line.text,
                rect: rawPixelBox(fromNormalized: line.box, imageWidth: imageWidth, imageHeight: imageHeight),
                confidence: line.candidate.confidence
            )
        }
        func subBox(_ index: Int, _ range: Range<String.Index>) -> CGRect? {
            guard let box = lines[index].subBox(for: range) else { return nil }
            return rawPixelBox(fromNormalized: box, imageWidth: imageWidth, imageHeight: imageHeight)
        }
        let regions = try kernel.regions(in: inputs, request: request, subBox: subBox, chineseSubBox: { index, range, kind in
            let input = inputs[index]
            let line = CGRect(x: input.left, y: input.top, width: input.width, height: input.height)
            return chineseProjection(in: input.text, range: range, kind: kind, line: line) {
                subBox(index, $0)
            }
        })
        let bounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        return try regions.map { region in
            let box = paddedTextBox(region.imageBoundingBox, kind: region.kind, bounds: bounds)
            guard !box.isEmpty else { throw PresidioKernelError.invalidRegion }
            return SensitiveRegion(kind: region.kind, imageBoundingBox: box, confidence: region.confidence)
        }
    }

    private static func paddedTextBox(_ rect: CGRect, kind: SensitiveEntityKind, bounds: CGRect) -> CGRect {
        // Vision substring boxes can clip edge glyphs, especially at Retina scales.
        let height = kind == .address || kind.group == .chineseAI ? rect.height : 0
        let dx = max(3, min(12, height * 0.15))
        let dy = max(2, min(8, height * 0.08))
        return rect.insetBy(dx: -dx, dy: -dy).integral.intersection(bounds)
    }

    static func chineseProjection(
        in text: String, range: Range<String.Index>, kind: SensitiveEntityKind, line: CGRect,
        subBox: (Range<String.Index>) -> CGRect?
    ) -> CGRect? {
        guard !range.isEmpty, !line.isEmpty else { return nil }
        var lower = range.lowerBound
        var upper = range.upperBound
        if kind == .chinesePerson {
            // Vision may transcribe a name separator as a bullet and NER may split the name there.
            func linksName(at index: String.Index) -> Bool {
                guard index > text.startIndex, index < text.endIndex, "·•・‧".contains(text[index]) else { return false }
                let after = text.index(after: index)
                return after < text.endIndex
                    && text[text.index(before: index)].unicodeScalars.first?.properties.isIdeographic == true
                    && text[after].unicodeScalars.first?.properties.isIdeographic == true
            }
            if lower > text.startIndex, linksName(at: text.index(before: lower)) { lower = text.index(before: lower) }
            if linksName(at: upper) { upper = text.index(after: upper) }
        }

        // A wrapped span can start or end in a single narrow digit. Use the observation's own edge.
        let startsLine = text[..<lower].allSatisfy(\.isWhitespace)
        let endsLine = text[upper...].allSatisfy(\.isWhitespace)
        if startsLine && endsLine { return line }
        guard var box = subBox(lower..<upper), !box.isEmpty, !box.intersection(line).isEmpty else { return nil }

        // For short spans double-check both glyphs instead of inferring widths from character counts.
        let second = text.index(after: lower)
        if second < upper, text[lower..<upper].count <= 5 {
            for edge in [lower..<second, text.index(before: upper)..<upper] {
                if let glyph = subBox(edge), !glyph.intersection(line).isEmpty, glyph.width <= 1.6 * line.height,
                   glyph.intersects(box.insetBy(dx: -line.height, dy: 0)) {
                    box = box.union(glyph)
                }
            }
        }
        let left = startsLine ? min(line.minX, box.minX) : box.minX
        let right = endsLine ? max(line.maxX, box.maxX) : box.maxX
        let top = min(line.minY, box.minY)
        let bottom = max(line.maxY, box.maxY)
        let rect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        if rect.width < 4, second == upper, text[lower].isNumber, line.width >= 4 {
            let x = max(line.minX, min(rect.midX - 2, line.maxX - 4))
            return rect.union(CGRect(x: x, y: top, width: 4, height: rect.height))
        }
        return rect
    }

    // A shorter native hit must not suppress the extra characters found after normalization.
    static func mergingKernelRegions(_ hits: [SensitiveRegion], into native: [SensitiveRegion]) -> [SensitiveRegion] {
        guard !hits.isEmpty else { return native }
        var regions = native
        for hit in hits {
            let box = hit.imageBoundingBox
            if regions.contains(where: { $0.imageBoundingBox.contains(box) }) { continue }
            let matches = regions.indices.filter { index in
                let region = regions[index]
                let sameAddress = hit.kind == .chineseAddress && region.kind == .address
                guard region.kind == hit.kind || sameAddress else { return false }
                let other = region.imageBoundingBox
                let overlap = box.intersection(other)
                return !overlap.isEmpty && overlap.height >= 0.75 * max(box.height, other.height)
                    && overlap.width >= 0.75 * min(box.width, other.width)
            }
            if let index = matches.first {
                let existing = regions[index]
                let union = matches.reduce(box) { $0.union(regions[$1].imageBoundingBox) }
                let confidence = matches.reduce(hit.confidence) { max($0, regions[$1].confidence) }
                regions[index] = SensitiveRegion(
                    id: existing.id, kind: hit.kind, imageBoundingBox: union, confidence: confidence
                )
                for duplicate in matches.dropFirst().reversed() { regions.remove(at: duplicate) }
            } else {
                regions.append(hit)
            }
        }
        return regions
    }

    /// Masks address spans. Private keys are masked separately so a line-by-line pass can keep the
    /// PEM header intact until the neighboring 64-character lines are visible.
    public static func maskAddresses(in text: String) -> (String, Int) {
        replaceRanges(addressRanges(in: text), in: text, with: "[REDACTED_ADDRESS]")
    }

    public static func maskPrivateKeys(in text: String) -> (String, Int) {
        replaceRanges(privateKeyRanges(in: text), in: text, with: "[REDACTED_KEY]")
    }

    public static func maskCardSecurityCodes(in text: String) -> (String, Int) {
        replaceRanges(cardSecurityCodeRanges(in: text), in: text, with: "[REDACTED_CVV]")
    }

    private struct OCRTextLine {
        let text: String
        let candidate: VNRecognizedText
        let observation: VNRecognizedTextObservation
        /// Normalized box of this line segment (equals the observation box unless a merged
        /// cross-pane Vision row was split into per-column segments).
        let box: CGRect
        /// Character offset of `text` inside `candidate.string`.
        let sourceOffset: Int
        /// `false` for synthetically merged multi-observation PEM marker rows where `candidate` only
        /// covers the first fragment.
        let canSubBox: Bool

        init(
            text: String,
            candidate: VNRecognizedText,
            observation: VNRecognizedTextObservation,
            box: CGRect? = nil,
            sourceOffset: Int = 0,
            canSubBox: Bool = true
        ) {
            self.text = text
            self.candidate = candidate
            self.observation = observation
            self.box = box ?? observation.boundingBox
            self.sourceOffset = sourceOffset
            self.canSubBox = canSubBox
        }

        /// Substring bounding box for a range of `text`, mapped back onto the original candidate string.
        func subBox(for range: Range<String.Index>) -> CGRect? {
            guard canSubBox else { return nil }
            let source = candidate.string
            let lower = sourceOffset + text.distance(from: text.startIndex, to: range.lowerBound)
            let upper = sourceOffset + text.distance(from: text.startIndex, to: range.upperBound)
            guard lower >= 0, upper <= source.count, lower < upper else { return nil }
            let start = source.index(source.startIndex, offsetBy: lower)
            let end = source.index(source.startIndex, offsetBy: upper)
            return (try? candidate.boundingBox(for: start..<end))?.boundingBox
        }
    }

    private static func chatTextRegions(
        lines: [OCRTextLine], avatarBoxes: [CGRect], enabledKinds: Set<SensitiveEntityKind>,
        image: CGImage
    ) -> [SensitiveRegion] {
        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        let bounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let chatLines = lines.map { line in
            ChatOCRLine(
                text: line.text,
                pixelBox: pixelBox(fromNormalized: line.box, imageWidth: imageWidth, imageHeight: imageHeight)
            )
        }
        var matches: [ChatLayoutMatch] = []
        if enabledKinds.contains(.chatNicknames) {
            let bubbles = incomingBubbleCorners(below: chatLines, in: image)
            matches = detectChatNicknamesAndHeaders(
                lines: chatLines, avatarBoxes: avatarBoxes, imageWidth: imageWidth, imageHeight: imageHeight,
                incomingBubbleBoxes: bubbles
            )
        }
        let layoutSenders = Set(matches.compactMap(\.sourceLineIndex))
        for (index, line) in chatLines.enumerated() {
            let hits = matchChatTextEntities(in: line.text, enabledKinds: enabledKinds)
            for hit in hits {
                if hit.kind == .chatNicknames {
                    // A field label followed by a colon is insufficient evidence of a chat.
                    guard !layoutSenders.contains(index),
                          !avatarBoxes.isEmpty || isExplicitChatQuote(line.text) else { continue }
                }
                matches.append(ChatLayoutMatch(
                    kind: hit.kind,
                    pixelBox: proportionalSubBox(for: hit.range, in: line.text, pixelBox: line.pixelBox),
                    preview: hit.match, confidence: lines[index].candidate.confidence,
                    sourceLineIndex: index, rangeInLine: hit.range
                ))
            }
        }

        return matches.compactMap { match in
            var box = match.pixelBox
            if let index = match.sourceLineIndex, let range = match.rangeInLine {
                let line = lines[index]
                if range != line.text.startIndex..<line.text.endIndex,
                   let sub = line.subBox(for: range), !sub.isEmpty {
                    box = pixelBox(fromNormalized: sub, imageWidth: imageWidth, imageHeight: imageHeight)
                }
            }
            // Low-contrast glyphs can extend beyond Vision's box, especially descenders.
            let margin = max(2, box.height * 0.14)
            let extraX = match.kind == .chatMentions ? max(0, margin - 3) : margin
            let rect = box.insetBy(dx: -extraX, dy: -margin).integral.intersection(bounds)
            guard rect.width >= 4, rect.height >= 4 else { return nil }
            return SensitiveRegion(
                kind: match.kind, imageBoundingBox: rect, matchedPreview: maskPreview(match.preview),
                confidence: match.confidence
            )
        }
    }

    private struct SourceLine {
        let text: String
        let range: Range<String.Index>
    }

    private static let addressKeywords: [String] = [
        "自治区", "组团", "大队", "单元", "街道",
        "省", "市", "县", "镇", "乡", "街", "道", "村", "组", "栋", "号"
    ]

    private static let addressBreakers: Set<Character> = [
        "，", "。", "；", ";", ",", ".", "!", "！", "?", "？", "、", "：", ":",
        "（", "）", "(", ")", "【", "】", "[", "]", "《", "》", "“", "”", "\"", "'", "·", "~", "～",
        "|", "｜", "=", "＝", "\t"
    ]

    private static let addressPrefixStops: Set<Character> = [
        "在", "的", "是", "为", "和", "与", "及", "到", "往", "从", "把", "被", "给", "对", "了", "将", "或"
    ]

    private static let addressIntroductions = ["地址", "住址", "寄至", "送至", "发至", "位于", "居住于"]

    private static let addressFields = [
        "姓名", "联系人", "电话", "手机", "邮箱", "收件人", "收货人", "备注", "订单", "邮编", "编号", "地址", "住址",
        "填写", "请输入", "选择"
    ]

    private static let base64Alphabet: Set<Character> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")

    /// Visual homoglyphs that Apple Vision Rev 3's multi-script recognizer occasionally emits
    /// inside random monospace Base64 lines (Cyrillic, Greek, Nordic slashed-zero, fullwidth).
    private static let base64HomoglyphMap: [Character: Character] = [
        // Cyrillic uppercase lookalikes
        "А": "A", "В": "B", "С": "C", "Е": "E", "Н": "H", "І": "I", "Ј": "J",
        "К": "K", "М": "M", "О": "O", "Р": "P", "Ѕ": "S", "Т": "T", "Х": "X", "Ү": "Y",
        // Cyrillic lowercase lookalikes
        "а": "a", "с": "c", "е": "e", "і": "i", "ј": "j", "о": "o", "р": "p",
        "ѕ": "s", "х": "x", "у": "y",
        // Greek uppercase lookalikes
        "Α": "A", "Β": "B", "Ε": "E", "Ζ": "Z", "Η": "H", "Ι": "I", "Κ": "K",
        "Μ": "M", "Ν": "N", "Ο": "O", "Ρ": "P", "Τ": "T", "Χ": "X",
        // Slashed zero & multiplication sign
        "Ø": "0", "ø": "0", "×": "x",
        // Vision Rev 3 Cyrillic/Latin-diacritic lookalikes occasionally emitted in dense Base64
        "З": "3", "з": "3", "ґ": "r", "Ґ": "r",
        // Fullwidth Base64 symbols
        "＋": "+", "／": "/", "＝": "="
    ]

    /// Canonical set of dash-like glyphs that Apple Vision Rev 3 may emit for PEM header/footer dashes
    /// (ASCII hyphen, Unicode dashes, underscore, CJK "一", box-drawing rules, and Japanese Katakana `ー`/`ｰ`).
    private static let pemDashChars: String = "-—–―−－‒‑_一─━ーｰ⎯"

    /// Protected PEM block labels: Private & Encrypted/Protected Keys, CSRs, Certificates,
    /// PKCS#7/CMS bundles, and RFC 4716 SSH2 keys (across RSA, EC, SM2, Ed25519/Ed448, DSA, PGP).
    /// Generic non-SSH `PUBLIC KEY` blocks remain excluded in `nonKeyHeaderRegex`.
    private static let protectedPEMLabelPattern: String =
        #"(?:(?:[A-Za-z0-9._-]+\s+){0,5}PRIVATE\s*KEY(?:\s+BLOCK)?|(?:[A-Za-z0-9._-]+\s+){0,3}(?:ENCRYPTED|PROTECTED)\s+(?:[A-Za-z0-9._-]+\s+){0,2}KEY(?:\s+BLOCK)?|(?:[A-Za-z0-9._-]+\s+){0,4}(?:CERTIFICATE\s*REQUEST|CSR)|(?:(?:TRUSTED|X\.?509|SM2|RSA|EC|ECDSA|ED25519|ED448|DSA|CA|ROOT|INTERMEDIATE|LEAF|CLIENT|SERVER|TLS|SSL)\s+){0,3}CERTIFICATE(?:\s+CHAIN)?|(?:[A-Za-z0-9._-]+\s+){0,2}(?:PKCS\s*#?\s*7|CMS)|SSH2\s+PUBLIC\s*KEY)"#

    private static let privateKeyHeaderRegex: NSRegularExpression = {
        try! NSRegularExpression(
            // Matches protected PEM headers (private/encrypted/protected keys, CSRs, certificates,
            // PKCS7/CMS, PGP private key blocks, RFC 4716 SSH2 keys) including single-dash, spaced-dash,
            // unicode-dash, and Katakana-dash variants even with surrounding prefix/suffix.
            pattern: "(?:[\(pemDashChars)]\\s*)+BEGIN\\s+\(protectedPEMLabelPattern)(?:\\s*[\(pemDashChars)]+)*",
            options: [.caseInsensitive]
        )
    }()

    private static let truncatedPrivateKeyHeaderRegex: NSRegularExpression = {
        try! NSRegularExpression(
            // Handles edge-truncated protected headers like "-BEGIN PRIVATE", "-----BEGIN RSA PRIVATE",
            // "-----BEGIN CERTIFICATE REQ", "-----BEGIN ENCRYPTED", or "---- BEGIN SSH2 PUB".
            pattern: "(?:[\(pemDashChars)]\\s*)+BEGIN\\s+(?:(?:[A-Za-z0-9._-]+\\s+){0,4}(?:PRIVATE(?:\\s+K(?:E(?:Y)?)?)?|(?:ENCRYPTED|PROTECTED)(?:\\s+(?:[A-Za-z0-9._-]+\\s+){0,2}K(?:E(?:Y)?)?)?|(?!ATTRIBUTE\\s)CERT(?:I(?:F(?:I(?:C(?:A(?:T(?:E)?)?)?)?)?)?)?(?:\\s+R(?:E(?:Q(?:U(?:E(?:S(?:T)?)?)?)?)?)?)?)|SSH2(?:\\s+(?:PUBLIC|ENCRYPTED)(?:\\s+(?:PRIVATE|KEY)?)?)?)(?:\\s*[\(pemDashChars)]*)\\s*$",
            options: [.caseInsensitive]
        )
    }()

    private static let privateKeyFooterRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "(?:[\(pemDashChars)]\\s*)+END\\s+\(protectedPEMLabelPattern)(?:\\s*[\(pemDashChars)]+)*",
            options: [.caseInsensitive]
        )
    }()

    private static let truncatedPrivateKeyFooterRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "(?:[\(pemDashChars)]\\s*)+END\\s+(?:(?:[A-Za-z0-9._-]+\\s+){0,4}(?:PRIVATE(?:\\s+K(?:E(?:Y)?)?)?|(?:ENCRYPTED|PROTECTED)(?:\\s+(?:[A-Za-z0-9._-]+\\s+){0,2}K(?:E(?:Y)?)?)?|(?!ATTRIBUTE\\s)CERT(?:I(?:F(?:I(?:C(?:A(?:T(?:E)?)?)?)?)?)?)?(?:\\s+R(?:E(?:Q(?:U(?:E(?:S(?:T)?)?)?)?)?)?)?)|SSH2(?:\\s+(?:PUBLIC|ENCRYPTED)(?:\\s+(?:PRIVATE|KEY)?)?)?)(?:\\s*[\(pemDashChars)]*)\\s*$",
            options: [.caseInsensitive]
        )
    }()

    private static let nonKeyHeaderRegex: NSRegularExpression = {
        try! NSRegularExpression(
            // Generic non-SSH public keys, CRLs, domain parameters, PGP public/message/signature blocks,
            // and attribute certificates remain excluded as non-protected PEM boundaries.
            pattern: "(?:[\(pemDashChars)]\\s*)*BEGIN\\s+(?:(?:(?:RSA|EC|ECDSA|DSA|SM2|ED25519|ED448|X\\.?509|OPENSSH|PKCS[0-9]+)\\s+){0,2}PUBLIC\\s*KEY|(?:[A-Za-z0-9._-]+\\s+){0,3}(?:X\\.?509\\s+CRL|CRL|PARAMETERS|PGP\\s+(?:PUBLIC\\s+KEY\\s+BLOCK|MESSAGE|SIGNATURE|SIGNED\\s+MESSAGE)|ATTRIBUTE\\s+CERTIFICATE))",
            options: [.caseInsensitive]
        )
    }()

    private static let nonKeyFooterRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "(?:[\(pemDashChars)]\\s*)*END\\s+(?:(?:(?:RSA|EC|ECDSA|DSA|SM2|ED25519|ED448|X\\.?509|OPENSSH|PKCS[0-9]+)\\s+){0,2}PUBLIC\\s*KEY|(?:[A-Za-z0-9._-]+\\s+){0,3}(?:X\\.?509\\s+CRL|CRL|PARAMETERS|PGP\\s+(?:PUBLIC\\s+KEY\\s+BLOCK|MESSAGE|SIGNATURE|SIGNED\\s+MESSAGE)|ATTRIBUTE\\s+CERTIFICATE))",
            options: [.caseInsensitive]
        )
    }()

    private static let pemMetadataHeaderRegex: NSRegularExpression = {
        try! NSRegularExpression(
            // Legacy encrypted PEM, RFC 4716 SSH2, & OpenPGP armor header lines below BEGIN.
            pattern: #"^\s*(?:Proc-Type|DEK-Info|Subject|Comment|Version|Hash|Charset|MessageID|Cipher)\s*:"#,
            options: [.caseInsensitive]
        )
    }()

    private static let garbledPEMDividerRegex: NSRegularExpression = {
        try! NSRegularExpression(
            // Clipped/corrupted dashed PEM header like "-----DCULN PALVHIC NCI-----" or "-----DEGINPRLVAIC KEY----".
            pattern: "^.{0,6}?(?:[\(pemDashChars)]\\s*){2,}[A-Za-z0-9][A-Za-z0-9 \\-.]{3,46}[A-Za-z0-9](?:\\s*[\(pemDashChars)]){2,}.{0,6}$",
            options: []
        )
    }()

    private static let splitPEMMarkerFragmentRegex: NSRegularExpression = {
        try! NSRegularExpression(
            // Matches half of a script-split or edge-clipped PEM marker such as "ーーーーーEND",
            // "-----BEGIN", "PRIVATE KEY-----", "CERTIFICATE REQUEST-----", or "SSH2 PUBLIC KEY ----"
            // so clipped-edge probing never redacts it.
            pattern: "^(?:(?:[\(pemDashChars)]\\s*){2,}(?:BEGIN|END)(?:\\s+[A-Z0-9._-]+){0,2}|(?:PRIVATE|PUBLIC|RSA|EC|ECDSA|DSA|SM2|SSH2|OPENSSH|ENCRYPTED|PROTECTED|TRUSTED|NEW|X\\.?509|PGP|PKCS#?7|CMS|CERTIFICATE|REQUEST|CSR|KEY|BLOCK)(?:\\s+[A-Z0-9._-]+){0,3}\\s*(?:[\(pemDashChars)]\\s*){2,})$",
            options: [.caseInsensitive]
        )
    }()

    /// OpenSSH key types (RSA, DSA, Ed25519, Ed448, SM2, ECDSA P-256/P-384/P-521, FIDO/SK, and OpenSSH certs).
    private static let openSSHKeyTypePattern: String =
        #"(?:(?:ssh-rsa|ssh-dss|ssh-ed25519|ssh-ed448|ssh-sm2|ecdsa-sha2-nistp(?:256|384|521)|sk-ssh-ed25519|sk-ecdsa-sha2-nistp256)-cert-v01@openssh\.com|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com|ecdsa-sha2-nistp(?:256|384|521)|ssh-(?:rsa|dss|ed25519|ed448|sm2))"#

    private static let openSSHKeyLineRegex: NSRegularExpression = {
        try! NSRegularExpression(
            // Matches `<key-type> <BASE64_BLOB>` AND Vision-glued `<key-type>AAAA...` (dropped space).
            pattern: "(?<![A-Za-z0-9._@-])(\(openSSHKeyTypePattern))(?:[ \\t]+|(?=AAAA))([^\\s]+)",
            options: []
        )
    }()

    private static let standaloneOpenSSHKeyTypeRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "^\\s*(?:[^\\s]+[ \\t]+)?\(openSSHKeyTypePattern)\\s*$",
            options: []
        )
    }()

    /// Verified Base64 prefixes of OpenSSH wire-format key & certificate blobs (plus OCR-resilient & compatibility forms).
    private static let unanchoredOpenSSHWirePrefixes: [String] = [
        "AAAAB3NzaC1yc2EA",                // ssh-rsa
        "AAAAB3NzaC1kc3MA",                // ssh-dss
        "AAAAC3NzaC1lZDI1NTE5",            // ssh-ed25519
        "AAAAC3NzaC11ZDI1",                // ssh-ed25519 (Vision OCR 'l' -> '1')
        "AAAAC3NzaC1IZDI1",                // ssh-ed25519 (Vision OCR 'l' -> 'I')
        "AAAACXNzaC1lZDQ0",                // ssh-ed448
        "AAAAB3NzaC1zbTI",                 // ssh-sm2
        "AAAAE2VjZHNhLXNoYTItbmlzdHA",     // ecdsa-sha2-nistp{256,384,521}
        "AAAAGnNrLXNzaC1lZDI1NTE5",        // sk-ssh-ed25519@openssh.com (RFC wire length 26)
        "AAAAGnNrLXNzaC1",                 // sk-ssh-ed25519@openssh.com (OCR-resilient)
        "AAAAInNrLXNzaC1lZDI1NTE5",        // sk-ssh-ed25519 compatibility prefix
        "AAAAInNrLXNzaC1",                 // sk-ssh-ed25519 compatibility (OCR-resilient)
        "AAAAInNrLWVjZHNh",                // sk-ecdsa-sha2-nistp256@openssh.com (RFC wire length 34)
        "AAAAH3NrLWVjZHNh",                // sk-ecdsa compatibility prefix
        "AAAAHHNzaC1yc2EtY2VydC12MDE",     // ssh-rsa-cert-v01@openssh.com (RFC wire length 28)
        "AAAAB3NzaC1yc2EtY2VydC12MDE",     // ssh-rsa-cert compatibility prefix
        "AAAAHHNzaC1kc3MtY2VydC12MDE",     // ssh-dss-cert-v01@openssh.com
        "AAAAIHNzaC1lZDI1NTE5LWNlcnQtdjAx",// ssh-ed25519-cert-v01@openssh.com
        "AAAAIHNzaC1",                     // ssh-ed25519-cert (OCR-resilient)
        "AAAAKGVjZHNhLXNoYTItbmlzdHA",     // ecdsa-sha2-nistp*-cert-v01@openssh.com
        "AAAAI3NrLXNzaC1",                 // sk-ssh-ed25519-cert-v01@openssh.com
        "AAAAK3NrLWVjZHNhLXNoYTItbmlzdHA"  // sk-ecdsa-sha2-nistp256-cert-v01@openssh.com
    ]

    private static let puttyFileHeaderRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^\s*PuTTY-User-Key-File-[123]\s*:"#,
            options: [.caseInsensitive]
        )
    }()

    private static let puttyKeySectionHeaderRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^\s*(?:Public-Lines|Private-Lines)\s*:\s*\d*\s*$"#,
            options: [.caseInsensitive]
        )
    }()

    private static let puttyMetadataLineRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^\s*(?:PuTTY-User-Key-File-[123]|Encryption|Comment|Key-Derivation|Argon2-Memory|Argon2-Passes|Argon2-Parallelism)\s*:"#,
            options: [.caseInsensitive]
        )
    }()

    private static let puttySensitiveFieldRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^\s*(?:Private-MAC|Private-Hash|Argon2-Salt)\s*:\s*([^\s'",;]{8,})"#,
            options: [.caseInsensitive]
        )
    }()

    private static let puttySensitiveLabelOnlyRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^\s*(?:Private-MAC|Private-Hash|Argon2-Salt)\s*:?\s*$"#,
            options: [.caseInsensitive]
        )
    }()

    private static let pureHexLineRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"^[0-9A-Fa-f]{8,}$"#, options: [])
    }()

    private static let protectedKeyOrCertHeadingRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?:私钥|私鑰|证书签名请求|證書簽名請求|憑證簽署要求|证书请求|憑證要求|数字证书|數字證書|數位憑證|证书|證書|憑證|加密密钥|加密金鑰|受保护密钥|受保護金鑰|国密密钥|國密金鑰|ssh2?\s*(?:密钥|金鑰|公钥|公鑰|私钥|私鑰)|(?:rsa|ec|ecdsa|sm2|ed25519|ed448|dsa)\s*(?:私钥|私鑰|密钥|金鑰|证书|憑證)|\b(?:private[\s_-]*key|encrypted[\s_-]*(?:private[\s_-]*)?key|protected[\s_-]*(?:private[\s_-]*)?key|certificate[\s_-]*(?:signing[\s_-]*)?request|certificates?|certs?|csr|ssh2?[\s_-]*(?:public[\s_-]*|private[\s_-]*|encrypted[\s_-]*)?(?:keys?|certs?|certificate)|openssh|authorized_keys|putty|(?:rsa|ec|ecdsa|ed25519|ed448|sm2|dsa|x\.?509|pkcs#?(?:1|7|8|10|12)|pem)[\s_-]+(?:private[\s_-]*|encrypted[\s_-]*|protected[\s_-]*)?(?:keys?|certs?|certificate|csr))\b)"#,
            options: [.caseInsensitive]
        )
    }()

    private static let normalUIKeywords: Set<String> = [
        "private", "public", "key", "keys", "keyfile", "certificate", "cert", "csr", "request",
        "signature", "fingerprint", "algorithm", "format", "token", "secret",
        "copy", "copied", "paste", "download", "downloaded", "upload", "uploaded", "save", "saved",
        "changes", "cancel", "close", "delete", "deleted", "remove", "clear", "reset", "submit",
        "click", "confirm", "create", "created", "generate", "generated", "regenerate", "export",
        "import", "share", "decrypt", "encrypt", "passphrase", "password", "status", "ready",
        "loading", "success", "valid", "invalid", "expires", "expired", "issuer", "subject",
        "edit", "view", "show", "hide", "open", "print", "settings", "options", "help", "info",
        "details", "back", "next", "done", "okay", "apply", "retry", "continue", "refresh",
        "reload", "warning", "error", "enable", "disable", "toggle", "select", "search", "filter",
        "update", "updated", "upgrade", "install", "login", "logout", "sign", "verify", "revoke",
        "decode", "encode", "backup", "restore", "replace", "dismiss", "finish", "previous",
        "expand", "collapse", "preview", "clipboard"
    ]

    private static let metadataBadgeRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^(?:(?:RSA|DSA|EC|ECDSA|ED25519|ED448|X25519|X448|SM2|SM3|SM4|PKCS#?(?:1|5|7|8|10|12)?|SHA(?:256|384|512)?|MD5|AES|DES|3DES|HMAC|TLS|SSL|SSH2?|OPENSSH|PUTTY|PGP|GPG|X\.?509|CSR|CRT|CER|PFX|P12|PPK|CMS|PEM|DER|ASN\.?1|JWK|JWT|UTF|ASCII|BASE64|PBE|PBES2|PBKDF2|SCRYPT|ARGON2(?:ID|I|D)?|CBC|GCM|CTR|NIST|SECP|PRIME|P-?(?:256|384|521)|RFC)(?:[-#\s/][A-Za-z0-9.#_-]{1,16})?|\d{1,5}\s*[- ]?(?:bits?|bytes?|kb|mb|lines?|chars?)|v\d+(?:\.\d+){1,3})$"#,
            options: [.caseInsensitive]
        )
    }()

    private static func appendStructuredRegions(
        _ results: inout [SensitiveRegion],
        lines: [OCRTextLine],
        in image: CGImage,
        enabledKinds: Set<SensitiveEntityKind>,
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) {
        let wantAddress = enabledKinds.contains(.address)
        let wantPrivateKey = enabledKinds.contains(.privateKey)
        let wantCardSecurityCode = enabledKinds.contains(.cardSecurityCode)
        guard wantAddress || wantPrivateKey || wantCardSecurityCode, !lines.isEmpty else { return }

        if wantCardSecurityCode {
            let imageBounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
            let cvvLines: [CardSecurityCodeOCRLine] = lines.map { line in
                CardSecurityCodeOCRLine(
                    text: line.text,
                    pixelBox: rawPixelBox(fromNormalized: line.box, imageWidth: imageWidth, imageHeight: imageHeight),
                    confidence: line.candidate.confidence
                )
            }
            let cvvMatches = Self.detectCardSecurityCodeRegions(
                lines: cvvLines,
                imageWidth: imageWidth,
                imageHeight: imageHeight,
                subBoxProvider: { lineIndex, range in
                    guard lines.indices.contains(lineIndex),
                          let normSub = lines[lineIndex].subBox(for: range) else { return nil }
                    return rawPixelBox(fromNormalized: normSub, imageWidth: imageWidth, imageHeight: imageHeight)
                }
            )
            for match in cvvMatches {
                let padded = match.pixelBox
                    .insetBy(dx: -3.0, dy: -2.0)
                    .intersection(imageBounds)
                guard !padded.isNull, !padded.isEmpty, padded.width >= 4, padded.height >= 4 else { continue }
                results.append(
                    SensitiveRegion(
                        kind: .cardSecurityCode,
                        imageBoundingBox: padded.integral,
                        matchedPreview: maskPreview(match.digits),
                        confidence: match.confidence
                    )
                )
            }
        }

        guard wantAddress || wantPrivateKey else { return }

        if wantAddress {
            let bounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
            let rows = lines.map { line in
                (text: line.text, box: rawPixelBox(fromNormalized: line.box, imageWidth: imageWidth, imageHeight: imageHeight))
            }
            func subBox(_ index: Int, _ range: Range<String.Index>) -> CGRect? {
                guard let box = lines[index].subBox(for: range) else { return nil }
                return rawPixelBox(fromNormalized: box, imageWidth: imageWidth, imageHeight: imageHeight)
            }
            let matches = addressLineRanges(in: rows) { subBox($0, $1)?.minX }
            for (index, ranges) in matches.enumerated() {
                let line = lines[index]
                for range in ranges {
                    let raw = chineseProjection(in: line.text, range: range, kind: .address, line: rows[index].box) {
                        subBox(index, $0)
                    } ?? rows[index].box
                    let box = paddedTextBox(raw, kind: .address, bounds: bounds)
                    guard !box.isEmpty, box.width >= 4, box.height >= 4 else { continue }
                    results.append(
                        SensitiveRegion(
                            kind: .address,
                            imageBoundingBox: box.integral,
                            matchedPreview: maskPreview(String(line.text[range])),
                            confidence: line.candidate.confidence
                        )
                    )
                }
            }
        }
        if wantPrivateKey {
            let sorted = lines.sorted { lhs, rhs in
                let ly = lhs.box.midY
                let ry = rhs.box.midY
                if abs(ly - ry) > 0.012 { return ly > ry }
                return lhs.box.minX < rhs.box.minX
            }
            appendColumnAwarePrivateKeyRegions(
                &results,
                sortedLines: mergeSplitPEMMarkerRows(splitMergedPaneRows(sorted)),
                in: image,
                imageWidth: imageWidth,
                imageHeight: imageHeight
            )
        }
    }

    /// Rows use top-left pixel boxes. Returned ranges retain the original Vision order.
    static func addressLineRanges(
        in rows: [(text: String, box: CGRect)],
        valueLeft: (Int, Range<String.Index>) -> CGFloat? = { _, _ in nil }
    ) -> [[Range<String.Index>]] {
        var hits = rows.map { addressRanges(in: $0.text) }
        // Vision reports fragments of the same baseline with slightly different heights.
        // Cluster against a fixed row anchor before sorting horizontally to avoid drift.
        var order = rows.indices.sorted { rows[$0].box.midY < rows[$1].box.midY }
        var first = 0
        while first < order.count {
            let anchor = rows[order[first]].box
            var end = first + 1
            while end < order.count {
                let box = rows[order[end]].box
                guard box.midY - anchor.midY <= 0.35 * min(anchor.height, box.height) else { break }
                end += 1
            }
            order[first..<end].sort { rows[$0].box.minX < rows[$1].box.minX }
            first = end
        }
        for (position, index) in order.enumerated() {
            let row = rows[index]
            let h = row.box.height
            guard h > 0, position + 1 < rows.count,
                  !hits[index].isEmpty || row.text.contains(where: { "址省市区县镇乡村街路巷道园栋厂".contains($0) }) else { continue }

            // A hanging indent can align with the value after the label.
            var left = row.box.minX
            if let colon = row.text.firstIndex(where: { ":：=".contains($0) }),
               row.text[..<colon].contains("址"),
               let start = row.text[row.text.index(after: colon)...].firstIndex(where: { !$0.isWhitespace }) {
                left = valueLeft(index, start..<row.text.endIndex) ?? left
            }
            var chain = [index]
            var last = row.box
            var pendingName = false
            for j in order.dropFirst(position + 1) {
                let box = rows[j].box
                let dy = box.midY - last.midY
                if dy > 2.6 * h { break }
                guard (0.55 * h...1.7 * h).contains(box.height) else { continue }
                let sameRow = abs(dy) <= 0.35 * h && (-0.2 * h...1.1 * h).contains(box.minX - last.maxX)
                let aligned = min(abs(box.minX - row.box.minX), abs(box.minX - left)) <= 1.3 * h
                guard sameRow || (dy >= 0.65 * h && aligned) else { continue }
                let text = rows[j].text.trimmingCharacters(in: .whitespaces)
                let site = ["基地", "园区", "工业园", "产业园", "厂房", "车间", "仓库"].contains(where: text.contains)
                let marker = site || text.contains { $0.isNumber || "省市区县镇乡村街路巷道弄园栋幢元室座楼层".contains($0) }
                let newField = text.prefix(while: { !$0.isNumber }).contains(where: { ":：=".contains($0) })
                    || addressFields.contains(where: text.hasPrefix)
                    || ["运单号", "账号", "编辑", "修改", "复制", "删除", "查看"].contains(where: text.hasPrefix)
                // Allow one unmarked name fragment only when a site suffix follows it.
                let possibleName = !sameRow && (2...12).contains(text.count) && text.allSatisfy(isHan)
                guard !newField, !pendingName || site, marker || possibleName else {
                    if sameRow { continue }
                    break
                }
                chain.append(j)
                last = box
                pendingName = !marker
                if chain.count == 5 { break }
            }
            if pendingName { chain.removeLast() }
            guard chain.count > 1 else { continue }
            let texts = chain.map { rows[$0].text }
            let joined = texts.joined(separator: "\n")
            let spans = lineSpans(in: joined, lineTexts: texts).map { NSRange($0, in: joined) }
            for match in addressRanges(in: joined) {
                let full = NSRange(match, in: joined)
                guard full.location < spans[0].length, NSMaxRange(full) > spans[0].length + 1 else { continue }
                for (j, span) in zip(chain, spans) {
                    let part = NSIntersectionRange(full, span)
                    guard part.length > 0 else { continue }
                    let local = NSRange(location: part.location - span.location, length: part.length)
                    if let range = Range(local, in: rows[j].text) { hits[j].append(range) }
                }
            }
        }
        return hits.map { ranges in
            var merged: [Range<String.Index>] = []
            for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let previous = merged.last, previous.overlaps(range) {
                    merged[merged.count - 1] = previous.lowerBound..<max(previous.upperBound, range.upperBound)
                } else {
                    merged.append(range)
                }
            }
            return merged
        }
    }

    private struct DetectedKeyBlock {
        var bodyLineIndices: [Int]
        var hasBeginHeader: Bool
        var hasEndFooter: Bool
        var startsWithDERPrefix: Bool
        var headerBox: CGRect?
        var footerBox: CGRect?
        var colMinX: CGFloat
        var colMaxX: CGFloat
    }

    /// 2D column-aware PEM private key scanner for OCR observations + pixel-level edge probing.
    /// Isolates lines belonging to the same horizontal column as `BEGIN/END ... PRIVATE KEY`
    /// (or unanchored DER/OpenSSH prefixes, `私钥`/`Private Key` headings, and garbled dividers),
    /// handles inline JSON-escaped PEM strings, clipped top/bottom OCR fragments, and OCR-invisible
    /// <=25% clipped lines via cropped `CGImage` pixel probing while strictly isolating CSR/Cert panes.
    private static func appendColumnAwarePrivateKeyRegions(
        _ results: inout [SensitiveRegion],
        sortedLines: [OCRTextLine],
        in image: CGImage,
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) {
        guard !sortedLines.isEmpty else { return }
        var markedLineIndices = Set<Int>()
        var handledFooters = Set<Int>()
        var closedInlineHeaders = Set<Int>()
        var detectedBlocks: [DetectedKeyBlock] = []
        var extraPixelRegions: [SensitiveRegion] = []

        func median(_ values: [CGFloat]) -> CGFloat? {
            guard !values.isEmpty else { return nil }
            let s = values.sorted()
            return s[s.count / 2]
        }

        func effectiveAnchorBox(for lineIndex: Int, matching regex: NSRegularExpression) -> CGRect {
            let line = sortedLines[lineIndex]
            let fullBox = line.box
            let nsRange = NSRange(line.text.startIndex..<line.text.endIndex, in: line.text)
            if let match = regex.firstMatch(in: line.text, options: [], range: nsRange),
               let swiftRange = Range(match.range, in: line.text),
               let sub = line.subBox(for: swiftRange) {
                // Keep union of fullBox left/right when the prefix is small, or use subBox when
                // header starts after a long JSON key prefix so column bounds stay accurate.
                if sub.minX - fullBox.minX > 0.08 {
                    return CGRect(
                        x: min(fullBox.minX, sub.minX),
                        y: fullBox.minY,
                        width: max(fullBox.maxX, sub.maxX) - min(fullBox.minX, sub.minX),
                        height: fullBox.height
                    )
                }
            }
            return fullBox
        }

        func headerMissingLeadingDashes(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            var dashCount = 0
            for ch in trimmed {
                if pemDashChars.contains(ch) {
                    dashCount += 1
                } else if ch.isWhitespace {
                    continue
                } else {
                    break
                }
            }
            return dashCount < 3
        }

        func isSameColumn(
            _ candidateBox: CGRect,
            anchorBox: CGRect,
            anchorTextLength: Int = 27,
            bodyLeft: CGFloat?,
            extraLeftTolerance: Bool = false,
            anchorIsBody: Bool = false
        ) -> Bool {
            let refLeft = bodyLeft ?? anchorBox.minX
            let leftMargin: CGFloat
            if bodyLeft != nil || anchorIsBody {
                leftMargin = 0.06
            } else if extraLeftTolerance {
                let approxCharWidth = anchorBox.width / CGFloat(max(8, anchorTextLength))
                leftMargin = max(0.08, min(0.14, approxCharWidth * 5.0))
            } else {
                leftMargin = 0.08
            }
            let columnLeft = max(0, refLeft - leftMargin)
            // Keep right boundary tight to the column's left anchor once body lines (or a wide body
            // anchor) are known so a narrow-gutter neighboring CSR/Certificate pane cannot join.
            let columnRight: CGFloat
            if let bodyLeft {
                columnRight = bodyLeft + 0.06
            } else if anchorIsBody {
                columnRight = anchorBox.minX + 0.06
            } else {
                columnRight = min(anchorBox.maxX + 0.04, anchorBox.minX + max(0.10, anchorBox.width * 0.45))
            }
            let minRequiredMaxX: CGFloat
            if bodyLeft != nil || anchorIsBody {
                minRequiredMaxX = refLeft
            } else if extraLeftTolerance {
                minRequiredMaxX = columnLeft
            } else {
                minRequiredMaxX = max(0, refLeft - 0.015)
            }
            return candidateBox.minX >= columnLeft
                && candidateBox.minX <= columnRight
                && candidateBox.maxX > minRequiredMaxX
        }

        func looksLikeKeyNoise(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard (4...16_384).contains(trimmed.count) else { return false }
            guard !trimmed.contains(where: { isHan($0) }) else { return false }
            guard !isExplicitUILabelOrPhrase(trimmed) else { return false }
            return true
        }

        func borderBetween(
            upperBox: CGRect,
            lowerBox: CGRect,
            colMinX: CGFloat,
            colMaxX: CGFloat,
            refWideBox: CGRect
        ) -> Bool {
            let leftPx = max(0, (min(colMinX, upperBox.minX) - 0.01) * imageWidth)
            let rightPx = min(imageWidth, (max(colMaxX, refWideBox.maxX) + 0.01) * imageWidth)
            let upperPx = rawPixelBox(fromNormalized: upperBox, imageWidth: imageWidth, imageHeight: imageHeight)
            let lowerPx = rawPixelBox(fromNormalized: lowerBox, imageWidth: imageWidth, imageHeight: imageHeight)
            let refPx = rawPixelBox(fromNormalized: refWideBox, imageWidth: imageWidth, imageHeight: imageHeight)
            return hasHorizontalBorderBetween(
                in: image,
                colLeftPx: leftPx,
                colRightPx: rightPx,
                topY: upperPx.maxY + 1,
                bottomY: lowerPx.minY,
                refBodyRect: refPx
            )
        }

        func subrangeNormalizedBox(in line: OCRTextLine, range: Range<String.Index>) -> CGRect {
            let full = line.box
            let totalCount = max(1, line.text.count)
            let startOffset = line.text.distance(from: line.text.startIndex, to: range.lowerBound)
            let endOffset = line.text.distance(from: line.text.startIndex, to: range.upperBound)
            let startFrac = CGFloat(startOffset) / CGFloat(totalCount)
            let endFrac = CGFloat(endOffset) / CGFloat(totalCount)
            let proportional = CGRect(
                x: full.minX + full.width * startFrac,
                y: full.minY,
                width: max(0.005, full.width * (endFrac - startFrac)),
                height: full.height
            )
            if let sub = line.subBox(for: range) {
                // Vision's `boundingBox(for:)` is word-granular: when a target range ends mid-token
                // (e.g. an OpenSSH blob glued onto a trailing comment without a space, or a split-pane
                // token), Vision returns the enclosing word box whose maxX overshoots `proportional`.
                // Clamp back to `proportional` whenever the range does not end on a word boundary and
                // Vision's subBox extends noticeably past the proportional end.
                let endsAtWordBoundary = range.upperBound == line.text.endIndex || line.text[range.upperBound].isWhitespace
                let startsAtWordBoundary = range.lowerBound == line.text.startIndex
                    || line.text[line.text.index(before: range.lowerBound)].isWhitespace
                let minXOk = startsAtWordBoundary || sub.minX >= proportional.minX - 0.004
                let maxXOk = endsAtWordBoundary || sub.maxX <= proportional.maxX + 0.004
                if minXOk && maxXOk {
                    return sub
                }
                let clampedMinX = startsAtWordBoundary ? sub.minX : max(sub.minX, proportional.minX)
                let clampedMaxX = endsAtWordBoundary ? sub.maxX : min(sub.maxX, proportional.maxX)
                if clampedMaxX > clampedMinX + 0.004 {
                    return CGRect(
                        x: clampedMinX,
                        y: sub.minY,
                        width: clampedMaxX - clampedMinX,
                        height: sub.height
                    )
                }
            }
            return proportional
        }

        // Pass 0: Exclude lines clearly belonging to non-key PEM blocks (Certificate / CSR / Public Key)
        var nonKeyLineIndices = Set<Int>()
        for idx in sortedLines.indices where isNonKeyHeader(sortedLines[idx].text) {
            nonKeyLineIndices.insert(idx)
            let anchorBox = sortedLines[idx].box
            let missingNonKeyDashes = headerMissingLeadingDashes(sortedLines[idx].text)
            let colIndices = sortedLines.indices
                .filter {
                    $0 == idx || isSameColumn(
                        sortedLines[$0].box,
                        anchorBox: anchorBox,
                        anchorTextLength: sortedLines[idx].text.count,
                        bodyLeft: nil,
                        extraLeftTolerance: missingNonKeyDashes
                    )
                }
                .sorted { lhs, rhs in
                    let ly = sortedLines[lhs].box.midY
                    let ry = sortedLines[rhs].box.midY
                    if abs(ly - ry) > 0.004 { return ly > ry }
                    return sortedLines[lhs].box.minX < sortedLines[rhs].box.minX
                }
            guard let pos = colIndices.firstIndex(of: idx) else { continue }
            var prevY = anchorBox.midY
            var prevBox = anchorBox
            var refLineHeight = anchorBox.height
            var bodyLeft: CGFloat?
            var colMinX = anchorBox.minX
            var colMaxX = anchorBox.maxX
            var refWideBox = anchorBox
            var bodyHeights: [CGFloat] = []
            var bodyMidSteps: [CGFloat] = []
            var sawNonKeyBody = false
            var i = pos + 1
            while i < colIndices.count {
                let cIdx = colIndices[i]
                let line = sortedLines[cIdx]
                let box = line.box
                if let bodyLeft, !isSameColumn(box, anchorBox: anchorBox, bodyLeft: bodyLeft) {
                    i += 1
                    continue
                }
                let dy = prevY - box.midY
                let nonKeyMaxGap = max(0.16, refLineHeight * 2.5)
                let estPitch = median(bodyMidSteps) ?? (refLineHeight * 1.45)
                let droppedLineMaxGap = max(nonKeyMaxGap, min(0.45, max(estPitch * 2.55, refLineHeight * 4.2)))
                if dy > droppedLineMaxGap { break }
                if isAnyPrivateKeyHeader(line.text) || isPrivateKeyFooter(line.text) || isTruncatedPrivateKeyFooter(line.text) {
                    break
                }
                let hasBorderBefore = borderBetween(
                    upperBox: prevBox,
                    lowerBox: box,
                    colMinX: colMinX,
                    colMaxX: colMaxX,
                    refWideBox: refWideBox
                )
                if dy > nonKeyMaxGap {
                    guard !hasBorderBefore, (isPrivateKeyBodyLine(line.text) || isNonKeyFooter(line.text)) else {
                        break
                    }
                }
                if isNonKeyFooter(line.text) {
                    nonKeyLineIndices.insert(cIdx)
                    break
                }
                if isNonKeyHeader(line.text) { break }
                if isPEMMetadataHeaderLine(line.text) && !sawNonKeyBody {
                    nonKeyLineIndices.insert(cIdx)
                    prevY = box.midY
                    prevBox = box
                    i += 1
                    continue
                }
                if isPrivateKeyBodyLine(line.text) {
                    nonKeyLineIndices.insert(cIdx)
                    let step = prevBox.midY - box.midY
                    if step >= refLineHeight * 0.5 && step <= refLineHeight * 2.25 {
                        bodyMidSteps.append(step)
                    }
                    bodyHeights.append(box.height)
                    refLineHeight = max(refLineHeight, box.height)
                    if bodyLeft == nil {
                        bodyLeft = box.minX
                        colMinX = box.minX
                    } else {
                        colMinX = min(colMinX, box.minX)
                    }
                    colMaxX = max(colMaxX, box.maxX)
                    if box.width > refWideBox.width { refWideBox = box }
                    sawNonKeyBody = true
                    prevY = box.midY
                    prevBox = box
                    i += 1
                    continue
                }
                if !hasBorderBefore && isPrivateKeyShortWrappedOrTailLine(line.text) {
                    nonKeyLineIndices.insert(cIdx)
                    let step = prevBox.midY - box.midY
                    if step >= refLineHeight * 0.5 && step <= refLineHeight * 3.0 {
                        bodyMidSteps.append(step)
                    }
                    if bodyLeft != nil { colMinX = min(colMinX, box.minX) }
                    colMaxX = max(colMaxX, box.maxX)
                    sawNonKeyBody = true
                    prevY = box.midY
                    prevBox = box
                    i += 1
                    continue
                }
                // Check whether another CSR/Certificate body line or END footer sits ahead in this column
                var hasNonKeyAhead = false
                if !hasBorderBefore {
                    let maxProbe = min(colIndices.count - 1, i + 3)
                    if i < maxProbe {
                        var probePrevBox = box
                        for p in (i + 1)...maxProbe {
                            let pIdx = colIndices[p]
                            let pLine = sortedLines[pIdx]
                            if let bodyLeft, !isSameColumn(pLine.box, anchorBox: anchorBox, bodyLeft: bodyLeft) {
                                continue
                            }
                            if isAnyPrivateKeyHeader(pLine.text) || isPrivateKeyFooter(pLine.text)
                                || isTruncatedPrivateKeyFooter(pLine.text) || isNonKeyHeader(pLine.text) {
                                break
                            }
                            if probePrevBox.midY - pLine.box.midY > nonKeyMaxGap { break }
                            if borderBetween(
                                upperBox: probePrevBox,
                                lowerBox: pLine.box,
                                colMinX: colMinX,
                                colMaxX: colMaxX,
                                refWideBox: refWideBox
                            ) {
                                break
                            }
                            if isPrivateKeyBodyLine(pLine.text) || isNonKeyFooter(pLine.text) {
                                hasNonKeyAhead = true
                                break
                            }
                            if !isSandwichedKeyBodyCandidate(pLine.text) && !looksLikeKeyNoise(pLine.text) {
                                break
                            }
                            probePrevBox = pLine.box
                        }
                    }
                }
                if hasNonKeyAhead && (isSandwichedKeyBodyCandidate(line.text) || (sawNonKeyBody && looksLikeKeyNoise(line.text))) {
                    nonKeyLineIndices.insert(cIdx)
                    let step = prevBox.midY - box.midY
                    if step >= refLineHeight * 0.5 && step <= refLineHeight * 3.0 {
                        bodyMidSteps.append(step)
                    }
                    if bodyLeft != nil { colMinX = min(colMinX, box.minX) }
                    colMaxX = max(colMaxX, box.maxX)
                    sawNonKeyBody = true
                    prevY = box.midY
                    prevBox = box
                    i += 1
                    continue
                }
                // Un-sandwiched final wrapped tail of an unclosed CSR/Certificate/Public Key pane
                if sawNonKeyBody,
                   let bodyLeft,
                   !hasBorderBefore,
                   abs(box.minX - bodyLeft) <= 0.03 {
                    let medianH = median(bodyHeights) ?? refLineHeight
                    let medianPitch = median(bodyMidSteps) ?? (medianH * 1.35)
                    let dy = prevBox.midY - box.midY
                    if dy > 0,
                       dy <= max(medianPitch * 1.45, medianH * 2.1),
                       box.height <= medianH * 1.35,
                       isUnclosedKeyWrappedTailCandidate(line.text) {
                        nonKeyLineIndices.insert(cIdx)
                    }
                }
                break
            }
        }

        // Pass 1: Inline single-line JSON-escaped PEM strings (e.g. "-----BEGIN PRIVATE KEY-----\nMIIE...\n-----END PRIVATE KEY-----")
        for idx in sortedLines.indices {
            let line = sortedLines[idx]
            let inline = extractInlinePrivateKeyPayloads(in: line.text)
            for payloadRange in inline.payloadRanges {
                let normBox = subrangeNormalizedBox(in: line, range: payloadRange)
                let box = pixelBox(fromNormalized: normBox, imageWidth: imageWidth, imageHeight: imageHeight)
                guard box.width >= 4, box.height >= 4 else { continue }
                extraPixelRegions.append(
                    SensitiveRegion(
                        kind: .privateKey,
                        imageBoundingBox: box.integral,
                        matchedPreview: maskPreview(String(line.text[payloadRange])),
                        confidence: line.candidate.confidence
                    )
                )
            }
            if inline.closedOnSameLine {
                closedInlineHeaders.insert(idx)
                handledFooters.insert(idx)
            }
        }

        func sortedColumnIndices(
            anchorIdx: Int,
            anchorBox: CGRect,
            extraLeftTolerance: Bool,
            anchorIsBody: Bool = false
        ) -> [Int] {
            let anchorTextLen = sortedLines[anchorIdx].text.count
            return sortedLines.indices
                .filter {
                    $0 == anchorIdx || isSameColumn(
                        sortedLines[$0].box,
                        anchorBox: anchorBox,
                        anchorTextLength: anchorTextLen,
                        bodyLeft: nil,
                        extraLeftTolerance: extraLeftTolerance,
                        anchorIsBody: anchorIsBody
                    )
                }
                .sorted { lhs, rhs in
                    let ly = sortedLines[lhs].box.midY
                    let ry = sortedLines[rhs].box.midY
                    if abs(ly - ry) > 0.004 { return ly > ry }
                    return sortedLines[lhs].box.minX < sortedLines[rhs].box.minX
                }
        }

        func scanForwardBlock(
            from anchorIdx: Int,
            anchorBox: CGRect,
            includeAnchorAsBody: Bool,
            hasBeginHeader: Bool,
            extraLeftTolerance: Bool
        ) -> DetectedKeyBlock? {
            let columnIndices = sortedColumnIndices(
                anchorIdx: anchorIdx,
                anchorBox: anchorBox,
                extraLeftTolerance: extraLeftTolerance,
                anchorIsBody: includeAnchorAsBody
            )
            guard let posInCol = columnIndices.firstIndex(of: anchorIdx) else { return nil }

            var bodyIndices: [Int] = []
            var bodyLeft: CGFloat?
            var colMinX = anchorBox.minX
            var colMaxX = anchorBox.maxX
            var refWideBox = anchorBox
            var prevY = anchorBox.midY
            var prevBox = anchorBox
            var sawEnd = false
            var footerBox: CGRect?
            var sawMetadataHeader = false
            var bodyHeights: [CGFloat] = []
            var bodyMidSteps: [CGFloat] = []

            if includeAnchorAsBody {
                bodyIndices.append(anchorIdx)
                bodyLeft = anchorBox.minX
                colMinX = anchorBox.minX
                colMaxX = anchorBox.maxX
                bodyHeights.append(anchorBox.height)
            }

            var i = posInCol + 1
            var refLineHeight = anchorBox.height

            func appendBodyLine(_ idx: Int, box: CGRect, isStrongBody: Bool) {
                if !bodyIndices.isEmpty || !sawMetadataHeader {
                    let step = prevBox.midY - box.midY
                    if step >= refLineHeight * 0.5 && step <= refLineHeight * 2.25 {
                        bodyMidSteps.append(step)
                    }
                }
                bodyIndices.append(idx)
                if isStrongBody {
                    refLineHeight = max(refLineHeight, box.height)
                    bodyHeights.append(box.height)
                    if bodyLeft == nil {
                        bodyLeft = box.minX
                        colMinX = box.minX
                        colMaxX = max(colMaxX, box.maxX)
                    } else {
                        colMinX = min(colMinX, box.minX)
                        colMaxX = max(colMaxX, box.maxX)
                    }
                    if box.width > refWideBox.width {
                        refWideBox = box
                    }
                } else {
                    if bodyLeft != nil {
                        colMinX = min(colMinX, box.minX)
                    }
                    colMaxX = max(colMaxX, box.maxX)
                }
                prevY = box.midY
                prevBox = box
            }

            while i < columnIndices.count {
                let idx = columnIndices[i]
                let line = sortedLines[idx]
                let box = line.box
                if let bodyLeft, !isSameColumn(box, anchorBox: anchorBox, bodyLeft: bodyLeft, anchorIsBody: includeAnchorAsBody) {
                    i += 1
                    continue
                }
                let dy = prevY - box.midY
                let maxGap: CGFloat = (bodyIndices.isEmpty && sawMetadataHeader)
                    ? max(0.24, refLineHeight * 3.5)
                    : max(0.16, refLineHeight * 2.5)
                let estPitch = median(bodyMidSteps) ?? (refLineHeight * 1.45)
                let droppedLineMaxGap = max(maxGap, min(0.45, max(estPitch * 2.55, refLineHeight * 4.2)))
                if dy > droppedLineMaxGap {
                    break
                }
                if nonKeyLineIndices.contains(idx) {
                    break
                }
                let hasBorderBefore = borderBetween(
                    upperBox: prevBox,
                    lowerBox: box,
                    colMinX: colMinX,
                    colMaxX: colMaxX,
                    refWideBox: refWideBox
                )
                if dy > maxGap {
                    // Allow bridging a single Vision-dropped short line (~2x pitch) ONLY when no horizontal
                    // border separates the rows and the next same-column line is a strong key body or END footer.
                    let isStrongContinuation = isPrivateKeyBodyLine(line.text)
                        || isPrivateKeyFooter(line.text)
                        || isTruncatedPrivateKeyFooter(line.text)
                    guard !hasBorderBefore && isStrongContinuation else {
                        break
                    }
                }
                if isPrivateKeyFooter(line.text) || isTruncatedPrivateKeyFooter(line.text) {
                    handledFooters.insert(idx)
                    sawEnd = true
                    footerBox = box
                    break
                }
                if isNonKeyHeader(line.text) || isNonKeyFooter(line.text) || isAnyPrivateKeyHeader(line.text) || isPuTTYStructuralLine(line.text) {
                    break
                }
                if bodyIndices.isEmpty && isPEMMetadataHeaderLine(line.text) {
                    sawMetadataHeader = true
                    prevY = box.midY
                    prevBox = box
                    i += 1
                    continue
                }
                if bodyIndices.isEmpty && sawMetadataHeader {
                    // RFC 4716 SSH2 multi-line wrapped Comment/Subject headers end with trailing `\` on the
                    // previous line, or continue on the next line before the Base64 key body begins.
                    let prevTrimmed = sortedLines[columnIndices[i - 1]].text.trimmingCharacters(in: .whitespaces)
                    if prevTrimmed.hasSuffix("\\") && !isPrivateKeyBodyLine(line.text) {
                        prevY = box.midY
                        prevBox = box
                        i += 1
                        continue
                    }
                }
                if isPrivateKeyBodyLine(line.text) {
                    appendBodyLine(idx, box: box, isStrongBody: true)
                    i += 1
                    continue
                }
                if !bodyIndices.isEmpty && !hasBorderBefore && isPrivateKeyShortWrappedOrTailLine(line.text) {
                    appendBodyLine(idx, box: box, isStrongBody: false)
                    i += 1
                    continue
                }
                // Check if another body line or END footer follows closely in the same column
                // with no horizontal border separating them.
                var hasKeyAhead = false
                if !hasBorderBefore {
                    let maxProbe = min(columnIndices.count - 1, i + 3)
                    if i < maxProbe {
                        var probePrevBox = box
                        for p in (i + 1)...maxProbe {
                            let pIdx = columnIndices[p]
                            let pLine = sortedLines[pIdx]
                            if let bodyLeft, !isSameColumn(pLine.box, anchorBox: anchorBox, bodyLeft: bodyLeft, anchorIsBody: includeAnchorAsBody) {
                                continue
                            }
                            if nonKeyLineIndices.contains(pIdx) { break }
                            if isNonKeyHeader(pLine.text) || isNonKeyFooter(pLine.text) || isAnyPrivateKeyHeader(pLine.text) { break }
                            if probePrevBox.midY - pLine.box.midY > max(0.16, refLineHeight * 2.5) { break }
                            if borderBetween(
                                upperBox: probePrevBox,
                                lowerBox: pLine.box,
                                colMinX: colMinX,
                                colMaxX: colMaxX,
                                refWideBox: refWideBox
                            ) {
                                break
                            }
                            if isPrivateKeyBodyLine(pLine.text) || isPrivateKeyFooter(pLine.text) || isTruncatedPrivateKeyFooter(pLine.text) {
                                hasKeyAhead = true
                                break
                            }
                            if !isSandwichedKeyBodyCandidate(pLine.text) && !looksLikeKeyNoise(pLine.text) {
                                break
                            }
                            probePrevBox = pLine.box
                        }
                    }
                }
                if hasKeyAhead {
                    if (!bodyIndices.isEmpty || hasBeginHeader) && isSandwichedKeyBodyCandidate(line.text) {
                        appendBodyLine(idx, box: box, isStrongBody: false)
                        i += 1
                        continue
                    }
                    if !bodyIndices.isEmpty && looksLikeKeyNoise(line.text) {
                        appendBodyLine(idx, box: box, isStrongBody: false)
                        i += 1
                        continue
                    }
                }
                // Un-sandwiched last wrapped Base64 tail (e.g. TitleCase `Ljcjulf`, all-lowercase `kpxqzr`,
                // all-uppercase `ABCDEFG`, all-digits `9482716`, or 1-3 char tail without `=`) sitting tightly
                // at ~1 line-pitch inside the same column with no separating horizontal border.
                // Clipped rows (< 0.62 * medianH) are left to Pass 5a so partial OCR gets unioned with pixel probing.
                if !bodyIndices.isEmpty,
                   let bodyLeft,
                   !hasBorderBefore,
                   abs(box.minX - bodyLeft) <= 0.03 {
                    let medianH = median(bodyHeights) ?? refLineHeight
                    let medianPitch = median(bodyMidSteps) ?? (medianH * 1.35)
                    let dy = prevBox.midY - box.midY
                    if dy > 0,
                       dy <= max(medianPitch * 1.45, medianH * 2.1),
                       box.height >= medianH * 0.62,
                       box.height <= medianH * 1.35,
                       isUnclosedKeyWrappedTailCandidate(line.text) {
                        appendBodyLine(idx, box: box, isStrongBody: false)
                        break
                    }
                }
                break
            }

            guard !bodyIndices.isEmpty else { return nil }
            let firstText = sortedLines[bodyIndices[0]].text
            return DetectedKeyBlock(
                bodyLineIndices: bodyIndices,
                hasBeginHeader: hasBeginHeader,
                hasEndFooter: sawEnd,
                startsWithDERPrefix: matchesProtectedKeyOrCertDERPrefix(firstText),
                headerBox: hasBeginHeader ? anchorBox : nil,
                footerBox: footerBox,
                colMinX: colMinX,
                colMaxX: colMaxX
            )
        }

        // Pass 2: Forward scan from every BEGIN ... PRIVATE KEY (or truncated -BEGIN PRIVATE) header
        for anchorIdx in sortedLines.indices where !closedInlineHeaders.contains(anchorIdx) {
            let text = sortedLines[anchorIdx].text
            let isFullHeader = isPrivateKeyHeader(text)
            let isTruncHeader = !isFullHeader && isTruncatedPrivateKeyHeader(text)
            guard isFullHeader || isTruncHeader else { continue }

            let anchorBox = effectiveAnchorBox(
                for: anchorIdx,
                matching: isFullHeader ? privateKeyHeaderRegex : truncatedPrivateKeyHeaderRegex
            )
            let missingDashes = headerMissingLeadingDashes(text)
            if let block = scanForwardBlock(
                from: anchorIdx,
                anchorBox: anchorBox,
                includeAnchorAsBody: false,
                hasBeginHeader: true,
                extraLeftTolerance: missingDashes || isTruncHeader
            ) {
                for bIdx in block.bodyLineIndices { markedLineIndices.insert(bIdx) }
                detectedBlocks.append(block)
            }

            // Preserve catching exact 64-char PEM lines directly above a full BEGIN header
            if isFullHeader {
                let colIndices = sortedColumnIndices(anchorIdx: anchorIdx, anchorBox: anchorBox, extraLeftTolerance: missingDashes)
                if let posInCol = colIndices.firstIndex(of: anchorIdx) {
                    var backPrevY = anchorBox.midY
                    let backMaxGap = max(0.16, anchorBox.height * 2.5)
                    var b = posInCol - 1
                    while b >= 0 {
                        let idx = colIndices[b]
                        if nonKeyLineIndices.contains(idx) { break }
                        let line = sortedLines[idx]
                        let box = line.box
                        if box.midY - backPrevY > backMaxGap { break }
                        guard isExactBase64Line(line.text, count: 64) else { break }
                        markedLineIndices.insert(idx)
                        backPrevY = box.midY
                        b -= 1
                    }
                }
            }
        }

        // Pass 3: Backward scan from any unanchored END ... PRIVATE KEY footer (scrolled-down key)
        for anchorIdx in sortedLines.indices where !handledFooters.contains(anchorIdx) {
            let text = sortedLines[anchorIdx].text
            let isFullFooter = isPrivateKeyFooter(text)
            let isTruncFooter = !isFullFooter && isTruncatedPrivateKeyFooter(text)
            guard isFullFooter || isTruncFooter else { continue }

            let anchorBox = effectiveAnchorBox(
                for: anchorIdx,
                matching: isFullFooter ? privateKeyFooterRegex : truncatedPrivateKeyFooterRegex
            )
            let missingDashes = headerMissingLeadingDashes(text)
            let columnIndices = sortedColumnIndices(
                anchorIdx: anchorIdx,
                anchorBox: anchorBox,
                extraLeftTolerance: missingDashes || isTruncFooter
            )
            guard let posInCol = columnIndices.firstIndex(of: anchorIdx) else { continue }

            var bodyIndicesReversed: [Int] = []
            var bodyLeft: CGFloat?
            var colMinX = anchorBox.minX
            var colMaxX = anchorBox.maxX
            var refWideBox = anchorBox
            var prevY = anchorBox.midY
            var prevBox = anchorBox
            var refLineHeight = anchorBox.height
            var bodyHeights: [CGFloat] = []
            var bodyMidSteps: [CGFloat] = []
            var sawBegin = false
            var headerBox: CGRect?
            var b = posInCol - 1

            func appendBackwardBodyLine(_ idx: Int, box: CGRect, isStrongBody: Bool) {
                let step = box.midY - prevBox.midY
                if step >= refLineHeight * 0.5 && step <= refLineHeight * 2.25 {
                    bodyMidSteps.append(step)
                }
                bodyIndicesReversed.append(idx)
                if isStrongBody {
                    refLineHeight = max(refLineHeight, box.height)
                    bodyHeights.append(box.height)
                    if bodyLeft == nil {
                        bodyLeft = box.minX
                        colMinX = box.minX
                        colMaxX = max(colMaxX, box.maxX)
                    } else {
                        colMinX = min(colMinX, box.minX)
                        colMaxX = max(colMaxX, box.maxX)
                    }
                    if box.width > refWideBox.width {
                        refWideBox = box
                    }
                } else {
                    if bodyLeft != nil {
                        colMinX = min(colMinX, box.minX)
                    }
                    colMaxX = max(colMaxX, box.maxX)
                }
                prevY = box.midY
                prevBox = box
            }

            while b >= 0 {
                let idx = columnIndices[b]
                let line = sortedLines[idx]
                let box = line.box
                if let bodyLeft, !isSameColumn(box, anchorBox: anchorBox, bodyLeft: bodyLeft) {
                    b -= 1
                    continue
                }
                let dy = box.midY - prevY
                let maxGap = max(0.16, refLineHeight * 2.5)
                let estPitch = median(bodyMidSteps) ?? (refLineHeight * 1.45)
                let droppedLineMaxGap = max(maxGap, min(0.45, max(estPitch * 2.55, refLineHeight * 4.2)))
                if dy > droppedLineMaxGap { break }
                if nonKeyLineIndices.contains(idx) { break }
                let hasBorderBetween = borderBetween(
                    upperBox: box,
                    lowerBox: prevBox,
                    colMinX: colMinX,
                    colMaxX: colMaxX,
                    refWideBox: refWideBox
                )
                if dy > maxGap {
                    let isStrongContinuation = isPrivateKeyBodyLine(line.text) || isAnyPrivateKeyHeader(line.text)
                    guard !hasBorderBetween && isStrongContinuation else {
                        break
                    }
                }
                if isAnyPrivateKeyHeader(line.text) {
                    sawBegin = true
                    headerBox = box
                    break
                }
                if isNonKeyHeader(line.text) || isNonKeyFooter(line.text) || isPEMMetadataHeaderLine(line.text) { break }
                if isPrivateKeyBodyLine(line.text) {
                    appendBackwardBodyLine(idx, box: box, isStrongBody: true)
                    b -= 1
                    continue
                }
                if !hasBorderBetween && isPrivateKeyShortWrappedOrTailLine(line.text) {
                    appendBackwardBodyLine(idx, box: box, isStrongBody: false)
                    b -= 1
                    continue
                }
                var hasKeyBehind = false
                if !hasBorderBetween {
                    let minProbe = max(0, b - 3)
                    if b > minProbe {
                        var probePrevBox = box
                        for p in stride(from: b - 1, through: minProbe, by: -1) {
                            let pIdx = columnIndices[p]
                            let pLine = sortedLines[pIdx]
                            if let bodyLeft, !isSameColumn(pLine.box, anchorBox: anchorBox, bodyLeft: bodyLeft) {
                                continue
                            }
                            if nonKeyLineIndices.contains(pIdx) { break }
                            if isNonKeyHeader(pLine.text) || isNonKeyFooter(pLine.text) { break }
                            if pLine.box.midY - probePrevBox.midY > max(0.16, refLineHeight * 2.5) { break }
                            if borderBetween(
                                upperBox: pLine.box,
                                lowerBox: probePrevBox,
                                colMinX: colMinX,
                                colMaxX: colMaxX,
                                refWideBox: refWideBox
                            ) {
                                break
                            }
                            if isPrivateKeyBodyLine(pLine.text) || isAnyPrivateKeyHeader(pLine.text) {
                                hasKeyBehind = true
                                break
                            }
                            if !isSandwichedKeyBodyCandidate(pLine.text) && !looksLikeKeyNoise(pLine.text) {
                                break
                            }
                            probePrevBox = pLine.box
                        }
                    }
                }
                if hasKeyBehind {
                    if isSandwichedKeyBodyCandidate(line.text) {
                        appendBackwardBodyLine(idx, box: box, isStrongBody: false)
                        b -= 1
                        continue
                    }
                    if !bodyIndicesReversed.isEmpty && looksLikeKeyNoise(line.text) {
                        appendBackwardBodyLine(idx, box: box, isStrongBody: false)
                        b -= 1
                        continue
                    }
                }
                // Un-sandwiched first visible wrapped tail at the top of a scrolled-down key block.
                if !bodyIndicesReversed.isEmpty,
                   let bodyLeft,
                   !hasBorderBetween,
                   abs(box.minX - bodyLeft) <= 0.03 {
                    let medianH = median(bodyHeights) ?? refLineHeight
                    let medianPitch = median(bodyMidSteps) ?? (medianH * 1.35)
                    let dy = box.midY - prevBox.midY
                    if dy > 0,
                       dy <= max(medianPitch * 1.45, medianH * 2.1),
                       box.height >= medianH * 0.62,
                       box.height <= medianH * 1.35,
                       isUnclosedKeyWrappedTailCandidate(line.text) {
                        appendBackwardBodyLine(idx, box: box, isStrongBody: false)
                        break
                    }
                }
                break
            }

            if !bodyIndicesReversed.isEmpty {
                let bodyIndices = Array(bodyIndicesReversed.reversed())
                for bIdx in bodyIndices { markedLineIndices.insert(bIdx) }
                let firstText = sortedLines[bodyIndices[0]].text
                detectedBlocks.append(
                    DetectedKeyBlock(
                        bodyLineIndices: bodyIndices,
                        hasBeginHeader: sawBegin,
                        hasEndFooter: true,
                        startsWithDERPrefix: matchesProtectedKeyOrCertDERPrefix(firstText),
                        headerBox: headerBox,
                        footerBox: anchorBox,
                        colMinX: colMinX,
                        colMaxX: colMaxX
                    )
                )
            }
        }

        // Pass 3b: OpenSSH single-line & multi-line wrapped keys (`ssh-rsa`, `ssh-ed25519`, `ecdsa-sha2-nistp*`,
        //          `ssh-sm2`, `sk-*`, OpenSSH cert keys, with optional `authorized_keys` options & comment)
        var partialLineOverrides: [Int: (normBox: CGRect, text: String)] = [:]
        var handledOpenSSHLines = Set<Int>()
        for anchorIdx in sortedLines.indices {
            guard !markedLineIndices.contains(anchorIdx),
                  !nonKeyLineIndices.contains(anchorIdx),
                  !handledOpenSSHLines.contains(anchorIdx),
                  !isPuTTYFileHeader(sortedLines[anchorIdx].text) else { continue }
            let anchorLine = sortedLines[anchorIdx]
            let anchorBox = anchorLine.box

            // Determine opening OpenSSH payload (either on the same observation as `<key-type>`, or on an
            // immediately adjacent same-row observation to the right when Vision splits `<key-type>` and blob).
            var payloadLineIdx = anchorIdx
            var payloadRange: Range<String.Index>?
            var hasTrailingComment = false
            var payloadText = ""

            if let sshMatch = extractOpenSSHKeyLine(in: anchorLine.text) {
                payloadRange = sshMatch.payloadRange
                hasTrailingComment = sshMatch.hasTrailingComment
                payloadText = String(anchorLine.text[sshMatch.payloadRange])
            } else if isStandaloneOpenSSHKeyTypeLine(anchorLine.text) {
                // Find the closest same-row observation to the right carrying the Base64 blob
                let rightCandidates = sortedLines.indices.filter { rIdx in
                    guard rIdx != anchorIdx,
                          !markedLineIndices.contains(rIdx),
                          !nonKeyLineIndices.contains(rIdx),
                          !handledOpenSSHLines.contains(rIdx) else { return false }
                    let rBox = sortedLines[rIdx].box
                    let sameRow = abs(rBox.midY - anchorBox.midY) <= max(0.015, min(anchorBox.height, rBox.height) * 0.65)
                    let gap = rBox.minX - anchorBox.maxX
                    return sameRow && gap >= -0.01 && gap <= max(0.12, anchorBox.height * 4.5)
                }.sorted { sortedLines[$0].box.minX < sortedLines[$1].box.minX }

                if let firstRightIdx = rightCandidates.first,
                   let blobMatch = extractOpenSSHPayloadToken(in: sortedLines[firstRightIdx].text, requireWireOrStrong: true) {
                    payloadLineIdx = firstRightIdx
                    payloadRange = blobMatch.payloadRange
                    hasTrailingComment = blobMatch.hasTrailingComment
                    payloadText = String(sortedLines[firstRightIdx].text[blobMatch.payloadRange])
                    handledOpenSSHLines.insert(anchorIdx)
                }
            }

            guard let activePayloadRange = payloadRange else { continue }
            let payloadLine = sortedLines[payloadLineIdx]
            let payloadNormBox = subrangeNormalizedBox(in: payloadLine, range: activePayloadRange)
            var payloadPixelBox = pixelBox(fromNormalized: payloadNormBox, imageWidth: imageWidth, imageHeight: imageHeight)
            // Guard against Vision's word-granular subBox overshooting into a trailing plain comment
            // (e.g. `ssh-sm2 AAAA... sm2-node`) by clamping against the trailing token's own subBox.
            if hasTrailingComment {
                let tailStart = payloadLine.text[activePayloadRange.upperBound...].firstIndex(where: { !$0.isWhitespace })
                if let tailStart, tailStart < payloadLine.text.endIndex {
                    let commentNormBox = subrangeNormalizedBox(in: payloadLine, range: tailStart..<payloadLine.text.endIndex)
                    let commentMinXPx = commentNormBox.minX * imageWidth
                    if payloadPixelBox.maxX > commentMinXPx - 4 && commentMinXPx - 4 > payloadPixelBox.minX + 8 {
                        payloadPixelBox = CGRect(
                            x: payloadPixelBox.minX,
                            y: payloadPixelBox.minY,
                            width: (commentMinXPx - 4) - payloadPixelBox.minX,
                            height: payloadPixelBox.height
                        )
                    }
                }
            }
            handledOpenSSHLines.insert(anchorIdx)
            handledOpenSSHLines.insert(payloadLineIdx)

            // Handle wide single-line OpenSSH blobs that Vision splits horizontally across multiple
            // same-row observations (e.g. `ecdsa-sha2-nistp256 AAAA...NTYAAA` + gap + `nVSR...YU=` + `ops-box`).
            var sawClosingTail = hasTrailingComment || payloadText.hasSuffix("=")
            var combinedRowPixelBox = payloadPixelBox
            var didMergeSameRowContinuation = false
            if !sawClosingTail {
                let refBox = payloadLine.box
                let sameRowRight = sortedLines.indices.filter { rIdx in
                    guard rIdx != anchorIdx,
                          rIdx != payloadLineIdx,
                          !markedLineIndices.contains(rIdx),
                          !nonKeyLineIndices.contains(rIdx),
                          !handledOpenSSHLines.contains(rIdx) else { return false }
                    let rBox = sortedLines[rIdx].box
                    let sameRow = abs(rBox.midY - refBox.midY) <= max(0.015, min(refBox.height, rBox.height) * 0.65)
                    return sameRow && rBox.minX >= refBox.maxX - 0.015
                }.sorted { sortedLines[$0].box.minX < sortedLines[$1].box.minX }

                var lastRightBox = refBox
                for rIdx in sameRowRight {
                    let rLine = sortedLines[rIdx]
                    let rBox = rLine.box
                    // Do not cross into a clearly distinct pane header or unrelated key
                    if isAnyPrivateKeyHeader(rLine.text) || isPrivateKeyFooter(rLine.text)
                        || isNonKeyHeader(rLine.text) || isNonKeyFooter(rLine.text)
                        || isPuTTYStructuralLine(rLine.text)
                        || extractOpenSSHKeyLine(in: rLine.text) != nil
                        || isStandaloneOpenSSHKeyTypeLine(rLine.text) {
                        break
                    }
                    // Allow bridging a Vision-dropped middle gap (up to ~0.35 normalized width) ONLY for
                    // strong Base64 continuation segments (never plain comments like `ops-ecdsa-box`).
                    let horizGap = rBox.minX - lastRightBox.maxX
                    guard horizGap <= 0.40 else { break }

                    if let tailBeforeComment = extractWrappedOpenSSHTailBeforeComment(in: rLine.text) {
                        let tailNorm = subrangeNormalizedBox(in: rLine, range: tailBeforeComment)
                        let tailPx = pixelBox(fromNormalized: tailNorm, imageWidth: imageWidth, imageHeight: imageHeight)
                        combinedRowPixelBox = combinedRowPixelBox.union(tailPx)
                        handledOpenSSHLines.insert(rIdx)
                        didMergeSameRowContinuation = true
                        sawClosingTail = true
                        break
                    }
                    if let contMatch = extractOpenSSHPayloadToken(in: rLine.text, requireWireOrStrong: false),
                       isStrongSameRowOpenSSHContinuation(String(rLine.text[contMatch.payloadRange])) {
                        let contNorm = subrangeNormalizedBox(in: rLine, range: contMatch.payloadRange)
                        var contPx = pixelBox(fromNormalized: contNorm, imageWidth: imageWidth, imageHeight: imageHeight)
                        if contMatch.hasTrailingComment {
                            let tStart = rLine.text[contMatch.payloadRange.upperBound...].firstIndex(where: { !$0.isWhitespace })
                            if let tStart, tStart < rLine.text.endIndex {
                                let cNorm = subrangeNormalizedBox(in: rLine, range: tStart..<rLine.text.endIndex)
                                let cMinX = cNorm.minX * imageWidth
                                if contPx.maxX > cMinX - 4 && cMinX - 4 > contPx.minX + 8 {
                                    contPx = CGRect(x: contPx.minX, y: contPx.minY, width: (cMinX - 4) - contPx.minX, height: contPx.height)
                                }
                            }
                        }
                        combinedRowPixelBox = combinedRowPixelBox.union(contPx)
                        handledOpenSSHLines.insert(rIdx)
                        didMergeSameRowContinuation = true
                        lastRightBox = rBox
                        let contStr = String(rLine.text[contMatch.payloadRange])
                        if contMatch.hasTrailingComment || contStr.hasSuffix("=") {
                            sawClosingTail = true
                            break
                        }
                        continue
                    }
                    break
                }
            }

            if combinedRowPixelBox.width >= 4, combinedRowPixelBox.height >= 4 {
                extraPixelRegions.append(
                    SensitiveRegion(
                        kind: .privateKey,
                        imageBoundingBox: combinedRowPixelBox.integral,
                        matchedPreview: maskPreview(payloadText),
                        confidence: payloadLine.candidate.confidence
                    )
                )
            }

            // If a trailing comment or same-row closing `=` already terminated the OpenSSH key, we're done.
            guard !sawClosingTail && !didMergeSameRowContinuation else { continue }

            // Otherwise scan wrapped continuation lines below in the same column (terminals / textareas)
            let columnIndices = sortedColumnIndices(
                anchorIdx: anchorIdx,
                anchorBox: anchorBox,
                extraLeftTolerance: false,
                anchorIsBody: true
            )
            guard let posInCol = columnIndices.firstIndex(of: anchorIdx) else { continue }
            var wrapIndices: [Int] = []
            var bodyLeft = anchorBox.minX
            var colMinX = anchorBox.minX
            var colMaxX = max(anchorBox.maxX, payloadLine.box.maxX)
            var refWideBox = anchorBox.width >= payloadLine.box.width ? anchorBox : payloadLine.box
            var prevY = anchorBox.midY
            var prevBox = anchorBox
            var refLineHeight = max(anchorBox.height, payloadLine.box.height)
            var bodyHeights: [CGFloat] = [refLineHeight]
            var bodyMidSteps: [CGFloat] = []
            var c = posInCol + 1
            while c < columnIndices.count {
                let idx = columnIndices[c]
                if markedLineIndices.contains(idx) || nonKeyLineIndices.contains(idx) || handledOpenSSHLines.contains(idx) {
                    break
                }
                let line = sortedLines[idx]
                let box = line.box
                if !isSameColumn(box, anchorBox: anchorBox, bodyLeft: bodyLeft, anchorIsBody: true) {
                    c += 1
                    continue
                }
                let dy = prevY - box.midY
                let maxGap = max(0.16, refLineHeight * 2.5)
                if dy > maxGap { break }
                if isAnyPrivateKeyHeader(line.text) || isPrivateKeyFooter(line.text) || isTruncatedPrivateKeyFooter(line.text)
                    || isNonKeyHeader(line.text) || isNonKeyFooter(line.text)
                    || isPuTTYStructuralLine(line.text)
                    || extractOpenSSHKeyLine(in: line.text) != nil
                    || isStandaloneOpenSSHKeyTypeLine(line.text) {
                    break
                }
                let hasBorderBefore = borderBetween(
                    upperBox: prevBox,
                    lowerBox: box,
                    colMinX: colMinX,
                    colMaxX: colMaxX,
                    refWideBox: refWideBox
                )
                if hasBorderBefore { break }

                if let tailBeforeComment = extractWrappedOpenSSHTailBeforeComment(in: line.text) {
                    let tailBox = subrangeNormalizedBox(in: line, range: tailBeforeComment)
                    let tailText = String(line.text[tailBeforeComment])
                    let tailPixel = pixelBox(fromNormalized: tailBox, imageWidth: imageWidth, imageHeight: imageHeight)
                    if tailPixel.width >= 4, tailPixel.height >= 4 {
                        extraPixelRegions.append(
                            SensitiveRegion(
                                kind: .privateKey,
                                imageBoundingBox: tailPixel.integral,
                                matchedPreview: maskPreview(tailText),
                                confidence: line.candidate.confidence
                            )
                        )
                    }
                    handledOpenSSHLines.insert(idx)
                    sawClosingTail = true
                    break
                }
                if isPrivateKeyBodyLine(line.text) {
                    let step = prevBox.midY - box.midY
                    if step >= refLineHeight * 0.5 && step <= refLineHeight * 2.25 {
                        bodyMidSteps.append(step)
                    }
                    wrapIndices.append(idx)
                    handledOpenSSHLines.insert(idx)
                    bodyHeights.append(box.height)
                    refLineHeight = max(refLineHeight, box.height)
                    colMinX = min(colMinX, box.minX)
                    colMaxX = max(colMaxX, box.maxX)
                    if box.width > refWideBox.width { refWideBox = box }
                    bodyLeft = min(bodyLeft, box.minX)
                    prevY = box.midY
                    prevBox = box
                    if line.text.trimmingCharacters(in: .whitespaces).hasSuffix("=") {
                        sawClosingTail = true
                        break
                    }
                    c += 1
                    continue
                }
                // Line 0 already contains the opening OpenSSH Base64 blob, so line 1 (2-line wrapped key
                // like 74-char wrapped `ssh-ed25519` ending in `EzTnXE`, `Ljcjulf`, or `ab==`) is already
                // a valid continuation tail inside the active OpenSSH key block!
                if isPrivateKeyShortWrappedOrTailLine(line.text) {
                    let step = prevBox.midY - box.midY
                    if step >= refLineHeight * 0.5 && step <= refLineHeight * 2.25 {
                        bodyMidSteps.append(step)
                    }
                    wrapIndices.append(idx)
                    handledOpenSSHLines.insert(idx)
                    colMinX = min(colMinX, box.minX)
                    colMaxX = max(colMaxX, box.maxX)
                    prevY = box.midY
                    prevBox = box
                    if line.text.trimmingCharacters(in: .whitespaces).hasSuffix("=") {
                        sawClosingTail = true
                        break
                    }
                    c += 1
                    continue
                }
                if abs(box.minX - bodyLeft) <= 0.03 {
                    let medianH = median(bodyHeights) ?? refLineHeight
                    let medianPitch = median(bodyMidSteps) ?? (medianH * 1.35)
                    let step = prevBox.midY - box.midY
                    if step > 0,
                       step <= max(medianPitch * 1.45, medianH * 2.1),
                       box.height >= medianH * 0.62,
                       box.height <= medianH * 1.35,
                       isUnclosedKeyWrappedTailCandidate(line.text) {
                        wrapIndices.append(idx)
                        handledOpenSSHLines.insert(idx)
                        prevY = box.midY
                        prevBox = box
                        if line.text.trimmingCharacters(in: .whitespaces).hasSuffix("=") {
                            sawClosingTail = true
                        }
                    }
                }
                break
            }

            if !wrapIndices.isEmpty {
                for bIdx in wrapIndices { markedLineIndices.insert(bIdx) }
                detectedBlocks.append(
                    DetectedKeyBlock(
                        bodyLineIndices: wrapIndices,
                        hasBeginHeader: true,
                        hasEndFooter: sawClosingTail,
                        startsWithDERPrefix: true,
                        headerBox: anchorBox,
                        footerBox: nil,
                        colMinX: colMinX,
                        colMaxX: colMaxX
                    )
                )
            } else if !sawClosingTail {
                // Register an unclosed 1-line OpenSSH key with Pass 5 ONLY when the blob looks like a wrapped
                // prefix (e.g. does not already equal a full standard single-line Ed25519/RSA key sitting alone)
                // OR another clipped observation sits directly below. Even safer: Pass 5a already requires
                // text-like clipped pixels at ~1 line pitch and stops at borders/UI text, AND we guard here
                // that the line doesn't already look like a short standalone key when a non-key line follows.
                if payloadText.count >= 40 {
                    detectedBlocks.append(
                        DetectedKeyBlock(
                            bodyLineIndices: [anchorIdx],
                            hasBeginHeader: true,
                            hasEndFooter: false,
                            startsWithDERPrefix: true,
                            headerBox: nil,
                            footerBox: nil,
                            colMinX: colMinX,
                            colMaxX: colMaxX
                        )
                    )
                }
            }
        }

        // Pass 3c: PuTTY Private Key files (`.ppk` v2 & v3, unencrypted & encrypted/protected)
        var handledPuTTYSensitiveLines = Set<Int>()
        for anchorIdx in sortedLines.indices {
            guard !nonKeyLineIndices.contains(anchorIdx) else { continue }
            let anchorText = sortedLines[anchorIdx].text
            guard isPuTTYFileHeader(anchorText) || isPuTTYKeySectionHeader(anchorText) else { continue }

            let anchorBox = sortedLines[anchorIdx].box
            let columnIndices = sortedColumnIndices(
                anchorIdx: anchorIdx,
                anchorBox: anchorBox,
                extraLeftTolerance: false,
                anchorIsBody: false
            )
            guard let posInCol = columnIndices.firstIndex(of: anchorIdx) else { continue }

            enum PuTTYSection { case none, keyLines, hexContinuation }
            var section: PuTTYSection = isPuTTYKeySectionHeader(anchorText) ? .keyLines : .none
            var sectionHeaderBox: CGRect? = isPuTTYKeySectionHeader(anchorText) ? anchorBox : nil
            var currentBodyIndices: [Int] = []
            var bodyLeft: CGFloat?
            var colMinX = anchorBox.minX
            var colMaxX = anchorBox.maxX
            var refWideBox = anchorBox
            var prevY = anchorBox.midY
            var prevBox = anchorBox
            var refLineHeight = anchorBox.height
            var sawClosingMAC = false

            func flushPuTTYKeySection(closed: Bool) {
                guard !currentBodyIndices.isEmpty else { return }
                for bIdx in currentBodyIndices { markedLineIndices.insert(bIdx) }
                detectedBlocks.append(
                    DetectedKeyBlock(
                        bodyLineIndices: currentBodyIndices,
                        hasBeginHeader: true,
                        hasEndFooter: closed,
                        startsWithDERPrefix: true,
                        headerBox: sectionHeaderBox,
                        footerBox: nil,
                        colMinX: colMinX,
                        colMaxX: colMaxX
                    )
                )
                currentBodyIndices.removeAll()
            }

            var c = posInCol + 1
            while c < columnIndices.count {
                let idx = columnIndices[c]
                if nonKeyLineIndices.contains(idx) { break }
                let line = sortedLines[idx]
                let box = line.box
                if let bodyLeft, !isSameColumn(box, anchorBox: anchorBox, bodyLeft: bodyLeft) {
                    c += 1
                    continue
                }
                let dy = prevY - box.midY
                let maxGap = max(0.18, refLineHeight * 2.8)
                if dy > maxGap { break }
                if isAnyPrivateKeyHeader(line.text) || isPrivateKeyFooter(line.text)
                    || isNonKeyHeader(line.text) || isNonKeyFooter(line.text)
                    || isPuTTYFileHeader(line.text) {
                    break
                }
                let hasBorderBefore = borderBetween(
                    upperBox: prevBox,
                    lowerBox: box,
                    colMinX: colMinX,
                    colMaxX: colMaxX,
                    refWideBox: refWideBox
                )
                if hasBorderBefore { break }

                if isPuTTYKeySectionHeader(line.text) {
                    flushPuTTYKeySection(closed: true)
                    section = .keyLines
                    sectionHeaderBox = box
                    prevY = box.midY
                    prevBox = box
                    refLineHeight = max(refLineHeight, box.height)
                    c += 1
                    continue
                }
                if let valRange = puttySensitiveValueRange(in: line.text) {
                    flushPuTTYKeySection(closed: true)
                    if !handledPuTTYSensitiveLines.contains(idx) {
                        let normValBox = subrangeNormalizedBox(in: line, range: valRange)
                        let valText = String(line.text[valRange])
                        partialLineOverrides[idx] = (normValBox, valText)
                        markedLineIndices.insert(idx)
                        handledPuTTYSensitiveLines.insert(idx)
                    }
                    let lower = line.text.lowercased()
                    if lower.contains("private-mac") || lower.contains("private-hash") {
                        sawClosingMAC = true
                    }
                    section = .hexContinuation
                    prevY = box.midY
                    prevBox = box
                    refLineHeight = max(refLineHeight, box.height)
                    c += 1
                    continue
                }
                if isPuTTYSensitiveLabelOnly(line.text) {
                    flushPuTTYKeySection(closed: true)
                    section = .hexContinuation
                    prevY = box.midY
                    prevBox = box
                    c += 1
                    continue
                }
                if isPuTTYMetadataLine(line.text) {
                    flushPuTTYKeySection(closed: true)
                    section = .none
                    prevY = box.midY
                    prevBox = box
                    refLineHeight = max(refLineHeight, box.height)
                    c += 1
                    continue
                }
                if section == .keyLines {
                    let isDirectKeyLine = isPrivateKeyBodyLine(line.text)
                        || (!currentBodyIndices.isEmpty && isPrivateKeyShortWrappedOrTailLine(line.text))
                    var isPuTTYSandwichedOrTail = false
                    if !isDirectKeyLine && !currentBodyIndices.isEmpty {
                        // Look ahead 1-2 lines in the same column for another PuTTY key line or closing structural line
                        // (`Private-MAC:`, `Private-Hash:`, `Key-Derivation:`, `Private-Lines:`, `Argon2-*`, etc.)
                        // so TitleCase / short Base64 tails like `Ljcjulf` inside `Public-Lines`/`Private-Lines` are never missed.
                        var hasPuTTYAhead = false
                        let maxProbe = min(columnIndices.count - 1, c + 2)
                        if c < maxProbe {
                            for p in (c + 1)...maxProbe {
                                let pLine = sortedLines[columnIndices[p]]
                                if let bodyLeft, !isSameColumn(pLine.box, anchorBox: anchorBox, bodyLeft: bodyLeft) {
                                    continue
                                }
                                if box.midY - pLine.box.midY > maxGap { break }
                                if isPuTTYStructuralLine(pLine.text) || isPrivateKeyBodyLine(pLine.text) {
                                    hasPuTTYAhead = true
                                    break
                                }
                                break
                            }
                        }
                        if hasPuTTYAhead && isSandwichedKeyBodyCandidate(line.text) {
                            isPuTTYSandwichedOrTail = true
                        } else if let bodyLeft, abs(box.minX - bodyLeft) <= 0.03, isUnclosedKeyWrappedTailCandidate(line.text) {
                            isPuTTYSandwichedOrTail = true
                        }
                    }
                    if isDirectKeyLine || isPuTTYSandwichedOrTail {
                        if !markedLineIndices.contains(idx) {
                            currentBodyIndices.append(idx)
                        }
                        if isDirectKeyLine {
                            refLineHeight = max(refLineHeight, box.height)
                            if bodyLeft == nil {
                                bodyLeft = box.minX
                                colMinX = box.minX
                            } else {
                                colMinX = min(colMinX, box.minX)
                            }
                            if box.width > refWideBox.width { refWideBox = box }
                        } else if bodyLeft != nil {
                            colMinX = min(colMinX, box.minX)
                        }
                        colMaxX = max(colMaxX, box.maxX)
                        prevY = box.midY
                        prevBox = box
                        c += 1
                        continue
                    }
                } else if section == .hexContinuation && isPureHexLine(line.text) {
                    markedLineIndices.insert(idx)
                    handledPuTTYSensitiveLines.insert(idx)
                    prevY = box.midY
                    prevBox = box
                    c += 1
                    continue
                }
                break
            }
            flushPuTTYKeySection(closed: sawClosingMAC)
        }

        // Also redact standalone PuTTY sensitive fields (`Private-MAC:`, `Private-Hash:`, `Argon2-Salt:`)
        // when the top `PuTTY-User-Key-File-*` header was scrolled out of frame.
        for idx in sortedLines.indices {
            guard !markedLineIndices.contains(idx),
                  !nonKeyLineIndices.contains(idx),
                  !handledPuTTYSensitiveLines.contains(idx) else { continue }
            let line = sortedLines[idx]
            if let valRange = puttySensitiveValueRange(in: line.text) {
                let normValBox = subrangeNormalizedBox(in: line, range: valRange)
                let valText = String(line.text[valRange])
                partialLineOverrides[idx] = (normValBox, valText)
                markedLineIndices.insert(idx)
                handledPuTTYSensitiveLines.insert(idx)
            }
        }

        // Pass 4a: Unanchored DER / OpenSSH / SSH-wire prefix fallback (scrolled or clipped BEGIN header)
        for idx in sortedLines.indices {
            guard !markedLineIndices.contains(idx),
                  !nonKeyLineIndices.contains(idx),
                  !handledOpenSSHLines.contains(idx) else { continue }
            let text = sortedLines[idx].text
            guard matchesProtectedKeyOrCertDERPrefix(text) else { continue }
            let anchorBox = sortedLines[idx].box
            if let block = scanForwardBlock(
                from: idx,
                anchorBox: anchorBox,
                includeAnchorAsBody: true,
                hasBeginHeader: false,
                extraLeftTolerance: false
            ) {
                for bIdx in block.bodyLineIndices { markedLineIndices.insert(bIdx) }
                detectedBlocks.append(block)
            }
        }

        // Pass 4b: Garbled dashed PEM divider ("-----DCULN PALVHIC NCI-----") fallback
        for idx in sortedLines.indices {
            guard !markedLineIndices.contains(idx), !nonKeyLineIndices.contains(idx) else { continue }
            let text = sortedLines[idx].text
            guard isGarbledPEMDivider(text) else { continue }
            let anchorBox = sortedLines[idx].box
            if let block = scanForwardBlock(
                from: idx,
                anchorBox: anchorBox,
                includeAnchorAsBody: false,
                hasBeginHeader: true,
                extraLeftTolerance: true
            ) {
                let firstLineText = sortedLines[block.bodyLineIndices[0]].text
                guard !isNonKeyDERPrefix(firstLineText),
                      hasStrongKeyBlockEvidence(block.bodyLineIndices.map { sortedLines[$0].text }) else {
                    continue
                }
                for bIdx in block.bodyLineIndices { markedLineIndices.insert(bIdx) }
                detectedBlocks.append(block)
            }
        }

        // Pass 4c: Nearby "私钥" / "Private Key" / "CSR" / "Certificate" / "SSH Key" heading above consecutive high-entropy Base64 lines
        for idx in sortedLines.indices {
            guard !markedLineIndices.contains(idx),
                  !nonKeyLineIndices.contains(idx),
                  !isPuTTYStructuralLine(sortedLines[idx].text) else { continue }
            guard isPrivateKeyHeading(sortedLines[idx].text) else { continue }
            let headingBox = sortedLines[idx].box
            let maxHeadingGap = max(0.28, headingBox.height * 3.5)
            // Find candidate lines below the heading aligned horizontally with it
            let belowCandidates = sortedLines.indices.filter { candIdx in
                guard candIdx != idx,
                      !markedLineIndices.contains(candIdx),
                      !nonKeyLineIndices.contains(candIdx),
                      !handledPuTTYSensitiveLines.contains(candIdx) else { return false }
                let box = sortedLines[candIdx].box
                let dy = headingBox.midY - box.midY
                guard dy > 0.015 && dy <= maxHeadingGap else { return false }
                return box.minX >= max(0, headingBox.minX - 0.08)
                    && box.minX <= headingBox.maxX + 0.14
                    && box.maxX > headingBox.minX
            }.sorted { lhs, rhs in
                sortedLines[lhs].box.midY > sortedLines[rhs].box.midY
            }
            guard !belowCandidates.isEmpty else { continue }

            // Allow at most 1 clipped/garbled top line immediately below the heading before the first full body line
            var firstBodyCandidateIdx: Int?
            for (offset, candIdx) in belowCandidates.prefix(2).enumerated() {
                let candText = sortedLines[candIdx].text
                if isNonKeyHeader(candText) || isNonKeyFooter(candText) || isAnyPrivateKeyHeader(candText)
                    || isPrivateKeyHeading(candText) || isPuTTYStructuralLine(candText) {
                    break
                }
                if isPrivateKeyBodyLine(candText) {
                    firstBodyCandidateIdx = candIdx
                    break
                }
                if offset == 0 && isExplicitUILabelOrPhrase(candText) {
                    break
                }
            }
            guard let startBodyIdx = firstBodyCandidateIdx,
                  !isNonKeyDERPrefix(sortedLines[startBodyIdx].text),
                  !looksLikePathURLOrIdentifier(sortedLines[startBodyIdx].text) else { continue }

            let startBox = sortedLines[startBodyIdx].box
            if let block = scanForwardBlock(
                from: startBodyIdx,
                anchorBox: startBox,
                includeAnchorAsBody: true,
                hasBeginHeader: false,
                extraLeftTolerance: false
            ) {
                let texts = block.bodyLineIndices.map { sortedLines[$0].text }
                guard texts.count >= 2,
                      hasStrongKeyBlockEvidence(texts, strictUnanchored: true) else { continue }
                for bIdx in block.bodyLineIndices { markedLineIndices.insert(bIdx) }
                detectedBlocks.append(block)
            }
        }

        // Pass 5: Geometric clipped edge OCR matching + pixel-level edge probing for every detected block
        // Collect left edges of ALL PEM panes (both protected panes like CSR/Cert/Private Key and non-key panes
        // like Public Key) so side-by-side panes stay strictly isolated with zero cross-column bleeding.
        let paneLeftEdges: [CGFloat] = sortedLines.indices
            .filter {
                isNonKeyHeader(sortedLines[$0].text)
                    || isAnyPrivateKeyHeader(sortedLines[$0].text)
                    || isPuTTYFileHeader(sortedLines[$0].text)
            }
            .map { sortedLines[$0].box.minX }

        func rightPaneBoundary(forColumnLeft colLeft: CGFloat) -> CGFloat? {
            paneLeftEdges
                .filter { $0 > colLeft + 0.15 }
                .min()
        }

        for block in detectedBlocks {
            guard !block.bodyLineIndices.isEmpty else { continue }
            let orderedBody = block.bodyLineIndices.sorted {
                sortedLines[$0].box.midY > sortedLines[$1].box.midY
            }
            let bodyBoxes = orderedBody.map { sortedLines[$0].box }
            guard let medianH = median(bodyBoxes.map(\.height)), medianH > 0.002 else { continue }

            // Compute robust 1x single-line pitch (midY, top-edge, bottom-edge steps), excluding 2x gaps
            // caused by Vision OCR dropping a 1-char wrapped line (e.g. wrap width 63: 63+1 alternating).
            var rawMidSteps: [CGFloat] = []
            var rawTopSteps: [CGFloat] = []
            var rawBottomSteps: [CGFloat] = []
            var sequenceBoxes = bodyBoxes
            if let hb = block.headerBox { sequenceBoxes.insert(hb, at: 0) }
            if let fb = block.footerBox { sequenceBoxes.append(fb) }
            for k in 0..<(sequenceBoxes.count - 1) {
                let upper = sequenceBoxes[k]
                let lower = sequenceBoxes[k + 1]
                let dm = upper.midY - lower.midY
                if dm >= medianH * 0.6 && dm <= medianH * 2.25 {
                    rawMidSteps.append(dm)
                    let dt = upper.maxY - lower.maxY
                    if dt >= medianH * 0.5 && dt <= medianH * 2.45 { rawTopSteps.append(dt) }
                    let db = upper.minY - lower.minY
                    if db >= medianH * 0.5 && db <= medianH * 2.45 { rawBottomSteps.append(db) }
                }
            }
            func filterSingleLineCluster(_ values: [CGFloat]) -> [CGFloat] {
                guard let lo = values.min(), let hi = values.max(), hi / max(0.0001, lo) >= 1.65 else {
                    return values
                }
                let clustered = values.filter { $0 <= lo * 1.42 }
                return clustered.isEmpty ? values : clustered
            }
            let pitchMid = median(filterSingleLineCluster(rawMidSteps)) ?? (medianH * 1.45)
            let pitchTop = median(filterSingleLineCluster(rawTopSteps)) ?? pitchMid
            let pitchBottom = median(filterSingleLineCluster(rawBottomSteps)) ?? pitchMid

            let bodyMinX = bodyBoxes.map(\.minX).min() ?? block.colMinX
            let bodyMaxX = bodyBoxes.map(\.maxX).max() ?? block.colMaxX
            let colMinX = bodyMinX
            var colMaxX = bodyMaxX - bodyMinX > 0.15 ? bodyMaxX : max(bodyMaxX, block.colMaxX)
            if let rightBoundary = rightPaneBoundary(forColumnLeft: colMinX) {
                colMaxX = min(colMaxX, max(colMinX + 0.08, rightBoundary - 0.01))
            }

            let firstBodyBox = bodyBoxes[0]
            let lastBodyBox = bodyBoxes[bodyBoxes.count - 1]
            let refWideBox = bodyBoxes.max(by: { $0.width < $1.width }) ?? lastBodyBox
            let refWidePixelBox = rawPixelBox(fromNormalized: refWideBox, imageWidth: imageWidth, imageHeight: imageHeight)
            let hPx = medianH * imageHeight
            let colLeftPx = max(0, (colMinX - 0.01) * imageWidth)
            let colRightPx = min(imageWidth, (colMaxX + 0.01) * imageWidth)

            // 5c. Interior OCR-dropped-line pixel probing: recover single-char (or short) wrapped
            //     Base64 lines dropped by Vision OCR inside ~2x-pitch gaps of a verified key block.
            if hPx >= 8, colRightPx - colLeftPx >= max(16, hPx) {
                for k in 0..<(sequenceBoxes.count - 1) {
                    let upper = sequenceBoxes[k]
                    let lower = sequenceBoxes[k + 1]
                    let dm = upper.midY - lower.midY
                    guard dm >= pitchMid * 1.60 && dm <= pitchMid * 2.65 else { continue }
                    // Skip if Vision already observed any text line inside this column within the gap
                    // (e.g. encrypted PEM `Proc-Type:` / `DEK-Info:` metadata header or rejected UI text).
                    let hasExistingOCRInGap = sortedLines.contains { line in
                        let b = line.box
                        return b.maxX > colMinX - 0.02 && b.minX < colMaxX + 0.02
                            && b.midY < upper.minY + medianH * 0.15
                            && b.midY > lower.maxY - medianH * 0.15
                    }
                    if hasExistingOCRInGap { continue }

                    let upperPx = rawPixelBox(fromNormalized: upper, imageWidth: imageWidth, imageHeight: imageHeight)
                    let lowerPx = rawPixelBox(fromNormalized: lower, imageWidth: imageWidth, imageHeight: imageHeight)
                    let stripTop = upperPx.maxY + 2
                    let stripBottom = lowerPx.minY - 2
                    guard stripBottom - stripTop >= max(4, hPx * 0.45) else { continue }
                    if hasHorizontalBorderBetween(
                        in: image,
                        colLeftPx: colLeftPx,
                        colRightPx: colRightPx,
                        topY: upperPx.maxY + 1,
                        bottomY: lowerPx.minY - 1,
                        refBodyRect: refWidePixelBox
                    ) {
                        continue
                    }
                    let stripRect = CGRect(
                        x: colLeftPx,
                        y: stripTop,
                        width: colRightPx - colLeftPx,
                        height: stripBottom - stripTop
                    )
                    if let probed = probeInteriorDroppedLinePixels(
                        in: image,
                        refBodyRect: refWidePixelBox,
                        stripRect: stripRect,
                        lineHeightPx: hPx,
                        expectedMidY: (upperPx.midY + lowerPx.midY) / 2.0
                    ) {
                        extraPixelRegions.append(
                            SensitiveRegion(
                                kind: .privateKey,
                                imageBoundingBox: probed.integral,
                                matchedPreview: "••••",
                                confidence: 0.65
                            )
                        )
                    }
                }
            }

            func isClippedRowCandidateTextAllowed(_ line: OCRTextLine, height: CGFloat) -> Bool {
                guard height <= medianH * 0.92 else { return false }
                let trimmed = line.text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { return false }
                if isAnyPrivateKeyHeader(trimmed) || isPrivateKeyFooter(trimmed) || isTruncatedPrivateKeyFooter(trimmed)
                    || isNonKeyHeader(trimmed) || isNonKeyFooter(trimmed)
                    || isPuTTYStructuralLine(trimmed)
                    || isGarbledPEMDivider(trimmed) || isPrivateKeyHeading(trimmed)
                    || matchesFirst(splitPEMMarkerFragmentRegex, trimmed) {
                    return false
                }
                if isExplicitUILabelOrPhrase(trimmed) || isPlausibleMetadataBadge(trimmed) {
                    return false
                }
                return true
            }

            // 5a. Clipped BOTTOM edge (when no END footer was seen)
            if !block.hasEndFooter {
                let lastPx = rawPixelBox(fromNormalized: lastBodyBox, imageWidth: imageWidth, imageHeight: imageHeight)
                var clippedBottomIndices: [Int] = []
                var hadRejectedOCROnBottomRow = false
                var maxAllowedProbeBottomY = imageHeight

                for idx in sortedLines.indices {
                    guard !markedLineIndices.contains(idx), !nonKeyLineIndices.contains(idx) else { continue }
                    let line = sortedLines[idx]
                    let box = line.box
                    // Must overlap horizontally with the block's column span
                    guard box.maxX > colMinX - 0.02 && box.minX < colMaxX + 0.02 else { continue }
                    // Must sit below lastBodyBox
                    guard box.midY < lastBodyBox.minY + medianH * 0.15 else { continue }
                    let topStep = lastBodyBox.maxY - box.maxY
                    let midStep = lastBodyBox.midY - box.midY
                    let candPx = rawPixelBox(fromNormalized: box, imageWidth: imageWidth, imageHeight: imageHeight)
                    let withinColumn = box.minX >= colMinX - 0.04 && box.maxX <= colMaxX + 0.04 && box.maxX > colMinX
                    let inClippedBand = withinColumn
                        && topStep >= pitchTop * 0.50 && topStep <= pitchTop * 1.55
                        && midStep >= pitchMid * 0.45 && midStep <= pitchMid * 1.55
                    if !inClippedBand {
                        // Clamp pixel probe strictly above any non-key OCR line sitting just below the band
                        // (e.g. a UI button at ~1.6x pitch without a separating border).
                        if topStep > 0 && topStep <= pitchTop * 2.4 && candPx.minY > lastPx.maxY {
                            maxAllowedProbeBottomY = min(maxAllowedProbeBottomY, candPx.minY - 1)
                        }
                        continue
                    }
                    if hasHorizontalBorderBetween(
                        in: image,
                        colLeftPx: colLeftPx,
                        colRightPx: colRightPx,
                        topY: lastPx.maxY + 1,
                        bottomY: candPx.minY,
                        refBodyRect: refWidePixelBox
                    ) {
                        hadRejectedOCROnBottomRow = true
                        continue
                    }
                    if isClippedRowCandidateTextAllowed(line, height: box.height) {
                        clippedBottomIndices.append(idx)
                    } else {
                        hadRejectedOCROnBottomRow = true
                    }
                }

                // Pixel-level bottom edge probing (for OCR-invisible <=25% clipped lines OR partial OCR on clipped row)
                var probedBottomRect: CGRect?
                if !hadRejectedOCROnBottomRow, hPx >= 8, colRightPx - colLeftPx >= max(16, hPx) {
                    let pitchTopPx = pitchTop * imageHeight
                    let expectedTopPx = lastPx.minY + pitchTopPx
                    if expectedTopPx < imageHeight - 1 {
                        let stripTop = max(lastPx.maxY + 2, expectedTopPx - hPx * 0.25)
                        let stripBottom = min(imageHeight, min(maxAllowedProbeBottomY, expectedTopPx + hPx * 1.10))
                        if stripBottom - stripTop >= 2 {
                            let stripRect = CGRect(x: colLeftPx, y: stripTop, width: colRightPx - colLeftPx, height: stripBottom - stripTop)
                            probedBottomRect = probeClippedEdgePixels(
                                in: image,
                                refBodyRect: refWidePixelBox,
                                stripRect: stripRect,
                                lineHeightPx: hPx,
                                isBottom: true,
                                expectedAnchorY: expectedTopPx,
                                allowAnywhereInColumn: !clippedBottomIndices.isEmpty
                            )
                        }
                    }
                }

                if !clippedBottomIndices.isEmpty {
                    var unionBox = CGRect.null
                    var previewText = ""
                    var maxConf: Float = 0.5
                    for cIdx in clippedBottomIndices {
                        let cLine = sortedLines[cIdx]
                        let b = pixelBox(fromNormalized: cLine.box, imageWidth: imageWidth, imageHeight: imageHeight)
                        unionBox = unionBox.isNull ? b : unionBox.union(b)
                        if previewText.isEmpty { previewText = cLine.text }
                        maxConf = max(maxConf, cLine.candidate.confidence)
                    }
                    if let probed = probedBottomRect {
                        unionBox = unionBox.union(probed)
                    }
                    let finalBox = unionBox.intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)).integral
                    if finalBox.width >= 4, finalBox.height >= 2 {
                        extraPixelRegions.append(
                            SensitiveRegion(
                                kind: .privateKey,
                                imageBoundingBox: finalBox,
                                matchedPreview: maskPreview(previewText),
                                confidence: maxConf
                            )
                        )
                    }
                } else if let probed = probedBottomRect, probed.width >= 4, probed.height >= 2 {
                    extraPixelRegions.append(
                        SensitiveRegion(
                            kind: .privateKey,
                            imageBoundingBox: probed.integral,
                            matchedPreview: "••••",
                            confidence: 0.55
                        )
                    )
                }
            }

            // 5b. Clipped TOP edge (when no BEGIN header was seen AND first body line isn't a DER/OpenSSH key start)
            if !block.hasBeginHeader && !block.startsWithDERPrefix {
                let firstPx = rawPixelBox(fromNormalized: firstBodyBox, imageWidth: imageWidth, imageHeight: imageHeight)
                var clippedTopIndices: [Int] = []
                var hadRejectedOCROnTopRow = false
                var minAllowedProbeTopY: CGFloat = 0

                for idx in sortedLines.indices {
                    guard !markedLineIndices.contains(idx), !nonKeyLineIndices.contains(idx) else { continue }
                    let line = sortedLines[idx]
                    let box = line.box
                    guard box.maxX > colMinX - 0.02 && box.minX < colMaxX + 0.02 else { continue }
                    guard box.midY > firstBodyBox.maxY - medianH * 0.15 else { continue }
                    let bottomStep = box.minY - firstBodyBox.minY
                    let midStep = box.midY - firstBodyBox.midY
                    let candPx = rawPixelBox(fromNormalized: box, imageWidth: imageWidth, imageHeight: imageHeight)
                    let withinColumn = box.minX >= colMinX - 0.04 && box.maxX <= colMaxX + 0.04 && box.maxX > colMinX
                    let inClippedBand = withinColumn
                        && bottomStep >= pitchBottom * 0.50 && bottomStep <= pitchBottom * 1.55
                        && midStep >= pitchMid * 0.45 && midStep <= pitchMid * 1.55
                    if !inClippedBand {
                        if bottomStep > 0 && bottomStep <= pitchBottom * 2.4 && candPx.maxY < firstPx.minY {
                            minAllowedProbeTopY = max(minAllowedProbeTopY, candPx.maxY + 1)
                        }
                        continue
                    }
                    if hasHorizontalBorderBetween(
                        in: image,
                        colLeftPx: colLeftPx,
                        colRightPx: colRightPx,
                        topY: candPx.maxY,
                        bottomY: firstPx.minY - 1,
                        refBodyRect: refWidePixelBox
                    ) {
                        hadRejectedOCROnTopRow = true
                        continue
                    }
                    if isClippedRowCandidateTextAllowed(line, height: box.height) {
                        clippedTopIndices.append(idx)
                    } else {
                        hadRejectedOCROnTopRow = true
                    }
                }

                var probedTopRect: CGRect?
                if !hadRejectedOCROnTopRow, hPx >= 8, colRightPx - colLeftPx >= max(16, hPx) {
                    let pitchBottomPx = pitchBottom * imageHeight
                    let expectedBottomPx = firstPx.maxY - pitchBottomPx
                    if expectedBottomPx > 1 {
                        let stripTop = max(0, max(minAllowedProbeTopY, expectedBottomPx - hPx * 1.10))
                        let stripBottom = min(firstPx.minY - 2, expectedBottomPx + hPx * 0.25)
                        if stripBottom - stripTop >= 2 {
                            let stripRect = CGRect(x: colLeftPx, y: stripTop, width: colRightPx - colLeftPx, height: stripBottom - stripTop)
                            probedTopRect = probeClippedEdgePixels(
                                in: image,
                                refBodyRect: refWidePixelBox,
                                stripRect: stripRect,
                                lineHeightPx: hPx,
                                isBottom: false,
                                expectedAnchorY: expectedBottomPx,
                                allowAnywhereInColumn: !clippedTopIndices.isEmpty
                            )
                        }
                    }
                }

                if !clippedTopIndices.isEmpty {
                    var unionBox = CGRect.null
                    var previewText = ""
                    var maxConf: Float = 0.5
                    for cIdx in clippedTopIndices {
                        let cLine = sortedLines[cIdx]
                        let b = pixelBox(fromNormalized: cLine.box, imageWidth: imageWidth, imageHeight: imageHeight)
                        unionBox = unionBox.isNull ? b : unionBox.union(b)
                        if previewText.isEmpty { previewText = cLine.text }
                        maxConf = max(maxConf, cLine.candidate.confidence)
                    }
                    if let probed = probedTopRect {
                        unionBox = unionBox.union(probed)
                    }
                    let finalBox = unionBox.intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)).integral
                    if finalBox.width >= 4, finalBox.height >= 2 {
                        extraPixelRegions.append(
                            SensitiveRegion(
                                kind: .privateKey,
                                imageBoundingBox: finalBox,
                                matchedPreview: maskPreview(previewText),
                                confidence: maxConf
                            )
                        )
                    }
                } else if let probed = probedTopRect, probed.width >= 4, probed.height >= 2 {
                    extraPixelRegions.append(
                        SensitiveRegion(
                            kind: .privateKey,
                            imageBoundingBox: probed.integral,
                            matchedPreview: "••••",
                            confidence: 0.55
                        )
                    )
                }
            }
        }

        func clippedLeftPrefixBox(for line: OCRTextLine, rightLimit: CGFloat) -> (box: CGRect, text: String)? {
            let fullBox = line.box
            guard fullBox.maxX > rightLimit + 0.02, line.text.contains(where: { $0.isWhitespace }) else {
                return nil
            }
            var prefixEnd = line.text.startIndex
            var cursor = line.text.startIndex
            while cursor < line.text.endIndex {
                while cursor < line.text.endIndex && line.text[cursor].isWhitespace {
                    cursor = line.text.index(after: cursor)
                }
                let tokenStart = cursor
                while cursor < line.text.endIndex && !line.text[cursor].isWhitespace {
                    cursor = line.text.index(after: cursor)
                }
                guard tokenStart < cursor else { break }
                let tokenBox = subrangeNormalizedBox(in: line, range: tokenStart..<cursor)
                if tokenBox.minX >= rightLimit - 0.02 {
                    break
                }
                prefixEnd = cursor
            }
            guard prefixEnd > line.text.startIndex else { return nil }
            let range = line.text.startIndex..<prefixEnd
            let normBox = subrangeNormalizedBox(in: line, range: range)
            return (normBox, String(line.text[range]))
        }

        var trimmedLineOverrides: [Int: (normBox: CGRect, text: String)] = partialLineOverrides
        for idx in markedLineIndices where trimmedLineOverrides[idx] == nil {
            let line = sortedLines[idx]
            if let rightLimit = rightPaneBoundary(forColumnLeft: line.box.minX),
               let trimmed = clippedLeftPrefixBox(for: line, rightLimit: rightLimit) {
                trimmedLineOverrides[idx] = (trimmed.box, trimmed.text)
            }
        }

        for idx in markedLineIndices.sorted() {
            let line = sortedLines[idx]
            let normBox = trimmedLineOverrides[idx]?.normBox ?? line.box
            let previewSource = trimmedLineOverrides[idx]?.text ?? line.text
            var box = pixelBox(fromNormalized: normBox, imageWidth: imageWidth, imageHeight: imageHeight)
            // When a non-key pane sits immediately to the right (narrow gutter), trim any trailing
            // whitespace/padding from Vision's box so the redaction stays strictly inside the left pane.
            if let rightBoundary = rightPaneBoundary(forColumnLeft: normBox.minX),
               box.maxX > rightBoundary * imageWidth - 20 {
                let clampMaxX = trimRightTrailingWhitespace(
                    in: image,
                    box: box,
                    rightPaneMinXPx: rightBoundary * imageWidth
                )
                if clampMaxX > box.minX + 8 && clampMaxX < box.maxX {
                    box = CGRect(x: box.minX, y: box.minY, width: clampMaxX - box.minX, height: box.height)
                }
            }
            guard box.width >= 4, box.height >= 4 else { continue }
            results.append(
                SensitiveRegion(
                    kind: .privateKey,
                    imageBoundingBox: box.integral,
                    matchedPreview: maskPreview(previewSource),
                    confidence: line.candidate.confidence
                )
            )
        }
        results.append(contentsOf: extraPixelRegions)
    }

    // MARK: - Merged Cross-Pane Row Splitting

    private static let inlinePEMMarkerRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: "(?:[\(pemDashChars)]\\s*){1,}(?:BEGIN|END)\\s+[A-Z0-9]",
            options: [.caseInsensitive]
        )
    }()

    /// Vision often merges two side-by-side panes separated by a narrow gutter into one observation
    /// (e.g. `"MIIEv…daA ——---BEGIN CERTIFICATE-————"` or `"R8tY…a4nMQSwCQ…"`). Split such rows into
    /// per-pane segments so column isolation and CSR/Certificate exclusion work on each pane separately.
    private static func splitMergedPaneRows(_ lines: [OCRTextLine]) -> [OCRTextLine] {
        guard lines.count >= 2 else { return lines }

        func makeSegment(_ line: OCRTextLine, from lower: Int, to upper: Int) -> OCRTextLine? {
            let chars = Array(line.text)
            var lo = lower
            var hi = upper
            while lo < hi, chars[lo].isWhitespace { lo += 1 }
            while hi > lo, chars[hi - 1].isWhitespace { hi -= 1 }
            guard lo < hi else { return nil }
            let start = line.text.index(line.text.startIndex, offsetBy: lo)
            let end = line.text.index(line.text.startIndex, offsetBy: hi)
            // Proportional estimate (Base64 is usually monospaced); used when Vision's word-granular
            // sub-box covers more than this segment (no whitespace at the pane boundary).
            let total = CGFloat(max(1, chars.count))
            let full = line.box
            let proportional = CGRect(
                x: full.minX + full.width * CGFloat(lo) / total,
                y: full.minY,
                width: full.width * CGFloat(hi - lo) / total,
                height: full.height
            )
            var box = proportional
            let startsAtBoundary = (lo == 0) || chars[lo - 1].isWhitespace
            let endsAtBoundary = (hi == chars.count) || chars[hi].isWhitespace
            if startsAtBoundary && endsAtBoundary,
               let sub = line.subBox(for: start..<end),
               sub.width > 0,
               sub.width <= proportional.width * 1.4 + 0.01 {
                box = sub
            }
            guard box.width > 0 else { return nil }
            return OCRTextLine(
                text: String(line.text[start..<end]),
                candidate: line.candidate,
                observation: line.observation,
                box: box,
                sourceOffset: line.sourceOffset + lo
            )
        }

        // 1. Split rows at a mid-line PEM BEGIN/END marker preceded by a gap and a Base64 body run.
        var paneEdges: [CGFloat] = []
        var stage1: [OCRTextLine] = []
        stage1.reserveCapacity(lines.count)
        for line in lines {
            let ns = NSRange(line.text.startIndex..<line.text.endIndex, in: line.text)
            var didSplit = false
            for match in inlinePEMMarkerRegex.matches(in: line.text, options: [], range: ns) {
                guard let markerRange = Range(match.range, in: line.text),
                      markerRange.lowerBound > line.text.startIndex else { continue }
                let prefix = line.text[line.text.startIndex..<markerRange.lowerBound]
                // Allow splitting both when separated by whitespace AND when Vision dropped the space
                // across a narrow gutter right before `----BEGIN`/`----END` (e.g. `...SdaA——--BEGIN PUBLIC KEY`).
                let markerStartsWithMultiDash = line.text[markerRange].prefix(2).allSatisfy { pemDashChars.contains($0) }
                guard (prefix.last?.isWhitespace == true) || markerStartsWithMultiDash else { continue }
                let prefixText = String(prefix).trimmingCharacters(in: .whitespaces)
                guard prefixText.count >= 16,
                      !matchesFirst(inlinePEMMarkerRegex, prefixText),
                      isPrivateKeyBodyLine(prefixText) else { continue }
                let splitAt = line.text.distance(from: line.text.startIndex, to: markerRange.lowerBound)
                if let left = makeSegment(line, from: 0, to: splitAt),
                   let right = makeSegment(line, from: splitAt, to: line.text.count),
                   right.box.minX - left.box.maxX >= -0.005 {
                    stage1.append(left)
                    stage1.append(right)
                    paneEdges.append(right.box.minX)
                    didSplit = true
                }
                break
            }
            if !didSplit { stage1.append(line) }
        }
        guard !paneEdges.isEmpty else { return lines }

        // 2. Split other rows that straddle a discovered pane edge (with or without whitespace between panes).
        var output: [OCRTextLine] = []
        output.reserveCapacity(stage1.count + 4)
        for line in stage1 {
            guard let edge = paneEdges.first(where: { line.box.minX < $0 - 0.05 && line.box.maxX > $0 + 0.05 }) else {
                output.append(line)
                continue
            }
            let count = line.text.count
            guard count >= 8 else {
                output.append(line)
                continue
            }
            // Largest k such that text[0..<k] ends left of the pane edge (binary search on substring boxes).
            var lo = 1
            var hi = count - 1
            var best = 0
            while lo <= hi {
                let mid = (lo + hi) / 2
                let end = line.text.index(line.text.startIndex, offsetBy: mid)
                if let box = line.subBox(for: line.text.startIndex..<end), box.maxX <= edge - 0.002 {
                    best = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            if best < 8 {
                // Word-granular sub-boxes could not bisect a gap-less merged token: split proportionally.
                let frac = (edge - 0.002 - line.box.minX) / max(0.0001, line.box.width)
                best = Int((frac * CGFloat(count)).rounded(.down))
            }
            guard best >= 8, count - best >= 8,
                  let left = makeSegment(line, from: 0, to: best),
                  let right = makeSegment(line, from: best, to: count) else {
                output.append(line)
                continue
            }
            output.append(left)
            output.append(right)
        }

        // 3. Also trim left-segment right edges when Vision's word-level subBox bleeds into the narrow
        //    gutter past actual ink right next to a discovered pane edge.
        return output.sorted { lhs, rhs in
            if abs(lhs.box.midY - rhs.box.midY) > 0.012 { return lhs.box.midY > rhs.box.midY }
            return lhs.box.minX < rhs.box.minX
        }
    }

    /// Reassembles same-row Vision Rev 3 observations when per-script segmentation splits a single
    /// PEM header/footer line into adjacent fragments (e.g. Japanese Katakana `"ーーーーーEND"` + English
    /// `"PRIVATE KEY-----"` with ~0 horizontal gap on the same baseline).
    private static func mergeSplitPEMMarkerRows(_ lines: [OCRTextLine]) -> [OCRTextLine] {
        guard lines.count >= 2 else { return lines }

        func isCompletePEMMarker(_ text: String) -> Bool {
            isAnyPrivateKeyHeader(text)
                || isPrivateKeyFooter(text)
                || isTruncatedPrivateKeyFooter(text)
                || isNonKeyHeader(text)
                || isNonKeyFooter(text)
        }

        // Group into horizontal visual rows (top-to-bottom), each sorted left-to-right.
        let ordered = lines.sorted { lhs, rhs in
            if abs(lhs.box.midY - rhs.box.midY) > 0.008 { return lhs.box.midY > rhs.box.midY }
            return lhs.box.minX < rhs.box.minX
        }
        var rows: [[OCRTextLine]] = []
        for line in ordered {
            if var lastRow = rows.last,
               let ref = lastRow.first,
               abs(line.box.midY - ref.box.midY) <= max(0.012, min(line.box.height, ref.box.height) * 0.55) {
                lastRow.append(line)
                rows[rows.count - 1] = lastRow
            } else {
                rows.append([line])
            }
        }

        var output: [OCRTextLine] = []
        output.reserveCapacity(lines.count)
        for row in rows {
            let sortedRow = row.sorted { $0.box.minX < $1.box.minX }
            var i = 0
            while i < sortedRow.count {
                let first = sortedRow[i]
                var mergedSpan = 1
                var mergedText: String?
                var mergedBox = first.box

                if !isCompletePEMMarker(first.text) {
                    // Try merging 2 or 3 horizontally touching fragments on the same row into a PEM marker.
                    let maxSpan = min(3, sortedRow.count - i)
                    if maxSpan >= 2 {
                        for span in stride(from: maxSpan, through: 2, by: -1) {
                            let slice = Array(sortedRow[i..<(i + span)])
                            // None of the fragments alone may already be a complete PEM marker.
                            if slice.contains(where: { isCompletePEMMarker($0.text) }) { continue }
                            var adjacent = true
                            for k in 0..<(slice.count - 1) {
                                let a = slice[k].box
                                let b = slice[k + 1].box
                                let gap = b.minX - a.maxX
                                let maxGap = max(0.045, min(a.height, b.height) * 2.2)
                                if gap < -0.01 || gap > maxGap {
                                    adjacent = false
                                    break
                                }
                            }
                            guard adjacent else { continue }
                            let spaced = slice.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
                            let tight = slice.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined()
                            let chosen: String?
                            if isCompletePEMMarker(spaced) {
                                chosen = spaced
                            } else if isCompletePEMMarker(tight) {
                                chosen = tight
                            } else {
                                chosen = nil
                            }
                            if let chosen {
                                mergedSpan = span
                                mergedText = chosen
                                mergedBox = slice.dropFirst().reduce(first.box) { $0.union($1.box) }
                                break
                            }
                        }
                    }
                }

                if mergedSpan > 1, let mergedText {
                    output.append(
                        OCRTextLine(
                            text: mergedText,
                            candidate: first.candidate,
                            observation: first.observation,
                            box: mergedBox,
                            sourceOffset: 0,
                            canSubBox: false
                        )
                    )
                    i += mergedSpan
                } else {
                    output.append(first)
                    i += 1
                }
            }
        }

        return output.sorted { lhs, rhs in
            if abs(lhs.box.midY - rhs.box.midY) > 0.012 { return lhs.box.midY > rhs.box.midY }
            return lhs.box.minX < rhs.box.minX
        }
    }

    // MARK: - Pixel-Level Clipped Edge Probing

    private struct RGBAStrip {
        let rect: CGRect
        let width: Int
        let height: Int
        let pixels: [UInt8]

        @inline(__always)
        func rgba(x: Int, y: Int) -> (Int, Int, Int, Int) {
            let offset = (y * width + x) * 4
            return (Int(pixels[offset]), Int(pixels[offset + 1]), Int(pixels[offset + 2]), Int(pixels[offset + 3]))
        }
    }

    /// Safely renders a small cropped region of any `CGImage` (any color space, bit depth, or alpha layout)
    /// into an 8-bit top-down RGBA buffer.
    private static func sampleRGBAStrip(in image: CGImage, pixelRect: CGRect) -> RGBAStrip? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let clamped = pixelRect.integral.intersection(bounds)
        guard !clamped.isNull, !clamped.isEmpty else { return nil }
        let w = Int(clamped.width)
        let h = Int(clamped.height)
        guard w >= 4, h >= 2, w <= 16_384, h <= 512 else { return nil }
        guard let cropped = image.cropping(to: clamped) else { return nil }

        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn: Bool = pixels.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        return RGBAStrip(rect: clamped, width: w, height: h, pixels: pixels)
    }

    /// Trims empty gutter whitespace off the right side of a left-pane box when a non-key pane sits
    /// right next to it, keeping a 2px safety margin past the last foreground ink column.
    private static func trimRightTrailingWhitespace(
        in image: CGImage,
        box: CGRect,
        rightPaneMinXPx: CGFloat
    ) -> CGFloat {
        let searchLeft = max(box.minX, rightPaneMinXPx - max(48, box.height * 2.5))
        let searchRight = min(box.maxX, rightPaneMinXPx - 1)
        guard searchRight - searchLeft >= 6 else { return box.maxX }
        let stripRect = CGRect(x: searchLeft, y: box.minY, width: searchRight - searchLeft, height: box.height)
        guard let strip = sampleRGBAStrip(in: image, pixelRect: stripRect) else { return box.maxX }

        var rs: [Int] = [], gs: [Int] = [], bs: [Int] = [], alphas: [Int] = []
        let stepX = max(1, strip.width / 32)
        let stepY = max(1, strip.height / 8)
        for y in stride(from: 0, to: strip.height, by: stepY) {
            for x in stride(from: 0, to: strip.width, by: stepX) {
                let (r, g, b, a) = strip.rgba(x: x, y: y)
                rs.append(r); gs.append(g); bs.append(b); alphas.append(a)
            }
        }
        guard !rs.isEmpty else { return box.maxX }
        rs.sort(); gs.sort(); bs.sort(); alphas.sort()
        let mid = rs.count / 2
        let bgR = rs[mid], bgG = gs[mid], bgB = bs[mid], bgA = alphas[mid]

        var colHasInk = [Bool](repeating: false, count: strip.width)
        for x in 0..<strip.width {
            var fgCount = 0
            for y in 0..<strip.height {
                let (r, g, b, a) = strip.rgba(x: x, y: y)
                let d = max(abs(r - bgR), abs(g - bgG), abs(b - bgB), abs(a - bgA))
                if d >= 28 {
                    fgCount += 1
                    if fgCount >= 2 {
                        colHasInk[x] = true
                        break
                    }
                }
            }
        }
        // Find the widest empty-gutter gap (>= 12px) separating the left pane from any right-pane ink
        // that bled slightly past `rightPaneMinXPx` (e.g. proportional split estimate offset by a few px).
        let minGutterPx = max(12, Int(box.height * 0.45))
        var bestGapStart = -1
        var bestGapLen = 0
        var curGapStart = -1
        for x in 0..<strip.width {
            if !colHasInk[x] {
                if curGapStart < 0 { curGapStart = x }
                let len = x - curGapStart + 1
                if len >= minGutterPx && len >= bestGapLen {
                    bestGapLen = len
                    bestGapStart = curGapStart
                }
            } else {
                curGapStart = -1
            }
        }
        if bestGapStart > 0 {
            return min(box.maxX, strip.rect.minX + CGFloat(bestGapStart) + 2.0)
        }
        guard let lastInkX = (0..<strip.width).last(where: { colHasInk[$0] }) else { return box.maxX }
        return min(box.maxX, strip.rect.minX + CGFloat(lastInkX + 1) + 2.0)
    }

    /// Detects a solid continuous horizontal container border / divider line strictly between two vertical
    /// coordinates (`topY..<bottomY`) across the column width so Pass 5a/5b do not reach outside a textarea.
    private static func hasHorizontalBorderBetween(
        in image: CGImage,
        colLeftPx: CGFloat,
        colRightPx: CGFloat,
        topY: CGFloat,
        bottomY: CGFloat,
        refBodyRect: CGRect
    ) -> Bool {
        let gapHeight = bottomY - topY
        guard gapHeight >= 2, colRightPx - colLeftPx >= 60 else { return false }
        let gapRect = CGRect(x: colLeftPx, y: topY, width: colRightPx - colLeftPx, height: gapHeight)
        guard let refStrip = sampleRGBAStrip(in: image, pixelRect: refBodyRect.insetBy(dx: 0, dy: -2)),
              let gapStrip = sampleRGBAStrip(in: image, pixelRect: gapRect) else {
            return false
        }
        var rs: [Int] = [], gs: [Int] = [], bs: [Int] = [], alphas: [Int] = []
        let stepX = max(1, refStrip.width / 60)
        let stepY = max(1, refStrip.height / 8)
        for y in stride(from: 0, to: refStrip.height, by: stepY) {
            for x in stride(from: 0, to: refStrip.width, by: stepX) {
                let (r, g, b, a) = refStrip.rgba(x: x, y: y)
                rs.append(r); gs.append(g); bs.append(b); alphas.append(a)
            }
        }
        guard !rs.isEmpty else { return false }
        rs.sort(); gs.sort(); bs.sort(); alphas.sort()
        let mid = rs.count / 2
        let bgR = rs[mid], bgG = gs[mid], bgB = bs[mid], bgA = alphas[mid]

        let w = gapStrip.width
        let h = gapStrip.height
        let minBorderRun = max(60, Int(Double(w) * 0.55))
        for y in 0..<h {
            var curRun = 0
            var maxRun = 0
            var diffCount = 0
            for x in 0..<w {
                let (r, g, b, a) = gapStrip.rgba(x: x, y: y)
                let d = max(abs(r - bgR), abs(g - bgG), abs(b - bgB), abs(a - bgA))
                if d >= 12 {
                    diffCount += 1
                    curRun += 1
                    if curRun > maxRun { maxRun = curRun }
                } else {
                    curRun = 0
                }
            }
            if maxRun >= minBorderRun && Double(diffCount) / Double(w) >= 0.60 {
                return true
            }
        }
        return false
    }

    /// Probes a small cropped strip one line-pitch beyond an unclosed PEM key block for clipped
    /// glyph strokes (<=25% visible or partially OCR'd), rejecting container borders and resize handles.
    private static func probeClippedEdgePixels(
        in image: CGImage,
        refBodyRect: CGRect,
        stripRect: CGRect,
        lineHeightPx: CGFloat,
        isBottom: Bool,
        expectedAnchorY: CGFloat,
        allowAnywhereInColumn: Bool
    ) -> CGRect? {
        guard let refStrip = sampleRGBAStrip(in: image, pixelRect: refBodyRect.insetBy(dx: 0, dy: -2)),
              let probe = sampleRGBAStrip(in: image, pixelRect: stripRect) else {
            return nil
        }

        // 1. Sample local background RGBA from median of the adjacent full body line strip
        var rs: [Int] = []
        var gs: [Int] = []
        var bs: [Int] = []
        var alphas: [Int] = []
        let stepX = max(1, refStrip.width / 80)
        let stepY = max(1, refStrip.height / 12)
        for y in stride(from: 0, to: refStrip.height, by: stepY) {
            for x in stride(from: 0, to: refStrip.width, by: stepX) {
                let (r, g, b, a) = refStrip.rgba(x: x, y: y)
                rs.append(r)
                gs.append(g)
                bs.append(b)
                alphas.append(a)
            }
        }
        guard !rs.isEmpty else { return nil }
        rs.sort(); gs.sort(); bs.sort(); alphas.sort()
        let mid = rs.count / 2
        let bgR = rs[mid]
        let bgG = gs[mid]
        let bgB = bs[mid]
        let bgA = alphas[mid]
        let bgLuma = (bgR * 299 + bgG * 587 + bgB * 114) / 1000

        // 2. Estimate foreground text contrast and brightness polarity from the body line
        var diffs: [Int] = []
        diffs.reserveCapacity(rs.count)
        var posCount = 0
        var negCount = 0
        for y in stride(from: 0, to: refStrip.height, by: stepY) {
            for x in stride(from: 0, to: refStrip.width, by: stepX) {
                let (r, g, b, a) = refStrip.rgba(x: x, y: y)
                let d = max(abs(r - bgR), abs(g - bgG), abs(b - bgB), abs(a - bgA))
                diffs.append(d)
                if d >= 28 {
                    let lum = (r * 299 + g * 587 + b * 114) / 1000
                    if lum > bgLuma + 15 { posCount += 1 }
                    else if lum < bgLuma - 15 { negCount += 1 }
                }
            }
        }
        diffs.sort()
        let p95Diff = diffs[min(diffs.count - 1, Int(Double(diffs.count) * 0.95))]
        guard p95Diff >= 28 else { return nil }
        let threshold = max(24, Int(Double(p95Diff) * 0.35))
        let polarity: Int
        if posCount > negCount * 2 && posCount >= 4 {
            polarity = 1
        } else if negCount > posCount * 2 && negCount >= 4 {
            polarity = -1
        } else {
            polarity = 0
        }

        // 3. Threshold foreground pixels in the probe strip while excluding solid horizontal border rows
        //    and stopping at container boundaries (never crossing a textarea border to external badges).
        let w = probe.width
        let h = probe.height
        var mask = [Bool](repeating: false, count: w * h)
        let maxSolidRun = max(Int(lineHeightPx * 2.2), 36)
        let minContainerBorderRun = max(60, Int(Double(w) * 0.55))

        let rowOrder: [Int] = isBottom ? Array(0..<h) : Array((0..<h).reversed())
        for y in rowOrder {
            var rowFgCount = 0
            var curRun = 0
            var maxRun = 0
            var borderDiffCount = 0
            var curBorderRun = 0
            var maxBorderRun = 0
            var rowMask = [Bool](repeating: false, count: w)
            for x in 0..<w {
                let (r, g, b, a) = probe.rgba(x: x, y: y)
                let d = max(abs(r - bgR), abs(g - bgG), abs(b - bgB), abs(a - bgA))
                if d >= 12 {
                    borderDiffCount += 1
                    curBorderRun += 1
                    if curBorderRun > maxBorderRun { maxBorderRun = curBorderRun }
                } else {
                    curBorderRun = 0
                }
                var isFg = d >= threshold
                if isFg && polarity != 0 {
                    let lum = (r * 299 + g * 587 + b * 114) / 1000
                    let dl = lum - bgLuma
                    if (polarity > 0 && dl < threshold / 2) || (polarity < 0 && dl > -threshold / 2) {
                        isFg = false
                    }
                }
                if isFg {
                    rowMask[x] = true
                    rowFgCount += 1
                    curRun += 1
                    if curRun > maxRun { maxRun = curRun }
                } else {
                    curRun = 0
                }
            }
            if maxBorderRun >= minContainerBorderRun && Double(borderDiffCount) / Double(w) >= 0.60 {
                // Reached a solid horizontal textarea/container border — stop scanning beyond it.
                break
            }
            let frac = Double(rowFgCount) / Double(w)
            if maxRun >= maxSolidRun || (frac >= 0.65 && maxRun >= max(16, Int(lineHeightPx))) {
                continue
            }
            for x in 0..<w where rowMask[x] {
                mask[y * w + x] = true
            }
        }

        // 4. Vertical projection (ignore 1px noise/1px horizontal hairlines when strip height >= 2)
        let minColHeight = min(2, h)
        var colInk = [Bool](repeating: false, count: w)
        for x in 0..<w {
            var count = 0
            for y in 0..<h where mask[y * w + x] { count += 1 }
            if count >= minColHeight { colInk[x] = true }
        }

        // 5. Anchor active text span near the column's left edge (or leftmost cluster when extending
        //    clipped OCR) and bridge only character-level gaps so far-right resize handles stay excluded.
        let leftStartLimit = allowAnywhereInColumn ? w : min(w, max(80, Int(lineHeightPx * 4.5)))
        guard let firstX = (0..<leftStartLimit).first(where: { colInk[$0] }) else { return nil }
        let maxCharGap = max(48, Int(lineHeightPx * (isBottom ? 4.5 : 6.0)))

        let spanMinX = firstX
        var spanMaxX = firstX
        var gap = 0
        for x in (firstX + 1)..<w {
            if colInk[x] {
                if gap <= maxCharGap {
                    spanMaxX = x
                    gap = 0
                } else {
                    break
                }
            } else {
                gap += 1
            }
        }

        let spanWidth = spanMaxX - spanMinX + 1
        guard spanWidth >= max(10, Int(lineHeightPx * 0.65)) else { return nil }

        // 6. Verify text-like horizontal modulation (multiple distinct glyph strokes, not a solid bar)
        var strokeRuns = 0
        var inRun = false
        var maxColRun = 0
        var curColRun = 0
        for x in spanMinX...spanMaxX {
            if colInk[x] {
                if !inRun {
                    strokeRuns += 1
                    inRun = true
                }
                curColRun += 1
                if curColRun > maxColRun { maxColRun = curColRun }
            } else {
                inRun = false
                curColRun = 0
            }
        }

        var minY = h
        var maxY = -1
        var fgTotal = 0
        for y in 0..<h {
            for x in spanMinX...spanMaxX where mask[y * w + x] {
                if y < minY { minY = y }
                if y > maxY { maxY = y }
                fgTotal += 1
            }
        }
        guard maxY >= minY else { return nil }
        let inkHeight = maxY - minY + 1
        guard inkHeight >= 2 else { return nil }

        let density = Double(fgTotal) / Double(spanWidth * inkHeight)
        guard strokeRuns >= 3 || (strokeRuns >= 2 && density >= 0.08 && density <= 0.78) else { return nil }
        guard maxColRun < max(32, Int(lineHeightPx * 2.0)) else { return nil }

        // 7. Verify vertical attachment at ~1 line-pitch from the adjacent body line
        let globalMinY = probe.rect.minY + CGFloat(minY)
        let globalMaxY = probe.rect.minY + CGFloat(maxY + 1)
        let anchorTolerance = max(10, lineHeightPx * 0.60)
        if isBottom {
            guard abs(globalMinY - expectedAnchorY) <= anchorTolerance else { return nil }
        } else {
            guard abs(globalMaxY - expectedAnchorY) <= anchorTolerance else { return nil }
        }

        let box = CGRect(
            x: probe.rect.minX + CGFloat(spanMinX),
            y: globalMinY,
            width: CGFloat(spanWidth),
            height: CGFloat(inkHeight)
        ).insetBy(dx: -3.0, dy: -2.0)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !box.isNull, !box.isEmpty, box.width >= 4, box.height >= 2 else { return nil }
        return box.integral
    }

    /// Probes an interior ~2x-pitch gap strictly sandwiched inside a verified private-key block
    /// to recover 1-char (or short) wrapped Base64 lines dropped by Vision OCR (e.g. `'o'`, `'h'`,
    /// `'e'`, `'q'` at wrap width 63) while safely returning `nil` on empty blank lines or borders.
    private static func probeInteriorDroppedLinePixels(
        in image: CGImage,
        refBodyRect: CGRect,
        stripRect: CGRect,
        lineHeightPx: CGFloat,
        expectedMidY: CGFloat
    ) -> CGRect? {
        guard let refStrip = sampleRGBAStrip(in: image, pixelRect: refBodyRect.insetBy(dx: 0, dy: -2)),
              let probe = sampleRGBAStrip(in: image, pixelRect: stripRect) else {
            return nil
        }

        // 1. Sample local background RGBA from median of adjacent body line
        var rs: [Int] = [], gs: [Int] = [], bs: [Int] = [], alphas: [Int] = []
        let stepX = max(1, refStrip.width / 80)
        let stepY = max(1, refStrip.height / 12)
        for y in stride(from: 0, to: refStrip.height, by: stepY) {
            for x in stride(from: 0, to: refStrip.width, by: stepX) {
                let (r, g, b, a) = refStrip.rgba(x: x, y: y)
                rs.append(r); gs.append(g); bs.append(b); alphas.append(a)
            }
        }
        guard !rs.isEmpty else { return nil }
        rs.sort(); gs.sort(); bs.sort(); alphas.sort()
        let mid = rs.count / 2
        let bgR = rs[mid], bgG = gs[mid], bgB = bs[mid], bgA = alphas[mid]
        let bgLuma = (bgR * 299 + bgG * 587 + bgB * 114) / 1000

        // 2. Estimate foreground text contrast & brightness polarity
        var diffs: [Int] = []
        diffs.reserveCapacity(rs.count)
        var posCount = 0
        var negCount = 0
        for y in stride(from: 0, to: refStrip.height, by: stepY) {
            for x in stride(from: 0, to: refStrip.width, by: stepX) {
                let (r, g, b, a) = refStrip.rgba(x: x, y: y)
                let d = max(abs(r - bgR), abs(g - bgG), abs(b - bgB), abs(a - bgA))
                diffs.append(d)
                if d >= 28 {
                    let lum = (r * 299 + g * 587 + b * 114) / 1000
                    if lum > bgLuma + 15 { posCount += 1 }
                    else if lum < bgLuma - 15 { negCount += 1 }
                }
            }
        }
        diffs.sort()
        let p95Diff = diffs[min(diffs.count - 1, Int(Double(diffs.count) * 0.95))]
        guard p95Diff >= 28 else { return nil }
        let threshold = max(24, Int(Double(p95Diff) * 0.35))
        let polarity: Int
        if posCount > negCount * 2 && posCount >= 4 {
            polarity = 1
        } else if negCount > posCount * 2 && negCount >= 4 {
            polarity = -1
        } else {
            polarity = 0
        }

        // 3. Threshold foreground pixels inside the interior gap, ignoring solid horizontal rules
        let w = probe.width
        let h = probe.height
        var mask = [Bool](repeating: false, count: w * h)
        let maxSolidRun = max(Int(lineHeightPx * 2.2), 36)
        for y in 0..<h {
            var rowFgCount = 0
            var curRun = 0
            var maxRun = 0
            var rowMask = [Bool](repeating: false, count: w)
            for x in 0..<w {
                let (r, g, b, a) = probe.rgba(x: x, y: y)
                let d = max(abs(r - bgR), abs(g - bgG), abs(b - bgB), abs(a - bgA))
                var isFg = d >= threshold
                if isFg && polarity != 0 {
                    let lum = (r * 299 + g * 587 + b * 114) / 1000
                    let dl = lum - bgLuma
                    if (polarity > 0 && dl < threshold / 2) || (polarity < 0 && dl > -threshold / 2) {
                        isFg = false
                    }
                }
                if isFg {
                    rowMask[x] = true
                    rowFgCount += 1
                    curRun += 1
                    if curRun > maxRun { maxRun = curRun }
                } else {
                    curRun = 0
                }
            }
            let frac = Double(rowFgCount) / Double(w)
            if maxRun >= maxSolidRun || (frac >= 0.65 && maxRun >= max(16, Int(lineHeightPx))) {
                continue
            }
            for x in 0..<w where rowMask[x] {
                mask[y * w + x] = true
            }
        }

        // 4. Locate left-aligned foreground glyph cluster (accepting even a single narrow glyph like `l`/`o`/`e`)
        let minColHeight = min(2, h)
        var colInk = [Bool](repeating: false, count: w)
        for x in 0..<w {
            var count = 0
            for y in 0..<h where mask[y * w + x] { count += 1 }
            if count >= minColHeight { colInk[x] = true }
        }

        let leftStartLimit = min(w, max(60, Int(lineHeightPx * 3.5)))
        guard let firstX = (0..<leftStartLimit).first(where: { colInk[$0] }) else { return nil }
        let maxCharGap = max(48, Int(lineHeightPx * 4.5))
        let spanMinX = firstX
        var spanMaxX = firstX
        var gap = 0
        for x in (firstX + 1)..<w {
            if colInk[x] {
                if gap <= maxCharGap {
                    spanMaxX = x
                    gap = 0
                } else {
                    break
                }
            } else {
                gap += 1
            }
        }

        let spanWidth = spanMaxX - spanMinX + 1
        guard spanWidth >= 2 else { return nil }

        var minY = h
        var maxY = -1
        var fgTotal = 0
        for y in 0..<h {
            for x in spanMinX...spanMaxX where mask[y * w + x] {
                if y < minY { minY = y }
                if y > maxY { maxY = y }
                fgTotal += 1
            }
        }
        guard maxY >= minY else { return nil }
        let inkHeight = maxY - minY + 1
        guard inkHeight >= max(4, Int(lineHeightPx * 0.25)),
              inkHeight <= Int(lineHeightPx * 1.45),
              fgTotal >= 6 else {
            return nil
        }

        let density = Double(fgTotal) / Double(spanWidth * inkHeight)
        guard density >= 0.08 && density <= 0.92 else { return nil }

        let globalMinY = probe.rect.minY + CGFloat(minY)
        let globalMaxY = probe.rect.minY + CGFloat(maxY + 1)
        let globalMidY = (globalMinY + globalMaxY) / 2.0
        guard abs(globalMidY - expectedMidY) <= max(12, lineHeightPx * 0.70) else { return nil }

        let box = CGRect(
            x: probe.rect.minX + CGFloat(spanMinX),
            y: globalMinY,
            width: CGFloat(spanWidth),
            height: CGFloat(inkHeight)
        ).insetBy(dx: -4.0, dy: -3.0)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !box.isNull, !box.isEmpty, box.width >= 4, box.height >= 4 else { return nil }
        return box.integral
    }

    private static func rawPixelBox(fromNormalized normBox: CGRect, imageWidth: CGFloat, imageHeight: CGFloat) -> CGRect {
        CGRect(
            x: normBox.minX * imageWidth,
            y: (1.0 - normBox.maxY) * imageHeight,
            width: normBox.width * imageWidth,
            height: normBox.height * imageHeight
        ).intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
    }

    private static func lineSpans(in joined: String, lineTexts: [String]) -> [Range<String.Index>] {
        var spans: [Range<String.Index>] = []
        spans.reserveCapacity(lineTexts.count)
        var cursor = joined.startIndex
        for (index, line) in lineTexts.enumerated() {
            let end = joined.index(cursor, offsetBy: line.count)
            spans.append(cursor..<end)
            cursor = end
            if index < lineTexts.count - 1, cursor < joined.endIndex {
                cursor = joined.index(after: cursor)
            }
        }
        return spans
    }

    private static func pixelBox(fromNormalized normBox: CGRect, imageWidth: CGFloat, imageHeight: CGFloat) -> CGRect {
        CGRect(
            x: normBox.minX * imageWidth,
            y: (1.0 - normBox.maxY) * imageHeight,
            width: normBox.width * imageWidth,
            height: normBox.height * imageHeight
        ).insetBy(dx: -3.0, dy: -2.0)
            .intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
    }

    private static func replaceRanges(
        _ ranges: [Range<String.Index>],
        in text: String,
        with replacement: String
    ) -> (String, Int) {
        let ordered = ranges.sorted { $0.lowerBound > $1.lowerBound }
        var working = text
        var count = 0
        var occupiedLower = text.endIndex
        for range in ordered {
            guard range.upperBound <= occupiedLower, !range.isEmpty else { continue }
            working.replaceSubrange(range, with: replacement)
            occupiedLower = range.lowerBound
            count += 1
        }
        return (working, count)
    }

    static func addressRanges(in text: String) -> [Range<String.Index>] {
        guard text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { return [] }
        let native = nativeAddressRanges(in: text)
        let detailed = DetailedAddressRules.ranges(in: text)
        guard !detailed.isEmpty else { return native }
        var merged: [Range<String.Index>] = []
        for range in (native + detailed).sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = merged.last, last.overlaps(range) {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// Keep legacy administrative and rural matches even without a detailed street or building.
    private static func nativeAddressRanges(in text: String) -> [Range<String.Index>] {
        var hits: [(range: Range<String.Index>, keyword: String)] = []
        var index = text.startIndex
        while index < text.endIndex {
            let rest = text[index...]
            if let keyword = addressKeywords.first(where: { rest.hasPrefix($0) }),
               acceptsAddressKeyword(keyword, in: text, at: index) {
                let end = text.index(index, offsetBy: keyword.count)
                hits.append((index..<end, keyword))
                index = end
            } else {
                index = text.index(after: index)
            }
        }
        guard hits.count >= 2 else { return [] }

        var clusters: [[(range: Range<String.Index>, keyword: String)]] = []
        var current = [hits[0]]
        for hit in hits.dropFirst() {
            let previous = current[current.count - 1]
            let gap = text[previous.range.upperBound..<hit.range.lowerBound]
            let restarts = ["号", "单元", "栋", "组", "村", "大队", "街", "道", "街道"].contains(previous.keyword)
                && ["省", "自治区", "市", "县", "镇", "乡"].contains(hit.keyword)
            if !restarts && isAddressGap(gap) {
                current.append(hit)
            } else {
                clusters.append(current)
                current = [hit]
            }
        }
        clusters.append(current)

        let locality: Set<String> = [
            "号", "栋", "单元", "村", "组", "大队", "组团", "街道", "街", "道", "县", "镇", "乡", "自治区"
        ]
        var results: [Range<String.Index>] = []
        for cluster in clusters where cluster.count >= 2 {
            let types = Set(cluster.map(\.keyword))
            let hasLocality = !types.isDisjoint(with: locality)
            let hasProvinceAndCity = types.contains("省") && types.contains("市")
            guard hasLocality || hasProvinceAndCity else { continue }

            var start = cluster[0].range.lowerBound
            var steps = 0
            let boundary = results.last?.upperBound ?? text.startIndex
            while start > boundary, steps < 8 {
                let prev = text.index(before: start)
                let ch = text[prev]
                if "址至于".contains(ch), addressIntroductions.contains(where: { text[..<start].hasSuffix($0) }) {
                    break
                }
                if ch.isWhitespace || addressBreakers.contains(ch) || addressPrefixStops.contains(ch) {
                    break
                }
                if !(isHan(ch) || ch.isNumber || ch.isLetter) { break }
                start = prev
                steps += 1
            }
            let end = cluster[cluster.count - 1].range.upperBound
            guard text.distance(from: start, to: end) >= 4 else { continue }
            results.append(start..<end)
        }
        return results
    }

    /// PEM material: redacts ONLY the private key base64 content (never the `BEGIN`/`END` headers/footers),
    /// handling single-line JSON-escaped PEM strings, encrypted PEM metadata headers, wrapped/short Base64
    /// lines (`oallIEL`, `Q==`, `==`), interleaved sidebar/UI labels, and unanchored DER/heading/divider fallbacks.
    static func privateKeyRanges(in text: String) -> [Range<String.Index>] {
        let lines = sourceLines(in: text)
        guard !lines.isEmpty else { return [] }
        var marked = Set<Int>()
        var anchoredFooters = Set<Int>()
        var closedInlineHeaders = Set<Int>()
        var inlineRanges: [Range<String.Index>] = []

        // Pass 0: Exclude lines belonging to explicit non-key PEM blocks (Certificate / CSR / Public Key)
        var nonKeyLines = Set<Int>()
        for index in lines.indices where isNonKeyHeader(lines[index].text) {
            nonKeyLines.insert(index)
            var cursor = index + 1
            var sawNonKeyBody = false
            while cursor < lines.count {
                let lineText = lines[cursor].text
                if isAnyPrivateKeyHeader(lineText) || isPrivateKeyFooter(lineText) || isTruncatedPrivateKeyFooter(lineText) {
                    break
                }
                if isNonKeyFooter(lineText) {
                    nonKeyLines.insert(cursor)
                    break
                }
                if isNonKeyHeader(lineText) { break }
                let trimmed = lineText.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || isPEMMetadataHeaderLine(lineText) {
                    nonKeyLines.insert(cursor)
                    cursor += 1
                    continue
                }
                if isPrivateKeyBodyLine(lineText) || isPrivateKeyShortWrappedOrTailLine(lineText) {
                    nonKeyLines.insert(cursor)
                    sawNonKeyBody = true
                    cursor += 1
                    continue
                }
                // Bridge sandwiched wrapped Base64 tails inside CSR / Certificate / Public Key blocks
                var hasNonKeyDirectlyAhead = false
                if isSandwichedKeyBodyCandidate(lineText) {
                    let maxDirect = min(lines.count - 1, cursor + 3)
                    if cursor < maxDirect {
                        for probe in (cursor + 1)...maxDirect {
                            let probeText = lines[probe].text
                            if isAnyPrivateKeyHeader(probeText) || isPrivateKeyFooter(probeText)
                                || isTruncatedPrivateKeyFooter(probeText) || isNonKeyHeader(probeText) {
                                break
                            }
                            if probeText.trimmingCharacters(in: .whitespaces).isEmpty || probeText.contains(where: { isHan($0) }) {
                                break
                            }
                            if isPrivateKeyBodyLine(probeText) || isNonKeyFooter(probeText) {
                                hasNonKeyDirectlyAhead = true
                                break
                            }
                            if !isSandwichedKeyBodyCandidate(probeText) {
                                break
                            }
                        }
                    }
                }
                if hasNonKeyDirectlyAhead {
                    nonKeyLines.insert(cursor)
                    sawNonKeyBody = true
                    cursor += 1
                    continue
                }
                if sawNonKeyBody && isUnclosedKeyWrappedTailCandidate(lineText) {
                    let nextIsHan = (cursor + 1 < lines.count) && lines[cursor + 1].text.contains(where: { isHan($0) })
                    if !nextIsHan {
                        nonKeyLines.insert(cursor)
                    }
                }
                break
            }
        }

        // Pass 1: Inline single-line JSON-escaped PEM strings
        for index in lines.indices {
            let line = lines[index]
            let inline = extractInlinePrivateKeyPayloads(in: line.text)
            for localRange in inline.payloadRanges {
                let startOffset = line.text.distance(from: line.text.startIndex, to: localRange.lowerBound)
                let endOffset = line.text.distance(from: line.text.startIndex, to: localRange.upperBound)
                let globalStart = text.index(line.range.lowerBound, offsetBy: startOffset)
                let globalEnd = text.index(line.range.lowerBound, offsetBy: endOffset)
                if globalStart < globalEnd {
                    inlineRanges.append(globalStart..<globalEnd)
                }
            }
            if inline.closedOnSameLine {
                closedInlineHeaders.insert(index)
                anchoredFooters.insert(index)
            }
        }

        func scanForwardTextLines(from startIndex: Int, includeStart: Bool, hasBeginHeader: Bool) -> [Int] {
            var collected: [Int] = includeStart ? [startIndex] : []
            var cursor = startIndex + 1
            var sawMetadata = false
            while cursor < lines.count {
                if nonKeyLines.contains(cursor) {
                    break
                }
                let lineText = lines[cursor].text
                let trimmed = lineText.trimmingCharacters(in: .whitespaces)
                if isPrivateKeyFooter(lineText) || isTruncatedPrivateKeyFooter(lineText) {
                    anchoredFooters.insert(cursor)
                    break
                }
                if isNonKeyHeader(lineText) || isNonKeyFooter(lineText) || isAnyPrivateKeyHeader(lineText) || isPuTTYStructuralLine(lineText) {
                    break
                }
                if collected.isEmpty && isPEMMetadataHeaderLine(lineText) {
                    sawMetadata = true
                    cursor += 1
                    continue
                }
                if collected.isEmpty && sawMetadata && trimmed.isEmpty {
                    cursor += 1
                    continue
                }
                if collected.isEmpty && sawMetadata && cursor > 0 {
                    let prevTrimmed = lines[cursor - 1].text.trimmingCharacters(in: .whitespaces)
                    if prevTrimmed.hasSuffix("\\") && !isPrivateKeyBodyLine(lineText) {
                        cursor += 1
                        continue
                    }
                }
                if isPrivateKeyBodyLine(lineText) {
                    collected.append(cursor)
                    cursor += 1
                    continue
                }
                if !collected.isEmpty && isPrivateKeyShortWrappedOrTailLine(lineText) {
                    collected.append(cursor)
                    cursor += 1
                    continue
                }
                // Directly sandwiched wrapped Base64 line (e.g. TitleCase `Ljcjulf`, all-lowercase `kpxqzr`,
                // all-uppercase `ABCDEFG`, all-digits `9482716`, 1-3 char tails `a`/`Z9`/`x/`/`ab`, or even a
                // random token matching a UI keyword) with key material directly before AND directly ahead,
                // with no blank or Han sidebar lines between them.
                let prevIsKeyAnchor = (!collected.isEmpty && collected.last == cursor - 1)
                    || (collected.isEmpty && hasBeginHeader && cursor == startIndex + 1)
                var directlySandwichedAhead = false
                if prevIsKeyAnchor && isSandwichedKeyBodyCandidate(lineText) {
                    let maxDirect = min(lines.count - 1, cursor + 3)
                    if cursor < maxDirect {
                        for probe in (cursor + 1)...maxDirect {
                            if nonKeyLines.contains(probe) { break }
                            let probeText = lines[probe].text
                            if isNonKeyHeader(probeText) || isNonKeyFooter(probeText) || isAnyPrivateKeyHeader(probeText) {
                                break
                            }
                            if probeText.trimmingCharacters(in: .whitespaces).isEmpty || probeText.contains(where: { isHan($0) }) {
                                break
                            }
                            if isPrivateKeyBodyLine(probeText) || isPrivateKeyFooter(probeText) || isTruncatedPrivateKeyFooter(probeText) {
                                directlySandwichedAhead = true
                                break
                            }
                            if !isSandwichedKeyBodyCandidate(probeText) {
                                break
                            }
                        }
                    }
                }
                if directlySandwichedAhead {
                    collected.append(cursor)
                    cursor += 1
                    continue
                }
                // Tolerate up to 4 interleaved sidebar/UI lines (e.g. left panel labels like `gongy`/`下载`)
                // if another PEM body line or END footer follows closely.
                var foundAhead = false
                let maxLookahead = min(lines.count - 1, cursor + 4)
                if cursor < maxLookahead {
                    for probe in (cursor + 1)...maxLookahead {
                        if nonKeyLines.contains(probe) { break }
                        let probeText = lines[probe].text
                        if isNonKeyHeader(probeText) || isNonKeyFooter(probeText) || isAnyPrivateKeyHeader(probeText) {
                            break
                        }
                        if isPrivateKeyBodyLine(probeText) || isPrivateKeyFooter(probeText) || isTruncatedPrivateKeyFooter(probeText) {
                            foundAhead = true
                            break
                        }
                    }
                }
                if foundAhead {
                    if isPrivateKeyShortWrappedOrTailLine(lineText) {
                        collected.append(cursor)
                    }
                    cursor += 1
                    continue
                }
                // Un-sandwiched final wrapped Base64 tail of an unclosed PEM key block
                if !collected.isEmpty,
                   collected.last == cursor - 1,
                   isUnclosedKeyWrappedTailCandidate(lineText) {
                    let nextIsHan = (cursor + 1 < lines.count) && lines[cursor + 1].text.contains(where: { isHan($0) })
                    if !nextIsHan {
                        collected.append(cursor)
                    }
                }
                break
            }
            return collected
        }

        // Pass 2: Forward scan from every BEGIN ... PRIVATE KEY (or truncated -BEGIN PRIVATE) header
        for index in lines.indices where !closedInlineHeaders.contains(index) {
            let lineText = lines[index].text
            let isFull = isPrivateKeyHeader(lineText)
            let isTrunc = !isFull && isTruncatedPrivateKeyHeader(lineText)
            guard isFull || isTrunc else { continue }

            let bodyIndices = scanForwardTextLines(from: index, includeStart: false, hasBeginHeader: true)
            for idx in bodyIndices { marked.insert(idx) }

            if isFull {
                var back = index - 1
                while back >= 0, !nonKeyLines.contains(back), isExactBase64Line(lines[back].text, count: 64) {
                    marked.insert(back)
                    back -= 1
                }
            }
        }

        // Pass 3: Backward scan from any unanchored END ... PRIVATE KEY footer
        for index in lines.indices where !anchoredFooters.contains(index) {
            let lineText = lines[index].text
            guard isPrivateKeyFooter(lineText) || isTruncatedPrivateKeyFooter(lineText) else { continue }
            anchoredFooters.insert(index)
            var back = index - 1
            var collectedCount = 0
            var lastCollectedIdx = index
            while back >= 0 {
                if nonKeyLines.contains(back) {
                    break
                }
                let backText = lines[back].text
                if isAnyPrivateKeyHeader(backText) || isNonKeyHeader(backText) || isNonKeyFooter(backText) || isPEMMetadataHeaderLine(backText) {
                    break
                }
                if isPrivateKeyBodyLine(backText) || isPrivateKeyShortWrappedOrTailLine(backText) {
                    marked.insert(back)
                    collectedCount += 1
                    lastCollectedIdx = back
                    back -= 1
                    continue
                }
                let nextIsKeyAnchor = (lastCollectedIdx == back + 1)
                var directlySandwichedBehind = false
                if nextIsKeyAnchor && isSandwichedKeyBodyCandidate(backText) {
                    let minDirect = max(0, back - 3)
                    if back > minDirect {
                        for probe in stride(from: back - 1, through: minDirect, by: -1) {
                            if nonKeyLines.contains(probe) { break }
                            let probeText = lines[probe].text
                            if isNonKeyHeader(probeText) || isNonKeyFooter(probeText) {
                                break
                            }
                            if probeText.trimmingCharacters(in: .whitespaces).isEmpty || probeText.contains(where: { isHan($0) }) {
                                break
                            }
                            if isPrivateKeyBodyLine(probeText) || isAnyPrivateKeyHeader(probeText) {
                                directlySandwichedBehind = true
                                break
                            }
                            if !isSandwichedKeyBodyCandidate(probeText) {
                                break
                            }
                        }
                    }
                }
                if directlySandwichedBehind {
                    marked.insert(back)
                    collectedCount += 1
                    lastCollectedIdx = back
                    back -= 1
                    continue
                }
                var foundBehind = false
                let minLookbehind = max(0, back - 4)
                if back > minLookbehind {
                    for probe in stride(from: back - 1, through: minLookbehind, by: -1) {
                        if nonKeyLines.contains(probe) { break }
                        let probeText = lines[probe].text
                        if isAnyPrivateKeyHeader(probeText) || isNonKeyHeader(probeText) || isNonKeyFooter(probeText) {
                            break
                        }
                        if isPrivateKeyBodyLine(probeText) {
                            foundBehind = true
                            break
                        }
                    }
                }
                if foundBehind {
                    back -= 1
                    continue
                }
                // Un-sandwiched first visible wrapped tail at the top of an unanchored END-only key
                if collectedCount > 0,
                   lastCollectedIdx == back + 1,
                   isUnclosedKeyWrappedTailCandidate(backText) {
                    let prevIsHan = (back > 0) && lines[back - 1].text.contains(where: { isHan($0) })
                    if !prevIsHan {
                        marked.insert(back)
                    }
                }
                break
            }
        }

        // Pass 3b: OpenSSH single-line & multi-line wrapped keys (`ssh-rsa`, `ssh-ed25519`, `ecdsa-sha2-nistp*`,
        //          `ssh-sm2`, `sk-*`, OpenSSH cert keys, with optional `authorized_keys` options & trailing comment)
        var handledOpenSSHLines = Set<Int>()
        for index in lines.indices {
            guard !marked.contains(index),
                  !nonKeyLines.contains(index),
                  !handledOpenSSHLines.contains(index),
                  !isPuTTYFileHeader(lines[index].text) else { continue }
            let line = lines[index]
            guard let sshMatch = extractOpenSSHKeyLine(in: line.text) else { continue }

            let startOffset = line.text.distance(from: line.text.startIndex, to: sshMatch.payloadRange.lowerBound)
            let endOffset = line.text.distance(from: line.text.startIndex, to: sshMatch.payloadRange.upperBound)
            let globalStart = text.index(line.range.lowerBound, offsetBy: startOffset)
            let globalEnd = text.index(line.range.lowerBound, offsetBy: endOffset)
            if globalStart < globalEnd {
                inlineRanges.append(globalStart..<globalEnd)
            }
            handledOpenSSHLines.insert(index)

            guard !sshMatch.hasTrailingComment else { continue }

            var cursor = index + 1
            var wrappedCount = 0
            while cursor < lines.count {
                if marked.contains(cursor) || nonKeyLines.contains(cursor) || handledOpenSSHLines.contains(cursor) {
                    break
                }
                let nextLine = lines[cursor]
                let nextText = nextLine.text
                let nextTrimmed = nextText.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty
                    || isAnyPrivateKeyHeader(nextText) || isPrivateKeyFooter(nextText) || isTruncatedPrivateKeyFooter(nextText)
                    || isNonKeyHeader(nextText) || isNonKeyFooter(nextText)
                    || isPuTTYStructuralLine(nextText)
                    || extractOpenSSHKeyLine(in: nextText) != nil
                    || isStandaloneOpenSSHKeyTypeLine(nextText) {
                    break
                }
                if let tailRange = extractWrappedOpenSSHTailBeforeComment(in: nextText) {
                    let tStart = nextText.distance(from: nextText.startIndex, to: tailRange.lowerBound)
                    let tEnd = nextText.distance(from: nextText.startIndex, to: tailRange.upperBound)
                    let gStart = text.index(nextLine.range.lowerBound, offsetBy: tStart)
                    let gEnd = text.index(nextLine.range.lowerBound, offsetBy: tEnd)
                    if gStart < gEnd {
                        inlineRanges.append(gStart..<gEnd)
                    }
                    handledOpenSSHLines.insert(cursor)
                    break
                }
                // Line 0 already carries the opening OpenSSH Base64 blob, so line 1 on a 2-line wrapped
                // key (e.g. `EzTnXE`, `Ljcjulf`, `ab==`) is already a valid continuation tail!
                if isPrivateKeyBodyLine(nextText) || isPrivateKeyShortWrappedOrTailLine(nextText) {
                    marked.insert(cursor)
                    handledOpenSSHLines.insert(cursor)
                    wrappedCount += 1
                    if nextTrimmed.hasSuffix("=") { break }
                    cursor += 1
                    continue
                }
                if isUnclosedKeyWrappedTailCandidate(nextText) {
                    let nextIsHan = (cursor + 1 < lines.count) && lines[cursor + 1].text.contains(where: { isHan($0) })
                    if !nextIsHan {
                        marked.insert(cursor)
                        handledOpenSSHLines.insert(cursor)
                    }
                }
                break
            }
        }

        // Pass 3c: PuTTY Private Key files (`.ppk` v2 & v3, unencrypted & encrypted/protected)
        var handledPuTTYSensitiveLines = Set<Int>()
        for index in lines.indices {
            guard !nonKeyLines.contains(index) else { continue }
            let lineText = lines[index].text
            guard isPuTTYFileHeader(lineText) || isPuTTYKeySectionHeader(lineText) else { continue }

            enum PuTTYTextSection { case none, keyLines, hexContinuation }
            var section: PuTTYTextSection = isPuTTYKeySectionHeader(lineText) ? .keyLines : .none
            var cursor = index + 1
            var sectionLineCount = 0
            while cursor < lines.count {
                if nonKeyLines.contains(cursor) { break }
                let nextLine = lines[cursor]
                let nextText = nextLine.text
                let trimmed = nextText.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    cursor += 1
                    continue
                }
                if isAnyPrivateKeyHeader(nextText) || isPrivateKeyFooter(nextText)
                    || isNonKeyHeader(nextText) || isNonKeyFooter(nextText)
                    || isPuTTYFileHeader(nextText) {
                    break
                }
                if isPuTTYKeySectionHeader(nextText) {
                    section = .keyLines
                    sectionLineCount = 0
                    cursor += 1
                    continue
                }
                if let valRange = puttySensitiveValueRange(in: nextText) {
                    if !handledPuTTYSensitiveLines.contains(cursor) {
                        let vStart = nextText.distance(from: nextText.startIndex, to: valRange.lowerBound)
                        let vEnd = nextText.distance(from: nextText.startIndex, to: valRange.upperBound)
                        let gStart = text.index(nextLine.range.lowerBound, offsetBy: vStart)
                        let gEnd = text.index(nextLine.range.lowerBound, offsetBy: vEnd)
                        if gStart < gEnd {
                            inlineRanges.append(gStart..<gEnd)
                        }
                        handledPuTTYSensitiveLines.insert(cursor)
                    }
                    section = .hexContinuation
                    cursor += 1
                    continue
                }
                if isPuTTYSensitiveLabelOnly(nextText) {
                    section = .hexContinuation
                    cursor += 1
                    continue
                }
                if isPuTTYMetadataLine(nextText) {
                    section = .none
                    cursor += 1
                    continue
                }
                if section == .keyLines {
                    let isDirectKeyLine = isPrivateKeyBodyLine(nextText)
                        || (sectionLineCount > 0 && isPrivateKeyShortWrappedOrTailLine(nextText))
                    var isPuTTYSandwichedOrTail = false
                    if !isDirectKeyLine && sectionLineCount > 0 {
                        var hasPuTTYAhead = false
                        let maxProbe = min(lines.count - 1, cursor + 2)
                        if cursor < maxProbe {
                            for probe in (cursor + 1)...maxProbe {
                                let probeText = lines[probe].text
                                if probeText.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                                if isPuTTYStructuralLine(probeText) || isPrivateKeyBodyLine(probeText) {
                                    hasPuTTYAhead = true
                                }
                                break
                            }
                        }
                        if hasPuTTYAhead && isSandwichedKeyBodyCandidate(nextText) {
                            isPuTTYSandwichedOrTail = true
                        } else if isUnclosedKeyWrappedTailCandidate(nextText) {
                            let nextIsHan = (cursor + 1 < lines.count) && lines[cursor + 1].text.contains(where: { isHan($0) })
                            if !nextIsHan {
                                isPuTTYSandwichedOrTail = true
                            }
                        }
                    }
                    if isDirectKeyLine || isPuTTYSandwichedOrTail {
                        marked.insert(cursor)
                        sectionLineCount += 1
                        cursor += 1
                        continue
                    }
                } else if section == .hexContinuation && isPureHexLine(nextText) {
                    marked.insert(cursor)
                    handledPuTTYSensitiveLines.insert(cursor)
                    cursor += 1
                    continue
                }
                break
            }
        }
        // Standalone PuTTY sensitive fields when header is scrolled out of view
        for index in lines.indices {
            guard !marked.contains(index),
                  !nonKeyLines.contains(index),
                  !handledPuTTYSensitiveLines.contains(index) else { continue }
            let line = lines[index]
            if let valRange = puttySensitiveValueRange(in: line.text) {
                let vStart = line.text.distance(from: line.text.startIndex, to: valRange.lowerBound)
                let vEnd = line.text.distance(from: line.text.startIndex, to: valRange.upperBound)
                let gStart = text.index(line.range.lowerBound, offsetBy: vStart)
                let gEnd = text.index(line.range.lowerBound, offsetBy: vEnd)
                if gStart < gEnd {
                    inlineRanges.append(gStart..<gEnd)
                }
                handledPuTTYSensitiveLines.insert(index)
            }
        }

        // Pass 4a: Unanchored DER / OpenSSH / SSH-wire prefix fallback
        for index in lines.indices {
            guard !marked.contains(index),
                  !nonKeyLines.contains(index),
                  !handledOpenSSHLines.contains(index),
                  !isPuTTYFileHeader(lines[index].text) else { continue }
            guard matchesProtectedKeyOrCertDERPrefix(lines[index].text) else { continue }
            let bodyIndices = scanForwardTextLines(from: index, includeStart: true, hasBeginHeader: false)
            for idx in bodyIndices { marked.insert(idx) }
        }

        // Pass 4b: Garbled dashed PEM divider or nearby "私钥"/"Private Key"/"CSR"/"Certificate" heading fallback
        for index in lines.indices {
            guard !marked.contains(index),
                  !nonKeyLines.contains(index),
                  !isPuTTYStructuralLine(lines[index].text) else { continue }
            let lineText = lines[index].text
            let isDivider = isGarbledPEMDivider(lineText)
            let isHeading = !isDivider && isPrivateKeyHeading(lineText)
            guard isDivider || isHeading else { continue }

            var startCursor = index + 1
            // Skip at most 1 blank line after a heading/divider
            if startCursor < lines.count && lines[startCursor].text.trimmingCharacters(in: .whitespaces).isEmpty {
                startCursor += 1
            }
            guard startCursor < lines.count,
                  !marked.contains(startCursor),
                  !nonKeyLines.contains(startCursor),
                  !handledPuTTYSensitiveLines.contains(startCursor),
                  !isPuTTYStructuralLine(lines[startCursor].text) else { continue }

            let firstText = lines[startCursor].text
            guard isPrivateKeyBodyLine(firstText),
                  !isNonKeyDERPrefix(firstText),
                  (isDivider || !looksLikePathURLOrIdentifier(firstText)) else { continue }
            let bodyIndices = scanForwardTextLines(from: startCursor, includeStart: true, hasBeginHeader: isDivider)
            let texts = bodyIndices.map { lines[$0].text }
            guard (isDivider || texts.count >= 2),
                  hasStrongKeyBlockEvidence(texts, strictUnanchored: !isDivider) else { continue }
            for idx in bodyIndices { marked.insert(idx) }
        }

        var allRanges = inlineRanges
        allRanges.reserveCapacity(inlineRanges.count + marked.count)
        for idx in marked.sorted() {
            let range = lines[idx].range
            if !range.isEmpty {
                allRanges.append(range)
            }
        }
        return allRanges.sorted { $0.lowerBound < $1.lowerBound }
    }

    private static func sourceLines(in text: String) -> [SourceLine] {
        var lines: [SourceLine] = []
        var lineStart = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch == "\n" || ch == "\r" {
                lines.append(SourceLine(text: String(text[lineStart..<index]), range: lineStart..<index))
                if ch == "\r" {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "\n" {
                        index = next
                    }
                }
                index = text.index(after: index)
                lineStart = index
                continue
            }
            index = text.index(after: index)
        }
        if lineStart < text.endIndex || lines.isEmpty {
            lines.append(SourceLine(text: String(text[lineStart..<text.endIndex]), range: lineStart..<text.endIndex))
        }
        return lines
    }

    private static func acceptsAddressKeyword(_ keyword: String, in text: String, at start: String.Index) -> Bool {
        if ["自治区", "组团", "大队", "街道"].contains(keyword) { return true }
        guard start > text.startIndex else { return false }
        let prefix = text[..<start]
        let immediate = text[text.index(before: start)]
        // 一、两、十 etc. are both Han characters and numbers in Swift.
        let han = prefix.suffix(2).reversed().prefix(while: isHan).count
        switch keyword {
        case "号":
            return immediate.isNumber || "甲乙丙丁".contains(immediate)
        case "栋", "单元":
            if keyword == "单元", text[start...].hasPrefix("单元测试") { return false }
            return immediate.isNumber || (immediate.isASCII && immediate.isLetter) || "甲乙丙丁东西南北".contains(immediate)
        case "组":
            return immediate.isNumber || (han >= 2 && !["项目", "用户", "权限", "工作", "分"].contains { prefix.hasSuffix($0) })
        case "街":
            return han >= 1
        case "道":
            return han >= 1 && !"知说报道取味渠人赤霸河".contains(immediate)
        case "村":
            return han >= 2 || immediate.isNumber
        case "市", "省", "县", "镇", "乡":
            return han >= 2 && !"省市区县镇乡".contains(immediate)
        default:
            return false
        }
    }

    private static func isAddressGap(_ gap: Substring) -> Bool {
        var lineBreaks = 0
        var payload = 0
        for ch in gap {
            if ch.isNewline {
                lineBreaks += 1
                if lineBreaks > 1 { return false }
                continue
            }
            if addressBreakers.contains(ch) { return false }
            payload += 1
            if payload > 18 { return false }
        }
        return !addressFields.contains { gap.contains($0) }
    }

    private static func isHan(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else { return false }
        return (0x4E00...0x9FFF).contains(Int(scalar.value)) || (0x3400...0x4DBF).contains(Int(scalar.value))
    }

    private static func matchesFirst(_ regex: NSRegularExpression, _ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.firstMatch(in: trimmed, options: [], range: range) != nil
    }

    private static func isPrivateKeyHeader(_ line: String) -> Bool {
        guard !matchesFirst(nonKeyHeaderRegex, line) else { return false }
        return matchesFirst(privateKeyHeaderRegex, line)
    }

    private static func isTruncatedPrivateKeyHeader(_ line: String) -> Bool {
        guard !isPrivateKeyHeader(line), !matchesFirst(nonKeyHeaderRegex, line) else { return false }
        return matchesFirst(truncatedPrivateKeyHeaderRegex, line)
    }

    private static func isAnyPrivateKeyHeader(_ line: String) -> Bool {
        isPrivateKeyHeader(line) || isTruncatedPrivateKeyHeader(line)
    }

    private static func isPrivateKeyFooter(_ line: String) -> Bool {
        guard !matchesFirst(nonKeyFooterRegex, line) else { return false }
        return matchesFirst(privateKeyFooterRegex, line)
    }

    private static func isTruncatedPrivateKeyFooter(_ line: String) -> Bool {
        guard !isPrivateKeyFooter(line), !matchesFirst(nonKeyFooterRegex, line) else { return false }
        return matchesFirst(truncatedPrivateKeyFooterRegex, line)
    }

    private static func isNonKeyHeader(_ line: String) -> Bool {
        if matchesFirst(nonKeyHeaderRegex, line) { return true }
        if isPrivateKeyHeader(line) || isTruncatedPrivateKeyHeader(line) { return false }
        let upper = line.trimmingCharacters(in: .whitespaces).uppercased()
        if upper.contains("BEGIN ")
            && !upper.contains("PRIVATE")
            && !upper.contains("ENCRYPTED")
            && !upper.contains("PROTECTED")
            && !upper.contains("CERTIFICATE")
            && !upper.contains("CSR")
            && !upper.contains("PKCS")
            && !upper.contains("CMS")
            && !upper.contains("SSH2") {
            return upper.contains(where: { pemDashChars.contains($0) })
        }
        return false
    }

    private static func isNonKeyFooter(_ line: String) -> Bool {
        if matchesFirst(nonKeyFooterRegex, line) { return true }
        if isPrivateKeyFooter(line) || isTruncatedPrivateKeyFooter(line) { return false }
        let upper = line.trimmingCharacters(in: .whitespaces).uppercased()
        if upper.contains("END ")
            && !upper.contains("PRIVATE")
            && !upper.contains("ENCRYPTED")
            && !upper.contains("PROTECTED")
            && !upper.contains("CERTIFICATE")
            && !upper.contains("CSR")
            && !upper.contains("PKCS")
            && !upper.contains("CMS")
            && !upper.contains("SSH2") {
            return upper.contains(where: { pemDashChars.contains($0) })
        }
        return false
    }

    private static func isPEMMetadataHeaderLine(_ line: String) -> Bool {
        matchesFirst(pemMetadataHeaderRegex, line)
    }

    private static func isPuTTYFileHeader(_ line: String) -> Bool {
        matchesFirst(puttyFileHeaderRegex, line)
    }

    private static func isPuTTYKeySectionHeader(_ line: String) -> Bool {
        matchesFirst(puttyKeySectionHeaderRegex, line)
    }

    private static func isPuTTYMetadataLine(_ line: String) -> Bool {
        matchesFirst(puttyMetadataLineRegex, line)
    }

    private static func isPuTTYSensitiveLabelOnly(_ line: String) -> Bool {
        matchesFirst(puttySensitiveLabelOnlyRegex, line)
    }

    private static func puttySensitiveValueRange(in line: String) -> Range<String.Index>? {
        let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = puttySensitiveFieldRegex.firstMatch(in: line, options: [], range: nsRange),
              match.numberOfRanges >= 2,
              let valueRange = Range(match.range(at: 1), in: line) else {
            return nil
        }
        let value = String(line[valueRange])
        guard !isExplicitUILabelOrPhrase(value) else { return nil }
        return valueRange
    }

    private static func isPuTTYStructuralLine(_ line: String) -> Bool {
        isPuTTYFileHeader(line)
            || isPuTTYKeySectionHeader(line)
            || isPuTTYMetadataLine(line)
            || puttySensitiveValueRange(in: line) != nil
            || isPuTTYSensitiveLabelOnly(line)
    }

    private static func isPureHexLine(_ line: String) -> Bool {
        matchesFirst(pureHexLineRegex, line)
    }

    private struct OpenSSHKeyLineMatch {
        let keyType: String
        let payloadRange: Range<String.Index>
        let hasTrailingComment: Bool
        let looksCompleteSingleLine: Bool
    }

    /// Trims surrounding quotes/delimiters and any Vision-glued trailing plain comment
    /// (e.g. `...Pj9Asm2-node`, `...HNzaDo=yubikey-ops`, `...BqLeuser@host`) from a raw OpenSSH
    /// Base64 payload token, returning the cleaned range and whether a trailing comment is present.
    private static func extractOpenSSHPayloadToken(
        in line: String,
        from tokenRange: Range<String.Index>? = nil,
        requireWireOrStrong: Bool
    ) -> (payloadRange: Range<String.Index>, hasTrailingComment: Bool)? {
        let baseRange: Range<String.Index>
        if let tokenRange {
            baseRange = tokenRange
        } else {
            guard let start = line.firstIndex(where: { !$0.isWhitespace }) else { return nil }
            let end = line[start...].firstIndex(where: { $0.isWhitespace }) ?? line.endIndex
            baseRange = start..<end
        }
        var pStart = baseRange.lowerBound
        var pEnd = baseRange.upperBound
        while pStart < pEnd, "\"'`([".contains(line[pStart]) {
            pStart = line.index(after: pStart)
        }
        while pEnd > pStart {
            let prev = line.index(before: pEnd)
            if "\"'`,;)]}".contains(line[prev]) {
                pEnd = prev
            } else {
                break
            }
        }
        var gluedCommentTrimmed = false
        let rawSlice = line[pStart..<pEnd]
        if let eqIdx = rawSlice.firstIndex(of: "=") {
            // Standard Base64 padding `=` or `==` always terminates the Base64 blob; anything glued
            // immediately after the trailing `=` run (e.g. `...HNzaDo=yubikey-ops`) is a comment.
            var afterEq = eqIdx
            while afterEq < pEnd && line[afterEq] == "=" {
                afterEq = line.index(after: afterEq)
            }
            if afterEq < pEnd {
                pEnd = afterEq
                gluedCommentTrimmed = true
            }
        } else if let nonB64Idx = rawSlice.firstIndex(where: { ch in
            ch == "-" || ch == "@" || ch == "." || ch == "_" || ch == ":"
        }) {
            var cutIdx = nonB64Idx
            var walk = nonB64Idx
            var walked = 0
            while walk > pStart && walked < 24 {
                let prev = line.index(before: walk)
                let ch = line[prev]
                if ch.isASCII && (ch.isLowercase || ch.isNumber) {
                    walk = prev
                    walked += 1
                } else {
                    break
                }
            }
            if walked >= 2 && line.distance(from: pStart, to: walk) >= 16 {
                let dist = line.distance(from: pStart, to: walk)
                let alignedDist = (dist / 4) * 4
                if alignedDist >= 16 && dist - alignedDist <= 3 {
                    cutIdx = line.index(pStart, offsetBy: alignedDist)
                } else {
                    cutIdx = walk
                }
            }
            if cutIdx > pStart && cutIdx < pEnd {
                pEnd = cutIdx
                gluedCommentTrimmed = true
            }
        }
        guard pStart < pEnd else { return nil }
        let payload = String(line[pStart..<pEnd])
        guard !isExplicitUILabelOrPhrase(payload), !isPlausibleMetadataBadge(payload) else { return nil }
        guard let norm = normalizeForBase64Check(payload) else { return nil }
        let len = norm.compact.count
        if requireWireOrStrong {
            guard len >= 12,
                  Double(norm.validCount) / Double(len) >= 0.85,
                  norm.realAlnumCount >= 8 else {
                return nil
            }
            let hasWirePrefix = norm.compact.hasPrefix("AAAA")
                || unanchoredOpenSSHWirePrefixes.contains(where: { norm.compact.hasPrefix($0) })
            guard hasWirePrefix || (len >= 20 && norm.classes >= 3) else {
                return nil
            }
        } else {
            guard (4...16_384).contains(len),
                  Double(norm.validCount) / Double(len) >= 0.80,
                  norm.realAlnumCount >= 2 else {
                return nil
            }
        }
        let tailAfterBlob = String(line[pEnd..<line.endIndex]).trimmingCharacters(in: .whitespaces)
        let hasTrailingComment = gluedCommentTrimmed
            || (!tailAfterBlob.isEmpty && !tailAfterBlob.allSatisfy { "\"'`,;)]}".contains($0) })
        return (pStart..<pEnd, hasTrailingComment)
    }

    /// Strict classifier for horizontally split same-row continuations of a wide single-line OpenSSH key
    /// (e.g. `nVSRVrjKkQ...X0ZsYU=`), rejecting plain comments like `ops-ecdsa-box` or `user@host`.
    private static func isStrongSameRowOpenSSHContinuation(_ token: String) -> Bool {
        if isBase64PaddingTail(token) { return true }
        guard !looksLikePathURLOrIdentifier(token),
              !isExplicitUILabelOrPhrase(token),
              !isPlausibleMetadataBadge(token) else { return false }
        guard let norm = normalizeForBase64Check(token) else { return false }
        let len = norm.compact.count
        guard len >= 6,
              norm.spaceCount == 0,
              Double(norm.validCount) / Double(len) >= 0.85,
              !norm.isSimpleTitleCase else { return false }
        // Reject tokens containing non-Base64 comment punctuation (`-`, `@`, `.`, `_`)
        guard !norm.compact.contains(where: { $0 == "-" || $0 == "@" || $0 == "." || $0 == "_" }) else {
            return false
        }
        return norm.compact.hasSuffix("=") || norm.classes >= 3 || (len >= 16 && norm.classes >= 2)
    }

    /// Detects an OpenSSH key line (`<key-type> <BASE64_BLOB> [comment]`, with optional
    /// `authorized_keys` options before `<key-type>`, or Vision-glued `<key-type>AAAA...`),
    /// returning the exact Base64 payload range while preserving `<key-type>` and any trailing comment.
    private static func extractOpenSSHKeyLine(in line: String) -> OpenSSHKeyLineMatch? {
        let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = openSSHKeyLineRegex.firstMatch(in: line, options: [], range: nsRange),
              match.numberOfRanges >= 3,
              let typeRange = Range(match.range(at: 1), in: line),
              let rawBlobRange = Range(match.range(at: 2), in: line) else {
            return nil
        }
        guard let extracted = extractOpenSSHPayloadToken(
            in: line,
            from: rawBlobRange,
            requireWireOrStrong: true
        ) else {
            return nil
        }
        let payload = String(line[extracted.payloadRange])
        let looksComplete = extracted.hasTrailingComment || payload.hasSuffix("=") || payload.count >= 64
        return OpenSSHKeyLineMatch(
            keyType: String(line[typeRange]),
            payloadRange: extracted.payloadRange,
            hasTrailingComment: extracted.hasTrailingComment,
            looksCompleteSingleLine: looksComplete
        )
    }

    /// Extracts the leading Base64 tail on the final wrapped line of a multi-line OpenSSH key
    /// when followed by a comment (e.g. `8qW2vN9+K3== user@host` -> returns range of `8qW2vN9+K3==`).
    private static func extractWrappedOpenSSHTailBeforeComment(in line: String) -> Range<String.Index>? {
        let trimmedStart = line.firstIndex(where: { !$0.isWhitespace }) ?? line.endIndex
        guard trimmedStart < line.endIndex else { return nil }
        guard let firstSpace = line[trimmedStart...].firstIndex(where: { $0.isWhitespace }) else {
            return nil
        }
        let remainder = line[firstSpace...].trimmingCharacters(in: .whitespaces)
        guard !remainder.isEmpty else { return nil }
        let tokenRange = trimmedStart..<firstSpace
        let token = String(line[tokenRange])
        guard !isExplicitUILabelOrPhrase(token), !isPlausibleMetadataBadge(token) else { return nil }
        if isBase64PaddingTail(token) {
            return tokenRange
        }
        guard let norm = normalizeForBase64Check(token) else { return nil }
        let len = norm.compact.count
        guard (4...128).contains(len),
              norm.spaceCount == 0,
              Double(norm.validCount) / Double(len) >= 0.85,
              !norm.isSimpleTitleCase,
              !norm.compact.contains(where: { $0.isASCII && !base64Alphabet.contains($0) }) else {
            return nil
        }
        // Require either padding `=`, strong Base64 classes, or clear comment marker (`@`, `.`, ` `)
        let hasCommentSignal = remainder.contains("@") || remainder.contains(".") || remainder.contains(" ")
        guard norm.compact.hasSuffix("=") || norm.classes >= 3 || (hasCommentSignal && norm.classes >= 2 && len >= 6) else {
            return nil
        }
        return tokenRange
    }

    private static func isStandaloneOpenSSHKeyTypeLine(_ line: String) -> Bool {
        matchesFirst(standaloneOpenSSHKeyTypeRegex, line)
    }

    private static func isGarbledPEMDivider(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        if isAnyPrivateKeyHeader(trimmed) || isPrivateKeyFooter(trimmed) || isTruncatedPrivateKeyFooter(trimmed)
            || isNonKeyHeader(trimmed) || isNonKeyFooter(trimmed) {
            return false
        }
        let upper = trimmed.uppercased()
        for blocked in ["PUBLIC", "CRL", "PARAMETERS", "MESSAGE", "SIGNATURE", "ATTRIBUTE"] {
            if upper.contains(blocked) { return false }
        }
        return matchesFirst(garbledPEMDividerRegex, trimmed)
    }

    private static func isPrivateKeyHeading(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return false }
        if isAnyPrivateKeyHeader(trimmed) || isPrivateKeyFooter(trimmed) || isNonKeyHeader(trimmed) || isNonKeyFooter(trimmed)
            || isPuTTYStructuralLine(trimmed) {
            return false
        }
        let lower = trimmed.lowercased()
        // Reject headings for generic non-SSH public keys (while allowing SSH / SSH2 public key headings).
        let isSSHHeading = lower.contains("ssh") || lower.contains("authorized_keys") || lower.contains("putty")
        if !isSSHHeading,
           (lower.contains("公钥") || lower.contains("公鑰") || lower.contains("public key")) {
            return false
        }
        // Require compact heading shape (avoid matching long prose paragraphs that mention "certificate" or "SSH").
        let words = trimmed.split(whereSeparator: { $0.isWhitespace })
        guard words.count <= 8 else { return false }
        return matchesFirst(protectedKeyOrCertHeadingRegex, trimmed)
    }

    private struct InlinePEMPayloads {
        let payloadRanges: [Range<String.Index>]
        let closedOnSameLine: Bool
    }

    /// Extracts inline Base64 payloads inside single-line JSON-escaped PEM strings such as
    /// `"private_key": "-----BEGIN PRIVATE KEY-----\nMIIE...\n-----END PRIVATE KEY-----"`
    /// while leaving the `BEGIN`/`END` headers/footers intact.
    private static func extractInlinePrivateKeyPayloads(in line: String) -> InlinePEMPayloads {
        let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
        let headerMatches = privateKeyHeaderRegex.matches(in: line, options: [], range: nsRange)
        let footerMatches = privateKeyFooterRegex.matches(in: line, options: [], range: nsRange)
        guard !headerMatches.isEmpty || !footerMatches.isEmpty else {
            return InlinePEMPayloads(payloadRanges: [], closedOnSameLine: false)
        }

        func skipLeadingSeparatorsAndMetadata(from start: String.Index, to limit: String.Index) -> (index: String.Index, sawLineEscape: Bool) {
            var cursor = start
            var sawEscape = false
            while cursor < limit {
                let ch = line[cursor]
                if ch.isWhitespace {
                    cursor = line.index(after: cursor)
                    continue
                }
                if ch == "\\" {
                    let next = line.index(after: cursor)
                    if next < limit, (line[next] == "n" || line[next] == "r") {
                        sawEscape = true
                        cursor = line.index(after: next)
                        continue
                    }
                }
                // Check for inline PEM metadata header segment (e.g. "Proc-Type: 4,ENCRYPTED\n")
                let rest = String(line[cursor..<limit])
                if isPEMMetadataHeaderLine(rest) {
                    // Advance to next literal \n or \r inside line[cursor..<limit]
                    var scan = cursor
                    var advanced = false
                    while scan < limit {
                        if line[scan] == "\\" {
                            let next = line.index(after: scan)
                            if next < limit, (line[next] == "n" || line[next] == "r") {
                                cursor = line.index(after: next)
                                sawEscape = true
                                advanced = true
                                break
                            }
                        }
                        scan = line.index(after: scan)
                    }
                    if advanced { continue }
                }
                break
            }
            return (cursor, sawEscape)
        }

        func trimTrailingSeparators(from start: String.Index, to end: String.Index, stripDelimiters: Bool) -> (index: String.Index, sawLineEscape: Bool) {
            var cursor = end
            var sawEscape = false
            while cursor > start {
                let prev = line.index(before: cursor)
                let ch = line[prev]
                if ch.isWhitespace {
                    cursor = prev
                    continue
                }
                if stripDelimiters && (ch == "\"" || ch == "'" || ch == "," || ch == ";" || ch == "}" || ch == "]") {
                    cursor = prev
                    continue
                }
                if (ch == "n" || ch == "r") && prev > start {
                    let beforePrev = line.index(before: prev)
                    if line[beforePrev] == "\\" {
                        sawEscape = true
                        cursor = beforePrev
                        continue
                    }
                }
                break
            }
            return (cursor, sawEscape)
        }

        var payloadRanges: [Range<String.Index>] = []
        var closedOnSameLine = false

        // 1. Handle payload before a leading END footer when there is no BEGIN before it on this line
        if let firstFooter = footerMatches.first, let footerRange = Range(firstFooter.range, in: line) {
            let hasHeaderBefore = headerMatches.contains { $0.range.location < firstFooter.range.location }
            if !hasHeaderBefore && footerRange.lowerBound > line.startIndex {
                var pStart = line.startIndex
                while pStart < footerRange.lowerBound {
                    let ch = line[pStart]
                    if ch.isWhitespace || ch == "\"" || ch == "'" {
                        pStart = line.index(after: pStart)
                    } else if ch == "\\",
                              line.index(after: pStart) < footerRange.lowerBound,
                              (line[line.index(after: pStart)] == "n" || line[line.index(after: pStart)] == "r") {
                        pStart = line.index(pStart, offsetBy: 2)
                    } else {
                        break
                    }
                }
                let (pEnd, sawEscapeBeforeEnd) = trimTrailingSeparators(from: pStart, to: footerRange.lowerBound, stripDelimiters: false)
                if pStart < pEnd {
                    let candidate = String(line[pStart..<pEnd])
                    if !candidate.contains(":"),
                       ((sawEscapeBeforeEnd && (isPrivateKeyBodyLine(candidate) || isPrivateKeyShortWrappedOrTailLine(candidate)))
                        || (candidate.count >= 8 && isPrivateKeyBodyLine(candidate))) {
                        payloadRanges.append(pStart..<pEnd)
                    }
                }
            }
        }

        // 2. Handle payload after each BEGIN header (up to matching END on same line, or end of string)
        for hMatch in headerMatches {
            guard let hRange = Range(hMatch.range, in: line) else { continue }
            let matchingFooter = footerMatches.first { $0.range.location >= hMatch.range.location + hMatch.range.length }
            let limit: String.Index
            let hasEndOnLine: Bool
            if let fm = matchingFooter, let fRange = Range(fm.range, in: line) {
                limit = fRange.lowerBound
                hasEndOnLine = true
                closedOnSameLine = true
            } else {
                limit = line.endIndex
                hasEndOnLine = false
            }

            let (pStart, sawLeadingEscape) = skipLeadingSeparatorsAndMetadata(from: hRange.upperBound, to: limit)
            let (pEnd, _) = trimTrailingSeparators(from: pStart, to: limit, stripDelimiters: !hasEndOnLine)
            guard pStart < pEnd else { continue }
            let candidate = String(line[pStart..<pEnd])
            if hasEndOnLine {
                if isPrivateKeyBodyLine(candidate) || isPrivateKeyShortWrappedOrTailLine(candidate) || isSandwichedKeyBodyCandidate(candidate) {
                    payloadRanges.append(pStart..<pEnd)
                }
            } else {
                // Without END on the same line, guard against trailing UI labels like "复制" or "Copy"
                if (sawLeadingEscape && (isPrivateKeyBodyLine(candidate) || isPrivateKeyShortWrappedOrTailLine(candidate)))
                    || (candidate.count >= 16 && isPrivateKeyBodyLine(candidate)) {
                    payloadRanges.append(pStart..<pEnd)
                }
            }
        }

        return InlinePEMPayloads(payloadRanges: payloadRanges, closedOnSameLine: closedOnSameLine)
    }

    private struct NormalizedBase64 {
        let compact: String
        let spaceCount: Int
        let validCount: Int
        let realAlnumCount: Int
        let classes: Int
        let isSimpleTitleCase: Bool
    }

    /// Normalizes a candidate Base64 line for classification: tolerates JSON escapes (`\/`, `\n`, `\r`),
    /// OCR slash misreads (`\`, `|`), and Vision Rev 3 Cyrillic/Greek/slashed-zero homoglyphs
    /// (folding homoglyphs only when true ASCII makes up at least half the line).
    private static func normalizeForBase64Check(_ raw: String) -> NormalizedBase64? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // Reject Han characters in short/medium lines; real Base64 never contains CJK ideographs.
        guard !trimmed.contains(where: { isHan($0) }) else { return nil }

        let chars = Array(trimmed)
        var spaceCount = 0
        var asciiNonSpace = 0
        var foldableNonSpace = 0
        var totalNonSpace = 0
        for ch in chars {
            if ch.isWhitespace {
                spaceCount += 1
            } else {
                totalNonSpace += 1
                if ch.isASCII {
                    asciiNonSpace += 1
                    foldableNonSpace += 1
                } else if base64HomoglyphMap[ch] != nil {
                    foldableNonSpace += 1
                }
            }
        }
        guard totalNonSpace > 0 else { return nil }
        // Fold visual homoglyphs when at least half the line is true ASCII, or when every single
        // non-space character is either ASCII or a direct visual lookalike (Vision Rev 3's per-line
        // script detector can decode short ASCII tokens like "Copy" or "acox" as 100% Cyrillic).
        let foldHomoglyphs = Double(asciiNonSpace) / Double(totalNonSpace) >= 0.50
            || foldableNonSpace == totalNonSpace

        var normalizedChars: [Character] = []
        normalizedChars.reserveCapacity(totalNonSpace)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace {
                i += 1
                continue
            }
            if ch == "\\", i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "n" || next == "r" {
                    // Literal JSON newline escape (\n / \r)
                    i += 2
                    continue
                }
                if next == "/" {
                    // JSON escaped slash (\/)
                    normalizedChars.append("/")
                    i += 2
                    continue
                }
            }
            if ch == "\\" || ch == "|" {
                // Common OCR misread of '/'
                normalizedChars.append("/")
                i += 1
                continue
            }
            if foldHomoglyphs, let mapped = base64HomoglyphMap[ch] {
                normalizedChars.append(mapped)
            } else if foldHomoglyphs, Double(asciiNonSpace) / Double(totalNonSpace) >= 0.50,
                      let foldedLatin = foldedLatinASCIILetter(ch) {
                normalizedChars.append(foldedLatin)
            } else {
                normalizedChars.append(ch)
            }
            i += 1
        }

        // Strip single surrounding JSON string quotes/trailing comma/semicolon/edge noise if present
        while let first = normalizedChars.first, first == "\"" || first == "'" {
            normalizedChars.removeFirst()
        }
        while let last = normalizedChars.last, last == "\"" || last == "'" || last == "," || last == ";" {
            normalizedChars.removeLast()
        }
        // Vision OCR occasionally attaches a stray leading `_` or `-` noise glyph from a nearby box border
        // onto the start of a long Base64 line (e.g. `_MIIEVQIBADAN...`).
        if normalizedChars.count >= 16,
           let first = normalizedChars.first,
           (first == "_" || first == "-" || first == "·" || first == "•") {
            normalizedChars.removeFirst()
        }
        guard !normalizedChars.isEmpty else { return nil }

        let compact = String(normalizedChars)
        var validCount = 0
        var realAlnumCount = 0
        var hasUpper = false
        var hasLower = false
        var hasDigit = false
        var hasSymbol = false

        for ch in normalizedChars {
            if base64Alphabet.contains(ch) {
                validCount += 1
                if ch.isASCII && ch.isUppercase {
                    hasUpper = true
                    realAlnumCount += 1
                } else if ch.isASCII && ch.isLowercase {
                    hasLower = true
                    realAlnumCount += 1
                } else if ch.isASCII && ch.isNumber {
                    hasDigit = true
                    realAlnumCount += 1
                } else if ch == "+" || ch == "/" || ch == "=" {
                    hasSymbol = true
                }
            }
        }
        let classes = (hasUpper ? 1 : 0) + (hasLower ? 1 : 0) + (hasDigit ? 1 : 0) + (hasSymbol ? 1 : 0)

        let simpleTitleCase: Bool
        if normalizedChars.count >= 2,
           normalizedChars[0].isASCII && normalizedChars[0].isUppercase,
           normalizedChars.dropFirst().allSatisfy({ $0.isASCII && $0.isLowercase }) {
            simpleTitleCase = true
        } else {
            simpleTitleCase = false
        }

        return NormalizedBase64(
            compact: compact,
            spaceCount: spaceCount,
            validCount: validCount,
            realAlnumCount: realAlnumCount,
            classes: classes,
            isSimpleTitleCase: simpleTitleCase
        )
    }

    /// Folds Vision Rev 3 Latin diacritic OCR misreads (e.g. Polish `ą` for `q` in `"kpxązr"`)
    /// back to their base ASCII letter when occurring inside an overwhelmingly ASCII Base64 token.
    private static func foldedLatinASCIILetter(_ ch: Character) -> Character? {
        guard !ch.isASCII, ch.isLetter else { return nil }
        let folded = String(ch).folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        guard folded.count == 1, let first = folded.first, first.isASCII, first.isLetter else {
            return nil
        }
        return first
    }

    private static func isPrivateKeyBodyLine(_ line: String) -> Bool {
        guard !isPlausibleNormalUILine(line), !isPlausibleMetadataBadge(line), !isPuTTYStructuralLine(line) else { return false }
        guard let norm = normalizeForBase64Check(line) else { return false }
        let len = norm.compact.count
        guard (4...16_384).contains(len) else { return false }
        let maxAllowedSpaces = max(2, min(8, len / 24))
        guard norm.spaceCount <= maxAllowedSpaces else { return false }
        guard norm.realAlnumCount >= 2 else { return false }
        guard Double(norm.validCount) / Double(len) >= 0.80 else { return false }
        if len <= 16 && norm.isSimpleTitleCase {
            return false
        }
        if len < 8 {
            return norm.classes >= 3
        }
        return norm.classes >= 2 || len >= 24
    }

    /// Recognizes short wrapped Base64 lines (4-7 chars, 2+ classes, not TitleCase like "Copy")
    /// such as `oallIEL`, `abcd==`, `AB/CD`, `LM6DT03`, as well as 1-3 char Base64 padding tails
    /// (`Q==`, `8A=`, `==`, `=`) and OpenPGP armor checksums (`=abcd`) inside an active PEM block.
    private static func isPrivateKeyShortWrappedOrTailLine(_ line: String) -> Bool {
        if isBase64PaddingTail(line) { return true }
        guard !isPlausibleNormalUILine(line), !isPlausibleMetadataBadge(line) else { return false }
        guard let norm = normalizeForBase64Check(line) else { return false }
        let len = norm.compact.count
        guard (4...7).contains(len), norm.spaceCount <= 1 else { return false }
        guard norm.realAlnumCount >= 2 else { return false }
        guard Double(norm.validCount) / Double(len) >= 0.80 else { return false }
        guard !norm.isSimpleTitleCase else { return false }
        return norm.classes >= 2
    }

    /// Recognizes any sandwiched wrapped Base64 line inside an active PEM block (key material
    /// directly before AND directly ahead/behind in the same column, with no separating border).
    /// Intentionally accepts arbitrary TitleCase (`Ljcjulf`), all-lowercase (`kpxqzr`, `ab`),
    /// all-uppercase (`ABCDEFG`, `YZDUDDG`), all-digits (`9482716`), 1-3 char tails without `=`
    /// (`a`, `Z9`, `x/`, `/`, `+`), and even single spaceless tokens that happen to match a UI keyword
    /// (e.g. `"Copy"`/`"Save"`), while rejecting Han text and multi-word English UI phrases.
    private static func isSandwichedKeyBodyCandidate(_ line: String) -> Bool {
        if isBase64PaddingTail(line) { return true }
        guard let norm = normalizeForBase64Check(line) else { return false }
        let len = norm.compact.count
        guard (1...16_384).contains(len) else { return false }
        if len <= 3 {
            return norm.spaceCount == 0 && norm.validCount == len
        }
        let maxAllowedSpaces = len <= 16 ? 1 : max(2, min(8, len / 24))
        guard norm.spaceCount <= maxAllowedSpaces else { return false }
        if norm.spaceCount >= 1 && isExplicitUILabelOrPhrase(line) {
            return false
        }
        return Double(norm.validCount) / Double(len) >= 0.80
    }

    /// Recognizes an un-sandwiched first or last wrapped Base64 tail (1-23 chars, single spaceless
    /// Base64 token after escape/homoglyph/diacritic normalization) inside an active PEM block when tightly
    /// aligned with no separating border — including TitleCase (`Ljcjulf`), all-lowercase (`kpxqzr`),
    /// all-uppercase (`ABCDEFG`), all-digits (`9482716`), and 1-3 char tails without `=` (`a`, `Z9`, `x/`, `ab`, `Q7m`),
    /// while strictly rejecting known UI keywords (`Copy`, `Download`, `Save`, `Cancel`, etc.),
    /// multi-word UI phrases (`Download Key`, `Save Changes`), Han labels, metadata badges (`RSA-2048`),
    /// and ASCII non-Base64 punctuation (`-`, `.`, `:`, `_`, `#`, `@`, `%`, brackets).
    private static func isUnclosedKeyWrappedTailCandidate(_ line: String) -> Bool {
        if isBase64PaddingTail(line) { return true }
        guard !isExplicitUILabelOrPhrase(line), !isPlausibleMetadataBadge(line) else { return false }
        guard let norm = normalizeForBase64Check(line) else { return false }
        let len = norm.compact.count
        guard (1...23).contains(len), norm.spaceCount == 0 else { return false }
        guard !norm.compact.contains(where: { $0.isASCII && !base64Alphabet.contains($0) }) else { return false }
        if len <= 3 {
            guard norm.validCount == len else { return false }
        } else {
            guard Double(norm.validCount) / Double(len) >= 0.80 else { return false }
        }
        guard norm.realAlnumCount >= 1 else { return false }
        return true
    }

    private static func isBase64PaddingTail(_ line: String) -> Bool {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        while let last = trimmed.last, last == "\"" || last == "'" || last == "," || last == ";" {
            trimmed.removeLast()
        }
        guard (1...7).contains(trimmed.count), !trimmed.contains(where: { $0.isWhitespace }) else { return false }
        let replaced = trimmed.replacingOccurrences(of: "\\/", with: "/")
        guard (1...7).contains(replaced.count), replaced.contains("=") else { return false }
        guard replaced.allSatisfy({ base64Alphabet.contains($0) }) else { return false }

        // OpenPGP ASCII armor CRC24 line: "=" followed by 4 Base64 chars (e.g. "=abcd")
        if replaced.count == 5, replaced.first == "=", !replaced.dropFirst().contains("=") {
            return true
        }
        // Standard Base64 padding tail: 1 or 2 '=' ONLY at the end (e.g. "=", "==", "A=", "Q==", "8A=", "abcd==")
        let eqCount = replaced.filter { $0 == "=" }.count
        guard eqCount == 1 || eqCount == 2 else { return false }
        return replaced.hasSuffix(String(repeating: "=", count: eqCount))
    }

    private enum DERPrefixClassification {
        case protectedKeyOrCert
        case nonKeyPublicKey
    }

    /// Reads one ASN.1 DER Tag-Length header from `bytes` starting at `offset`, returning
    /// `(tag, contentLength, valueOffset)` or `nil` if malformed/truncated.
    private static func readASN1DERHeader(_ bytes: [UInt8], at offset: Int) -> (tag: UInt8, length: Int, valueOffset: Int)? {
        guard offset < bytes.count else { return nil }
        let tag = bytes[offset]
        var idx = offset + 1
        guard idx < bytes.count else { return nil }
        let firstLen = bytes[idx]
        idx += 1
        let length: Int
        if firstLen < 0x80 {
            length = Int(firstLen)
        } else {
            let lenBytes = Int(firstLen & 0x7F)
            guard (1...3).contains(lenBytes), idx + lenBytes <= bytes.count else { return nil }
            var accum = 0
            for _ in 0..<lenBytes {
                accum = (accum << 8) | Int(bytes[idx])
                idx += 1
            }
            length = accum
        }
        return (tag, length, idx)
    }

    /// Empirically verified ASN.1 DER structural classifier for the first Base64 line (up to 48 chars = 36 bytes).
    /// Accurately distinguishes:
    /// - Protected private keys (RSA/EC/SM2/Ed25519/Ed448/DSA PKCS#8, PKCS#1, SEC1)
    /// - Encrypted PKCS#8 keys (PBES2 `1.2.840.113549.1.5.13`, PBES1 `1.2.840.113549.1.5.*`, PKCS#12 PBE `1.2.840.113549.1.12.1.*`)
    /// - PKCS#10 CSRs (RSA, EC P-256/P-384/P-521/secp256k1, SM2, Ed25519/Ed448)
    /// - X.509 Certificates (v3 & v1 across RSA, EC, SM2, Ed25519/Ed448)
    /// - PKCS#7 / CMS bundles (signedData / envelopedData / encryptedData & SM2 CMS)
    /// while strictly classifying generic SubjectPublicKeyInfo & PKCS#1 RSA Public Keys as `.nonKeyPublicKey`.
    private static func classifyASN1DERBase64Prefix(_ compact: String) -> DERPrefixClassification? {
        // Take the longest leading clean-Base64 prefix (up to 48 chars, aligned down to a 4-char quantum)
        // so a single Vision OCR glitch later in the line (e.g. `†` U+2020 at char #32 of an SM2 CSR)
        // does not prevent decoding the clean leading 16..31 chars (12..21 bytes).
        var cleanPrefixCount = 0
        for ch in compact.prefix(48) {
            if base64Alphabet.contains(ch) && ch != "=" {
                cleanPrefixCount += 1
            } else {
                break
            }
        }
        let usable = cleanPrefixCount & ~3
        guard usable >= 16 else { return nil }
        let prefixStr = String(compact.prefix(usable))
        guard let data = Data(base64Encoded: prefixStr) else { return nil }
        let bytes = [UInt8](data)
        guard let outer = readASN1DERHeader(bytes, at: 0),
              outer.tag == 0x30,
              outer.length >= 24,
              let first = readASN1DERHeader(bytes, at: outer.valueOffset) else {
            return nil
        }

        let keyAlgorithmOIDs: Set<[UInt8]> = [
            [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01], // 1.2.840.113549.1.1.1 rsaEncryption
            [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01],             // 1.2.840.10045.2.1 ecPublicKey (EC & SM2)
            [0x2A, 0x81, 0x1C, 0xCF, 0x55, 0x01, 0x82, 0x2D],       // 1.2.156.10197.1.301 SM2 direct OID
            [0x2A, 0x86, 0x48, 0xCE, 0x38, 0x04, 0x01],             // 1.2.840.10040.4.1 id-dsa
            [0x2B, 0x65, 0x70],                                     // 1.3.101.112 Ed25519
            [0x2B, 0x65, 0x6E],                                     // 1.3.101.110 X25519
            [0x2B, 0x65, 0x71],                                     // 1.3.101.113 Ed448
            [0x2B, 0x65, 0x6F]                                      // 1.3.101.111 X448
        ]
        let pkcs7OIDs: Set<[UInt8]> = [
            [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02], // signedData
            [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x03], // envelopedData
            [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x06], // encryptedData
            [0x2A, 0x81, 0x1C, 0xCF, 0x55, 0x06, 0x01, 0x04, 0x02]  // SM2 signedData
        ]
        let pkcs5PBEPrefix: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05]
        let pkcs12PBEPrefix: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01]

        switch first.tag {
        case 0x06:
            // PKCS#7 / CMS ContentInfo: SEQUENCE { OID contentType, [0] EXPLICIT ... }
            let oidEnd = first.valueOffset + first.length
            guard oidEnd <= bytes.count else { return nil }
            let oid = Array(bytes[first.valueOffset..<oidEnd])
            return pkcs7OIDs.contains(oid) ? .protectedKeyOrCert : nil

        case 0x02:
            // PKCS#1 RSA Public Key: SEQUENCE { INTEGER modulus (>= 64 bytes), INTEGER exponent }
            if first.length >= 64 {
                return .nonKeyPublicKey
            }
            // PKCS#8 / SEC1 / PKCS#1 Private Key: starts with small version INTEGER 0 or 1
            guard first.length == 1, first.valueOffset < bytes.count else { return nil }
            let version = bytes[first.valueOffset]
            guard let second = readASN1DERHeader(bytes, at: first.valueOffset + 1) else { return nil }
            if (version == 0 || version == 1) && second.tag == 0x30 {
                // PKCS#8 PrivateKeyInfo: version(0|1) + AlgorithmIdentifier(SEQUENCE { OID ... })
                if let algOID = readASN1DERHeader(bytes, at: second.valueOffset),
                   algOID.tag == 0x06,
                   algOID.valueOffset + algOID.length <= bytes.count {
                    let oid = Array(bytes[algOID.valueOffset..<(algOID.valueOffset + algOID.length)])
                    if keyAlgorithmOIDs.contains(oid) {
                        return .protectedKeyOrCert
                    }
                }
            } else if version == 1 && second.tag == 0x04 && (24...72).contains(second.length) {
                // SEC1 EC / SM2 Private Key: version(1) + OCTET STRING privateKey (32/48/66 bytes)
                return .protectedKeyOrCert
            } else if version == 0 && second.tag == 0x02 && second.length >= 64 {
                // PKCS#1 RSA / legacy DSA Private Key: version(0) + INTEGER modulus/p (>= 64 bytes)
                return .protectedKeyOrCert
            }
            return nil

        case 0x30:
            guard let inner1 = readASN1DERHeader(bytes, at: first.valueOffset) else { return nil }
            if inner1.tag == 0x06 {
                let oidEnd = inner1.valueOffset + inner1.length
                guard oidEnd <= bytes.count else { return nil }
                let oid = Array(bytes[inner1.valueOffset..<oidEnd])
                // EncryptedPrivateKeyInfo (PKCS#8 PBES2 / PBES1 / PKCS#12 PBE)
                if (oid.count == 9 && oid.starts(with: pkcs5PBEPrefix))
                    || (oid.count == 10 && oid.starts(with: pkcs12PBEPrefix)) {
                    return .protectedKeyOrCert
                }
                // Generic SubjectPublicKeyInfo (RSA / EC / SM2 / Ed25519 / Ed448 / DSA Public Key)
                if keyAlgorithmOIDs.contains(oid) {
                    return .nonKeyPublicKey
                }
            } else if inner1.tag == 0xA0 && inner1.length == 3 && inner1.valueOffset + 3 <= bytes.count {
                // X.509 v3 Certificate: TBSCertificate starts with [0] EXPLICIT INTEGER (0, 1, or 2)
                if bytes[inner1.valueOffset] == 0x02
                    && bytes[inner1.valueOffset + 1] == 0x01
                    && bytes[inner1.valueOffset + 2] <= 2 {
                    return .protectedKeyOrCert
                }
            } else if inner1.tag == 0x02 {
                // PKCS#10 CSR: CertificationRequestInfo starts with version INTEGER 0 + subject SEQUENCE
                if inner1.length == 1 && inner1.valueOffset < bytes.count && bytes[inner1.valueOffset] == 0x00,
                   let inner2 = readASN1DERHeader(bytes, at: inner1.valueOffset + 1),
                   inner2.tag == 0x30 {
                    if inner2.length == 0
                        || inner2.valueOffset >= bytes.count
                        || bytes[inner2.valueOffset] == 0x31 {
                        return .protectedKeyOrCert
                    }
                }
                // X.509 v1 Certificate: TBSCertificate starts with serialNumber INTEGER + signature SEQUENCE { OID }
                if (1...20).contains(inner1.length),
                   inner1.valueOffset + inner1.length < bytes.count,
                   let inner2 = readASN1DERHeader(bytes, at: inner1.valueOffset + inner1.length),
                   inner2.tag == 0x30,
                   let sigOID = readASN1DERHeader(bytes, at: inner2.valueOffset),
                   sigOID.tag == 0x06 {
                    return .protectedKeyOrCert
                }
            }
            return nil

        default:
            return nil
        }
    }

    /// Rejects ONLY generic non-SSH public-key DER prefixes (SubjectPublicKeyInfo & PKCS#1 RSA Public Key).
    /// CSRs, X.509 Certificates, Encrypted PKCS#8 keys, and Private Keys are protected and return `false`.
    private static func isNonKeyDERPrefix(_ line: String) -> Bool {
        guard let norm = normalizeForBase64Check(line) else { return false }
        let s = norm.compact
        // Explicit fast-path for common SPKI / PKCS#1 Public Key prefixes (tolerates trailing OCR noise)
        let nonSSHPublicKeyPrefixes = [
            "MIIBIjAN", "MIIBojAN", "MIICIjAN", "MIGfMA0G", "MIGeMA0G",
            "MFkwEwYH", "MFYwEAYH", "MHYwEAYH", "MIGbMBAG",
            "MCowBQYD", "MEMwBQYD",
            "MIIBCgKCA", "MIIBigKCA", "MIICCgKCA", "MIGJAoGBA"
        ]
        if nonSSHPublicKeyPrefixes.contains(where: { s.hasPrefix($0) }) {
            return true
        }
        return classifyASN1DERBase64Prefix(s) == .nonKeyPublicKey
    }

    /// Recognizes unanchored DER / OpenSSH / SSH-wire Base64 first lines for ALL protected material
    /// across RSA, EC (P-256/P-384/P-521/secp256k1), SM2 (OID `1.2.156.10197.1.301`), Ed25519/Ed448, DSA:
    /// Private Keys (PKCS#8, PKCS#1, SEC1), Encrypted PKCS#8 (PBES2/PBES1/PKCS#12 PBE),
    /// CSRs (PKCS#10), X.509 Certificates, PKCS#7/CMS, OpenSSH Private Keys, and OpenSSH Wire Blobs,
    /// while strictly rejecting generic non-SSH SubjectPublicKeyInfo (`MIIBIjAN`, `MFkwEwYH`, etc.).
    private static func matchesProtectedKeyOrCertDERPrefix(_ line: String) -> Bool {
        guard isPrivateKeyBodyLine(line), !isNonKeyDERPrefix(line) else { return false }
        guard let norm = normalizeForBase64Check(line) else { return false }
        let s = norm.compact
        guard s.count >= 16 else { return false }

        // 1. Structural ASN.1 DER classification (covers RSA/EC/SM2/Ed25519/Ed448/DSA keys, encrypted PKCS#8,
        //    CSRs, X.509 certificates, and PKCS#7/CMS regardless of subject length or key size).
        //    Note: Vision OCR occasionally misreads a single char inside the first 48 Base64 chars (e.g.
        //    `'q'` -> `'ą'` -> `'a'` in `BgkqhkiG...`, or `'l'` -> `'1'`), which can make strict DER byte
        //    decoding return `nil` on a genuine key — so fall through to explicit prefix matchers below
        //    whenever structural parsing returns `nil` (while still strictly rejecting `.nonKeyPublicKey`).
        if let derClass = classifyASN1DERBase64Prefix(s) {
            return derClass == .protectedKeyOrCert
        }

        // 2. Explicit prefix fallbacks (resilient to 1-char OCR misreads in headers that break strict Base64 decode,
        //    plus OpenSSH private key & SSH wire-format blobs).
        let explicitPrefixes = [
            // PKCS#8 / PKCS#1 RSA-2048/3072/4096/1024/512 & DSA
            "MIIEv", "MIIEV",
            "MIIEp", "MIIEP",
            "MIIEowIBAAKCA", "MIIEogIBAAKCA", "MIIEoQIBAAKCA", "MIIEoAIBAAKCA",
            "MIIG/QIBAD", "MIIG/gIBAD", "MIIG4wIBAA", "MIIG5AIBAA",
            "MIIJQgIBAD", "MIIJQQIBAD", "MIIJRAIBAD", "MIIJRQIBAD", "MIIJRgIBAD", "MIIJQwIBAD",
            "MIIJKAIBAA", "MIIJKQIBAA", "MIIJKgIBAA", "MIIJJwIBAA",
            "MIICdwIBAD", "MIICdQIBAD", "MIICdgIBAD",
            "MIICXQIBAA", "MIICXAIBAA", "MIICXgIBAA", "MIICWwIBAA",
            "MIIBOgIBAA", "MIIBOAIBAA", "MIIBOwIBAA",
            "MIIBUwIBAD", "MIIBVQIBAD", "MIIBVgIBAD", "MIIBWwIBAD",
            // EC & SM2 PKCS#8 (with & without embedded public key) + SEC1
            "MIGHAgEA", "MIGTAgEA", "MIG2AgEA", "MIHuAgEA", "MIGEAgEA",
            "MEECAQAwEwYHKoZIzj0CAQYIKoZIzj0DAQc", // P-256 PKCS#8 (no pub)
            "MEECAQAwEwYHKoZIzj0CAQYIKoEcz1UBgi0", // SM2 PKCS#8 (no pub)
            "MEECAQAwEwYHKoZIzj",                  // EC / SM2 PKCS#8 (no pub, resilient to 0/O OCR confusion)
            "MIGHAgEAMBMGByqGSM49AgEGCCqBHM9VAYIt", // SM2 PKCS#8 (with pub)
            "MIGTAgEAMBMGByqGSM49AgEGCCqBHM9VAYIt", // SM2 PKCS#8 variant
            "ME4CAQAwEAYHKoZIzj",                  // P-384 PKCS#8 (no pub, OCR-resilient)
            "MGACAQAwEAYHKoZIzj",                  // P-521 PKCS#8 (no pub, OCR-resilient)
            "MHcCAQEE", "MHCCAQEE", "MHgCAQEE", "MHGCAQEE", "MHQCAQEE", "MHqCAQEE", "MDECAQEE",
            "MIGkAgEB", "MIGbAgEB", "MIHcAgEB",
            // Ed25519 / X25519 / Ed448 PKCS#8
            "MC4CAQAwBQYDK2VwBCIE", "MC4CAQAwBQYDK2VuBCIE", "MEcCAQAwBQYDK2Vx",
            // OpenSSH private key ("openssh-key-v1\0" -> b3BlbnNzaC1rZXktdjE; tolerate OCR 'l' -> 'I')
            "b3BlbnNzaC1rZXktdjE", "b3BIbnNzaC1rZXktdjE"
        ]
        if explicitPrefixes.contains(where: { s.hasPrefix($0) }) {
            return true
        }
        if unanchoredOpenSSHWirePrefixes.contains(where: { s.hasPrefix($0) }) {
            return true
        }
        // OCR-tolerant encrypted PKCS#8 PBES2/PBES1/PKCS#12 PBE OID substrings inside MII/MIH/MIG/MFg/MHA headers
        let pbeOIDFragments = [
            "BgkqhkiG9w0BBQ0", "GCSqGSIb3DQEFD", "KoZIhvcNAQUN",
            "BgoqhkiG9w0BDAE", "GCiqGSIb3DQEMA", "KoZIhvcNAQwB"
        ]
        if (s.hasPrefix("MII") || s.hasPrefix("MIH") || s.hasPrefix("MIG") || s.hasPrefix("MFg") || s.hasPrefix("MHA")),
           pbeOIDFragments.contains(where: { s.contains($0) }) {
            return true
        }
        // OCR-tolerant X.509 Certificate / CSR `TCC`/`DCC` structural marker (e.g. when a single OCR char
        // inside a synthetic or slightly noisy MII... CSR/Cert header fails strict ASN.1 length parsing).
        if s.hasPrefix("MII") && s.count >= 20 {
            let start = s.index(s.startIndex, offsetBy: 4)
            let end = s.index(s.startIndex, offsetBy: min(11, s.count))
            let window = s[start..<end]
            if window.contains("TCC") || window.contains("DCC") {
                return true
            }
            if s.hasPrefix("MIIJ") && s.count >= 24 {
                return true
            }
        }
        return false
    }

    /// Rejects Unix/Windows file paths, URLs, and code/config identifiers (camelCase, snake_case, kebab-case)
    /// from unanchored heading fallbacks so settings/docs like `enableStrictHostKeyChecking`,
    /// `~/.ssh/id_ed25519.pub`, or `/etc/ssl/certs/sm2-server.crt` under "Certificate Settings" or
    /// "SSH Key Management" headings are never falsely redacted.
    private static func looksLikePathURLOrIdentifier(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        // File paths & URLs
        if lower.hasPrefix("~/") || lower.hasPrefix("./") || lower.hasPrefix("../")
            || lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("ssh://")
            || lower.hasPrefix("file://") || lower.contains("://") {
            return true
        }
        let fileExts = [
            ".pub", ".pem", ".crt", ".cer", ".der", ".key", ".csr", ".ppk", ".p12", ".pfx", ".jks",
            ".conf", ".cfg", ".json", ".yaml", ".yml", ".toml", ".txt", ".log", ".sh", ".swift", ".py"
        ]
        if fileExts.contains(where: { lower.hasSuffix($0) }) {
            return true
        }
        // Any non-Base64 ASCII punctuation (`~`, `.`, `_`, `-`, `:`, `?`, `&`, `$`, `@`) indicates
        // a path, URL, config key, or identifier rather than clean PEM Base64 — EXCEPT when the token
        // is already a long (>= 44-char) high-entropy Base64 line with at most 1 stray Vision OCR glitch
        // (e.g. `0` misread as `@` inside a 64-char CSR line: `...VAYN1A@gAMEUCIAx...`).
        let nonBase64PunctCount = trimmed.filter { "~._-:?&$@".contains($0) }.count
        if nonBase64PunctCount > 0 {
            let allowSingleOCRGlitch = trimmed.count >= 44
                && nonBase64PunctCount == 1
                && trimmed.contains(where: { $0.isASCII && $0.isUppercase })
                && trimmed.contains(where: { $0.isASCII && $0.isLowercase })
                && trimmed.contains(where: { $0.isASCII && $0.isNumber })
                && (trimmed.contains("+") || trimmed.contains("/") || trimmed.contains("="))
                && !trimmed.contains(where: { "~._-:".contains($0) })
            if !allowSingleOCRGlitch {
                return true
            }
        }
        // Leading `/`: Unix absolute paths like `/usr/local/etc/openssl/certs` or `/etc/ssl/certs`
        // have no `+`/`=`, typically lowercase/TitleCase path segments (often 0 digits and/or low uppercase ratio),
        // whereas genuine scrolled Base64 lines starting with `/` (e.g. `/hj2o7hr/3Mf9wHBHuuza2Z62nBgCGZf/EgPlqM0uX3KOneYhQoMH+w02bw6U1Fn`)
        // have high-entropy mixed uppercase + lowercase + digits (or `+`/`=`).
        if trimmed.hasPrefix("/") {
            let hasUpper = trimmed.contains(where: { $0.isASCII && $0.isUppercase })
            let hasDigit = trimmed.contains(where: { $0.isASCII && $0.isNumber })
            let hasPlusOrEq = trimmed.contains("+") || trimmed.contains("=")
            if !(hasPlusOrEq || (hasUpper && hasDigit && trimmed.count >= 24)) {
                return true
            }
            // Reject paths like `/Users/alice/Project2/Certs` where every `/`-separated segment is
            // mostly lowercase/TitleCase words (few uppercase chars total) and lacks `+`/`=`.
            if !hasPlusOrEq {
                let segments = trimmed.split(separator: "/")
                if segments.count >= 3 && segments.allSatisfy({ seg in
                    guard let first = seg.first else { return true }
                    return seg.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber) })
                        || (first.isUppercase && seg.dropFirst().allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber) }))
                }) {
                    return true
                }
            }
        }
        // Pure-ASCII-letter camelCase / PascalCase / lowercase identifiers with 0 digits and 0 Base64 symbols (`+/=`)
        // (e.g. `enableStrictHostKeyChecking`, `allowLegacyCertificateChain`) under 48 chars:
        // real Base64 key lines of length >= 20 almost always contain digits or `+/=` or dense uppercase transitions.
        if trimmed.count < 48 && trimmed.allSatisfy({ $0.isASCII && $0.isLetter }) {
            let uppercaseCount = trimmed.filter { $0.isUppercase }.count
            let lowercaseCount = trimmed.filter { $0.isLowercase }.count
            // camelCase/PascalCase words have mostly lowercase letters (typically > 70% lowercase) and sparse capitals
            if lowercaseCount >= 6 && Double(uppercaseCount) / Double(trimmed.count) <= 0.30 {
                return true
            }
        }
        return false
    }

    private static func hasStrongKeyBlockEvidence(_ lines: [String], strictUnanchored: Bool = false) -> Bool {
        var totalBase64Chars = 0
        var hasHighEntropyLine = false
        var cleanBase64LineCount = 0
        for line in lines {
            if strictUnanchored && looksLikePathURLOrIdentifier(line) {
                return false
            }
            guard let norm = normalizeForBase64Check(line) else { continue }
            if strictUnanchored {
                // Reject lines containing non-Base64 ASCII symbols in unanchored heading blocks,
                // tolerating at most 1 stray Vision OCR misread (e.g. `0` -> `@`) on a long >=44-char
                // 4-class Base64 line (which already passed `looksLikePathURLOrIdentifier` above).
                let badASCIICount = norm.compact.filter { $0.isASCII && !base64Alphabet.contains($0) }.count
                if badASCIICount > 1 || (badASCIICount == 1 && (norm.compact.count < 44 || norm.classes < 4)) {
                    return false
                }
            }
            totalBase64Chars += norm.validCount
            if norm.compact.count >= 16 && norm.classes >= 3 {
                hasHighEntropyLine = true
            }
            if norm.compact.count >= 24 && norm.classes >= 3 {
                cleanBase64LineCount += 1
            } else if norm.compact.count >= 48 && norm.classes >= 2 {
                cleanBase64LineCount += 1
            }
        }
        if strictUnanchored {
            // Unanchored heading fallback requires at least one genuine >=3-class high-entropy Base64 line
            // (digits or `+/=` plus mixed case) OR >=2 long (>=48-char) clean Base64 lines.
            return hasHighEntropyLine || (cleanBase64LineCount >= 2 && totalBase64Chars >= 80)
        }
        return hasHighEntropyLine || (lines.count >= 2 && totalBase64Chars >= 40)
    }

    private static func isPlausibleMetadataBadge(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...32).contains(trimmed.count) else { return false }
        let folded = String(trimmed.map { base64HomoglyphMap[$0] ?? $0 })
        let range = NSRange(folded.startIndex..<folded.endIndex, in: folded)
        guard metadataBadgeRegex.firstMatch(in: folded, options: [], range: range) != nil else {
            return false
        }
        // For bare pure-letter matches (e.g. `EC`, `RSA`, `PEM` without digits or separators),
        // reject random mixed-case Base64 chunks like `eC`, `rSa`, or 2-char lowercase `ec`.
        if folded.allSatisfy({ $0.isASCII && $0.isLetter }) {
            let allUpper = folded.allSatisfy { $0.isUppercase }
            let allLower = folded.count >= 3 && folded.allSatisfy { $0.isLowercase }
            return allUpper || allLower
        }
        return true
    }

    /// Returns `true` only for explicit UI/prose indicators: Han labels, known UI keywords
    /// (all-lower, TitleCase, or ALL-CAPS >= 3 chars, including homoglyph-folded Vision OCR),
    /// or multi-word English phrases (`Download Key`, `Save Changes`, `Click to Copy`).
    /// Does NOT reject arbitrary single random TitleCase or all-lowercase tokens (like `Ljcjulf` or `kpxqzr`).
    private static func isExplicitUILabelOrPhrase(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let hanCount = trimmed.filter { isHan($0) }.count
        if hanCount >= 2 { return true }
        if hanCount == 1 && trimmed.count <= 4 { return true }

        // Continuous spaceless Base64-length tokens (>= 24 chars) without Han are never normal UI labels.
        if trimmed.count >= 24 && !trimmed.contains(where: { $0.isWhitespace }) {
            return false
        }

        // Fold Latin/Cyrillic/Greek homoglyphs (e.g. Vision Rev 3 reading "Copy" as "Сору")
        let folded = String(trimmed.map { base64HomoglyphMap[$0] ?? $0 })

        // Check individual ASCII words for common UI labels or clean English prose
        let words = folded.split(whereSeparator: { $0.isWhitespace || "()[]{}:：,，。!！?？·•".contains($0) })
        guard !words.isEmpty else { return false }

        let lowerWords = words.map { $0.lowercased() }
        if lowerWords.contains(where: { normalUIKeywords.contains($0) }) {
            // Confirm it actually contains normal English word boundaries (not a Base64 string that happens to contain letters)
            if words.contains(where: { word in
                let w = String(word)
                return normalUIKeywords.contains(w.lowercased())
                    && (w.allSatisfy({ $0.isASCII && $0.isLowercase })
                        || (w.first?.isUppercase == true && w.dropFirst().allSatisfy({ $0.isASCII && $0.isLowercase }))
                        || (w.count >= 3 && w.allSatisfy({ $0.isASCII && $0.isUppercase })))
            }) {
                return true
            }
        }

        // Multi-word clean English sentence/phrase (2+ normal lowercase/TitleCase words)
        if words.count >= 2 {
            let cleanWordCount = words.filter { word in
                let s = String(word).trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?\"'"))
                guard s.count >= 2 else { return false }
                let allLower = s.allSatisfy { $0.isASCII && $0.isLowercase }
                let titleCase = (s.first?.isASCII == true && s.first?.isUppercase == true)
                    && s.dropFirst().allSatisfy { $0.isASCII && $0.isLowercase }
                return allLower || titleCase
            }.count
            if cleanWordCount >= 2 && cleanWordCount * 2 >= words.count {
                return true
            }
        }
        return false
    }

    /// Guards standalone body classifiers against normal UI sentences, buttons, single-word labels,
    /// and Chinese/English text (such as "私钥 (Private Key)", "复制", "Copy", "Download Key", "Save Changes")
    /// while permitting Base64 tokens.
    private static func isPlausibleNormalUILine(_ text: String) -> Bool {
        if isExplicitUILabelOrPhrase(text) {
            return true
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 24 && !trimmed.contains(where: { $0.isWhitespace }) {
            return false
        }
        let folded = String(trimmed.map { base64HomoglyphMap[$0] ?? $0 })
        let words = folded.split(whereSeparator: { $0.isWhitespace || "()[]{}:：,，。!！?？·•".contains($0) })
        // Single clean TitleCase or all-lowercase English word (capped at <= 22 chars so synthetic
        // 24-64 char lowercase Base64 lines remain allowed).
        if words.count == 1, let only = words.first {
            let s = String(only)
            if (3...22).contains(s.count), s.allSatisfy({ $0.isASCII && $0.isLowercase }) {
                return true
            }
            if (3...22).contains(s.count),
               s.first?.isASCII == true && s.first?.isUppercase == true,
               s.dropFirst().allSatisfy({ $0.isASCII && $0.isLowercase }) {
                return true
            }
        }
        return false
    }

    private static func isExactBase64Line(_ line: String, count: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count == count, trimmed.allSatisfy({ !$0.isWhitespace }) else { return false }
        return isBase64Token(trimmed, min: count, max: count)
    }

    private static func isBase64Token(_ token: String, min: Int, max: Int) -> Bool {
        guard (min...max).contains(token.count) else { return false }
        return token.allSatisfy { base64Alphabet.contains($0) }
    }

    public static func isOpenSSHAlgorithmIdentifier(_ value: String) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.hasSuffix("@openssh.com") else { return false }
        return lower.hasPrefix("sk-ssh-")
            || lower.hasPrefix("sk-ecdsa-")
            || lower.contains("-cert-v01@openssh.com")
    }

    public static func isValidCalendarDate(year: Int, month: Int, day: Int) -> Bool {
        guard (1900...2099).contains(year), (1...12).contains(month) else {
            return false
        }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2: maxDay = isLeap ? 29 : 28
        default: return false
        }
        return (1...maxDay).contains(day)
    }

    public static func isValidBirthdayDate(_ raw: String) -> Bool {
        let parts = raw.split { !$0.isNumber }.compactMap { Int($0) }
        guard parts.count >= 3 else { return false }
        return isValidCalendarDate(year: parts[0], month: parts[1], day: parts[2])
    }

    public static func isValidIDCardBirthday(_ raw: String) -> Bool {
        let chars = Array(raw)
        guard chars.count == 18,
              let year = Int(String(chars[6..<10])),
              let month = Int(String(chars[10..<12])),
              let day = Int(String(chars[12..<14])),
              (1900...2099).contains(year),
              (1...12).contains(month) else {
            return false
        }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2: maxDay = isLeap ? 29 : 28
        default: return false
        }
        return (1...maxDay).contains(day)
    }

    public static func passesLuhnCheck(_ raw: String) -> Bool {
        let digits = raw.compactMap(\.wholeNumberValue)
        guard (13...19).contains(digits.count) else { return false }
        guard digits.contains(where: { $0 != 0 }) else { return false }
        var sum = 0
        let parity = digits.count % 2
        for (idx, digit) in digits.enumerated() {
            var d = digit
            if idx % 2 == parity {
                d *= 2
                if d > 9 { d -= 9 }
            }
            sum += d
        }
        return sum % 10 == 0
    }

    private static func maskPreview(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 6 else { return "••••" }
        let prefix = trimmed.prefix(3)
        let suffix = trimmed.suffix(2)
        return "\(prefix)•••\(suffix)"
    }

    private static func shouldKeepBothOverlappingKinds(
        _ lhs: SensitiveEntityKind,
        _ rhs: SensitiveEntityKind
    ) -> Bool {
        if (lhs == .chatNicknames && rhs == .socialAndAccountIDs)
            || (lhs == .socialAndAccountIDs && rhs == .chatNicknames) {
            return true
        }
        if (lhs == .chatAvatars && rhs == .face)
            || (lhs == .face && rhs == .chatAvatars) {
            return true
        }
        if (lhs == .chatNicknames && rhs == .chatMentions)
            || (lhs == .chatMentions && rhs == .chatNicknames) {
            return true
        }
        return false
    }

    private static func deduplicate(_ regions: [SensitiveRegion]) -> [SensitiveRegion] {
        var kept: [SensitiveRegion] = []
        for candidate in regions {
            let overlapsExisting = kept.contains { existing in
                if shouldKeepBothOverlappingKinds(candidate.kind, existing.kind) {
                    return false
                }
                if SensitiveEntityKind.chatKinds.contains(candidate.kind) {
                    return existing.imageBoundingBox.contains(candidate.imageBoundingBox)
                }
                let inter = existing.imageBoundingBox.intersection(candidate.imageBoundingBox)
                guard !inter.isNull && !inter.isEmpty else { return false }
                let interArea = inter.width * inter.height
                let candArea = max(1, candidate.imageBoundingBox.width * candidate.imageBoundingBox.height)
                return (interArea / candArea) > 0.72
            }
            if !overlapsExisting {
                kept.append(candidate)
            }
        }
        return kept
    }
}
