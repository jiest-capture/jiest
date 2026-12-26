import CoreGraphics

extension SensitiveEntityScanner {
    static func clippedChatAvatars(in image: CGImage, detected: [SensitiveRegion]) -> [SensitiveRegion] {
        let boxes = detected.filter { $0.kind == .chatAvatars }.map(\.imageBoundingBox)
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var extra: [SensitiveRegion] = []
        for left in [true, false] {
            let column = boxes.filter { ($0.midX < bounds.midX) == left }.sorted { $0.midX < $1.midX }
            guard column.count >= 2 else { continue }
            let reference = column[column.count / 2]
            let tolerance = reference.width * 0.15
            guard min(reference.width, reference.height) >= 12, column.contains(where: {
                !$0.intersects(reference) && abs($0.midX - reference.midX) < tolerance
                    && abs($0.width - reference.width) < tolerance && abs($0.height - reference.height) < tolerance
            }) else { continue }

            for top in [true, false] {
                let rect = CGRect(x: reference.minX, y: top ? 0 : bounds.height - reference.height,
                                  width: reference.width, height: reference.height).integral.intersection(bounds)
                guard let fragment = chatAvatarFragment(in: image, rect: rect, top: top),
                      !boxes.contains(where: { $0.intersects(fragment) }) else { continue }
                extra.append(SensitiveRegion(kind: .chatAvatars, imageBoundingBox: fragment, confidence: 0.84))
            }
        }
        return extra
    }

    private static func chatAvatarFragment(in image: CGImage, rect: CGRect, top: Bool) -> CGRect? {
        let margin = max(2, (rect.width / 20).rounded())
        let crop = rect.insetBy(dx: -margin, dy: 0)
        guard let patch = ToolsPixelBuffer(cgImage: image, croppedTo: crop) else { return nil }
        let start = Int(min(rect.minX, margin))
        let end = start + Int(rect.width)
        let left = start > 0 ? 0 : patch.width - 1
        let right = end < patch.width ? patch.width - 1 : left
        var first: Int?
        var last = 0
        var widest = 0
        var textured = 0
        // Compare with the same row's gutters so full-width bars disappear.
        for offset in 0..<patch.height {
            let y = top ? offset : patch.height - offset - 1
            let background = patch.pixel(x: left, y: y)
            let center = patch.pixel(x: (start + end) / 2, y: y)
            var filled = 0
            var varied = 0
            if ToolsRGBA8Pixel.perceptualDistance(background, patch.pixel(x: right, y: y)) < 45 {
                for x in start..<end {
                    let pixel = patch.pixel(x: x, y: y)
                    guard ToolsRGBA8Pixel.perceptualDistance(pixel, background) > 40 else { continue }
                    filled += 1
                    if ToolsRGBA8Pixel.perceptualDistance(pixel, center) > 60 { varied += 1 }
                }
            }
            if filled * 2 < end - start {
                if first != nil || offset >= patch.height / 10 { break }
                continue
            }
            if first == nil { first = offset }
            last = offset
            widest = max(widest, filled)
            textured += varied
        }
        guard let first, last - first + 1 >= max(4, patch.height / 12),
              widest * 10 >= (end - start) * 7,
              textured * 20 >= (end - start) * (last - first + 1) else { return nil }
        let outer = first <= 2 ? 0 : first
        let inner = min(patch.height, last + 3)
        return CGRect(x: rect.minX, y: rect.minY + CGFloat(top ? outer : patch.height - inner),
                      width: rect.width, height: CGFloat(inner - outer))
    }
}
