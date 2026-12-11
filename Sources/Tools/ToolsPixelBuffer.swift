import CoreGraphics
import Foundation

/// Single 8-bit RGBA pixel in sRGB space used by `Sources/Tools/`.
struct ToolsRGBA8Pixel: Sendable, Equatable {
    var r: UInt8
    var g: UInt8
    var b: UInt8
    var a: UInt8

    static let clear = ToolsRGBA8Pixel(r: 0, g: 0, b: 0, a: 0)

    /// Converts a premultiplied RGBA8 pixel to straight (unpremultiplied) RGBA8 components.
    var unpremultiplied: ToolsRGBA8Pixel {
        if a == 255 { return self }
        if a == 0 { return .clear }
        let af = Double(a) / 255.0
        let ur = UInt8(min(255.0, max(0.0, (Double(r) / af).rounded())))
        let ug = UInt8(min(255.0, max(0.0, (Double(g) / af).rounded())))
        let ub = UInt8(min(255.0, max(0.0, (Double(b) / af).rounded())))
        return ToolsRGBA8Pixel(r: ur, g: ug, b: ub, a: a)
    }

    /// Converts a premultiplied RGBA8 pixel to `BSColor` (straight sRGB).
    var bsColorFromPremultiplied: BSColor {
        let u = unpremultiplied
        return BSColor(r8: u.r, g8: u.g, b8: u.b, a8: u.a)
    }

    /// Perceptual redmean color distance normalized to roughly 0...255 scale.
    static func perceptualDistance(_ lhs: ToolsRGBA8Pixel, _ rhs: ToolsRGBA8Pixel) -> Double {
        let rMean = 0.5 * (Double(lhs.r) + Double(rhs.r))
        let dr = Double(lhs.r) - Double(rhs.r)
        let dg = Double(lhs.g) - Double(rhs.g)
        let db = Double(lhs.b) - Double(rhs.b)
        let da = Double(lhs.a) - Double(rhs.a)
        let weightR = 2.0 + rMean / 256.0
        let weightG = 4.0
        let weightB = 2.0 + (255.0 - rMean) / 256.0
        let weightA = 3.0
        return sqrt((weightR * dr * dr + weightG * dg * dg + weightB * db * db + weightA * da * da) / 9.0)
    }
}

/// Safe, `Sendable`, top-left origin sRGB RGBA8 premultiplied pixel buffer for image processing and color analysis.
struct ToolsPixelBuffer: Sendable {
    let width: Int
    let height: Int
    var bytes: [UInt8]

    var bytesPerRow: Int { width * 4 }

    static let sRGBColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let bitmapInfo: UInt32 = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    /// Renders `cgImage` into a normalized sRGB RGBA8 premultiplied buffer (row 0 = top of image).
    init?(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }

        var data = [UInt8](repeating: 0, count: w * h * 4)
        let rendered: Bool = data.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: baseAddress,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: Self.sRGBColorSpace,
                    bitmapInfo: Self.bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard rendered else { return nil }
        self.width = w
        self.height = h
        self.bytes = data
    }

    /// Fast cropped extraction of a top-left pixel sub-rectangle without decoding the entire image.
    init?(cgImage: CGImage, croppedTo topLeftRect: CGRect) {
        let fullBounds = CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height)
        let clamped = topLeftRect.standardized.integral.intersection(fullBounds)
        guard !clamped.isEmpty, let subImage = cgImage.cropping(to: clamped) else {
            return nil
        }
        self.init(cgImage: subImage)
    }

    @inline(__always)
    func pixel(x: Int, y: Int) -> ToolsRGBA8Pixel {
        let idx = (y * width + x) * 4
        return ToolsRGBA8Pixel(r: bytes[idx], g: bytes[idx + 1], b: bytes[idx + 2], a: bytes[idx + 3])
    }

    @inline(__always)
    mutating func setPixel(x: Int, y: Int, _ pixel: ToolsRGBA8Pixel) {
        let idx = (y * width + x) * 4
        bytes[idx] = pixel.r
        bytes[idx + 1] = pixel.g
        bytes[idx + 2] = pixel.b
        bytes[idx + 3] = pixel.a
    }

    /// Creates an immutable sRGB RGBA8 `CGImage` from this buffer.
    func makeCGImage() -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: Self.sRGBColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// Converts a top-left canonical document rect to CoreGraphics bottom-left coordinate space.
    static func topLeftToBottomLeft(_ rect: CGRect, imageHeight: Int) -> CGRect {
        let std = rect.standardized
        return CGRect(
            x: std.minX,
            y: CGFloat(imageHeight) - std.maxY,
            width: std.width,
            height: std.height
        )
    }
}
