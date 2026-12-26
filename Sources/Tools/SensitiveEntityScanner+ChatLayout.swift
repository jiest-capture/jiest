import CoreGraphics
import Foundation

/// Lightweight OCR line representation in top-left pixel coordinates
/// relative to the original image dimensions.
///
/// Decoupled from Apple Vision so both `SensitiveEntityScanner` and
/// unit tests can exercise the 2D chat layout detector directly.
struct ChatOCRLine: Sendable, Equatable {
    let text: String
    let pixelBox: CGRect

    init(text: String, pixelBox: CGRect) {
        self.text = text
        self.pixelBox = pixelBox
    }
}

/// Detection result produced by the 2D chat layout detector.
struct ChatLayoutMatch: Sendable, Equatable {
    let kind: SensitiveEntityKind
    let pixelBox: CGRect
    let preview: String
    let confidence: Float
    let sourceLineIndex: Int?
    let rangeInLine: Range<String.Index>?

    init(
        kind: SensitiveEntityKind = .chatNicknames,
        pixelBox: CGRect,
        preview: String,
        confidence: Float,
        sourceLineIndex: Int? = nil,
        rangeInLine: Range<String.Index>? = nil
    ) {
        self.kind = kind
        self.pixelBox = pixelBox
        self.preview = preview
        self.confidence = confidence
        self.sourceLineIndex = sourceLineIndex
        self.rangeInLine = rangeInLine
    }
}

extension SensitiveEntityScanner {

    // MARK: - Public Entry Point

    /// Detects chat group/window headers and incoming sender nicknames
    /// using left-column avatars, message bubbles and neighboring OCR rows.
    ///
    /// Coordinate convention: top-left origin (`minY` is top edge, `maxY` is bottom edge)
    /// in original image pixel space.
    static func detectChatNicknamesAndHeaders(
        lines: [ChatOCRLine],
        avatarBoxes: [CGRect],
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        incomingBubbleBoxes: [CGRect] = []
    ) -> [ChatLayoutMatch] {
        guard imageWidth > 0, imageHeight > 0, !lines.isEmpty else {
            return []
        }

        var usedLineIndices: Set<Int> = []

        // 1. Detect macOS menu bar band so full-screen screenshots do not treat
        //    system status items (e.g., top-right clock "08:30") as chat headers.
        let menuBarBottomY = detectMacOSMenuBarBottomY(
            lines: lines,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )

        // 2. Top-bar chat/group header detection: e.g. "春雪 AI 社区 (467)"
        var headerBottomY: CGFloat = menuBarBottomY ?? 0
        let headerMatch = detectTopBarChatHeader(
            lines: lines,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            menuBarBottomY: menuBarBottomY
        )
        if let idx = headerMatch?.sourceLineIndex {
            usedLineIndices.insert(idx)
            headerBottomY = max(headerBottomY, lines[idx].pixelBox.maxY)
        }

        // 3. Filter and normalize left-column incoming avatars.
        let leftAvatars = filteredLeftColumnAvatars(
            from: avatarBoxes,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            minAllowedTopY: menuBarBottomY
        )

        // 4. Avatar-anchored incoming nickname detection.
        var anchoredMatches: [ChatLayoutMatch] = []
        for avatar in leftAvatars {
            guard let candidate = bestNicknameLine(
                for: avatar,
                lines: lines,
                usedLineIndices: usedLineIndices,
                imageWidth: imageWidth,
                headerBottomY: headerBottomY
            ) else {
                continue
            }

            usedLineIndices.insert(candidate.index)

            let match = ChatLayoutMatch(
                kind: .chatNicknames,
                pixelBox: candidate.subBox,
                preview: candidate.trimmedText,
                confidence: 0.92,
                sourceLineIndex: candidate.index,
                rangeInLine: candidate.trimmedRange
            )
            anchoredMatches.append(match)
        }

        let additional = detectUnanchoredNicknames(
            lines: lines, anchoredMatches: anchoredMatches,
            incomingBubbleBoxes: incomingBubbleBoxes, hasHeader: headerMatch != nil,
            usedLineIndices: &usedLineIndices, imageWidth: imageWidth,
            imageHeight: imageHeight, headerBottomY: headerBottomY
        )
        let senders = anchoredMatches + additional
        var matches = senders.map {
            withOrganizationSuffix($0, lines: lines, usedLineIndices: &usedLineIndices)
        }

        let quoteSenders = detectChatQuoteSenders(
            lines: lines,
            knownNicknames: Set(senders.map(\.preview) + matches.map(\.preview))
        )
        for sender in quoteSenders {
            if let index = sender.sourceLineIndex, usedLineIndices.contains(index) { continue }
            matches.append(sender)
        }
        // A window title with an item count alone is not chat evidence.
        if let headerMatch, !avatarBoxes.isEmpty || !senders.isEmpty {
            matches.append(headerMatch)
        }

        // Deterministic reading-order sort (top-to-bottom, left-to-right).
        return matches.sorted { lhs, rhs in
            if abs(lhs.pixelBox.minY - rhs.pixelBox.minY) > 1.0 {
                return lhs.pixelBox.minY < rhs.pixelBox.minY
            }
            return lhs.pixelBox.minX < rhs.pixelBox.minX
        }
    }

    // MARK: - Top-Bar Header Detection

    private static func detectMacOSMenuBarBottomY(
        lines: [ChatOCRLine],
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) -> CGFloat? {
        let topStripLimit = min(max(44, imageHeight * 0.04), imageHeight * 0.08)
        let rightZoneMinX = imageWidth * 0.65

        var maxMenuBarY: CGFloat?
        for line in lines {
            let box = line.pixelBox
            guard box.minY < topStripLimit, box.midX >= rightZoneMinX else {
                continue
            }
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isMenuBarClockOrStatus(trimmed) {
                let candidateBottom = box.maxY + max(4, box.height * 0.2)
                maxMenuBarY = max(maxMenuBarY ?? 0, candidateBottom)
            }
        }
        return maxMenuBarY
    }

    private static func detectTopBarChatHeader(
        lines: [ChatOCRLine],
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        menuBarBottomY: CGFloat?
    ) -> ChatLayoutMatch? {
        let maxHeaderMinY = imageHeight * 0.14
        let maxHeaderMinX = imageWidth * 0.35

        var bestCandidate: (index: Int, match: ChatLayoutMatch, minY: CGFloat)?

        for (index, line) in lines.enumerated() {
            let box = line.pixelBox
            guard box.width > 0, box.height > 0 else { continue }
            guard box.minY <= maxHeaderMinY, box.minX <= maxHeaderMinX else { continue }

            // Skip macOS menu bar items on full-screen captures.
            if let barBottom = menuBarBottomY, box.midY <= barBottom {
                continue
            }
            if box.minY < 28 && menuBarBottomY != nil {
                continue
            }

            let trimmedLine = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty else { continue }

            // Never misclassify menu bar clocks or notice banners as chat headers.
            if isMenuBarClockOrStatus(trimmedLine) || isNoticeBanner(trimmedLine) {
                continue
            }

            guard let titleRange = extractChatHeaderTitleRange(in: line.text) else {
                continue
            }

            let titleText = String(line.text[titleRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidHeaderTitle(titleText) else {
                continue
            }

            let refinedBox = proportionalSubBox(for: titleRange, in: line.text, pixelBox: box)
            let match = ChatLayoutMatch(
                kind: .chatNicknames,
                pixelBox: refinedBox,
                preview: titleText,
                confidence: 0.95,
                sourceLineIndex: index,
                rangeInLine: titleRange
            )

            if let currentBest = bestCandidate {
                if box.minY < currentBest.minY {
                    bestCandidate = (index, match, box.minY)
                }
            } else {
                bestCandidate = (index, match, box.minY)
            }
        }

        return bestCandidate?.match
    }

    /// Matches `<Title> (<memberCount>)` or `<Title>（<memberCount>）` and returns
    /// the range of `<Title>` inside the original `lineText` without trailing whitespace
    /// or the member count parenthesis.
    private static func extractChatHeaderTitleRange(in lineText: String) -> Range<String.Index>? {
        let pattern = #"^(.+?)\s*[\(（]\s*(\d{1,6})\s*[\)）]\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return nil
        }

        let nsRange = NSRange(lineText.startIndex..<lineText.endIndex, in: lineText)
        guard let match = regex.firstMatch(in: lineText, options: [], range: nsRange),
              match.numberOfRanges >= 3,
              let rawTitleRange = Range(match.range(at: 1), in: lineText)
        else {
            return nil
        }

        return trimmedRange(rawTitleRange, in: lineText)
    }

    private static func isValidHeaderTitle(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if isTimestamp(text) || isBroadcastOrUIButton(text) || isNoticeBanner(text) {
            return false
        }
        return containsLetterOrDigit(text)
    }

    // MARK: - Avatar-Anchored Nickname Detection

    private static func filteredLeftColumnAvatars(
        from avatarBoxes: [CGRect],
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        minAllowedTopY: CGFloat?
    ) -> [CGRect] {
        let maxAvatarMidX = imageWidth * 0.45
        let valid = avatarBoxes.filter { box in
            guard box.width >= 8, box.height >= 8 else { return false }
            guard box.midX < maxAvatarMidX else { return false }
            guard box.minY >= 0, box.maxY <= imageHeight * 1.02 else { return false }
            if let minTop = minAllowedTopY, box.midY < minTop {
                return false
            }
            return true
        }

        var deduplicated: [CGRect] = []
        for box in valid.sorted(by: { $0.minY < $1.minY }) {
            let overlapsExisting = deduplicated.contains { existing in
                let intersection = existing.intersection(box)
                guard !intersection.isNull, !intersection.isEmpty else { return false }
                let minArea = min(existing.width * existing.height, box.width * box.height)
                return minArea > 0 && (intersection.width * intersection.height) / minArea > 0.5
            }
            if !overlapsExisting {
                deduplicated.append(box)
            }
        }
        return deduplicated
    }

    private struct NicknameCandidate {
        let index: Int
        let trimmedText: String
        let trimmedRange: Range<String.Index>
        let subBox: CGRect
        let minY: CGFloat
        let minX: CGFloat
    }

    private static func bestNicknameLine(
        for avatar: CGRect,
        lines: [ChatOCRLine],
        usedLineIndices: Set<Int>,
        imageWidth: CGFloat,
        headerBottomY: CGFloat
    ) -> NicknameCandidate? {
        let minAllowedX = avatar.maxX - avatar.width * 0.15
        let maxAllowedX = avatar.maxX + avatar.width * 1.4
        let minAllowedMidY = avatar.minY - avatar.height * 0.25
        // A message without a sender label is centered lower in the bubble.
        let maxAllowedMidY = avatar.minY + avatar.height * 0.40
        let maxLineHeight = avatar.height * 0.72
        let maxLineWidth = imageWidth * 0.75

        var best: NicknameCandidate?

        for (index, line) in lines.enumerated() {
            if usedLineIndices.contains(index) { continue }

            let box = line.pixelBox
            guard box.width > 0, box.height > 0 else { continue }
            guard box.minY >= headerBottomY - 2 else { continue }

            guard box.minX >= minAllowedX, box.minX <= maxAllowedX else { continue }
            guard box.midY >= minAllowedMidY, box.midY <= maxAllowedMidY else { continue }
            guard box.height <= maxLineHeight, box.width <= maxLineWidth else { continue }

            if line.text.contains("\n") || line.text.contains("\r") { continue }

            guard let textRange = trimmedRange(line.text.startIndex..<line.text.endIndex, in: line.text) else {
                continue
            }
            let trimmed = String(line.text[textRange])
            guard isValidNicknameCandidate(trimmed) else { continue }

            let candidate = NicknameCandidate(
                index: index,
                trimmedText: trimmed,
                trimmedRange: textRange,
                subBox: proportionalSubBox(for: textRange, in: line.text, pixelBox: box),
                minY: box.minY,
                minX: box.minX
            )

            if let current = best {
                // A separately recognized @organization may start slightly higher.
                let sameRow = abs(candidate.subBox.midY - current.subBox.midY) <= current.subBox.height * 0.4
                if sameRow ? candidate.minX < current.minX : candidate.minY < current.minY {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }

        return best
    }

    // MARK: - Sender labels without a detected avatar

    private static func detectUnanchoredNicknames(
        lines: [ChatOCRLine],
        anchoredMatches: [ChatLayoutMatch],
        incomingBubbleBoxes: [CGRect],
        hasHeader: Bool,
        usedLineIndices: inout Set<Int>,
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        headerBottomY: CGFloat
    ) -> [ChatLayoutMatch] {
        let timestamps = lines.compactMap { line -> CGRect? in
            guard abs(line.pixelBox.midX - imageWidth / 2) <= imageWidth * 0.10 else { return nil }
            let text = line.text.replacingOccurrences(of: "：", with: ":")
            guard text.contains(":"), isTimestamp(text) else { return nil }
            return line.pixelBox
        }
        guard !anchoredMatches.isEmpty || !incomingBubbleBoxes.isEmpty ||
            !timestamps.isEmpty || hasHeader else { return [] }

        let bubbleRows = Set(lines.indices.filter { index in
            let box = lines[index].pixelBox
            let h = box.height
            return incomingBubbleBoxes.contains {
                abs($0.minX - box.minX) <= h * 0.5 && (-0.12 * h...h * 1.1).contains($0.minY - box.maxY)
            }
        })
        let confirmed = bubbleRows.union(anchoredMatches.compactMap(\.sourceLineIndex))
        let knownNicknames = Set(confirmed.map { quoteNameKey(lines[$0].text[...]) }.filter { !$0.isEmpty })
        let sortedMinX = confirmed.map { lines[$0].pixelBox.minX }.sorted()
        let sortedHeights = confirmed.map { lines[$0].pixelBox.height }.sorted()
        let medianMinX = sortedMinX.isEmpty ? 0 : sortedMinX[sortedMinX.count / 2]
        let medianHeight = sortedHeights.isEmpty ? 0 : sortedHeights[sortedHeights.count / 2]

        var results: [ChatLayoutMatch] = []

        for (index, line) in lines.enumerated() {
            if usedLineIndices.contains(index) { continue }

            let box = line.pixelBox
            let h = box.height
            guard box.width > 0, h >= 4, box.minX <= imageWidth * 0.32 else { continue }
            guard box.minY >= headerBottomY, box.minY < imageHeight else { continue }
            let aboveBubble = bubbleRows.contains(index)
            let aligned = medianHeight > 0 && abs(box.minX - medianMinX) <= max(5, medianHeight * 0.5)
                && h <= medianHeight * 1.6
            guard aboveBubble || (box.width <= imageWidth * 0.65 &&
                (aligned || hasHeader || !timestamps.isEmpty)) else { continue }
            guard let textRange = trimmedRange(line.text.startIndex..<line.text.endIndex, in: line.text) else {
                continue
            }
            let trimmed = String(line.text[textRange])
            guard !trimmed.hasPrefix("@"), !trimmed.hasPrefix("＠"),
                  isValidNicknameCandidate(trimmed) else { continue }

            let repeated = aligned && confirmed.count >= 2 &&
                knownNicknames.contains(quoteNameKey(line.text[textRange]))
            if !aboveBubble && !repeated {
                let afterTime = timestamps.contains { (0...h * 3).contains(box.minY - $0.maxY) }
                // A masked mention can push the first visible body word far to the right.
                let hasBody = lines.contains { body in
                    let b = body.pixelBox
                    guard (0.25 * h...2.25 * h).contains(b.minY - box.maxY),
                          (h * 1.05...h * 2.1).contains(b.height),
                          b.minX >= box.minX + h * 0.1 else { return false }
                    return b.minX <= box.minX + h * 1.55 ||
                        (afterTime && b.minX <= min(imageWidth * 0.35, box.maxX + h * 3))
                }
                guard hasBody else { continue }
            }

            usedLineIndices.insert(index)
            results.append(
                ChatLayoutMatch(
                    kind: .chatNicknames,
                    pixelBox: proportionalSubBox(for: textRange, in: line.text, pixelBox: box),
                    preview: trimmed,
                    confidence: 0.78,
                    sourceLineIndex: index,
                    rangeInLine: textRange
                )
            )
        }

        return results
    }

    private static func withOrganizationSuffix(
        _ sender: ChatLayoutMatch, lines: [ChatOCRLine], usedLineIndices: inout Set<Int>
    ) -> ChatLayoutMatch {
        let box = sender.pixelBox
        for (index, line) in lines.enumerated() {
            guard !usedLineIndices.contains(index),
                  abs(line.pixelBox.midY - box.midY) <= box.height * 0.4,
                  (-box.height * 0.35...box.height * 0.8).contains(line.pixelBox.minX - box.maxX)
            else { continue }
            let suffix = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard suffix.hasPrefix("@") || suffix.hasPrefix("＠") ||
                sender.preview.hasSuffix("@") || sender.preview.hasSuffix("＠") else { continue }
            usedLineIndices.insert(index)
            return ChatLayoutMatch(
                pixelBox: box.union(line.pixelBox), preview: sender.preview + suffix,
                confidence: sender.confidence, sourceLineIndex: sender.sourceLineIndex
            )
        }
        return sender
    }

    // MARK: - Content Filters

    private static func isValidNicknameCandidate(_ text: String) -> Bool {
        guard !text.isEmpty, !text.contains(":"), !text.contains("：") else { return false }

        // Keep 1-character nicknames such as "途" — do NOT impose a min-length >= 2 rule.
        if isTimestamp(text) { return false }
        if isBroadcastOrUIButton(text) { return false }
        if isNoticeBanner(text) { return false }
        if isMenuBarClockOrStatus(text) { return false }

        return containsLetterOrDigit(text)
    }

    private static func isTimestamp(_ text: String) -> Bool {
        let patterns: [String] = [
            #"^\d{1,2}:\d{2}(\s*[AaPp][Mm])?$"#,
            #"^(\d{4}\s*年\s*)?\d{1,2}\s*月\s*\d{1,2}\s*日(\s*\d{1,2}:\d{2})?$"#,
            #"^(今天|昨天|前天)(\s+\d{1,2}:\d{2})?$"#,
            #"^(星期[一二三四五六日天]|周[一二三四五六日天])(\s+\d{1,2}:\d{2})?$"#,
            #"^(?i)(yesterday|today)(\s+\d{1,2}:\d{2}(\s*[ap]m)?)?$"#,
            #"^(?i)(mon|tue|wed|thu|fri|sat|sun|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\s+\d{1,2}:\d{2}(\s*[ap]m)?$"#,
            #"^\d{4}[-/]\d{1,2}[-/]\d{1,2}(\s+\d{1,2}:\d{2})?$"#,
        ]

        return matchesAnyPattern(text, patterns: patterns)
    }

    private static func isMenuBarClockOrStatus(_ text: String) -> Bool {
        let patterns: [String] = [
            #"^\d{1,2}月\d{1,2}日\s+(星期[一二三四五六日天]|周[一二三四五六日天])\s+\d{1,2}:\d{2}$"#,
            #"^(?i)(mon|tue|wed|thu|fri|sat|sun)(\s+[a-z]{3}\s+\d{1,2})?\s+\d{1,2}:\d{2}(\s*[ap]m)?$"#,
            #"^\d{1,2}:\d{2}(\s*[AaPp][Mm])?$"#,
        ]
        return matchesAnyPattern(text, patterns: patterns)
    }

    private static func isBroadcastOrUIButton(_ text: String) -> Bool {
        let cleaned = text.trimmingCharacters(
            in: CharacterSet(charactersIn: "^⌃˄›>» ").union(.whitespacesAndNewlines)
        )
        let exactButtons: Set<String> = [
            "@所有人",
            "@all",
            "@All",
            "@ALL",
            "发送",
            "Send",
        ]
        return exactButtons.contains(cleaned)
    }

    private static func isNoticeBanner(_ text: String) -> Bool {
        let patterns: [String] = [
            #"[\[【]\s*(图片|视频|语音|文件|链接|聊天记录)\s*[\]】]\s*[\(（]\s*共\s*\d+\s*条\s*[\)）]"#,
            #"^[A-Za-z0-9_]+:\s+.+[>›»]$"#,
        ]
        return matchesAnyPattern(text, patterns: patterns)
    }

    private static func containsLetterOrDigit(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            CharacterSet.alphanumerics.contains(scalar)
        }
    }

    private static func matchesAnyPattern(_ text: String, patterns: [String]) -> Bool {
        for pattern in patterns {
            if text.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - String & Geometry Helpers

    private static func trimmedRange(_ range: Range<String.Index>, in string: String) -> Range<String.Index>? {
        var lower = range.lowerBound
        var upper = range.upperBound

        while lower < upper, string[lower].isWhitespace {
            lower = string.index(after: lower)
        }
        while upper > lower {
            let prev = string.index(before: upper)
            if string[prev].isWhitespace {
                upper = prev
            } else {
                break
            }
        }

        return lower < upper ? lower..<upper : nil
    }

    static func proportionalSubBox(
        for subRange: Range<String.Index>,
        in fullText: String,
        pixelBox: CGRect
    ) -> CGRect {
        if subRange.lowerBound == fullText.startIndex && subRange.upperBound == fullText.endIndex {
            return pixelBox
        }

        let totalWeight = displayWidthWeight(of: fullText[...])
        guard totalWeight > 0 else { return pixelBox }

        let prefixWeight = displayWidthWeight(of: fullText[fullText.startIndex..<subRange.lowerBound])
        let subWeight = displayWidthWeight(of: fullText[subRange])

        let startFraction = min(max(prefixWeight / totalWeight, 0), 1)
        let widthFraction = min(max(subWeight / totalWeight, 0), 1 - startFraction)

        return CGRect(
            x: pixelBox.minX + pixelBox.width * startFraction,
            y: pixelBox.minY,
            width: pixelBox.width * widthFraction,
            height: pixelBox.height
        )
    }

    private static func displayWidthWeight(of substring: Substring) -> CGFloat {
        var weight: CGFloat = 0
        for scalar in substring.unicodeScalars {
            let value = scalar.value
            if value == 0x20 || value == 0x09 {
                weight += 0.45
            } else if isWideScalar(value) {
                weight += 1.85
            } else if scalar.isASCII {
                weight += 0.95
            } else {
                weight += 1.25
            }
        }
        return weight
    }

    private static func isWideScalar(_ value: UInt32) -> Bool {
        (0x2E80...0x9FFF).contains(value)
            || (0xAC00...0xD7AF).contains(value)
            || (0xF900...0xFAFF).contains(value)
            || (0xFE30...0xFE4F).contains(value)
            || (0xFF00...0xFF60).contains(value)
            || (0xFFE0...0xFFE6).contains(value)
            || (0x20000...0x2FA1F).contains(value)
    }
}
