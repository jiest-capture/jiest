import CoreGraphics
import Foundation

/// Transforms Vision `OCRResult` text blocks into structured Markdown tables or indentation-preserved code blocks (M2-6).
public enum StructuredOCRFormatter {

    public static func format(
        _ result: OCRResult,
        mode: StructuredOCRMode
    ) -> StructuredOCRResult {
        switch mode {
        case .plainText:
            return StructuredOCRResult(
                mode: .plainText,
                formattedText: result.fullText,
                rawResult: result,
                detectedColumns: 1,
                detectedRows: result.fullText.components(separatedBy: .newlines).count
            )

        case .markdownTable:
            return formatAsMarkdownTable(result)

        case .codeBlock:
            return formatAsCodeBlock(result)
        }
    }

    // MARK: - Markdown Table Clustering

    /// Groups OCR blocks into visual rows and clusters column X-positions to emit a clean GFM table.
    private static func formatAsMarkdownTable(_ result: OCRResult) -> StructuredOCRResult {
        let blocks = result.blocks
        guard !blocks.isEmpty else {
            return StructuredOCRResult(mode: .markdownTable, formattedText: "", rawResult: result)
        }

        let visualRows = VisionOCRService.groupAndSortVisualLines(blocks)
        guard !visualRows.isEmpty else {
            return StructuredOCRResult(mode: .markdownTable, formattedText: result.fullText, rawResult: result)
        }

        // Estimate average character width to set an adaptive X-cluster merge threshold.
        let avgHeight = blocks.map(\.imageBoundingBox.height).reduce(0, +) / CGFloat(blocks.count)
        let clusterTolerance = max(16.0, avgHeight * 1.4)

        // Discover column anchor X centers across all blocks.
        var columnCenters: [CGFloat] = []
        let sortedMinXs = blocks.map(\.imageBoundingBox.minX).sorted()
        for x in sortedMinXs {
            if let last = columnCenters.last, abs(x - last) <= clusterTolerance {
                // Keep running average of cluster
                columnCenters[columnCenters.count - 1] = (last + x) * 0.5
            } else {
                columnCenters.append(x)
            }
        }

        let colCount = max(1, columnCenters.count)
        var grid: [[String]] = []
        grid.reserveCapacity(visualRows.count)

        for row in visualRows {
            var cells = Array(repeating: "", count: colCount)
            for block in row {
                let colIdx = nearestColumnIndex(for: block.imageBoundingBox.minX, anchors: columnCenters)
                let escaped = block.text
                    .replacingOccurrences(of: "|", with: "\\|")
                    .replacingOccurrences(of: "\n", with: " ")
                if cells[colIdx].isEmpty {
                    cells[colIdx] = escaped
                } else {
                    cells[colIdx] += " " + escaped
                }
            }
            grid.append(cells)
        }

        // Trim completely empty columns.
        let nonEmptyCols = (0..<colCount).filter { col in
            grid.contains { !$0[col].isEmpty }
        }
        let activeCols = nonEmptyCols.isEmpty ? [0] : nonEmptyCols

        var lines: [String] = []
        for (rowIdx, row) in grid.enumerated() {
            let line = "| " + activeCols.map { row[$0] }.joined(separator: " | ") + " |"
            lines.append(line)
            if rowIdx == 0 {
                let sep = "| " + activeCols.map { _ in "---" }.joined(separator: " | ") + " |"
                lines.append(sep)
            }
        }

        return StructuredOCRResult(
            mode: .markdownTable,
            formattedText: lines.joined(separator: "\n"),
            rawResult: result,
            detectedColumns: activeCols.count,
            detectedRows: grid.count
        )
    }

    private static func nearestColumnIndex(for x: CGFloat, anchors: [CGFloat]) -> Int {
        var bestIdx = 0
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (idx, anchor) in anchors.enumerated() {
            let d = abs(x - anchor)
            if d < bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        return bestIdx
    }

    // MARK: - Indentation-Preserving Code Block

    /// Preserves relative horizontal indentation based on `minX` offset from the leftmost line.
    private static func formatAsCodeBlock(_ result: OCRResult) -> StructuredOCRResult {
        let blocks = result.blocks
        guard !blocks.isEmpty else {
            return StructuredOCRResult(mode: .codeBlock, formattedText: "", rawResult: result)
        }

        let visualRows = VisionOCRService.groupAndSortVisualLines(blocks)
        guard !visualRows.isEmpty else {
            return StructuredOCRResult(mode: .codeBlock, formattedText: "```\n\(result.fullText)\n```", rawResult: result)
        }

        let leftBaseline = visualRows.compactMap { $0.first?.imageBoundingBox.minX }.min() ?? 0
        let charWidths: [CGFloat] = blocks.compactMap { b in
            let len = max(1, b.text.count)
            return b.imageBoundingBox.width / CGFloat(len)
        }
        let approxCharWidth = max(5.0, charWidths.isEmpty ? 8.0 : charWidths.reduce(0, +) / CGFloat(charWidths.count))

        var codeLines: [String] = []
        codeLines.reserveCapacity(visualRows.count)

        for row in visualRows {
            guard let first = row.first else { continue }
            let indentDelta = max(0, first.imageBoundingBox.minX - leftBaseline)
            let rawSpaces = Int((indentDelta / approxCharWidth).rounded())
            // Snap to 2-space indent steps for clean code formatting.
            let snappedSpaces = max(0, min(32, (rawSpaces / 2) * 2))
            let indent = String(repeating: " ", count: snappedSpaces)

            var lineText = first.text
            for i in 1..<row.count {
                let prev = row[i - 1]
                let curr = row[i]
                let gap = max(0, curr.imageBoundingBox.minX - prev.imageBoundingBox.maxX)
                let gapSpaces = max(1, min(8, Int((gap / approxCharWidth).rounded())))
                lineText += String(repeating: " ", count: gapSpaces) + curr.text
            }
            codeLines.append(indent + lineText)
        }

        let fenced = "```\n" + codeLines.joined(separator: "\n") + "\n```"
        return StructuredOCRResult(
            mode: .codeBlock,
            formattedText: fenced,
            rawResult: result,
            detectedColumns: 1,
            detectedRows: codeLines.count
        )
    }
}
