import CoreGraphics
import Foundation

/// Vision-backed text OCR & QR/barcode recognition service implemented by `tools-eng` in `Sources/Tools/` (SPEC §7).
public protocol OCRServicing: Sendable {
    func recognizeText(
        in image: CGImage,
        regionOfInterest: CGRect?,
        primaryLanguage: String,
        removeLineBreaks: Bool,
        detectQRCodes: Bool
    ) async throws -> OCRResult

    func detectQRCodes(
        in image: CGImage,
        regionOfInterest: CGRect?
    ) async throws -> [QRCodePayload]

    /// Returns all BCP-47 language codes supported by Vision `.accurate` recognition on this macOS release.
    func supportedLanguages() -> [String]

    /// Detects sensitive PII/secret/face regions in canonical top-left pixel coordinates for one-click Auto-Redaction.
    func detectSensitiveRegions(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String
    ) async throws -> [SensitiveRegion]

    func detectSensitiveRegions(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String,
        customRegexPatterns: [String],
        customKeywords: [String]
    ) async throws -> [SensitiveRegion]

    /// Recognizes text and formats it as Plain Text, Markdown Table, or Indented Code Block (M2-6).
    func recognizeStructuredText(
        in image: CGImage,
        regionOfInterest: CGRect?,
        mode: StructuredOCRMode,
        primaryLanguage: String
    ) async throws -> StructuredOCRResult

    /// Background indexing optimized OCR (auto-language detection, tiling for tall captures, compact LZFSE layout blob).
    func recognizeForIndexing(
        in image: CGImage,
        primaryLanguage: String,
        detectQRCodes: Bool
    ) async throws -> (result: OCRResult, compactLayoutData: Data?)
}

public extension OCRServicing {
    func detectSensitiveRegions(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String
    ) async throws -> [SensitiveRegion] {
        _ = (image, config, primaryLanguage)
        return []
    }

    func detectSensitiveRegions(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String,
        customRegexPatterns: [String],
        customKeywords: [String] = []
    ) async throws -> [SensitiveRegion] {
        _ = (customRegexPatterns, customKeywords)
        return try await detectSensitiveRegions(
            in: image,
            config: config,
            primaryLanguage: primaryLanguage
        )
    }

    func recognizeStructuredText(
        in image: CGImage,
        regionOfInterest: CGRect?,
        mode: StructuredOCRMode,
        primaryLanguage: String
    ) async throws -> StructuredOCRResult {
        let raw = try await recognizeText(
            in: image,
            regionOfInterest: regionOfInterest,
            primaryLanguage: primaryLanguage,
            removeLineBreaks: false,
            detectQRCodes: false
        )
        return StructuredOCRResult(mode: mode, formattedText: raw.fullText, rawResult: raw)
    }

    func recognizeForIndexing(
        in image: CGImage,
        primaryLanguage: String,
        detectQRCodes: Bool
    ) async throws -> (result: OCRResult, compactLayoutData: Data?) {
        let result = try await recognizeText(
            in: image,
            regionOfInterest: nil,
            primaryLanguage: primaryLanguage,
            removeLineBreaks: false,
            detectQRCodes: detectQRCodes
        )
        return (result, nil)
    }
}

/// Image manipulation, conceal/inpainting, edge-detection, color sampling, and Compare GIF generator implemented by `tools-eng` in `Sources/Tools/` (SPEC §3, §5, §6, §11).
public protocol ImageProcessingServicing: Sendable {
    // MARK: - Conceal / Redaction (Blur, Mosaic, Blur Text, Smart Erase, Erase Text)
    func applyBlur(
        to image: CGImage,
        in rect: CGRect,
        shape: AnnotationShape,
        intensity: Int
    ) throws -> CGImage

    func applyMosaic(
        to image: CGImage,
        in rect: CGRect,
        shape: AnnotationShape,
        granularity: Int
    ) throws -> CGImage

    func applySmartErase(
        to image: CGImage,
        in rect: CGRect,
        shape: AnnotationShape
    ) throws -> CGImage

    func applyTextConceal(
        to image: CGImage,
        textBoxes: [CGRect],
        mode: ConcealMode,
        intensity: Int
    ) throws -> CGImage

    // MARK: - Geometric Transforms
    func crop(_ image: CGImage, to rect: CGRect) throws -> CGImage
    func resize(_ image: CGImage, spec: CanvasResizeSpec) throws -> CGImage
    func downscaleTo1x(_ image: CGImage, currentScaleFactor: CGFloat) throws -> CGImage
    func rotate90(_ image: CGImage, clockwise: Bool) throws -> CGImage

    /// Detects uniform outer border to trim for Backdrop Auto-Crop (SPEC §6.1).
    func detectAutoCropRect(in image: CGImage) -> CGRect?

    /// Detects UI element edges around a point in image pixel coordinates for Screen Pixel Ruler (SPEC §3.1).
    func detectElementBounds(around point: CGPoint, in image: CGImage) -> CGRect?

    // MARK: - Color Inspection Helpers (SPEC §3.2)
    func samplePixelColor(at point: CGPoint, in image: CGImage) -> BSColor?
    /// Samples darkest / most-contrasting foreground text color in a neighborhood (default 20px, `Shift+Tab`).
    func sampleDarkestTextColor(around point: CGPoint, radius: Int, in image: CGImage) -> BSColor?
    /// Computes mean color inside a selection rect (`C` shortcut).
    func sampleAverageColor(in rect: CGRect, of image: CGImage) -> BSColor?

    // MARK: - Animated Compare GIF (SPEC §5 #13)
    func createCompareGIF(
        baseImage: CGImage,
        overlayImage: CGImage,
        overlayRect: CGRect,
        frameDelaySeconds: Double
    ) throws -> Data

    /// Heuristic for `Auto (PNG/JPEG)` format selection (SPEC §11.2).
    func shouldPreferPNG(for image: CGImage) -> Bool

    /// Extracts the foreground subject with a transparent alpha channel using Vision Subject Lift (M2-6).
    func extractForegroundSubject(from image: CGImage) async throws -> CGImage
}

public extension ImageProcessingServicing {
    func applyMosaic(
        to image: CGImage,
        in rect: CGRect,
        shape: AnnotationShape,
        granularity: Int
    ) throws -> CGImage {
        try applyBlur(
            to: image,
            in: rect,
            shape: shape,
            intensity: max(1, min(9, granularity / 5))
        )
    }

    func extractForegroundSubject(from image: CGImage) async throws -> CGImage {
        image
    }
}

/// Multi-format image encoding/decoding (`Auto PNG/JPEG`, `PNG`, `JPEG`, `WebP`, `HEIC`, `Base64`) implemented by `tools-eng` in `Sources/Tools/` (SPEC §11).
public protocol ImageEncodingServicing: Sendable {
    /// Encodes image and returns both bytes and the resolved concrete format (e.g., `.png` or `.jpeg` when `.autoPngJpeg` is requested).
    func encode(
        _ image: CGImage,
        format: ImageExportFormat,
        quality: Double,
        scaleFactor: CGFloat,
        downscaleTo1x: Bool
    ) throws -> (data: Data, resolvedFormat: ImageExportFormat)

    func encodeBase64DataURI(
        _ image: CGImage,
        format: ImageExportFormat,
        quality: Double,
        scaleFactor: CGFloat,
        downscaleTo1x: Bool
    ) throws -> String

    func decodeImage(from data: Data) throws -> CGImage
    func decodeImage(from url: URL) throws -> (image: CGImage, scaleFactor: CGFloat)
}

/// Dependency container returned by `ToolsModule.makeServices(...)` in `Sources/Tools/`.
@MainActor
public struct ToolsModuleServices {
    public let ocr: any OCRServicing
    public let imageProcessing: any ImageProcessingServicing
    public let imageEncoding: any ImageEncodingServicing

    public init(
        ocr: any OCRServicing,
        imageProcessing: any ImageProcessingServicing,
        imageEncoding: any ImageEncodingServicing
    ) {
        self.ocr = ocr
        self.imageProcessing = imageProcessing
        self.imageEncoding = imageEncoding
    }
}
