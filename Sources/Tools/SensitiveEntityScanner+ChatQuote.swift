import CoreGraphics
import Foundation

extension SensitiveEntityScanner {
    /// Vision often splits a quoted sender from the message and drops the colon.
    static func detectChatQuoteSenders(
        lines: [ChatOCRLine],
        knownNicknames: Set<String>
    ) -> [ChatLayoutMatch] {
        let names = Set(knownNicknames.map { quoteNameKey($0[...]) }.filter {
            (1...32).contains($0.count) && $0.contains(where: \.isLetter)
        })
        guard !names.isEmpty else { return [] }

        let longNames = names.filter { $0.count >= 7 }
        let missingFirst = Set(longNames.map { String($0.dropFirst()) })
        let missingLast = Set(longNames.map { String($0.dropLast()) })
        return lines.enumerated().compactMap { index, line in
            let box = line.pixelBox
            let text = line.text
            let body = text.drop { $0.isWhitespace || "|│┃▎▍▌丨>".contains($0) }
            guard !box.isEmpty, !body.isEmpty else { return nil }

            // Longest first so a multi-word display name wins over its first word.
            for last in body.prefix(32).indices.reversed() {
                let end = text.index(after: last)
                let tail = text[end...]
                guard !text[last].isWhitespace else { continue }
                if let next = tail.first {
                    guard next.isWhitespace || next == ":" || next == "：" ||
                        (text[last].isASCII && !next.isASCII && next.isLetter) ||
                        ("@＠".contains(next) && tail.dropFirst().first?.isASCII == false)
                    else { continue }
                }

                let range = body.startIndex..<end
                let key = quoteNameKey(text[range])
                let exact = names.contains(key)
                let extendLeft = !exact && missingFirst.contains(key)
                let extendRight = !exact && missingLast.contains(key)
                guard exact || extendLeft || extendRight else { continue }
                if tail.allSatisfy(\.isWhitespace) {
                    guard lines.contains(where: { isAdjacentQuoteBody($0, after: box) }) else { continue }
                } else if key.count == 1, !tail.hasPrefix(":"), !tail.hasPrefix("：") {
                    continue
                }

                var rect = proportionalSubBox(for: range, in: text, pixelBox: box)
                // Cover the lost edge glyph even when Vision's box ends before it.
                let extra = box.height * 0.65
                if extendLeft {
                    rect.origin.x -= extra
                    rect.size.width += extra
                }
                if extendRight { rect.size.width += extra }
                return ChatLayoutMatch(
                    pixelBox: rect,
                    preview: String(text[range]),
                    confidence: exact ? 0.92 : 0.82,
                    sourceLineIndex: index,
                    rangeInLine: exact ? range : nil
                )
            }
            return nil
        }
    }

    static func quoteNameKey(_ value: Substring) -> String {
        value.filter { !$0.isWhitespace && !".．·".contains($0) }.lowercased()
    }

    private static func isAdjacentQuoteBody(_ line: ChatOCRLine, after sender: CGRect) -> Bool {
        let box = line.pixelBox
        let height = sender.height
        let gap = box.minX - sender.maxX
        return !box.isEmpty && box.midX > sender.midX && !line.text.isEmpty &&
            abs(box.midY - sender.midY) <= height * 0.45 &&
            (height * 0.55...height * 1.65).contains(box.height) &&
            (-height * 0.25...height * 1.75).contains(gap)
    }
}
