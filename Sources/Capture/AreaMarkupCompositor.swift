import CoreGraphics
import AppKit
import Foundation

/// Bakes overlay quick-annotations and non-rectangular selection masks into a cropped capture.
enum AreaMarkupCompositor {
    /// Converts area-overlay quick-annotation strokes into editable canvas `Annotation` objects
    /// layered on top of the untouched base screenshot in canonical top-left pixel coordinates.
    static func makeAnnotations(
        from strokes: [AreaOverlayAnnotationStroke],
        imagePixelSize: CGSize,
        selectionPointSize: CGSize
    ) -> [Annotation] {
        guard !strokes.isEmpty, imagePixelSize.width > 1, imagePixelSize.height > 1 else { return [] }
        let scaleX = imagePixelSize.width / max(selectionPointSize.width, 1)
        let scaleY = imagePixelSize.height / max(selectionPointSize.height, 1)
        let avgScale = max(scaleX, scaleY)

        return strokes.enumerated().map { index, stroke in
            let start = CGPoint(x: stroke.start.x * scaleX, y: stroke.start.y * scaleY)
            let end = CGPoint(x: stroke.end.x * scaleX, y: stroke.end.y * scaleY)
            let color = BSColor(hex: stroke.colorHex) ?? .annotationRed
            var style = AnnotationStyle(strokeColor: color)
            style.hasShadow = false

            switch stroke.tool {
            case .rectangle:
                let rect = CGRect(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y),
                    width: max(4, abs(end.x - start.x)),
                    height: max(4, abs(end.y - start.y))
                )
                return Annotation(kind: .rectangle(rect: rect), style: style, zIndex: index)
            case .arrow:
                return Annotation(kind: .arrow(start: start, end: end, controlPoint: nil), style: style, zIndex: index)
            case .mosaic:
                let rect = CGRect(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y),
                    width: max(4, abs(end.x - start.x)),
                    height: max(4, abs(end.y - start.y))
                )
                style.concealMode = .mosaic
                style.concealIntensity = 3
                style.mosaicGranularity = 14
                return Annotation(
                    kind: .conceal(rect: rect, mode: .mosaic, shape: .rectangle, textBoxes: nil),
                    style: style,
                    zIndex: index
                )
            case .text:
                let label = stroke.text?.isEmpty == false ? stroke.text! : "Text"
                style.customFontSize = max(13, 15 * avgScale * 0.45)
                return Annotation(
                    kind: .text(origin: start, boxSize: nil, content: label),
                    style: style,
                    zIndex: index
                )
            }
        }
    }

    static func apply(
        to image: CGImage,
        selectionPointSize: CGSize,
        shape: AreaSelectionShape,
        lassoLocalPoints: [CGPoint],
        strokes: [AreaOverlayAnnotationStroke],
        roundedRadiusPoints: CGFloat = 16
    ) throws -> CGImage {
        let width = image.width
        let height = image.height
        guard shape != .rectangle || !strokes.isEmpty else { return image }
        guard shape != .freehandLasso || lassoLocalPoints.count >= 3 else { throw JiestError.invalidCaptureRect }
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }

        let scaleX = CGFloat(width) / max(selectionPointSize.width, 1)
        let scaleY = CGFloat(height) / max(selectionPointSize.height, 1)
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        ctx.draw(image, in: bounds)

        let mosaicPixelRects: [CGRect] = strokes.compactMap { stroke in
            guard stroke.tool == .mosaic else { return nil }
            let start = CGPoint(x: stroke.start.x * scaleX, y: stroke.start.y * scaleY)
            let end = CGPoint(x: stroke.end.x * scaleX, y: stroke.end.y * scaleY)
            let topLeft = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: max(4, abs(end.x - start.x)),
                height: max(4, abs(end.y - start.y))
            )
            return CGRect(
                x: topLeft.minX,
                y: CGFloat(height) - topLeft.maxY,
                width: topLeft.width,
                height: topLeft.height
            )
        }
        if !mosaicPixelRects.isEmpty {
            let pixelated = try mosaicRects(on: image, pixelRects: mosaicPixelRects)
            ctx.clear(bounds)
            ctx.draw(pixelated, in: bounds)
        }

        if shape == .roundedRectangle || (shape == .freehandLasso && lassoLocalPoints.count >= 3) {
            ctx.saveGState()
            let mask = CGMutablePath()
            if shape == .roundedRectangle {
                let radius = min(roundedRadiusPoints * max(scaleX, scaleY), min(bounds.width, bounds.height) / 2)
                mask.addRoundedRect(in: bounds, cornerWidth: radius, cornerHeight: radius)
            } else {
                let first = lassoLocalPoints[0]
                mask.move(to: CGPoint(x: first.x * scaleX, y: CGFloat(height) - first.y * scaleY))
                for point in lassoLocalPoints.dropFirst() {
                    mask.addLine(to: CGPoint(x: point.x * scaleX, y: CGFloat(height) - point.y * scaleY))
                }
                mask.closeSubpath()
            }
            guard let painted = ctx.makeImage() else {
                throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
            }
            ctx.clear(bounds)
            ctx.addPath(mask)
            ctx.clip()
            ctx.draw(painted, in: bounds)
            ctx.restoreGState()
        }

        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        for stroke in strokes where stroke.tool != .mosaic {
            draw(stroke, scaleX: scaleX, scaleY: scaleY, in: ctx)
        }
        ctx.restoreGState()
        guard let rendered = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        return rendered
    }

    static func mosaicRects(on image: CGImage, pixelRects: [CGRect], block: Int = 14) throws -> CGImage {
        guard !pixelRects.isEmpty else { return image }
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        let bytesPerRow = ctx.bytesPerRow
        let blockSize = max(4, block)
        for rect in pixelRects {
            let minX = max(0, Int(rect.minX.rounded(.down)))
            let minY = max(0, Int(rect.minY.rounded(.down)))
            let maxX = min(image.width, Int(rect.maxX.rounded(.up)))
            let maxY = min(image.height, Int(rect.maxY.rounded(.up)))
            guard maxX > minX, maxY > minY else { continue }
            var y = minY
            while y < maxY {
                var x = minX
                while x < maxX {
                    let x1 = min(maxX, x + blockSize)
                    let y1 = min(maxY, y + blockSize)
                    var r = 0
                    var g = 0
                    var b = 0
                    var n = 0
                    var sy = y
                    while sy < y1 {
                        var sx = x
                        let row = sy * bytesPerRow
                        while sx < x1 {
                            let o = row + sx * 4
                            r += Int(pixels[o])
                            g += Int(pixels[o + 1])
                            b += Int(pixels[o + 2])
                            n += 1
                            sx += 1
                        }
                        sy += 1
                    }
                    if n > 0 {
                        let cr = UInt8(r / n)
                        let cg = UInt8(g / n)
                        let cb = UInt8(b / n)
                        var fy = y
                        while fy < y1 {
                            var fx = x
                            let row = fy * bytesPerRow
                            while fx < x1 {
                                let o = row + fx * 4
                                pixels[o] = cr
                                pixels[o + 1] = cg
                                pixels[o + 2] = cb
                                fx += 1
                            }
                            fy += 1
                        }
                    }
                    x += blockSize
                }
                y += blockSize
            }
        }
        guard let rendered = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_failed"))
        }
        return rendered
    }

    private static func draw(
        _ stroke: AreaOverlayAnnotationStroke,
        scaleX: CGFloat,
        scaleY: CGFloat,
        in ctx: CGContext
    ) {
        let start = CGPoint(x: stroke.start.x * scaleX, y: stroke.start.y * scaleY)
        let end = CGPoint(x: stroke.end.x * scaleX, y: stroke.end.y * scaleY)
        let color = NSColor(hexString: stroke.colorHex)?.cgColor ?? NSColor.systemRed.cgColor
        switch stroke.tool {
        case .rectangle:
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            ctx.setStrokeColor(color)
            ctx.setLineWidth(max(2, 2.5 * max(scaleX, scaleY) * 0.5))
            ctx.stroke(rect)
        case .arrow:
            ctx.setStrokeColor(color)
            ctx.setLineWidth(max(2, 2.5 * max(scaleX, scaleY) * 0.5))
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()
            let angle = atan2(end.y - start.y, end.x - start.x)
            let head = 12 * max(scaleX, scaleY)
            ctx.beginPath()
            ctx.move(to: end)
            ctx.addLine(to: CGPoint(x: end.x - cos(angle - 0.45) * head, y: end.y - sin(angle - 0.45) * head))
            ctx.addLine(to: CGPoint(x: end.x - cos(angle + 0.45) * head, y: end.y - sin(angle + 0.45) * head))
            ctx.closePath()
            ctx.setFillColor(color)
            ctx.fillPath()
        case .mosaic:
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: max(4, abs(end.x - start.x)),
                height: max(4, abs(end.y - start.y))
            )
            // Mosaic is applied in pixel space before the flipped text/vector pass by the caller when possible.
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.08).cgColor)
            ctx.fill(rect)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(1)
            let step = max(6, 10 * max(scaleX, scaleY) * 0.35)
            var x = rect.minX
            while x < rect.maxX {
                ctx.move(to: CGPoint(x: x, y: rect.minY))
                ctx.addLine(to: CGPoint(x: x, y: rect.maxY))
                x += step
            }
            var y = rect.minY
            while y < rect.maxY {
                ctx.move(to: CGPoint(x: rect.minX, y: y))
                ctx.addLine(to: CGPoint(x: rect.maxX, y: y))
                y += step
            }
            ctx.strokePath()
            ctx.restoreGState()
        case .text:
            let label = stroke.text?.isEmpty == false ? stroke.text! : "Text"
            let font = NSFont.systemFont(ofSize: max(13, 15 * max(scaleX, scaleY) * 0.45), weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor(cgColor: color) ?? NSColor.systemRed
            ]
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            (label as NSString).draw(at: start, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

enum CaptureImageTransform {
    static func rotated90Clockwise(_ image: CGImage) -> CGImage? {
        rotate(image, clockwise: true)
    }

    static func rotated90CounterClockwise(_ image: CGImage) -> CGImage? {
        rotate(image, clockwise: false)
    }

    private static func rotate(_ image: CGImage, clockwise: Bool) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil,
            width: height,
            height: width,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        // Quartz uses a bottom-left origin, so clockwise image rotation needs a negative angle.
        if !clockwise {
            ctx.translateBy(x: CGFloat(height), y: 0)
            ctx.rotate(by: .pi / 2)
        } else {
            ctx.translateBy(x: 0, y: CGFloat(width))
            ctx.rotate(by: -.pi / 2)
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}

private extension NSColor {
    convenience init?(hexString: String) {
        var hex = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let value = Int(hex, radix: 16) else { return nil }
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}
