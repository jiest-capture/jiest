import CoreGraphics
import Foundation

extension SensitiveEntityScanner {
    /// A rounded incoming bubble below a label is evidence even when the avatar is absent.
    static func incomingBubbleCorners(below lines: [ChatOCRLine], in image: CGImage) -> [CGRect] {
        lines.compactMap { line in
            let box = line.pixelBox
            let h = Int(box.height.rounded())
            guard (9...180).contains(h), line.text.count <= 48,
                  box.minX < CGFloat(image.width) * 0.36, box.minX >= CGFloat(h) * 0.6 else { return nil }

            // Inspect only the corner. Message text or an existing mask can obscure the interior.
            let x = Int(box.minX) - h / 2
            let y = Int(box.maxY) - h / 6
            let patch = CGRect(x: x, y: y, width: 5 * h / 2, height: 5 * h / 3)
            guard let pixels = ToolsPixelBuffer(cgImage: image, croppedTo: patch),
                  pixels.width >= 2 * h, pixels.height > h / 2 else { return nil }

            let step = max(1, h / 12)
            let depth = h / 3
            let last = min(h, pixels.height - depth - step - 1)
            guard last >= step else { return nil }
            for top in step...last {
                let fill = pixels.pixel(x: h, y: top)
                let background = pixels.pixel(x: h, y: top - step)
                guard ToolsRGBA8Pixel.perceptualDistance(fill, background) >= 10 else { continue }
                func near(_ x: Int, _ y: Int, _ color: ToolsRGBA8Pixel) -> Bool {
                    ToolsRGBA8Pixel.perceptualDistance(pixels.pixel(x: x, y: y), color) < 5
                }
                guard [h, h * 3 / 2, 2 * h - 1].allSatisfy({
                    near($0, top - step, background) && near($0, top, fill) && near($0, top + step, fill)
                }), near(0, top + depth, background) else { continue }
                guard let edge = (step..<h).first(where: { near($0, top + depth, fill) }),
                      near(edge - step, top + depth, background),
                      near(edge, top + depth + step, fill),
                      near(edge, top, background) else { continue }
                return CGRect(x: x + edge, y: y + top, width: 2 * h - edge, height: depth + step)
            }
            return nil
        }
    }
}
