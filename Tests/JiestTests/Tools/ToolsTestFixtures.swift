import CoreGraphics
import CoreImage
import CoreText
import Foundation
@testable import Jiest

/// Deterministic synthetic `CGImage` fixture helpers for `Tests/JiestTests/Tools/`.
enum ToolsTestFixtures {
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let bitmapInfo: UInt32 = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    static func makeContext(width: Int, height: Int) -> CGContext {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGB,
            bitmapInfo: bitmapInfo
        )!
    }

    /// Converts top-left pixel rect to CoreGraphics bottom-left rect.
    static func cgRect(_ topLeft: CGRect, height: Int) -> CGRect {
        CGRect(
            x: topLeft.minX,
            y: CGFloat(height) - topLeft.maxY,
            width: topLeft.width,
            height: topLeft.height
        )
    }

    static func makeSolidImage(width: Int, height: Int, color: BSColor) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        ctx.setBlendMode(.copy)
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    static func makeLinearGradientImage(
        width: Int,
        height: Int,
        from: BSColor,
        to: BSColor,
        horizontal: Bool
    ) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let t: Double
                if horizontal {
                    t = width > 1 ? Double(x) / Double(width - 1) : 0
                } else {
                    t = height > 1 ? Double(y) / Double(height - 1) : 0
                }
                let r = UInt8(((from.red * (1.0 - t) + to.red * t) * 255.0).rounded())
                let g = UInt8(((from.green * (1.0 - t) + to.green * t) * 255.0).rounded())
                let b = UInt8(((from.blue * (1.0 - t) + to.blue * t) * 255.0).rounded())
                let idx = (y * width + x) * 4
                bytes[idx] = r
                bytes[idx + 1] = g
                bytes[idx + 2] = b
                bytes[idx + 3] = 255
            }
        }
        return ToolsPixelBuffer(width: width, height: height, bytes: bytes).makeCGImage()!
    }

    /// Renders crisp CoreText lines at explicit top-left origins onto a background, with optional extra UI rectangles.
    static func makeCoreTextImage(
        width: Int,
        height: Int,
        background: BSColor = .white,
        lines: [(text: String, topLeftOrigin: CGPoint, fontSize: CGFloat, color: BSColor)],
        coloredRects: [(rect: CGRect, color: BSColor)] = []
    ) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        ctx.setFillColor(background.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        for box in coloredRects {
            ctx.setFillColor(box.color.cgColor)
            ctx.fill(cgRect(box.rect, height: height))
        }

        ctx.textMatrix = .identity
        for item in lines {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, item.fontSize, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: item.color.cgColor
            ]
            let attrStr = NSAttributedString(string: item.text, attributes: attrs)
            let ctLine = CTLineCreateWithAttributedString(attrStr)
            let ascent = CTFontGetAscent(font)
            // Baseline in bottom-left CG coords corresponding to `topLeftOrigin.y` as visual top of line.
            let baselineY = CGFloat(height) - item.topLeftOrigin.y - ascent
            ctx.textPosition = CGPoint(x: item.topLeftOrigin.x, y: baselineY)
            CTLineDraw(ctLine, ctx)
        }

        return ctx.makeImage()!
    }

    /// Generates a crisp QR code image with white quiet zone via CoreImage `CIQRCodeGenerator`.
    static func makeQRCodeImage(payload: String, pixelSize: Int = 260) -> CGImage {
        let filter = CIFilter(name: "CIQRCodeGenerator")!
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        let qrCI = filter.outputImage!

        let margin = 24
        let innerSize = max(64, pixelSize - margin * 2)
        let scale = CGFloat(innerSize) / max(qrCI.extent.width, qrCI.extent.height)
        let scaled = qrCI.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let ciCtx = CIContext(options: [.workingColorSpace: sRGB, .outputColorSpace: sRGB])
        let qrCG = ciCtx.createCGImage(scaled, from: scaled.extent)!

        let ctx = makeContext(width: pixelSize, height: pixelSize)
        ctx.setFillColor(BSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        ctx.interpolationQuality = .none
        let drawRect = CGRect(
            x: (pixelSize - qrCG.width) / 2,
            y: (pixelSize - qrCG.height) / 2,
            width: qrCG.width,
            height: qrCG.height
        )
        ctx.draw(qrCG, in: drawRect)
        return ctx.makeImage()!
    }

    /// Deterministic SplitMix64 RGB noise image (photographic/high-entropy fixture).
    static func makeDeterministicNoiseImage(width: Int, height: Int, seed: UInt64 = 0xCAFEBABE) -> CGImage {
        var state = seed
        func nextByte() -> UInt8 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return UInt8((z ^ (z >> 31)) & 0xFF)
        }
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            bytes[i * 4] = nextByte()
            bytes[i * 4 + 1] = nextByte()
            bytes[i * 4 + 2] = nextByte()
            bytes[i * 4 + 3] = 255
        }
        return ToolsPixelBuffer(width: width, height: height, bytes: bytes).makeCGImage()!
    }

    /// Reads an exact pixel in top-left image coordinates as `ToolsRGBA8Pixel`.
    static func pixel(x: Int, y: Int, in image: CGImage) -> ToolsRGBA8Pixel {
        let buf = ToolsPixelBuffer(cgImage: image, croppedTo: CGRect(x: x, y: y, width: 1, height: 1))!
        return buf.pixel(x: 0, y: 0)
    }

    /// Computes RGB standard deviation inside a top-left rect (useful to verify blur intensity / variance drop).
    static func rgbStdDev(in rect: CGRect, of image: CGImage) -> Double {
        let buf = ToolsPixelBuffer(cgImage: image, croppedTo: rect)!
        let count = Double(buf.width * buf.height)
        guard count > 0 else { return 0 }

        var sumR = 0.0, sumG = 0.0, sumB = 0.0
        for y in 0..<buf.height {
            for x in 0..<buf.width {
                let p = buf.pixel(x: x, y: y)
                sumR += Double(p.r)
                sumG += Double(p.g)
                sumB += Double(p.b)
            }
        }
        let mR = sumR / count, mG = sumG / count, mB = sumB / count
        var varSum = 0.0
        for y in 0..<buf.height {
            for x in 0..<buf.width {
                let p = buf.pixel(x: x, y: y)
                let dr = Double(p.r) - mR
                let dg = Double(p.g) - mG
                let db = Double(p.b) - mB
                varSum += (dr * dr + dg * dg + db * db) / 3.0
            }
        }
        return sqrt(varSum / count)
    }

    /// Computes mean absolute channel error (0...255) between two equal-size images inside a top-left rect.
    static func meanAbsoluteError(between lhs: CGImage, and rhs: CGImage, in rect: CGRect) -> Double {
        let b1 = ToolsPixelBuffer(cgImage: lhs, croppedTo: rect)!
        let b2 = ToolsPixelBuffer(cgImage: rhs, croppedTo: rect)!
        let count = min(b1.bytes.count, b2.bytes.count)
        guard count > 0 else { return 0 }
        var total = 0.0
        for i in 0..<count {
            total += abs(Double(b1.bytes[i]) - Double(b2.bytes[i]))
        }
        return total / Double(count)
    }
}
