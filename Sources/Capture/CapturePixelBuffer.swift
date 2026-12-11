import CoreGraphics
import Foundation

/// Immutable, `Sendable` top-left origin sRGB RGBA8 pixel buffer backed by a `[UInt8]` array.
/// Enables fast O(1) pixel reads for Color Picker loupe sampling, Pixel Ruler edge detection,
/// shadow trimming, and scrolling frame comparison without repeatedly creating `CGContext`s.
internal struct CapturePixelBuffer: Sendable {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    /// Tightly packed RGBA8 (non-premultiplied or premultiplied sRGB) bytes, top-left origin.
    let bytes: [UInt8]

    init(width: Int, height: Int, bytesPerRow: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bytes = bytes
    }

    /// Extracts an sRGB RGBA8 top-left origin buffer from a `CGImage`.
    /// Note: `CGContext` with `noneSkipLast` or `premultipliedLast` renders with row 0 at the top
    /// of memory when drawn into `(0, 0, width, height)` in default Quartz coordinates!
    init?(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }

        let bpr = w * 4
        var storage = [UInt8](repeating: 0, count: bpr * h)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let success: Bool = storage.withUnsafeMutableBytes { rawPtr in
            guard let baseAddress = rawPtr.baseAddress,
                  let ctx = CGContext(
                    data: baseAddress,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: bpr,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.setBlendMode(.copy)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }

        guard success else { return nil }
        self.width = w
        self.height = h
        self.bytesPerRow = bpr
        self.bytes = storage
    }

    /// Reads the un-premultiplied sRGB color at physical pixel coordinates `(x, y)` (top-left origin).
    func color(atX x: Int, y: Int) -> BSColor {
        let cx = min(max(0, x), width - 1)
        let cy = min(max(0, y), height - 1)
        let offset = cy * bytesPerRow + cx * 4
        let pr = bytes[offset]
        let pg = bytes[offset + 1]
        let pb = bytes[offset + 2]
        let a = bytes[offset + 3]

        if a == 255 {
            return BSColor(r8: pr, g8: pg, b8: pb, a8: 255)
        } else if a == 0 {
            return BSColor(r8: 0, g8: 0, b8: 0, a8: 0)
        } else {
            let alpha = Double(a) / 255.0
            let r = min(1.0, (Double(pr) / 255.0) / alpha)
            let g = min(1.0, (Double(pg) / 255.0) / alpha)
            let b = min(1.0, (Double(pb) / 255.0) / alpha)
            return BSColor(red: r, green: g, blue: b, alpha: alpha)
        }
    }

    /// Fast raw premultiplied RGBA tuple at `(x, y)` (caller must ensure bounds).
    @inline(__always)
    func rawRGBA(atX x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let offset = y * bytesPerRow + x * 4
        return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
    }

    /// Fast single-pixel sampling directly from a `CGImage` without allocating the full bitmap.
    static func sampleSinglePixel(from image: CGImage, x: Int, y: Int) -> BSColor? {
        guard image.width > 0, image.height > 0 else { return nil }
        let cx = min(max(0, x), image.width - 1)
        let cy = min(max(0, y), image.height - 1)
        guard let pixelImage = image.cropping(to: CGRect(x: cx, y: cy, width: 1, height: 1)),
              let buffer = CapturePixelBuffer(cgImage: pixelImage) else {
            return nil
        }
        return buffer.color(atX: 0, y: 0)
    }

    /// Creates a `CGImage` directly from an RGBA8 premultiplied byte buffer.
    func makeCGImage() -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let data = Data(bytes) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
