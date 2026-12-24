import CoreGraphics
import Foundation
import Vision

extension SensitiveEntityScanner {
    private static let barcodeSymbologies: [VNBarcodeSymbology] = [
        .qr,
        .microQR,
        .pdf417,
        .aztec,
        .dataMatrix,
        .code128,
        .code39,
        .ean13,
        .upce
    ]

    private static let oneDimensionalSymbologies: Set<VNBarcodeSymbology> = [
        .code128,
        .code39,
        .ean13,
        .upce
    ]

    private static let sealMaxWorkingDimension: Int = 800
    private static let sealGridCellSize: Int = 4
    private static let sealMinOriginalSize: CGFloat = 36
    private static let sealMaxImageFraction: CGFloat = 0.45
    private static let sealMinAspectRatio: CGFloat = 0.65
    private static let sealMaxAspectRatio: CGFloat = 1.85
    private static let sealMinInkFillRatio: Double = 0.08
    private static let sealMaxInkFillRatio: Double = 0.62
    private static let sealPaddingFraction: CGFloat = 0.08

    static func detectVisualSensitiveRegions(
        in image: CGImage,
        enabledKinds: Set<SensitiveEntityKind>
    ) -> [SensitiveRegion] {
        guard image.width > 0, image.height > 0 else {
            return []
        }

        var regions: [SensitiveRegion] = []

        if enabledKinds.contains(.qrAndBarcode) {
            regions.append(contentsOf: detectBarcodes(in: image))
        }

        if enabledKinds.contains(.officialSeals) {
            regions.append(contentsOf: detectOfficialSeals(in: image))
        }

        return regions
    }

    // MARK: - QR & Barcode Detection

    private static func detectBarcodes(in image: CGImage) -> [SensitiveRegion] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = barcodeSymbologies

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results, !observations.isEmpty else {
            return []
        }

        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        let imageBounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)

        var regions: [SensitiveRegion] = []
        regions.reserveCapacity(observations.count)

        for observation in observations {
            let vb = observation.boundingBox

            let baseX = vb.minX * imageWidth
            let baseY = (1.0 - vb.maxY) * imageHeight
            let baseWidth = vb.width * imageWidth
            let baseHeight = vb.height * imageHeight

            let padX = baseWidth * 0.12
            let padY = baseHeight * 0.12

            let x = baseX - padX
            let y = baseY - padY
            let width = baseWidth + (padX * 2.0)
            var height = baseHeight + (padY * 2.0)

            if oneDimensionalSymbologies.contains(observation.symbology) {
                height += baseHeight * 0.28
            }

            let clamped = CGRect(x: x, y: y, width: width, height: height)
                .intersection(imageBounds)
                .integral

            guard !clamped.isNull, clamped.width >= 8, clamped.height >= 8 else {
                continue
            }

            let preview = maskedBarcodePreview(
                payload: observation.payloadStringValue,
                symbology: observation.symbology
            )

            regions.append(
                SensitiveRegion(
                    kind: .qrAndBarcode,
                    imageBoundingBox: clamped,
                    matchedPreview: preview,
                    confidence: observation.confidence
                )
            )
        }

        return regions
    }

    private static func maskedBarcodePreview(
        payload: String?,
        symbology: VNBarcodeSymbology
    ) -> String {
        guard let raw = payload?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return symbology.rawValue
        }

        let count = raw.count
        if count <= 4 {
            return String(repeating: "*", count: count)
        }
        if count <= 8 {
            return "\(raw.prefix(1))***\(raw.suffix(2))"
        }
        return "\(raw.prefix(2))•••\(raw.suffix(4))"
    }

    // MARK: - Official Seal Detection (Offline CoreGraphics RGBA + HSV)

    private struct PixelBounds {
        var minX: Int
        var minY: Int
        var maxX: Int
        var maxY: Int

        mutating func expand(x: Int, y: Int) {
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }

        mutating func merge(with other: PixelBounds) {
            if other.minX < minX { minX = other.minX }
            if other.minY < minY { minY = other.minY }
            if other.maxX > maxX { maxX = other.maxX }
            if other.maxY > maxY { maxY = other.maxY }
        }
    }

    private static func detectOfficialSeals(in image: CGImage) -> [SensitiveRegion] {
        let origWidth = image.width
        let origHeight = image.height
        let maxDim = max(origWidth, origHeight)

        let scale: Double = maxDim > sealMaxWorkingDimension
            ? Double(sealMaxWorkingDimension) / Double(maxDim)
            : 1.0

        let workWidth = max(1, Int((Double(origWidth) * scale).rounded()))
        let workHeight = max(1, Int((Double(origHeight) * scale).rounded()))
        let bytesPerRow = workWidth * 4
        var rgbaBuffer = [UInt8](repeating: 0, count: bytesPerRow * workHeight)

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered: Bool = rgbaBuffer.withUnsafeMutableBytes { rawPtr in
            guard let baseAddress = rawPtr.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: workWidth,
                      height: workHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }

            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: workWidth, height: workHeight))
            return true
        }

        guard rendered else {
            return []
        }

        let cellSize = sealGridCellSize
        let gridWidth = (workWidth + cellSize - 1) / cellSize
        let gridHeight = (workHeight + cellSize - 1) / cellSize
        let gridCount = gridWidth * gridHeight

        var redMask = [UInt8](repeating: 0, count: workWidth * workHeight)
        var cellOccupied = [UInt8](repeating: 0, count: gridCount)
        var cellBounds = [PixelBounds?](repeating: nil, count: gridCount)

        for y in 0..<workHeight {
            let rowPixelOffset = y * workWidth
            let rowByteOffset = y * bytesPerRow
            let cellRowOffset = (y / cellSize) * gridWidth

            for x in 0..<workWidth {
                let byteIdx = rowByteOffset + (x * 4)
                let r = Int(rgbaBuffer[byteIdx])
                let g = Int(rgbaBuffer[byteIdx + 1])
                let b = Int(rgbaBuffer[byteIdx + 2])

                guard r > g + 45, r > b + 45 else {
                    continue
                }

                let value = Double(r) / 255.0
                guard value >= 0.30 else {
                    continue
                }

                let minC = min(g, b)
                let delta = r - minC
                let saturation = Double(delta) / Double(r)
                guard saturation >= 0.42 else {
                    continue
                }

                var hue = 60.0 * (Double(g - b) / Double(delta))
                if hue < 0.0 {
                    hue += 360.0
                }

                guard hue <= 16.0 || hue >= 340.0 else {
                    continue
                }

                redMask[rowPixelOffset + x] = 1

                let cellIdx = cellRowOffset + (x / cellSize)
                cellOccupied[cellIdx] = 1
                if var existing = cellBounds[cellIdx] {
                    existing.expand(x: x, y: y)
                    cellBounds[cellIdx] = existing
                } else {
                    cellBounds[cellIdx] = PixelBounds(minX: x, minY: y, maxX: x, maxY: y)
                }
            }
        }

        var visited = [UInt8](repeating: 0, count: gridCount)
        var stack: [Int] = []
        stack.reserveCapacity(64)

        let scaleToOrigX = CGFloat(origWidth) / CGFloat(workWidth)
        let scaleToOrigY = CGFloat(origHeight) / CGFloat(workHeight)
        let origBounds = CGRect(x: 0, y: 0, width: origWidth, height: origHeight)
        let maxOrigWidth = CGFloat(origWidth) * sealMaxImageFraction
        let maxOrigHeight = CGFloat(origHeight) * sealMaxImageFraction

        var regions: [SensitiveRegion] = []

        for startIdx in 0..<gridCount {
            guard cellOccupied[startIdx] == 1, visited[startIdx] == 0 else {
                continue
            }

            visited[startIdx] = 1
            stack.append(startIdx)
            guard var compBounds = cellBounds[startIdx] else {
                stack.removeAll(keepingCapacity: true)
                continue
            }

            while let curr = stack.popLast() {
                if let b = cellBounds[curr] {
                    compBounds.merge(with: b)
                }

                let cx = curr % gridWidth
                let cy = curr / gridWidth

                let nyStart = max(0, cy - 1)
                let nyEnd = min(gridHeight - 1, cy + 1)
                let nxStart = max(0, cx - 1)
                let nxEnd = min(gridWidth - 1, cx + 1)

                for ny in nyStart...nyEnd {
                    let rowBase = ny * gridWidth
                    for nx in nxStart...nxEnd {
                        let neighborIdx = rowBase + nx
                        if cellOccupied[neighborIdx] == 1 && visited[neighborIdx] == 0 {
                            visited[neighborIdx] = 1
                            stack.append(neighborIdx)
                        }
                    }
                }
            }

            let boxWorkWidth = compBounds.maxX - compBounds.minX + 1
            let boxWorkHeight = compBounds.maxY - compBounds.minY + 1
            guard boxWorkWidth > 0, boxWorkHeight > 0 else {
                continue
            }

            let origRect = CGRect(
                x: CGFloat(compBounds.minX) * scaleToOrigX,
                y: CGFloat(compBounds.minY) * scaleToOrigY,
                width: CGFloat(boxWorkWidth) * scaleToOrigX,
                height: CGFloat(boxWorkHeight) * scaleToOrigY
            )

            guard origRect.width >= sealMinOriginalSize,
                  origRect.height >= sealMinOriginalSize,
                  origRect.width <= maxOrigWidth,
                  origRect.height <= maxOrigHeight else {
                continue
            }

            let aspectRatio = origRect.width / origRect.height
            guard aspectRatio >= sealMinAspectRatio, aspectRatio <= sealMaxAspectRatio else {
                continue
            }

            var redPixelCount = 0
            for py in compBounds.minY...compBounds.maxY {
                let rowOffset = py * workWidth
                for px in compBounds.minX...compBounds.maxX {
                    if redMask[rowOffset + px] == 1 {
                        redPixelCount += 1
                    }
                }
            }

            let boxArea = Double(boxWorkWidth * boxWorkHeight)
            let inkFillRatio = Double(redPixelCount) / boxArea
            guard inkFillRatio >= sealMinInkFillRatio, inkFillRatio <= sealMaxInkFillRatio else {
                continue
            }

            let padX = origRect.width * sealPaddingFraction
            let padY = origRect.height * sealPaddingFraction
            let paddedRect = origRect
                .insetBy(dx: -padX, dy: -padY)
                .intersection(origBounds)
                .integral

            guard !paddedRect.isNull, paddedRect.width > 0, paddedRect.height > 0 else {
                continue
            }

            regions.append(
                SensitiveRegion(
                    kind: .officialSeals,
                    imageBoundingBox: paddedRect,
                    matchedPreview: "Seal",
                    confidence: 0.85
                )
            )
        }

        return regions
    }
}
