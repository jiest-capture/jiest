import Foundation

struct ChatTextMatch: Sendable, Equatable {
    let kind: SensitiveEntityKind
    let range: Range<String.Index>
    let match: String
}

extension SensitiveEntityScanner {
    /// Generic broadcast tags that are not specific individuals (compared lowercased, without leading `@`).
    private static let excludedBroadcastMentions: Set<String> = [
        "所有人",
        "all",
        "here",
        "channel",
        "everyone"
    ]

    /// Trailing punctuation stripped from the end of a candidate mention range.
    private static let trailingMentionPunctuation: Set<Character> = [
        ".", ",", "，", "。", ":", "：", ";", "；", "!", "！", "?", "？"
    ]

    /// Maximum character count allowed inside an attached parenthesized suffix such as `(linglingz)` or `（设计）`.
    private static let maxMentionParenSuffixLength = 24

    /// Maximum allowed character length (grapheme clusters) for a quote-sender nickname before `:`.
    private static let maxQuoteSenderLength = 32

    /// Known non-chat config, log, code, URL-scheme, and document field labels (lowercased).
    private static let excludedQuoteLabels: Set<String> = [
        "key", "error", "warning", "info", "debug", "note", "tip", "todo", "fixme",
        "cookie", "authorization", "host", "port", "path", "url", "http", "https",
        "ftp", "mailto", "file",
        "status", "type", "name", "id", "uid", "qq", "email", "phone", "tel",
        "address", "password", "secret", "token", "bearer", "iban", "cvv", "cv2", "cvv2", "cvc", "cvc2", "exp",
        "routing", "dob", "mrn", "gpa", "icd-10",
        "顺丰单号", "车牌号", "微信号", "工号", "病历号", "验证码", "护照号",
        "姓名", "收件人", "联系人", "备注", "余额", "原唱", "时间", "日期"
    ]

    /// Strict email check used to avoid treating `alice@example.com:` as a `name@company` quote sender.
    private static let chatEmailRegex: NSRegularExpression = {
        let pattern = #"^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$"#
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    /// Common OCR artifacts for the vertical bar preceding quote blocks (e.g. WeChat dark-gray quote bar).
    private static let quoteBarPrefixCharacters: Set<Character> = [
        "|", "│", "┃", "▎", "▍", "▌", "丨", ">"
    ]

    static func isExplicitChatQuote(_ text: String) -> Bool {
        if let first = text.first(where: { !$0.isWhitespace }), quoteBarPrefixCharacters.contains(first) {
            return true
        }
        return text.contains(where: \.isChatMentionMarker)
    }

    /// Sentence-ending or structural characters that indicate prose/URL/code rather than a chat nickname.
    private static let forbiddenSenderCharacters: Set<Character> = [
        "\\", "\"", "“", "”", "。", "！", "？", "；"
    ]

    // MARK: - Combined Convenience Wrapper

    /// Convenience matcher combining `.chatNicknames` (quote senders) and `.chatMentions`.
    /// Even when `.chatNicknames` is disabled, quote-sender ranges are still computed to exclude
    /// embedded `@` segments (like `@公钥重庆` in `蓝剑波@公钥重庆:`) from `.chatMentions`.
    static func matchChatTextEntities(
        in text: String,
        enabledKinds: Set<SensitiveEntityKind>
    ) -> [ChatTextMatch] {
        let wantsNicknames = enabledKinds.contains(.chatNicknames)
        let wantsMentions = enabledKinds.contains(.chatMentions)
        guard wantsNicknames || wantsMentions else { return [] }

        var results: [ChatTextMatch] = []
        var excludedMentionRanges: [Range<String.Index>] = []

        if wantsNicknames {
            appendQuoteSenders(
                in: text,
                to: &results,
                excludedMentionRanges: &excludedMentionRanges
            )
        } else {
            var discardedNicknames: [ChatTextMatch] = []
            appendQuoteSenders(
                in: text,
                to: &discardedNicknames,
                excludedMentionRanges: &excludedMentionRanges
            )
        }

        if wantsMentions {
            appendChatMentions(
                in: text,
                excluding: excludedMentionRanges,
                to: &results
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.range.lowerBound != rhs.range.lowerBound {
                return lhs.range.lowerBound < rhs.range.lowerBound
            }
            return lhs.range.upperBound < rhs.range.upperBound
        }
    }

    // MARK: - Quote-Sender Detection

    /// Detects chat quote-sender nicknames at the start of lines (e.g. `蓝剑波@公钥重庆: @Alvin.Wang ...`)
    /// and appends matches as `.chatNicknames`, while recording their ranges in `excludedMentionRanges`
    /// so `appendChatMentions` does not re-match embedded `@` tokens such as `@公钥重庆`.
    static func appendQuoteSenders(
        in text: String,
        to results: inout [ChatTextMatch],
        excludedMentionRanges: inout [Range<String.Index>]
    ) {
        var lineStart = text.startIndex

        while lineStart < text.endIndex {
            let lineEnd = findChatLineEnd(in: text, from: lineStart)
            let lineRange = lineStart..<lineEnd

            if let senderRange = matchQuoteSender(in: text, lineRange: lineRange) {
                results.append(
                    ChatTextMatch(
                        kind: .chatNicknames,
                        range: senderRange,
                        match: String(text[senderRange])
                    )
                )
                excludedMentionRanges.append(senderRange)
            }

            lineStart = advancePastChatLineBreak(in: text, from: lineEnd)
        }
    }

    // MARK: - @Mention Detection

    /// Scans `text` for `@` mentions representing specific people and appends them as `.chatMentions`.
    static func appendChatMentions(
        in text: String,
        excluding excludedRanges: [Range<String.Index>],
        to results: inout [ChatTextMatch]
    ) {
        var index = text.startIndex
        var previousMentionEnd: String.Index?

        while index < text.endIndex {
            guard isMentionStart(in: text, at: index) else {
                index = text.index(after: index)
                continue
            }

            let atIndex = index

            // An adjacent mention may end in an ASCII letter, just like an email local part.
            if atIndex > text.startIndex, atIndex != previousMentionEnd {
                let prevChar = text[text.index(before: atIndex)]
                if isEmailLocalPartCharacter(prevChar) {
                    index = text.index(after: atIndex)
                    continue
                }
            }

            // Keep OCR-inserted spaces in the original range for Vision's substring geometry.
            var bodyStart = text.index(after: atIndex)
            while bodyStart < text.endIndex, text[bodyStart].isWhitespace, !text[bodyStart].isNewline {
                bodyStart = text.index(after: bodyStart)
            }
            var cursor = bodyStart

            // 1. Scan primary handle characters (ASCII handle chars + Unicode letters/digits, incl. 1-char CJK like `@途`).
            while cursor < text.endIndex, isMentionBodyCharacter(text[cursor]) {
                cursor = text.index(after: cursor)
            }

            guard cursor > bodyStart else {
                index = text.index(after: atIndex)
                continue
            }

            // 2. Optionally include a single balanced, directly attached suffix like `(linglingz)` or `（设计）`.
            if let suffixEnd = scanBalancedParenthesizedSuffix(in: text, from: cursor) {
                cursor = suffixEnd
            }

            // 3. Strip trailing punctuation (e.g. `@Alvin.Wang.` / `@Alvin.Wang，` / `@Alvin.Wang:`).
            var endIndex = cursor
            while endIndex > bodyStart {
                let prevIndex = text.index(before: endIndex)
                if trailingMentionPunctuation.contains(text[prevIndex]) {
                    endIndex = prevIndex
                } else {
                    break
                }
            }

            guard endIndex > bodyStart else {
                index = text.index(after: atIndex)
                continue
            }

            let handle = text[bodyStart..<endIndex]

            // 4. Require at least one letter or digit (reject bare `@-`, `@_`, `@--`).
            guard handle.contains(where: isMentionLetterOrDigit) else {
                index = text.index(after: atIndex)
                continue
            }

            // 5. Exclude generic broadcast tags (case-insensitive).
            let normalized = handle.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            guard !excludedBroadcastMentions.contains(normalized) else {
                index = text.index(after: atIndex)
                continue
            }

            let mentionRange = atIndex..<endIndex

            // 6. Skip mentions overlapping ranges owned by quote-sender prefixes (e.g. `蓝剑波@公钥重庆`).
            if excludedRanges.contains(where: { mentionRange.overlaps($0) }) {
                index = text.index(after: atIndex)
                continue
            }

            results.append(
                ChatTextMatch(
                    kind: .chatMentions,
                    range: mentionRange,
                    match: String(text[mentionRange])
                )
            )
            previousMentionEnd = endIndex
            index = endIndex
        }
    }

    // MARK: - Private Helpers (Mentions)

    private static func isMentionStart(in text: String, at index: String.Index) -> Bool {
        if text[index].isChatMentionMarker { return true }
        // Vision sometimes reads the first @ in a Chinese mention pair as a list bullet.
        guard text[index] == "◎" else { return false }
        let name = text[text.index(after: index)...].prefix { !$0.isASCII && $0.isLetter }
        return !name.isEmpty && name.endIndex < text.endIndex && text[name.endIndex].isChatMentionMarker
    }

    private static func scanBalancedParenthesizedSuffix(
        in text: String,
        from start: String.Index
    ) -> String.Index? {
        guard start < text.endIndex else { return nil }

        let openChar = text[start]
        let expectedClose: Character
        if openChar == "(" {
            expectedClose = ")"
        } else if openChar == "（" {
            expectedClose = "）"
        } else {
            return nil
        }

        var cursor = text.index(after: start)
        var innerCount = 0

        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == expectedClose {
                guard innerCount > 0 else { return nil }
                return text.index(after: cursor)
            }
            guard innerCount < maxMentionParenSuffixLength, isMentionBodyCharacter(ch) else {
                return nil
            }
            innerCount += 1
            cursor = text.index(after: cursor)
        }

        return nil
    }

    private static func isEmailLocalPartCharacter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return false
        }
        let value = (0xFF01...0xFF5E).contains(scalar.value) ? scalar.value - 0xFEE0 : scalar.value
        switch value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x25, 0x2B, 0x2D:
            return true
        default:
            return false
        }
    }

    private static func isMentionBodyCharacter(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            if scalar.isASCII {
                switch scalar.value {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x2E, 0x2D:
                    continue
                default:
                    return false
                }
            }
            let props = scalar.properties
            if props.isAlphabetic || props.numericType == .decimal || props.isGraphemeExtend {
                continue
            }
            return false
        }
        return true
    }

    private static func isMentionLetterOrDigit(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            let props = scalar.properties
            return props.isAlphabetic || props.numericType == .decimal
        }
    }

    // MARK: - Private Helpers (Quote Senders)

    private static func matchQuoteSender(
        in text: String,
        lineRange: Range<String.Index>
    ) -> Range<String.Index>? {
        var start = lineRange.lowerBound
        let end = lineRange.upperBound

        while start < end {
            let ch = text[start]
            if ch.isWhitespace || quoteBarPrefixCharacters.contains(ch) {
                start = text.index(after: start)
            } else {
                break
            }
        }

        guard start < end, !isMentionStart(in: text, at: start) else { return nil }

        guard let colonIndex = findQuoteDelimiter(in: text, from: start, end: end) else {
            return nil
        }

        let isFullWidthColon = (text[colonIndex] == "：")
        let afterColon = text.index(after: colonIndex)

        if !isFullWidthColon, text[afterColon...].hasPrefix("//") {
            return nil
        }

        if !isFullWidthColon, afterColon < end {
            let nextChar = text[afterColon]
            let isAllowedFollower = nextChar.isWhitespace || nextChar == "@" || !nextChar.isASCII
            if !isAllowedFollower {
                return nil
            }
        }

        var senderEnd = colonIndex
        while senderEnd > start {
            let prev = text.index(before: senderEnd)
            if text[prev].isWhitespace {
                senderEnd = prev
            } else {
                break
            }
        }

        guard start < senderEnd else { return nil }

        let sender = String(text[start..<senderEnd])
        guard !sender.isEmpty, sender.count <= maxQuoteSenderLength else {
            return nil
        }

        if isNumericOrTimestamp(sender) {
            return nil
        }

        if isExcludedQuoteLabel(sender) {
            return nil
        }

        if sender.contains(where: { forbiddenSenderCharacters.contains($0) }) || sender.contains("://") {
            return nil
        }

        if sender.contains("@") {
            if isChatEmailAddress(sender) {
                return nil
            }
            return start..<senderEnd
        }

        return start..<senderEnd
    }

    private static func findQuoteDelimiter(
        in text: String,
        from start: String.Index,
        end: String.Index
    ) -> String.Index? {
        var idx = start
        var charCount = 0
        let maxScanLength = maxQuoteSenderLength + 4

        while idx < end && charCount <= maxScanLength {
            let ch = text[idx]
            if ch == "：" {
                return idx
            }
            if ch == ":" {
                let nextIdx = text.index(after: idx)
                let prevIsDigit = (idx > start) && text[text.index(before: idx)].isChatASCIIDigit
                let nextIsDigit = (nextIdx < end) && text[nextIdx].isChatASCIIDigit
                if !(prevIsDigit && nextIsDigit) {
                    return idx
                }
            }
            idx = text.index(after: idx)
            charCount += 1
        }

        return nil
    }

    private static func isExcludedQuoteLabel(_ sender: String) -> Bool {
        let normalized = sender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if excludedQuoteLabels.contains(normalized) {
            return true
        }

        if let lastToken = normalized
            .split(whereSeparator: { $0.isWhitespace || $0 == "》" || $0 == "]" || $0 == "】" || $0 == ")" || $0 == "）" })
            .last
        {
            if excludedQuoteLabels.contains(String(lastToken)) {
                return true
            }
        }

        return false
    }

    private static func isNumericOrTimestamp(_ sender: String) -> Bool {
        var hasDigit = false
        for ch in sender {
            if ch.isWhitespace { continue }
            if ch.isChatASCIIDigit {
                hasDigit = true
                continue
            }
            if ch == ":" || ch == "." || ch == "/" || ch == "-" {
                continue
            }
            return false
        }
        return hasDigit
    }

    private static func isChatEmailAddress(_ value: String) -> Bool {
        let fullRange = NSRange(value.startIndex..<value.endIndex, in: value)
        return chatEmailRegex.firstMatch(in: value, options: [], range: fullRange) != nil
    }

    private static func findChatLineEnd(in text: String, from start: String.Index) -> String.Index {
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                return idx
            }
            idx = text.index(after: idx)
        }
        return text.endIndex
    }

    private static func advancePastChatLineBreak(in text: String, from lineEnd: String.Index) -> String.Index {
        guard lineEnd < text.endIndex else { return text.endIndex }
        return text.index(after: lineEnd)
    }
}

private extension Character {
    var isChatMentionMarker: Bool {
        self == "@" || self == "＠" || self == "﹫"
    }

    var isChatASCIIDigit: Bool {
        guard let scalar = unicodeScalars.first, unicodeScalars.count == 1 else { return false }
        return scalar.value >= 0x30 && scalar.value <= 0x39
    }
}
