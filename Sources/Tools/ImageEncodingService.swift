import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Multi-format image encoding/decoding service supporting `Auto (PNG/JPEG)`, `PNG`, `JPEG`, `WebP`, `HEIC`,
/// accurate Retina (`144 DPI`) vs 1× (`72 DPI`) metadata, and Base64 Data URIs (`SPEC §11`).
struct MultiFormatImageEncodingService: ImageEncodingServicing {
    private static let nativeWebPEncodingSupported: Bool = {
        let supported = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        return supported.contains(UTType.webP.identifier)
    }()

    private let imageProcessing: any ImageProcessingServicing

    init(imageProcessing: any ImageProcessingServicing) {
        self.imageProcessing = imageProcessing
    }

    func encode(
        _ image: CGImage,
        format: ImageExportFormat,
        quality: Double,
        scaleFactor: CGFloat,
        downscaleTo1x: Bool
    ) throws -> (data: Data, resolvedFormat: ImageExportFormat) {
        let clampedScale = max(scaleFactor, 1.0)
        let workingImage: CGImage
        let outputDPI: Double

        if downscaleTo1x && clampedScale > 1.01 {
            workingImage = try imageProcessing.downscaleTo1x(image, currentScaleFactor: clampedScale)
            outputDPI = 72.0
        } else {
            workingImage = image
            outputDPI = Double(clampedScale) * 72.0
        }

        let resolved: ImageExportFormat
        if format == .autoPngJpeg {
            resolved = imageProcessing.shouldPreferPNG(for: workingImage) ? .png : .jpeg
        } else {
            resolved = format
        }

        let clampedQuality = min(max(quality, 0.0), 1.0)
        let data = try encodeConcrete(
            workingImage,
            format: resolved,
            quality: clampedQuality,
            dpi: outputDPI
        )
        return (data: data, resolvedFormat: resolved)
    }

    func encodeBase64DataURI(
        _ image: CGImage,
        format: ImageExportFormat,
        quality: Double,
        scaleFactor: CGFloat,
        downscaleTo1x: Bool
    ) throws -> String {
        let encoded = try encode(
            image,
            format: format,
            quality: quality,
            scaleFactor: scaleFactor,
            downscaleTo1x: downscaleTo1x
        )
        return "data:\(encoded.resolvedFormat.mimeType);base64,\(encoded.data.base64EncodedString())"
    }

    func decodeImage(from data: Data) throws -> CGImage {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw JiestError.imageDecodingFailed("Could not decode image from \(data.count) bytes.")
        }
        return cgImage
    }

    func decodeImage(from url: URL) throws -> (image: CGImage, scaleFactor: CGFloat) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw JiestError.imageDecodingFailed("Could not decode image at \(url.lastPathComponent).")
        }

        let scale = extractScaleFactor(from: source, fileURL: url)
        return (image: cgImage, scaleFactor: scale)
    }

    // MARK: - Format Encoders

    private func encodeConcrete(
        _ image: CGImage,
        format: ImageExportFormat,
        quality: Double,
        dpi: Double
    ) throws -> Data {
        switch format {
        case .webp:
            // Prefer native ImageIO WebP destination if supported by this macOS release;
            // otherwise encode directly via our pure-Swift RFC 9649 WebP Lossless + EXIF DPI encoder.
            if Self.nativeWebPEncodingSupported,
               let nativeData = try? encodeViaImageIO(image, utType: .webP, quality: quality, dpi: dpi, supportsLossy: true, flattenAlpha: false) {
                return nativeData
            }
            return try WebPLosslessEncoder.encode(image, dpi: dpi)

        case .png, .autoPngJpeg:
            return try encodeViaImageIO(image, utType: .png, quality: 1.0, dpi: dpi, supportsLossy: false, flattenAlpha: false)

        case .jpeg:
            return try encodeViaImageIO(image, utType: .jpeg, quality: quality, dpi: dpi, supportsLossy: true, flattenAlpha: true)

        case .heic:
            let hasTransparency = imageHasTransparentPixels(image)
            return try encodeViaImageIO(image, utType: .heic, quality: quality, dpi: dpi, supportsLossy: true, flattenAlpha: !hasTransparency)

        case .pdf:
            return try encodeSinglePagePDF(image, dpi: dpi)
        }
    }

    private func encodeSinglePagePDF(_ image: CGImage, dpi: Double) throws -> Data {
        let scale = max(1.0, dpi / 72.0)
        let pageWidth = max(1.0, Double(image.width) / scale)
        let pageHeight = max(1.0, Double(image.height) / scale)
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)

        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw JiestError.imageEncodingFailed("Could not allocate PDF graphics context.")
        }
        ctx.beginPDFPage(nil)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: mediaBox)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    private func encodeViaImageIO(
        _ image: CGImage,
        utType: UTType,
        quality: Double,
        dpi: Double,
        supportsLossy: Bool,
        flattenAlpha: Bool
    ) throws -> Data {
        let outputData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outputData, utType.identifier as CFString, 1, nil) else {
            throw JiestError.imageEncodingFailed("Unsupported image destination type: \(utType.identifier)")
        }

        let imageToEncode: CGImage
        if flattenAlpha && imageMayContainAlpha(image) {
            imageToEncode = flattenOntoWhite(image) ?? image
        } else {
            imageToEncode = image
        }

        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFXResolution: dpi,
                kCGImagePropertyTIFFYResolution: dpi,
                kCGImagePropertyTIFFResolutionUnit: 2 // inches
            ]
        ]

        if utType == .jpeg {
            properties[kCGImagePropertyJFIFDictionary] = [
                kCGImagePropertyJFIFXDensity: Int(dpi.rounded()),
                kCGImagePropertyJFIFYDensity: Int(dpi.rounded()),
                kCGImagePropertyJFIFDensityUnit: 1 // dots per inch
            ]
        }

        if supportsLossy {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }

        CGImageDestinationAddImage(dest, imageToEncode, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw JiestError.imageEncodingFailed("CGImageDestinationFinalize failed for \(utType.identifier).")
        }
        return outputData as Data
    }

    private func imageMayContainAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            return true
        }
    }

    private func imageHasTransparentPixels(_ image: CGImage) -> Bool {
        guard imageMayContainAlpha(image), let buf = ToolsPixelBuffer(cgImage: image) else {
            return false
        }
        let stepX = max(1, buf.width / 128)
        let stepY = max(1, buf.height / 128)
        var y = 0
        while y < buf.height {
            var x = 0
            while x < buf.width {
                if buf.pixel(x: x, y: y).a < 255 { return true }
                x += stepX
            }
            y += stepY
        }
        return false
    }

    /// Composites an image with alpha onto an opaque white canvas so JPEG export avoids dark transparent halos.
    private func flattenOntoWhite(_ image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0,
              let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: ToolsPixelBuffer.sRGBColorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return nil
        }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    private func extractScaleFactor(from source: CGImageSource, fileURL: URL) -> CGFloat {
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let dpiW = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue, dpiW > 1.0 {
                let ratio = dpiW / 72.0
                if ratio >= 1.5 {
                    return CGFloat(ratio.rounded())
                }
                return 1.0
            }
            if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
               let xRes = (tiff[kCGImagePropertyTIFFXResolution] as? NSNumber)?.doubleValue, xRes > 1.0 {
                let ratio = xRes / 72.0
                if ratio >= 1.5 {
                    return CGFloat(ratio.rounded())
                }
                return 1.0
            }
        }

        let stem = fileURL.deletingPathExtension().lastPathComponent.lowercased()
        if stem.hasSuffix("@3x") { return 3.0 }
        if stem.hasSuffix("@2x") { return 2.0 }
        return 1.0
    }
}

// MARK: - Scene-Based 1x Override Extensions

public extension ImageEncodingServicing {
    /// Encodes an image with an optional explicit 1x downscale override (`forceDownscaleTo1x`).
    func encode(
        _ image: CGImage,
        format: ImageExportFormat,
        quality: Double,
        scaleFactor: CGFloat,
        downscaleTo1x: Bool,
        forceDownscaleTo1x: Bool?
    ) throws -> (data: Data, resolvedFormat: ImageExportFormat) {
        try encode(
            image,
            format: format,
            quality: quality,
            scaleFactor: scaleFactor,
            downscaleTo1x: forceDownscaleTo1x ?? downscaleTo1x
        )
    }

    /// Encodes a Base64 Data URI with an optional explicit 1x downscale override (`forceDownscaleTo1x`).
    func encodeBase64DataURI(
        _ image: CGImage,
        format: ImageExportFormat,
        quality: Double,
        scaleFactor: CGFloat,
        downscaleTo1x: Bool,
        forceDownscaleTo1x: Bool?
    ) throws -> String {
        try encodeBase64DataURI(
            image,
            format: format,
            quality: quality,
            scaleFactor: scaleFactor,
            downscaleTo1x: forceDownscaleTo1x ?? downscaleTo1x
        )
    }
}
