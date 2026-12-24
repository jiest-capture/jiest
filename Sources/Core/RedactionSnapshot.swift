import CoreGraphics
import Foundation

/// Scan the oriented, cropped canvas. Only the extension margins need conversion back to document space.
struct RedactionSnapshot: Sendable {
    let image: CGImage
    let origin: CGPoint

    init(document: ScreenshotDocument, renderer: any CanvasRendering) throws {
        let insets = renderer.computeExtendedCanvasInsets(for: document)
        let scale = document.scaleFactor
        origin = CGPoint(x: (insets.left * scale).rounded(), y: (insets.top * scale).rounded())
        if document.annotations.isEmpty, document.cropRect == nil,
           document.rotation == .deg0, insets == .zero {
            image = document.baseImage
        } else {
            image = try renderer.renderDocument(document, includeBackdrop: false, downscaleTo1x: false)
        }
    }

    static func renderMasks(
        _ regions: [SensitiveRegion], on original: ScreenshotDocument,
        config: AutoRedactionConfig, renderer: any CanvasRendering
    ) throws -> (document: ScreenshotDocument, image: CGImage) {
        var doc = original
        let firstZ = (doc.annotations.map(\.zIndex).max() ?? -1) + 1
        for (index, region) in regions.enumerated() {
            doc.annotations.append(region.concealAnnotation(config: config, zIndex: firstZ + index))
        }
        let image = try renderer.renderDocument(doc, includeBackdrop: false, downscaleTo1x: false)
        return (doc, image)
    }

    func detect(
        using ocr: any OCRServicing,
        preferences: AppPreferences,
        customPayload: RedactionRulesPayload = .empty
    ) async throws -> [SensitiveRegion] {
        let patterns = customPayload.customRedactionRules
            .filter(\.isEnabled)
            .map(\.effectivePattern)
            .filter { !$0.isEmpty }
        for pattern in patterns {
            _ = try NSRegularExpression(pattern: pattern)
        }
        let regions = try await ocr.detectSensitiveRegions(
            in: image, config: preferences.autoRedactionConfig, primaryLanguage: preferences.primaryOCRLanguage,
            customRegexPatterns: patterns, customKeywords: customPayload.customSensitiveKeywords
        )
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        return try regions.map { region in
            let rect = region.imageBoundingBox.standardized.integral.intersection(bounds)
            guard !rect.isEmpty else { throw JiestError.imageProcessingFailed(L10n.tr("redact.output_changed")) }
            return SensitiveRegion(
                id: region.id, kind: region.kind,
                imageBoundingBox: rect.offsetBy(dx: -origin.x, dy: -origin.y),
                matchedPreview: region.matchedPreview, confidence: region.confidence
            )
        }
    }
}

extension SensitiveRegion {
    func concealAnnotation(config: AutoRedactionConfig, style: AnnotationStyle = .init(), zIndex: Int) -> Annotation {
        var style = style
        // Detection already supplied the text bounds. A second OCR pass could miss them.
        let mode: ConcealMode = switch config.concealMode {
        case .blurText: .blur
        case .eraseText: .erase
        default: config.concealMode
        }
        style.concealMode = mode
        style.concealIntensity = config.concealIntensity
        if config.concealMode == .mosaic {
            style.mosaicGranularity = min(max(config.concealIntensity * 5, 4), 48)
        }
        return Annotation(
            kind: .conceal(rect: imageBoundingBox, mode: mode, shape: .rectangle, textBoxes: nil),
            style: style, zIndex: zIndex
        )
    }
}
