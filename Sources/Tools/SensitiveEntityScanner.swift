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
            // High-confidence API keys / secrets / Bearer tokens
            (.apiKey, #"\b(?:AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-(?:proj-|ant-)?[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|(?:sk|pk)_(?:live|test)_[A-Za-z0-9]{16,}|AIza[0-9A-Za-z_-]{30,})\b"#, [], false),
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

    public static func scan(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String,
        customRegexPatterns: [String] = [],
        customKeywords: [String] = []
    ) throws -> [SensitiveRegion] {
        let customRules = compileCustomRules(
            customRegexPatterns: customRegexPatterns,
            customKeywords: customKeywords
        )
        guard (!config.enabledKinds.isEmpty || !customRules.isEmpty), image.width > 0, image.height > 0 else {
            return []
        }

        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        let wantFaces = config.enabledKinds.contains(.face)
        let textKinds = config.enabledKinds.subtracting([.face])

        var requests: [VNRequest] = []
        var textRequest: VNRecognizeTextRequest?
        var faceRequest: VNDetectFaceRectanglesRequest?

        if !textKinds.isEmpty || !customRules.isEmpty {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            let trimmed = primaryLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == "auto" {
                req.automaticallyDetectsLanguage = true
            } else {
                var langs = [trimmed]
                if trimmed.lowercased() != "en-us" {
                    langs.append("en-US")
                }
                if textKinds.contains(.address),
                   !langs.contains(where: { $0.lowercased().hasPrefix("zh") }) {
                    // Place zh-Hans first so Apple Vision loads the CJK+Latin recognizer;
                    // placing en-US before zh-Hans causes Vision to drop/garble Chinese characters.
                    langs.insert("zh-Hans", at: 0)
                }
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

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        do {
            try handler.perform(requests)
        } catch {
            throw JiestError.ocrFailed(error.localizedDescription)
        }

        var results: [SensitiveRegion] = []

        if let observations = textRequest?.results {
            let activeRules = compiledRules.filter { textKinds.contains($0.kind) } + customRules
            var ocrLines: [OCRTextLine] = []
            ocrLines.reserveCapacity(observations.count)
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
            }

            appendStructuredRegions(
                &results,
                lines: ocrLines,
                enabledKinds: textKinds,
                imageWidth: imageWidth,
                imageHeight: imageHeight
            )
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

        return deduplicate(results)
    }

    // MARK: - Helpers

    /// Pure-Swift regex scanner for unit testing & text-only validation.
    public static func matchTextEntities(
        in text: String,
        enabledKinds: Set<SensitiveEntityKind>,
        customRegexPatterns: [String] = [],
        customKeywords: [String] = []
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
                hits.append((rule.kind, str))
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
        return hits
    }

    /// Masks address spans. Private keys are masked separately so a line-by-line pass can keep the
    /// PEM header intact until the neighboring 64-character lines are visible.
    public static func maskAddresses(in text: String) -> (String, Int) {
        replaceRanges(addressRanges(in: text), in: text, with: "[REDACTED_ADDRESS]")
    }

    public static func maskPrivateKeys(in text: String) -> (String, Int) {
        replaceRanges(privateKeyRanges(in: text), in: text, with: "[REDACTED_KEY]")
    }

    private struct OCRTextLine {
        let text: String
        let candidate: VNRecognizedText
        let observation: VNRecognizedTextObservation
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
        "（", "）", "(", ")", "【", "】", "[", "]", "《", "》", "“", "”", "\"", "'", "·", "~", "～"
    ]

    private static let addressPrefixStops: Set<Character> = [
        "在", "的", "是", "为", "和", "与", "及", "到", "往", "从", "把", "被", "给", "对", "了", "将", "或"
    ]

    private static let base64Alphabet: Set<Character> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")

    private static let privateKeyHeaderRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^[-—–]{2,}\s*BEGIN [A-Za-z0-9 -]{0,48}PRIVATE KEY\s*[-—–]{2,}$"#,
            options: [.caseInsensitive]
        )
    }()

    private static let privateKeyFooterRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^[-—–]{2,}\s*END [A-Za-z0-9 -]{0,48}PRIVATE KEY\s*[-—–]{2,}$"#,
            options: [.caseInsensitive]
        )
    }()

    private static func appendStructuredRegions(
        _ results: inout [SensitiveRegion],
        lines: [OCRTextLine],
        enabledKinds: Set<SensitiveEntityKind>,
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) {
        let wantAddress = enabledKinds.contains(.address)
        let wantPrivateKey = enabledKinds.contains(.privateKey)
        guard wantAddress || wantPrivateKey, !lines.isEmpty else { return }

        let sorted = lines.sorted { lhs, rhs in
            let ly = lhs.observation.boundingBox.midY
            let ry = rhs.observation.boundingBox.midY
            if abs(ly - ry) > 0.012 { return ly > ry }
            return lhs.observation.boundingBox.minX < rhs.observation.boundingBox.minX
        }
        let joined = sorted.map(\.text).joined(separator: "\n")
        let spans = lineSpans(in: joined, lineTexts: sorted.map(\.text))

        func append(kind: SensitiveEntityKind, match: Range<String.Index>) {
            for (lineIndex, span) in spans.enumerated() {
                let lower = max(span.lowerBound, match.lowerBound)
                let upper = min(span.upperBound, match.upperBound)
                guard lower < upper else { continue }
                let line = sorted[lineIndex]
                let startOffset = joined.distance(from: span.lowerBound, to: lower)
                let endOffset = joined.distance(from: span.lowerBound, to: upper)
                guard startOffset >= 0, endOffset <= line.text.count, startOffset < endOffset else { continue }
                let localStart = line.text.index(line.text.startIndex, offsetBy: startOffset)
                let localEnd = line.text.index(line.text.startIndex, offsetBy: endOffset)
                let localRange = localStart..<localEnd
                let normBox: CGRect
                if let subBox = try? line.candidate.boundingBox(for: localRange) {
                    normBox = subBox.boundingBox
                } else {
                    normBox = line.observation.boundingBox
                }
                let box = pixelBox(fromNormalized: normBox, imageWidth: imageWidth, imageHeight: imageHeight)
                guard box.width >= 4, box.height >= 4 else { continue }
                results.append(
                    SensitiveRegion(
                        kind: kind,
                        imageBoundingBox: box.integral,
                        matchedPreview: maskPreview(String(line.text[localRange])),
                        confidence: line.candidate.confidence
                    )
                )
            }
        }

        if wantAddress {
            for range in addressRanges(in: joined) {
                append(kind: .address, match: range)
            }
        }
        if wantPrivateKey {
            appendColumnAwarePrivateKeyRegions(
                &results,
                sortedLines: sorted,
                imageWidth: imageWidth,
                imageHeight: imageHeight
            )
        }
    }

    /// 2D column-aware PEM private key scanner for OCR observations.
    /// Isolates lines belonging to the same horizontal column as `BEGIN/END ... PRIVATE KEY`,
    /// ignores left/right sidebars, tolerates OCR noise on sandwiched key lines, and never
    /// redacts the `BEGIN/END` header/footer lines themselves.
    private static func appendColumnAwarePrivateKeyRegions(
        _ results: inout [SensitiveRegion],
        sortedLines: [OCRTextLine],
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) {
        guard !sortedLines.isEmpty else { return }
        var markedLineIndices = Set<Int>()
        var handledFooters = Set<Int>()

        func isNonKeyHeader(_ text: String) -> Bool {
            let upper = text.trimmingCharacters(in: .whitespaces).uppercased()
            return upper.contains("BEGIN ") && !upper.contains("PRIVATE KEY")
        }

        func isSameColumn(_ candidateBox: CGRect, anchorBox: CGRect) -> Bool {
            let columnLeft = max(0, anchorBox.minX - 0.08)
            return candidateBox.minX >= columnLeft && candidateBox.maxX > anchorBox.minX
        }

        func looksLikeKeyNoise(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 6, trimmed.count <= 96 else { return false }
            return !trimmed.contains(where: { isHan($0) })
        }

        // 1. Forward scan from every BEGIN ... PRIVATE KEY header in its own horizontal column
        for anchorIdx in sortedLines.indices {
            guard isPrivateKeyHeader(sortedLines[anchorIdx].text) else { continue }
            let anchorBox = sortedLines[anchorIdx].observation.boundingBox
            let columnIndices = sortedLines.indices.filter {
                $0 == anchorIdx || isSameColumn(sortedLines[$0].observation.boundingBox, anchorBox: anchorBox)
            }
            guard let posInCol = columnIndices.firstIndex(of: anchorIdx) else { continue }

            var prevY = anchorBox.midY
            var i = posInCol + 1
            while i < columnIndices.count {
                let idx = columnIndices[i]
                let line = sortedLines[idx]
                let box = line.observation.boundingBox
                if prevY - box.midY > 0.16 {
                    break
                }
                if isPrivateKeyFooter(line.text) {
                    handledFooters.insert(idx)
                    break
                }
                if isNonKeyHeader(line.text) || isPrivateKeyHeader(line.text) {
                    break
                }
                if isPrivateKeyBodyLine(line.text) {
                    markedLineIndices.insert(idx)
                    prevY = box.midY
                    i += 1
                    continue
                }
                // If a line in the same column is sandwiched before another key body line or END footer,
                // include it as well (guards against heavy OCR corruption on a single wrapped key line).
                var hasKeyAhead = false
                let maxProbe = min(columnIndices.count - 1, i + 2)
                if i < maxProbe {
                    for p in (i + 1)...maxProbe {
                        let pLine = sortedLines[columnIndices[p]]
                        if isNonKeyHeader(pLine.text) || isPrivateKeyHeader(pLine.text) { break }
                        if isPrivateKeyBodyLine(pLine.text) || isPrivateKeyFooter(pLine.text) {
                            hasKeyAhead = true
                            break
                        }
                    }
                }
                if hasKeyAhead && looksLikeKeyNoise(line.text) {
                    markedLineIndices.insert(idx)
                    prevY = box.midY
                    i += 1
                    continue
                }
                break
            }

            // Also catch 64-char PEM lines directly above a BEGIN header in the same column
            var backPrevY = anchorBox.midY
            var b = posInCol - 1
            while b >= 0 {
                let idx = columnIndices[b]
                let line = sortedLines[idx]
                let box = line.observation.boundingBox
                if box.midY - backPrevY > 0.16 { break }
                guard isExactBase64Line(line.text, count: 64) else { break }
                markedLineIndices.insert(idx)
                backPrevY = box.midY
                b -= 1
            }
        }

        // 2. Backward scan from any unanchored END ... PRIVATE KEY footer (scrolled-down key)
        for anchorIdx in sortedLines.indices where !handledFooters.contains(anchorIdx) {
            guard isPrivateKeyFooter(sortedLines[anchorIdx].text) else { continue }
            let anchorBox = sortedLines[anchorIdx].observation.boundingBox
            let columnIndices = sortedLines.indices.filter {
                $0 == anchorIdx || isSameColumn(sortedLines[$0].observation.boundingBox, anchorBox: anchorBox)
            }
            guard let posInCol = columnIndices.firstIndex(of: anchorIdx) else { continue }

            var prevY = anchorBox.midY
            var b = posInCol - 1
            while b >= 0 {
                let idx = columnIndices[b]
                let line = sortedLines[idx]
                let box = line.observation.boundingBox
                if box.midY - prevY > 0.16 { break }
                if isPrivateKeyHeader(line.text) || isNonKeyHeader(line.text) { break }
                if isPrivateKeyBodyLine(line.text) {
                    markedLineIndices.insert(idx)
                    prevY = box.midY
                    b -= 1
                    continue
                }
                var hasKeyBehind = false
                let minProbe = max(0, b - 2)
                if b > minProbe {
                    for p in stride(from: b - 1, through: minProbe, by: -1) {
                        let pLine = sortedLines[columnIndices[p]]
                        if isPrivateKeyHeader(pLine.text) || isNonKeyHeader(pLine.text) { break }
                        if isPrivateKeyBodyLine(pLine.text) {
                            hasKeyBehind = true
                            break
                        }
                    }
                }
                if hasKeyBehind && looksLikeKeyNoise(line.text) {
                    markedLineIndices.insert(idx)
                    prevY = box.midY
                    b -= 1
                    continue
                }
                break
            }
        }

        for idx in markedLineIndices.sorted() {
            let line = sortedLines[idx]
            let box = pixelBox(fromNormalized: line.observation.boundingBox, imageWidth: imageWidth, imageHeight: imageHeight)
            guard box.width >= 4, box.height >= 4 else { continue }
            results.append(
                SensitiveRegion(
                    kind: .privateKey,
                    imageBoundingBox: box.integral,
                    matchedPreview: maskPreview(line.text),
                    confidence: line.candidate.confidence
                )
            )
        }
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

    /// Address spans built from administrative suffixes. A hit needs two or more markers
    /// (for example 省+市, or 市+号) so a lone “订单号” or “超市” is left alone.
    static func addressRanges(in text: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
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
            let gap = text[current[current.count - 1].range.upperBound..<hit.range.lowerBound]
            if isAddressGap(gap) {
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
            while start > text.startIndex, steps < 8 {
                let prev = text.index(before: start)
                let ch = text[prev]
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

    /// PEM material: redacts ONLY the private key base64 content lines anchored by
    /// `BEGIN ... PRIVATE KEY` / `END ... PRIVATE KEY` (leaving the header/footer lines unredacted
    /// and tolerating interleaved sidebar/UI labels between wrapped base64 lines).
    static func privateKeyRanges(in text: String) -> [Range<String.Index>] {
        let lines = sourceLines(in: text)
        guard !lines.isEmpty else { return [] }
        var marked = Set<Int>()
        var anchoredHeaders = Set<Int>()
        var anchoredFooters = Set<Int>()

        func isNonKeyHeader(_ line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces).uppercased()
            return trimmed.contains("BEGIN ") && !trimmed.contains("PRIVATE KEY")
        }

        for index in lines.indices {
            guard isPrivateKeyHeader(lines[index].text) else { continue }
            anchoredHeaders.insert(index)
            var cursor = index + 1
            while cursor < lines.count {
                let lineText = lines[cursor].text
                if isPrivateKeyFooter(lineText) {
                    anchoredFooters.insert(cursor)
                    break
                }
                if isNonKeyHeader(lineText) || isPrivateKeyHeader(lineText) {
                    break
                }
                if isPrivateKeyBodyLine(lineText) {
                    marked.insert(cursor)
                    cursor += 1
                    continue
                }
                // Tolerate up to 4 interleaved sidebar/UI lines (e.g. left panel labels in a screenshot)
                // if another PEM body line or END footer follows closely.
                var foundAhead = false
                let maxLookahead = min(lines.count - 1, cursor + 4)
                if cursor < maxLookahead {
                    for probe in (cursor + 1)...maxLookahead {
                        let probeText = lines[probe].text
                        if isNonKeyHeader(probeText) || isPrivateKeyHeader(probeText) {
                            break
                        }
                        if isPrivateKeyBodyLine(probeText) || isPrivateKeyFooter(probeText) {
                            foundAhead = true
                            break
                        }
                    }
                }
                if foundAhead {
                    cursor += 1
                    continue
                }
                break
            }
            var back = index - 1
            while back >= 0, isExactBase64Line(lines[back].text, count: 64) {
                marked.insert(back)
                back -= 1
            }
        }

        for index in lines.indices where !anchoredFooters.contains(index) && isPrivateKeyFooter(lines[index].text) {
            anchoredFooters.insert(index)
            var back = index - 1
            while back >= 0 {
                let lineText = lines[back].text
                if isPrivateKeyHeader(lineText) || isNonKeyHeader(lineText) {
                    break
                }
                if isPrivateKeyBodyLine(lineText) {
                    marked.insert(back)
                    back -= 1
                    continue
                }
                var foundBehind = false
                let minLookbehind = max(0, back - 4)
                if back > minLookbehind {
                    for probe in stride(from: back - 1, through: minLookbehind, by: -1) {
                        let probeText = lines[probe].text
                        if isPrivateKeyHeader(probeText) || isNonKeyHeader(probeText) {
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
                break
            }
        }

        return marked.sorted().compactMap { idx in
            let range = lines[idx].range
            return range.isEmpty ? nil : range
        }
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
        switch keyword {
        case "自治区", "组团", "大队", "单元", "街道":
            return true
        default:
            break
        }
        let runs = prefixRuns(in: text, before: start)
        switch keyword {
        case "号", "栋":
            return runs.digits >= 1 || runs.han >= 1
        case "组":
            return runs.digits >= 1 || runs.han >= 2
        case "街":
            return runs.han >= 1
        case "道":
            if let immediate = runs.immediate, "知说报道取味渠人赤霸河".contains(immediate) {
                return false
            }
            return runs.han >= 1
        case "市", "省", "县", "镇", "乡", "村":
            return runs.han >= 2
        default:
            return runs.han >= 2 || runs.digits >= 1
        }
    }

    private static func prefixRuns(
        in text: String,
        before index: String.Index
    ) -> (han: Int, digits: Int, immediate: Character?) {
        guard index > text.startIndex else { return (0, 0, nil) }
        var cursor = index
        var han = 0
        var digits = 0
        var immediate: Character?
        var mode = 0
        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            let ch = text[prev]
            if immediate == nil { immediate = ch }
            if ch.isNumber, mode == 0 || mode == 2 {
                mode = 2
                digits += 1
                cursor = prev
                continue
            }
            if isHan(ch), mode == 0 || mode == 1 {
                mode = 1
                han += 1
                cursor = prev
                continue
            }
            break
        }
        return (han, digits, immediate)
    }

    private static func isAddressGap(_ gap: Substring) -> Bool {
        var lineBreaks = 0
        var payload = 0
        var cursor = gap.startIndex
        while cursor < gap.endIndex {
            let ch = gap[cursor]
            if ch == "\r" {
                lineBreaks += 1
                let next = gap.index(after: cursor)
                if next < gap.endIndex, gap[next] == "\n" {
                    cursor = gap.index(after: next)
                } else {
                    cursor = next
                }
                continue
            }
            if ch == "\n" {
                lineBreaks += 1
                cursor = gap.index(after: cursor)
                continue
            }
            if addressBreakers.contains(ch) { return false }
            payload += 1
            cursor = gap.index(after: cursor)
        }
        return lineBreaks <= 1 && payload <= 18
    }

    private static func isHan(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else { return false }
        return (0x4E00...0x9FFF).contains(Int(scalar.value)) || (0x3400...0x4DBF).contains(Int(scalar.value))
    }

    private static func matchesAnchored(_ regex: NSRegularExpression, _ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.firstMatch(in: trimmed, options: [], range: range) != nil
    }

    private static func isPrivateKeyHeader(_ line: String) -> Bool {
        matchesAnchored(privateKeyHeaderRegex, line)
    }

    private static func isPrivateKeyFooter(_ line: String) -> Bool {
        matchesAnchored(privateKeyFooterRegex, line)
    }

    private static func isPrivateKeyBodyLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        let spaceCount = trimmed.filter { $0.isWhitespace }.count
        guard spaceCount <= 2 else { return false }
        let compact = trimmed.filter { !$0.isWhitespace }
        guard (8...96).contains(compact.count) else { return false }
        guard !compact.contains(where: { isHan($0) }) else { return false }
        let validCount = compact.filter { base64Alphabet.contains($0) }.count
        guard Double(validCount) / Double(compact.count) >= 0.90 else { return false }
        let hasUpper = compact.contains { $0.isASCII && $0.isUppercase }
        let hasLower = compact.contains { $0.isASCII && $0.isLowercase }
        let hasDigit = compact.contains { $0.isASCII && $0.isNumber }
        let hasSymbol = compact.contains { $0 == "+" || $0 == "/" || $0 == "=" }
        let classes = (hasUpper ? 1 : 0) + (hasLower ? 1 : 0) + (hasDigit ? 1 : 0) + (hasSymbol ? 1 : 0)
        return classes >= 2 || compact.count >= 24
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

    private static func deduplicate(_ regions: [SensitiveRegion]) -> [SensitiveRegion] {
        var kept: [SensitiveRegion] = []
        for candidate in regions {
            let overlapsExisting = kept.contains { existing in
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
