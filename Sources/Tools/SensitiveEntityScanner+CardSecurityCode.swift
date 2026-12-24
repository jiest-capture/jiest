import CoreGraphics
import Foundation

/// Lightweight OCR line representation in top-left pixel coordinates
/// relative to the original image dimensions.
///
/// Decoupled from Apple Vision so both `SensitiveEntityScanner` and
/// unit tests can exercise the 2D CVV/CV2 spatial detector directly.
struct CardSecurityCodeOCRLine: Sendable, Equatable {
    let text: String
    let pixelBox: CGRect
    let confidence: Float

    init(text: String, pixelBox: CGRect, confidence: Float = 1.0) {
        self.text = text
        self.pixelBox = pixelBox
        self.confidence = confidence
    }
}

/// Detection result produced by the 2D card security code (CVV / CV2) detector.
struct CardSecurityCodeLayoutMatch: Sendable, Equatable {
    let pixelBox: CGRect
    let digits: String
    let confidence: Float
    let sourceLineIndex: Int
    let rangeInLine: Range<String.Index>
}

extension SensitiveEntityScanner {

    // MARK: - Compiled Regexes

    private enum CardSecurityCodePatterns {
        /// Standard card security code keywords (longest-first alternation).
        static let keywordToken = try! NSRegularExpression(
            pattern: #"(?i)(?<![A-Za-z0-9])(CVV2|CVC2|CV2|CVV|CVC)(?![A-Za-z0-9])"#,
            options: []
        )

        /// Same-line forward: `<keyword>[optional modifier]<separator><3 digits>`.
        /// Group 1 = primary keyword, Group 2 = exact 3 digits.
        static let inlineForwardSeparated = try! NSRegularExpression(
            pattern: #"(?i)(?<![A-Za-z0-9])(CVV2|CVC2|CV2|CVV|CVC)(?![A-Za-z0-9])(?:\s*[/／]\s*(?:CVV2|CVC2|CV2|CVV|CVC)(?![A-Za-z0-9]))?(?:(?:\s*(?:security\s*code|code|number|no\.?))?(?:\s*[\(（][^\n\)）]{1,20}[\)）])?(?:\s+is(?=\s))?(?:\s*[\)）]\s*[:：=#\-·•]\s*|\s*[:：=#\-·•/／]\s*|\s+)|(?:\s*(?:安全码|安全碼|校验码|校驗碼|验证码|驗證碼|码|碼))(?:\s*[\(（][^\n\)）]{1,20}[\)）])?\s*[\)）]?\s*[:：=#\-·•/／]?\s*)[\[\(（]?(\d{3})(?![A-Za-z0-9%/]|(?:\.\d)|(?:-\d))"#,
            options: []
        )

        /// Same-line forward (glued): `CVV163` / `CVC042` (only 3-letter keywords so `CV2`/`CVV2` never collide).
        /// Group 1 = keyword, Group 2 = exact 3 digits.
        static let inlineForwardGlued = try! NSRegularExpression(
            pattern: #"(?i)(?<![A-Za-z0-9])(CVV|CVC)(\d{3})(?![A-Za-z0-9%/]|(?:\.\d)|(?:-\d))"#,
            options: []
        )

        /// Same-line reverse with parenthesized keyword: `163 (CVV)`, `042（CV2）`, `163 (CVV/CVC)`.
        /// Group 1 = exact 3 digits, Group 2 = primary keyword.
        static let inlineReverseParenthesized = try! NSRegularExpression(
            pattern: #"(?i)(?<![A-Za-z0-9./\-+$€£¥￥])(\d{3})(?![A-Za-z0-9%/]|(?:\.\d)|(?:-\d))\s*[\(（]\s*(CVV2|CVC2|CV2|CVV|CVC)(?:\s*[/／]\s*(?:CVV2|CVC2|CV2|CVV|CVC))?\s*[\)）]"#,
            options: []
        )

        /// Same-line reverse bare: `163 CVV`, `042 - CV2` (fallback only when keyword has no following/2D value).
        /// Group 1 = exact 3 digits, Group 2 = primary keyword.
        static let inlineReverseBare = try! NSRegularExpression(
            pattern: #"(?i)(?<![A-Za-z0-9./\-+$€£¥￥])(\d{3})(?![A-Za-z0-9%/]|(?:\.\d)|(?:-\d))(?:\s*[-·•:：]\s*|\s+)(CVV2|CVC2|CV2|CVV|CVC)(?![A-Za-z0-9])"#,
            options: []
        )

        /// Standalone 3-digit line (optionally wrapped in brackets/parens).
        /// Group 1 = exact 3 digits.
        static let standaloneThreeDigits = try! NSRegularExpression(
            pattern: #"^\s*[\[\(（]?\s*(\d{3})\s*[\]\)）]?\s*$"#,
            options: []
        )

        /// Embedded 3-digit token inside a multi-column merged OCR line (e.g. `09/2031   163`).
        /// Group 1 = exact 3 digits.
        static let embeddedThreeDigits = try! NSRegularExpression(
            pattern: #"(?<![A-Za-z0-9./\-+$€£¥￥])(\d{3})(?![A-Za-z0-9%/\-]|(?:\.\d))"#,
            options: []
        )

        /// Tabular trailing 3-digit value separated by 2+ spaces or tab (for 1D multi-column text).
        static let tabularTrailingThreeDigits = try! NSRegularExpression(
            pattern: #"(?:[ \t]{2,}|\t)[\[\(（]?(\d{3})[\]\)）]?\s*$"#,
            options: []
        )

        /// OpenCV Python context guards for `cv2`.
        static let openCVLineContext = try! NSRegularExpression(
            pattern: #"(?i)(?:\b(?:import|from)\s+cv2\b|\bas\s+cv2\b|\bopencv\b|\bpip\s+install\b|\bcv2\s*\.\s*[A-Za-z_])"#,
            options: []
        )

        /// Trailing label suffixes allowed after a keyword on a standalone label line (e.g. `CVV / CVC (3 digits):`, `Security code (CVV):`).
        static let labelTrailingAllowed = try! NSRegularExpression(
            pattern: #"(?i)^(?:\s*[/／]\s*(?:CVV2|CVC2|CV2|CVV|CVC)(?![A-Za-z0-9]))?(?:\s*(?:security\s*code|code|number|no\.?|安全码|安全碼|校验码|校驗碼|验证码|驗證碼|码|碼))?(?:\s*[\(（][^\n\)）]{1,20}[\)）])?\s*[\)）]?\s*[:：?？ⓘℹ]?\s*$"#,
            options: []
        )

        /// Prefix words indicating another field on the same merged header line.
        static let unrelatedFieldTerms = try! NSRegularExpression(
            pattern: #"(?i)(?:\b(?:expiry|expires?|exp\.?|valid\s*thru|card\s*number|cardholder|holder|date|balance|amount|limit|pin|iban|routing)\b|卡号|卡號|有效期|到期|持卡人|余额|餘額)"#,
            options: []
        )

        /// Masked placeholder values (e.g. `•••`, `***`, `xxx`).
        static let maskedValueLine = try! NSRegularExpression(
            pattern: #"^\s*(?:[•*●▪◦×xX]{3,4}|_{3,4})\s*$"#,
            options: []
        )
    }

    // MARK: - 1D Text Matcher (matchTextEntities & OCRRedactionGateway)

    /// Returns exact 3-digit ranges in `text` that appear adjacent to CVV/CV2/CVV2/CVC/CVC2 keywords,
    /// covering same-line inline patterns and cross-line stacked layouts (e.g. `CVV\n163`).
    static func cardSecurityCodeRanges(in text: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }

        struct TextLineInfo {
            let text: String
            let range: Range<String.Index>
        }

        var lines: [TextLineInfo] = []
        var cursor = text.startIndex
        while cursor <= text.endIndex {
            let lineEnd = text[cursor...].firstIndex(where: { $0 == "\n" || $0 == "\r" }) ?? text.endIndex
            lines.append(TextLineInfo(text: String(text[cursor..<lineEnd]), range: cursor..<lineEnd))
            if lineEnd == text.endIndex {
                break
            }
            if text[lineEnd] == "\r" {
                let next = text.index(after: lineEnd)
                if next < text.endIndex && text[next] == "\n" {
                    cursor = text.index(after: next)
                } else {
                    cursor = next
                }
            } else {
                cursor = text.index(after: lineEnd)
            }
        }

        var results: [Range<String.Index>] = []
        var consumedDigitRangesPerLine: [Int: [Range<String.Index>]] = [:]
        var satisfiedKeywordRangesPerLine: [Int: [Range<String.Index>]] = [:]

        func globalRange(for localRange: Range<String.Index>, inLine index: Int) -> Range<String.Index> {
            let info = lines[index]
            let startOff = info.text.distance(from: info.text.startIndex, to: localRange.lowerBound)
            let endOff = info.text.distance(from: info.text.startIndex, to: localRange.upperBound)
            let gStart = text.index(info.range.lowerBound, offsetBy: startOff)
            let gEnd = text.index(info.range.lowerBound, offsetBy: endOff)
            return gStart..<gEnd
        }

        func markConsumed(lineIndex: Int, digitsRange: Range<String.Index>, keywordRange: Range<String.Index>) {
            consumedDigitRangesPerLine[lineIndex, default: []].append(digitsRange)
            satisfiedKeywordRangesPerLine[lineIndex, default: []].append(keywordRange)
            results.append(globalRange(for: digitsRange, inLine: lineIndex))
        }

        func overlapsAny(_ range: Range<String.Index>, in list: [Range<String.Index>]) -> Bool {
            list.contains { $0.lowerBound < range.upperBound && range.lowerBound < $0.upperBound }
        }

        // Pass 1: Same-line forward and parenthesized reverse matches.
        for (lineIndex, info) in lines.enumerated() {
            let lineText = info.text
            guard !lineText.isEmpty else { continue }
            let nsRange = NSRange(lineText.startIndex..<lineText.endIndex, in: lineText)

            for regex in [CardSecurityCodePatterns.inlineForwardSeparated, CardSecurityCodePatterns.inlineForwardGlued] {
                for match in regex.matches(in: lineText, options: [], range: nsRange) {
                    guard match.numberOfRanges >= 3,
                          let fullRange = Range(match.range, in: lineText),
                          let kwRange = Range(match.range(at: 1), in: lineText),
                          let digitsRange = Range(match.range(at: 2), in: lineText) else { continue }
                    let kw = String(lineText[kwRange])
                    if isOpenCVReference(keyword: kw, keywordRange: kwRange, in: lineText) { continue }
                    if overlapsAny(digitsRange, in: consumedDigitRangesPerLine[lineIndex] ?? []) { continue }
                    markConsumed(lineIndex: lineIndex, digitsRange: digitsRange, keywordRange: fullRange)
                }
            }

            for match in CardSecurityCodePatterns.inlineReverseParenthesized.matches(in: lineText, options: [], range: nsRange) {
                guard match.numberOfRanges >= 3,
                      let fullRange = Range(match.range, in: lineText),
                      let digitsRange = Range(match.range(at: 1), in: lineText),
                      let kwRange = Range(match.range(at: 2), in: lineText) else { continue }
                let kw = String(lineText[kwRange])
                if isOpenCVReference(keyword: kw, keywordRange: kwRange, in: lineText) { continue }
                if overlapsAny(kwRange, in: satisfiedKeywordRangesPerLine[lineIndex] ?? []) { continue }
                if overlapsAny(digitsRange, in: consumedDigitRangesPerLine[lineIndex] ?? []) { continue }
                markConsumed(lineIndex: lineIndex, digitsRange: digitsRange, keywordRange: fullRange)
            }
        }

        // Pass 2: Multi-line stacked (`CVV\n163`, `CV2\n\n042`) & tabular (`Expiry  CVV\n09/2031  163`),
        // then bare reverse inline fallback (`163 CVV`).
        for (lineIndex, info) in lines.enumerated() {
            let lineText = info.text
            guard !lineText.isEmpty else { continue }
            let nsRange = NSRange(lineText.startIndex..<lineText.endIndex, in: lineText)
            let kwMatches = CardSecurityCodePatterns.keywordToken.matches(in: lineText, options: [], range: nsRange)
            guard !kwMatches.isEmpty else { continue }

            // Collect unsatisfied non-OpenCV keywords on this line.
            var unsatisfiedKeywords: [(keyword: String, range: Range<String.Index>)] = []
            for m in kwMatches {
                guard m.numberOfRanges >= 2, let kwRange = Range(m.range(at: 1), in: lineText) else { continue }
                let kw = String(lineText[kwRange])
                if isOpenCVReference(keyword: kw, keywordRange: kwRange, in: lineText) { continue }
                if overlapsAny(kwRange, in: satisfiedKeywordRangesPerLine[lineIndex] ?? []) { continue }
                unsatisfiedKeywords.append((kw, kwRange))
            }
            guard !unsatisfiedKeywords.isEmpty else { continue }

            // Check next non-empty line (allowing at most 1 blank line between label and value).
            var nextNonEmptyIndex: Int?
            var candidateIdx = lineIndex + 1
            while candidateIdx < lines.count && candidateIdx <= lineIndex + 2 {
                if !lines[candidateIdx].text.trimmingCharacters(in: .whitespaces).isEmpty {
                    nextNonEmptyIndex = candidateIdx
                    break
                }
                candidateIdx += 1
            }

            var matchedNextLine = false
            if let nextIdx = nextNonEmptyIndex,
               let lastKw = unsatisfiedKeywords.last,
               isLabelLineEndingNearKeyword(lineText: lineText, keywordRange: lastKw.range)
            {
                let nextText = lines[nextIdx].text
                let nextNS = NSRange(nextText.startIndex..<nextText.endIndex, in: nextText)

                // Case A: Dedicated CVV label line followed by standalone 3-digit line (`CVV\n163`).
                if isStandaloneLabelLine(lineText: lineText, keywordRange: lastKw.range),
                   let standalone = CardSecurityCodePatterns.standaloneThreeDigits.firstMatch(in: nextText, options: [], range: nextNS),
                   standalone.numberOfRanges >= 2,
                   let digitsRange = Range(standalone.range(at: 1), in: nextText),
                   !overlapsAny(digitsRange, in: consumedDigitRangesPerLine[nextIdx] ?? [])
                {
                    consumedDigitRangesPerLine[nextIdx, default: []].append(digitsRange)
                    satisfiedKeywordRangesPerLine[lineIndex, default: []].append(lastKw.range)
                    results.append(globalRange(for: digitsRange, inLine: nextIdx))
                    matchedNextLine = true
                }
                // Case B: Tabular multi-column header ending with CVV (`Expiry   CVV\n09/2031   163`).
                else if nextIdx == lineIndex + 1,
                        hasTabularSeparatorBefore(keywordRange: lastKw.range, in: lineText),
                        let tabMatch = CardSecurityCodePatterns.tabularTrailingThreeDigits.firstMatch(in: nextText, options: [], range: nextNS),
                        tabMatch.numberOfRanges >= 2,
                        let digitsRange = Range(tabMatch.range(at: 1), in: nextText),
                        !overlapsAny(digitsRange, in: consumedDigitRangesPerLine[nextIdx] ?? [])
                {
                    consumedDigitRangesPerLine[nextIdx, default: []].append(digitsRange)
                    satisfiedKeywordRangesPerLine[lineIndex, default: []].append(lastKw.range)
                    results.append(globalRange(for: digitsRange, inLine: nextIdx))
                    matchedNextLine = true
                }
            }

            if matchedNextLine { continue }

            // Bare reverse inline fallback (`163 CVV`, `042 - CV2`) only when the keyword has no trailing
            // colon/value on the same line and the next line isn't a masked placeholder (`•••` / `***`).
            let nextLineIsMaskedPlaceholder: Bool
            if let nextIdx = nextNonEmptyIndex {
                let nextText = lines[nextIdx].text
                let nextNS = NSRange(nextText.startIndex..<nextText.endIndex, in: nextText)
                nextLineIsMaskedPlaceholder = CardSecurityCodePatterns.maskedValueLine.firstMatch(in: nextText, options: [], range: nextNS) != nil
            } else {
                nextLineIsMaskedPlaceholder = false
            }
            guard !nextLineIsMaskedPlaceholder else { continue }

            for match in CardSecurityCodePatterns.inlineReverseBare.matches(in: lineText, options: [], range: nsRange) {
                guard match.numberOfRanges >= 3,
                      let digitsRange = Range(match.range(at: 1), in: lineText),
                      let kwRange = Range(match.range(at: 2), in: lineText) else { continue }
                let kw = String(lineText[kwRange])
                if isOpenCVReference(keyword: kw, keywordRange: kwRange, in: lineText) { continue }
                if overlapsAny(kwRange, in: satisfiedKeywordRangesPerLine[lineIndex] ?? []) { continue }
                if overlapsAny(digitsRange, in: consumedDigitRangesPerLine[lineIndex] ?? []) { continue }
                let trailing = lineText[kwRange.upperBound...].trimmingCharacters(in: .whitespaces)
                guard trailing.isEmpty || trailing.hasPrefix(",") || trailing.hasPrefix("，")
                        || trailing.hasPrefix(".") || trailing.hasPrefix("。")
                        || trailing.hasPrefix(";") || trailing.hasPrefix("；") else { continue }
                markConsumed(lineIndex: lineIndex, digitsRange: digitsRange, keywordRange: kwRange)
            }
        }

        return deduplicateRanges(results)
    }

    // MARK: - 2D Spatial OCR Layout Detector

    /// Detects 3-digit card security codes adjacent to CVV/CV2/CVV2/CVC/CVC2 keywords
    /// across both single-line and multi-line 2D OCR layouts (stacked cards, multi-column forms,
    /// key-value detail rows, and conservative above/left fallback).
    ///
    /// Coordinate convention: top-left origin (`minY` is top edge, `maxY` is bottom edge)
    /// in original image pixel space.
    static func detectCardSecurityCodeRegions(
        lines: [CardSecurityCodeOCRLine],
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        subBoxProvider: ((_ lineIndex: Int, _ range: Range<String.Index>) -> CGRect?)? = nil
    ) -> [CardSecurityCodeLayoutMatch] {
        guard imageWidth > 0, imageHeight > 0, !lines.isEmpty else {
            return []
        }

        func resolvedBox(lineIndex: Int, range: Range<String.Index>) -> CGRect {
            let line = lines[lineIndex]
            if let provided = subBoxProvider?(lineIndex, range), provided.width > 0, provided.height > 0 {
                return provided
            }
            return proportionalCardSubBox(for: range, in: line.text, pixelBox: line.pixelBox)
        }

        func overlapsAny(_ range: Range<String.Index>, in list: [Range<String.Index>]) -> Bool {
            list.contains { $0.lowerBound < range.upperBound && range.lowerBound < $0.upperBound }
        }

        struct KeywordAnchor {
            let id: Int
            let lineIndex: Int
            let keyword: String
            let keywordRange: Range<String.Index>
            /// Anchor bounding box used for 2D spatial alignment (full label box for dedicated
            /// label lines, or exact keyword token box for merged multi-column headers).
            let box: CGRect
            let hasTrailingSeparatorOrValue: Bool
        }

        struct DigitCandidate {
            let id: Int
            let lineIndex: Int
            let digits: String
            let digitsRange: Range<String.Index>
            let box: CGRect
            let isStandaloneLine: Bool
            let startsLine: Bool
            let hasImmediateLabelPrefix: Bool
            let prefixBox: CGRect?
            let confidence: Float
        }

        var results: [CardSecurityCodeLayoutMatch] = []
        var consumedDigitRangesPerLine: [Int: [Range<String.Index>]] = [:]
        var satisfiedKeywordRangesPerLine: [Int: [Range<String.Index>]] = [:]
        var anchors: [KeywordAnchor] = []
        var candidates: [DigitCandidate] = []
        var nextAnchorID = 0
        var nextCandidateID = 0

        // Pass 1: Same-line forward inline & parenthesized reverse inline matches, plus anchor extraction.
        for (lineIndex, line) in lines.enumerated() {
            guard !line.text.isEmpty, line.pixelBox.width > 0, line.pixelBox.height > 0 else { continue }
            let text = line.text
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)

            // 1a. Forward inline (separated + glued CVV163/CVC042)
            for regex in [CardSecurityCodePatterns.inlineForwardSeparated, CardSecurityCodePatterns.inlineForwardGlued] {
                for match in regex.matches(in: text, options: [], range: nsRange) {
                    guard match.numberOfRanges >= 3,
                          let fullRange = Range(match.range, in: text),
                          let kwRange = Range(match.range(at: 1), in: text),
                          let digitsRange = Range(match.range(at: 2), in: text) else { continue }
                    let kw = String(text[kwRange])
                    if isOpenCVReference(keyword: kw, keywordRange: kwRange, in: text) { continue }
                    if overlapsAny(digitsRange, in: consumedDigitRangesPerLine[lineIndex] ?? []) { continue }

                    let digitsBox = resolvedBox(lineIndex: lineIndex, range: digitsRange)
                    consumedDigitRangesPerLine[lineIndex, default: []].append(digitsRange)
                    satisfiedKeywordRangesPerLine[lineIndex, default: []].append(fullRange)
                    results.append(
                        CardSecurityCodeLayoutMatch(
                            pixelBox: digitsBox,
                            digits: String(text[digitsRange]),
                            confidence: line.confidence,
                            sourceLineIndex: lineIndex,
                            rangeInLine: digitsRange
                        )
                    )
                }
            }

            // 1b. Reverse parenthesized inline: `163 (CVV)` / `042（CV2）`
            for match in CardSecurityCodePatterns.inlineReverseParenthesized.matches(in: text, options: [], range: nsRange) {
                guard match.numberOfRanges >= 3,
                      let fullRange = Range(match.range, in: text),
                      let digitsRange = Range(match.range(at: 1), in: text),
                      let kwRange = Range(match.range(at: 2), in: text) else { continue }
                let kw = String(text[kwRange])
                if isOpenCVReference(keyword: kw, keywordRange: kwRange, in: text) { continue }
                if overlapsAny(kwRange, in: satisfiedKeywordRangesPerLine[lineIndex] ?? []) { continue }
                if overlapsAny(digitsRange, in: consumedDigitRangesPerLine[lineIndex] ?? []) { continue }

                let digitsBox = resolvedBox(lineIndex: lineIndex, range: digitsRange)
                consumedDigitRangesPerLine[lineIndex, default: []].append(digitsRange)
                satisfiedKeywordRangesPerLine[lineIndex, default: []].append(fullRange)
                results.append(
                    CardSecurityCodeLayoutMatch(
                        pixelBox: digitsBox,
                        digits: String(text[digitsRange]),
                        confidence: line.confidence,
                        sourceLineIndex: lineIndex,
                        rangeInLine: digitsRange
                    )
                )
            }

            // 1c. Unsatisfied keyword anchors for 2D spatial lookup.
            let kwMatches = CardSecurityCodePatterns.keywordToken.matches(in: text, options: [], range: nsRange)
            var lineAnchors: [(kw: String, range: Range<String.Index>)] = []
            for m in kwMatches {
                guard m.numberOfRanges >= 2, let kwRange = Range(m.range(at: 1), in: text) else { continue }
                let kw = String(text[kwRange])
                if isOpenCVReference(keyword: kw, keywordRange: kwRange, in: text) { continue }
                if overlapsAny(kwRange, in: satisfiedKeywordRangesPerLine[lineIndex] ?? []) { continue }
                // Collapse paired `CVV / CVC`, `CVV、CV2`, `CVV or CVC` on a single label into one anchor.
                if let prev = lineAnchors.last {
                    let between = text[prev.range.upperBound..<kwRange.lowerBound]
                        .trimmingCharacters(in: .whitespaces)
                        .lowercased()
                    if between == "/" || between == "／" || between == "、" || between == "," || between == "or" {
                        continue
                    }
                }
                lineAnchors.append((kw, kwRange))
            }

            for item in lineAnchors {
                let isDedicatedLabel = isStandaloneLabelLine(lineText: text, keywordRange: item.range)
                let anchorBox: CGRect
                if isDedicatedLabel {
                    anchorBox = line.pixelBox
                } else {
                    anchorBox = resolvedBox(lineIndex: lineIndex, range: item.range)
                }

                let trailing = text[item.range.upperBound...].trimmingCharacters(in: .whitespaces)
                let hasTrailing = !trailing.isEmpty && !(trailing.hasPrefix(",") || trailing.hasPrefix("，")
                    || trailing.hasPrefix(".") || trailing.hasPrefix("。")
                    || trailing.hasPrefix(";") || trailing.hasPrefix("；"))

                anchors.append(
                    KeywordAnchor(
                        id: nextAnchorID,
                        lineIndex: lineIndex,
                        keyword: item.kw,
                        keywordRange: item.range,
                        box: anchorBox,
                        hasTrailingSeparatorOrValue: hasTrailing
                    )
                )
                nextAnchorID += 1
            }
        }

        guard !anchors.isEmpty else {
            return sortLayoutMatches(results)
        }

        // Pass 2: Extract 3-digit value candidates from all OCR lines.
        for (lineIndex, line) in lines.enumerated() {
            guard !line.text.isEmpty, line.pixelBox.width > 0, line.pixelBox.height > 0 else { continue }
            let text = line.text
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)

            if let standalone = CardSecurityCodePatterns.standaloneThreeDigits.firstMatch(in: text, options: [], range: nsRange),
               standalone.numberOfRanges >= 2,
               let digitsRange = Range(standalone.range(at: 1), in: text)
            {
                if !overlapsAny(digitsRange, in: consumedDigitRangesPerLine[lineIndex] ?? []) {
                    let box = resolvedBox(lineIndex: lineIndex, range: digitsRange)
                    candidates.append(
                        DigitCandidate(
                            id: nextCandidateID,
                            lineIndex: lineIndex,
                            digits: String(text[digitsRange]),
                            digitsRange: digitsRange,
                            box: box,
                            isStandaloneLine: true,
                            startsLine: true,
                            hasImmediateLabelPrefix: false,
                            prefixBox: nil,
                            confidence: line.confidence
                        )
                    )
                    nextCandidateID += 1
                }
                continue
            }

            // Embedded 3-digit tokens (for Vision-merged multi-column rows like `09/2031   163`).
            for match in CardSecurityCodePatterns.embeddedThreeDigits.matches(in: text, options: [], range: nsRange) {
                guard match.numberOfRanges >= 2,
                      let digitsRange = Range(match.range(at: 1), in: text) else { continue }
                if overlapsAny(digitsRange, in: consumedDigitRangesPerLine[lineIndex] ?? []) { continue }

                let prefixSlice = text[text.startIndex..<digitsRange.lowerBound]
                let trimmedPrefix = prefixSlice.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "[（(")))
                let startsLine = trimmedPrefix.isEmpty

                let hasImmediateLabelPrefix: Bool
                let prefixBox: CGRect?
                if !startsLine, let lastNonSpace = prefixSlice.lastIndex(where: { !$0.isWhitespace }) {
                    let lastChar = prefixSlice[lastNonSpace]
                    let isColonLike = lastChar == ":" || lastChar == "：" || lastChar == "="
                    // Also treat single-space separated word labels like `Error 404` or `Order 163` as labeled,
                    // whereas `09/2031   163` has digits/slash before whitespace.
                    let trailingSpaces = prefixSlice.distance(from: prefixSlice.index(after: lastNonSpace), to: prefixSlice.endIndex)
                    let prevWordEndsWithLetter = lastChar.isLetter && trailingSpaces <= 1
                    hasImmediateLabelPrefix = isColonLike || prevWordEndsWithLetter
                    prefixBox = resolvedBox(lineIndex: lineIndex, range: text.startIndex..<text.index(after: lastNonSpace))
                } else {
                    hasImmediateLabelPrefix = false
                    prefixBox = nil
                }

                let box = resolvedBox(lineIndex: lineIndex, range: digitsRange)
                candidates.append(
                    DigitCandidate(
                        id: nextCandidateID,
                        lineIndex: lineIndex,
                        digits: String(text[digitsRange]),
                        digitsRange: digitsRange,
                        box: box,
                        isStandaloneLine: false,
                        startsLine: startsLine,
                        hasImmediateLabelPrefix: hasImmediateLabelPrefix,
                        prefixBox: prefixBox,
                        confidence: line.confidence
                    )
                )
                nextCandidateID += 1
            }
        }

        // Obstacle helper: ignores single non-alphanumeric tooltip/separator glyphs (`?`, `ⓘ`, `:`).
        func isIgnorableObstacleText(_ raw: String) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return true }
            if trimmed.count == 1, let ch = trimmed.first, ":：?？-—·•ⓘℹ|｜".contains(ch) {
                return true
            }
            return false
        }

        func hasVerticalObstacle(
            between upper: CGRect,
            and lower: CGRect,
            excludingLines excluded: Set<Int>,
            refH: CGFloat
        ) -> Bool {
            let bandMinX = min(upper.minX, lower.minX)
            let bandMaxX = max(upper.maxX, lower.maxX)
            let topLimit = upper.maxY - refH * 0.15
            let bottomLimit = lower.minY + refH * 0.15
            guard bottomLimit > topLimit else { return false }

            for (idx, line) in lines.enumerated() where !excluded.contains(idx) {
                if isIgnorableObstacleText(line.text) { continue }
                let ob = line.pixelBox
                guard ob.width > 0, ob.height > 0 else { continue }
                guard ob.midY > topLimit, ob.midY < bottomLimit else { continue }
                let hOverlap = min(ob.maxX, bandMaxX) - max(ob.minX, bandMinX)
                if hOverlap > 0 {
                    return true
                }
            }
            return false
        }

        func hasHorizontalObstacle(
            between left: CGRect,
            and right: CGRect,
            excludingLines excluded: Set<Int>,
            refH: CGFloat
        ) -> Bool {
            let bandMinY = min(left.minY, right.minY)
            let bandMaxY = max(left.maxY, right.maxY)
            let leftLimit = left.maxX - refH * 0.15
            let rightLimit = right.minX + refH * 0.15
            guard rightLimit > leftLimit else { return false }

            for (idx, line) in lines.enumerated() where !excluded.contains(idx) {
                if isIgnorableObstacleText(line.text) { continue }
                let ob = line.pixelBox
                guard ob.width > 0, ob.height > 0 else { continue }
                guard ob.midX > leftLimit, ob.midX < rightLimit else { continue }
                let vOverlap = min(ob.maxY, bandMaxY) - max(ob.minY, bandMinY)
                if vOverlap > 0 {
                    return true
                }
            }
            return false
        }

        // Pass 3: Primary 2D spatial matching (`below` and `right`).
        struct ScoredPair {
            let anchorID: Int
            let candidateID: Int
            let score: CGFloat
        }

        var primaryPairs: [ScoredPair] = []

        for anchor in anchors {
            for candidate in candidates {
                guard candidate.lineIndex != anchor.lineIndex else { continue }
                let aBox = anchor.box
                let cBox = candidate.box
                let refH = max(aBox.height, cBox.height, 1.0)
                let heightRatio = cBox.height / max(aBox.height, 1.0)

                // Direction 1: Directly Below (`CVV` above `163`)
                let gapY = cBox.minY - aBox.maxY
                if gapY >= -refH * 0.25 && gapY <= refH * 2.8 && heightRatio >= 0.45 && heightRatio <= 2.8 {
                    let hOverlap = min(aBox.maxX, cBox.maxX) - max(aBox.minX, cBox.minX)
                    let leftDiff = abs(cBox.minX - aBox.minX)
                    let midDiff = abs(cBox.midX - aBox.midX)
                    let rightDiff = abs(cBox.maxX - aBox.maxX)

                    let isAligned: Bool
                    if candidate.isStandaloneLine {
                        isAligned = hOverlap > 0
                            || leftDiff <= max(refH * 1.5, aBox.width * 0.5)
                            || midDiff <= max(aBox.width, cBox.width) * 0.6 + refH * 0.8
                            || rightDiff <= max(refH * 1.5, aBox.width * 0.5)
                    } else {
                        // Embedded token in a merged row: require tight column alignment and ensure
                        // it isn't preceded by its own label or displaced by prefix text sitting under anchor.
                        let prefixUnderAnchor: Bool
                        if let pBox = candidate.prefixBox {
                            prefixUnderAnchor = min(aBox.maxX, pBox.maxX) - max(aBox.minX, pBox.minX) > 0
                        } else {
                            prefixUnderAnchor = false
                        }
                        isAligned = !candidate.hasImmediateLabelPrefix
                            && !prefixUnderAnchor
                            && (hOverlap > 0
                                || leftDiff <= refH * 1.0
                                || midDiff <= max(aBox.width, cBox.width) * 0.5)
                    }

                    if isAligned && !hasVerticalObstacle(
                        between: aBox,
                        and: cBox,
                        excludingLines: [anchor.lineIndex, candidate.lineIndex],
                        refH: refH
                    ) {
                        let score = max(0, gapY) / refH + min(leftDiff, midDiff) / (refH * 4.0)
                        primaryPairs.append(ScoredPair(anchorID: anchor.id, candidateID: candidate.id, score: score))
                    }
                }

                // Direction 2: Same Row to the Right (`CVV          163`)
                let gapX = cBox.minX - aBox.maxX
                let maxGapX = min(max(refH * 28.0, 260.0), max(imageWidth * 0.72, 260.0))
                if (candidate.isStandaloneLine || candidate.startsLine),
                   gapX >= -refH * 0.25 && gapX <= maxGapX,
                   heightRatio >= 0.45 && heightRatio <= 2.5
                {
                    let vOverlap = min(aBox.maxY, cBox.maxY) - max(aBox.minY, cBox.minY)
                    let minH = min(aBox.height, cBox.height)
                    let sameRow = abs(cBox.midY - aBox.midY) <= refH * 0.85 || (minH > 0 && vOverlap >= minH * 0.4)

                    if sameRow && !hasHorizontalObstacle(
                        between: aBox,
                        and: cBox,
                        excludingLines: [anchor.lineIndex, candidate.lineIndex],
                        refH: refH
                    ) {
                        let score = (max(0, gapX) / (refH * 3.0)) + 0.15
                        primaryPairs.append(ScoredPair(anchorID: anchor.id, candidateID: candidate.id, score: score))
                    }
                }
            }
        }

        var matchedAnchorIDs: Set<Int> = []
        var matchedCandidateIDs: Set<Int> = []
        let anchorByID = Dictionary(uniqueKeysWithValues: anchors.map { ($0.id, $0) })
        let candidateByID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })

        for pair in primaryPairs.sorted(by: { $0.score < $1.score }) {
            guard !matchedAnchorIDs.contains(pair.anchorID),
                  !matchedCandidateIDs.contains(pair.candidateID),
                  let candidate = candidateByID[pair.candidateID] else { continue }
            matchedAnchorIDs.insert(pair.anchorID)
            matchedCandidateIDs.insert(pair.candidateID)
            consumedDigitRangesPerLine[candidate.lineIndex, default: []].append(candidate.digitsRange)
            results.append(
                CardSecurityCodeLayoutMatch(
                    pixelBox: candidate.box,
                    digits: candidate.digits,
                    confidence: candidate.confidence,
                    sourceLineIndex: candidate.lineIndex,
                    rangeInLine: candidate.digitsRange
                )
            )
        }

        // Pass 4: Conservative fallback (`bare reverse inline`, `above`, `left`) ONLY when
        // the anchor's primary value slots (`below` & `right`) are unoccupied.
        func hasOccupiedPrimaryValueSlot(for anchor: KeywordAnchor) -> Bool {
            if anchor.hasTrailingSeparatorOrValue { return true }
            let aBox = anchor.box
            let refH = max(aBox.height, 1.0)

            for (idx, line) in lines.enumerated() where idx != anchor.lineIndex {
                if isIgnorableObstacleText(line.text) { continue }
                let ob = line.pixelBox
                guard ob.width > 0, ob.height > 0 else { continue }

                // Check `below` slot (e.g. `•••` / `***` / placeholder below `CVV`)
                let gapY = ob.minY - aBox.maxY
                if gapY >= -refH * 0.2 && gapY <= refH * 2.2 {
                    let hOverlap = min(aBox.maxX, ob.maxX) - max(aBox.minX, ob.minX)
                    if hOverlap > 0 || abs(ob.minX - aBox.minX) <= refH * 1.5 {
                        return true
                    }
                }

                // Check tight `right` slot (e.g. `CVV   •••`)
                let gapX = ob.minX - aBox.maxX
                if gapX >= -refH * 0.2 && gapX <= refH * 8.0 && abs(ob.midY - aBox.midY) <= refH * 0.85 {
                    return true
                }
            }
            return false
        }

        // 4a. Bare reverse inline (`163 CVV`, `042 - CV2`)
        for anchor in anchors where !matchedAnchorIDs.contains(anchor.id) {
            guard !hasOccupiedPrimaryValueSlot(for: anchor) else { continue }
            let text = lines[anchor.lineIndex].text
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)

            for match in CardSecurityCodePatterns.inlineReverseBare.matches(in: text, options: [], range: nsRange) {
                guard match.numberOfRanges >= 3,
                      let digitsRange = Range(match.range(at: 1), in: text),
                      let kwRange = Range(match.range(at: 2), in: text),
                      kwRange == anchor.keywordRange else { continue }
                if overlapsAny(digitsRange, in: consumedDigitRangesPerLine[anchor.lineIndex] ?? []) { continue }

                let digitsBox = resolvedBox(lineIndex: anchor.lineIndex, range: digitsRange)
                matchedAnchorIDs.insert(anchor.id)
                consumedDigitRangesPerLine[anchor.lineIndex, default: []].append(digitsRange)
                results.append(
                    CardSecurityCodeLayoutMatch(
                        pixelBox: digitsBox,
                        digits: String(text[digitsRange]),
                        confidence: lines[anchor.lineIndex].confidence,
                        sourceLineIndex: anchor.lineIndex,
                        rangeInLine: digitsRange
                    )
                )
                break
            }
        }

        // 4b. Tight standalone `above` or `left` fallback
        var fallbackPairs: [ScoredPair] = []
        for anchor in anchors where !matchedAnchorIDs.contains(anchor.id) {
            guard !hasOccupiedPrimaryValueSlot(for: anchor) else { continue }
            let aBox = anchor.box

            for candidate in candidates where !matchedCandidateIDs.contains(candidate.id) {
                guard candidate.lineIndex != anchor.lineIndex, candidate.isStandaloneLine else { continue }
                let cBox = candidate.box
                let refH = max(aBox.height, cBox.height, 1.0)
                let heightRatio = cBox.height / max(aBox.height, 1.0)
                guard heightRatio >= 0.45 && heightRatio <= 2.8 else { continue }

                // Tightly directly above (`163` above small `CVV` caption)
                let gapAbove = aBox.minY - cBox.maxY
                if gapAbove >= -refH * 0.2 && gapAbove <= refH * 1.3 {
                    let hOverlap = min(aBox.maxX, cBox.maxX) - max(aBox.minX, cBox.minX)
                    if (hOverlap > 0 || abs(cBox.midX - aBox.midX) <= max(aBox.width, cBox.width) * 0.6 + refH * 0.5),
                       !hasVerticalObstacle(
                           between: cBox,
                           and: aBox,
                           excludingLines: [anchor.lineIndex, candidate.lineIndex],
                           refH: refH
                       )
                    {
                        let score = max(0, gapAbove) / refH
                        fallbackPairs.append(ScoredPair(anchorID: anchor.id, candidateID: candidate.id, score: score))
                    }
                }

                // Tightly same row to the left (`163   CVV`)
                let gapLeft = aBox.minX - cBox.maxX
                if gapLeft >= -refH * 0.2 && gapLeft <= refH * 3.0 && abs(cBox.midY - aBox.midY) <= refH * 0.75 {
                    if !hasHorizontalObstacle(
                        between: cBox,
                        and: aBox,
                        excludingLines: [anchor.lineIndex, candidate.lineIndex],
                        refH: refH
                    ) {
                        let score = (max(0, gapLeft) / (refH * 2.0)) + 0.1
                        fallbackPairs.append(ScoredPair(anchorID: anchor.id, candidateID: candidate.id, score: score))
                    }
                }
            }
        }

        for pair in fallbackPairs.sorted(by: { $0.score < $1.score }) {
            guard !matchedAnchorIDs.contains(pair.anchorID),
                  !matchedCandidateIDs.contains(pair.candidateID),
                  anchorByID[pair.anchorID] != nil,
                  let candidate = candidateByID[pair.candidateID] else { continue }
            matchedAnchorIDs.insert(pair.anchorID)
            matchedCandidateIDs.insert(pair.candidateID)
            consumedDigitRangesPerLine[candidate.lineIndex, default: []].append(candidate.digitsRange)
            results.append(
                CardSecurityCodeLayoutMatch(
                    pixelBox: candidate.box,
                    digits: candidate.digits,
                    confidence: candidate.confidence,
                    sourceLineIndex: candidate.lineIndex,
                    rangeInLine: candidate.digitsRange
                )
            )
        }

        return sortLayoutMatches(results)
    }

    // MARK: - Helpers

    private static func isOpenCVReference(
        keyword: String,
        keywordRange: Range<String.Index>,
        in lineText: String
    ) -> Bool {
        guard keyword.lowercased() == "cv2" else { return false }

        // Check immediate attribute access like `cv2.imread`, `cv2.waitKey(100)`.
        let after = lineText[keywordRange.upperBound...]
        if after.hasPrefix(".") {
            let nextIdx = after.index(after: after.startIndex)
            if nextIdx < after.endIndex {
                let nextChar = after[nextIdx]
                if nextChar.isLetter || nextChar == "_" {
                    return true
                }
            }
        }

        let nsRange = NSRange(lineText.startIndex..<lineText.endIndex, in: lineText)
        return CardSecurityCodePatterns.openCVLineContext.firstMatch(in: lineText, options: [], range: nsRange) != nil
    }

    private static func isLabelLineEndingNearKeyword(
        lineText: String,
        keywordRange: Range<String.Index>
    ) -> Bool {
        let trailing = String(lineText[keywordRange.upperBound...])
        let nsRange = NSRange(trailing.startIndex..<trailing.endIndex, in: trailing)
        return CardSecurityCodePatterns.labelTrailingAllowed.firstMatch(in: trailing, options: [], range: nsRange) != nil
    }

    private static func isStandaloneLabelLine(
        lineText: String,
        keywordRange: Range<String.Index>
    ) -> Bool {
        let trimmed = lineText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 28 else { return false }
        guard isLabelLineEndingNearKeyword(lineText: lineText, keywordRange: keywordRange) else { return false }

        let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        if CardSecurityCodePatterns.unrelatedFieldTerms.firstMatch(in: trimmed, options: [], range: nsRange) != nil {
            return false
        }
        if hasTabularSeparatorBefore(keywordRange: keywordRange, in: lineText) {
            return false
        }

        let prefix = lineText[lineText.startIndex..<keywordRange.lowerBound].trimmingCharacters(in: .whitespaces)
        return prefix.count <= 14
    }

    private static func hasTabularSeparatorBefore(
        keywordRange: Range<String.Index>,
        in lineText: String
    ) -> Bool {
        let prefix = lineText[lineText.startIndex..<keywordRange.lowerBound]
        guard prefix.contains(where: { !$0.isWhitespace }) else { return false }
        return prefix.hasSuffix("  ") || prefix.hasSuffix("\t")
    }

    private static func deduplicateRanges(_ ranges: [Range<String.Index>]) -> [Range<String.Index>] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound { return lhs.lowerBound < rhs.lowerBound }
            return lhs.upperBound > rhs.upperBound
        }
        var kept: [Range<String.Index>] = []
        for range in sorted {
            if let last = kept.last, range.lowerBound < last.upperBound {
                continue
            }
            kept.append(range)
        }
        return kept
    }

    private static func sortLayoutMatches(_ matches: [CardSecurityCodeLayoutMatch]) -> [CardSecurityCodeLayoutMatch] {
        matches.sorted { lhs, rhs in
            if abs(lhs.pixelBox.minY - rhs.pixelBox.minY) > 1.0 {
                return lhs.pixelBox.minY < rhs.pixelBox.minY
            }
            return lhs.pixelBox.minX < rhs.pixelBox.minX
        }
    }

    private static func proportionalCardSubBox(
        for subRange: Range<String.Index>,
        in fullText: String,
        pixelBox: CGRect
    ) -> CGRect {
        if subRange.lowerBound == fullText.startIndex && subRange.upperBound == fullText.endIndex {
            return pixelBox
        }

        func weight(of substring: Substring) -> CGFloat {
            var total: CGFloat = 0
            for scalar in substring.unicodeScalars {
                let v = scalar.value
                if v == 0x20 || v == 0x09 {
                    total += 0.45
                } else if (0x2E80...0x9FFF).contains(v) || (0xFF00...0xFF60).contains(v) {
                    total += 1.85
                } else if scalar.isASCII {
                    total += 0.95
                } else {
                    total += 1.25
                }
            }
            return total
        }

        let totalWeight = weight(of: fullText[...])
        guard totalWeight > 0 else { return pixelBox }

        let prefixWeight = weight(of: fullText[fullText.startIndex..<subRange.lowerBound])
        let subWeight = weight(of: fullText[subRange])

        let startFraction = min(max(prefixWeight / totalWeight, 0), 1)
        let widthFraction = min(max(subWeight / totalWeight, 0), 1 - startFraction)

        return CGRect(
            x: pixelBox.minX + pixelBox.width * startFraction,
            y: pixelBox.minY,
            width: pixelBox.width * widthFraction,
            height: pixelBox.height
        )
    }
}
