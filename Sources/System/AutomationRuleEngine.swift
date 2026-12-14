import CoreGraphics
import Foundation

/// Evaluates and executes user-configured post-capture automation rules (M3-7).
@MainActor
public final class AutomationRuleEngine {
    private let rulesFileURL: URL
    public private(set) var rules: [CaptureAutomationRule] = []

    public init(rulesFileURL: URL? = nil) {
        if let rulesFileURL {
            self.rulesFileURL = rulesFileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let dir = appSupport.appendingPathComponent("Jiest", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.rulesFileURL = dir.appendingPathComponent("automation_rules.json")
        }
        loadRules()
    }

    public func loadRules() {
        guard FileManager.default.fileExists(atPath: rulesFileURL.path),
              let data = try? Data(contentsOf: rulesFileURL),
              let decoded = try? JSONDecoder().decode([CaptureAutomationRule].self, from: data) else {
            return
        }
        self.rules = decoded
    }

    public func saveRules(_ updated: [CaptureAutomationRule]) {
        self.rules = updated
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(updated) {
            try? data.write(to: rulesFileURL, options: .atomic)
        }
    }

    /// Returns all enabled rules matching `metadata` and `pixelSize` in priority order,
    /// honoring `stopProcessingSubsequentRules`.
    public func matchingRules(
        for metadata: CaptureMetadata,
        pixelSize: CGSize
    ) -> [CaptureAutomationRule] {
        var matched: [CaptureAutomationRule] = []
        for rule in rules where rule.isEnabled {
            if rule.condition.matches(metadata: metadata, pixelSize: pixelSize) {
                matched.append(rule)
                if rule.stopProcessingSubsequentRules {
                    break
                }
            }
        }
        return matched
    }

    /// Executes matched rules on a captured image, returning the (possibly auto-redacted) image
    /// and list of executed action descriptions.
    @discardableResult
    public func execute(
        rules matchedRules: [CaptureAutomationRule],
        image: CGImage,
        scaleFactor: CGFloat,
        metadata: CaptureMetadata,
        coordinator: any AppCoordinating
    ) async -> CGImage {
        var workingImage = image
        let prefs = coordinator.preferencesStore.preferences

        for rule in matchedRules {
            for action in rule.actions {
                switch action {
                case .autoRedact:
                    let customPatterns = prefs.customRedactionRules.filter { $0.isEnabled }.map { $0.pattern }
                    if let regions = try? await coordinator.toolsServices.ocr.detectSensitiveRegions(
                        in: workingImage,
                        config: prefs.autoRedactionConfig,
                        primaryLanguage: prefs.primaryOCRLanguage,
                        customRegexPatterns: customPatterns,
                        customKeywords: []
                    ), !regions.isEmpty {
                        let boxes = regions.map { $0.imageBoundingBox }
                        if let redacted = try? coordinator.toolsServices.imageProcessing.applyTextConceal(
                            to: workingImage,
                            textBoxes: boxes,
                            mode: prefs.autoRedactionConfig.concealMode,
                            intensity: prefs.autoRedactionConfig.concealIntensity
                        ) {
                            workingImage = redacted
                        }
                    }

                case .saveToFolder(let path):
                    let expanded = (path as NSString).expandingTildeInPath
                    let folderURL = URL(fileURLWithPath: expanded, isDirectory: true)
                    try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
                    let engine = FilenameTemplateEngine()
                    let ctx = FilenameTemplateEngine.Context(
                        date: metadata.capturedAt,
                        metadata: metadata,
                        pixelSize: CGSize(width: workingImage.width, height: workingImage.height)
                    )
                    let targetURL = engine.makeUniqueFileURL(
                        in: folderURL,
                        template: prefs.filenameTemplate,
                        format: prefs.saveFormat == .autoPngJpeg ? .png : prefs.saveFormat,
                        context: ctx
                    )
                    _ = try? coordinator.saveRenderedImage(workingImage, metadata: metadata, customURL: targetURL)

                case .copyToClipboard:
                    try? coordinator.copyRenderedImage(workingImage, scaleFactor: scaleFactor)

                case .pinToScreen:
                    coordinator.pinImage(workingImage, scaleFactor: scaleFactor, title: metadata.sourceWindowTitle)

                case .uploadToCloud:
                    coordinator.uploadRenderedImage(workingImage, metadata: metadata)

                case .copyOCRText:
                    coordinator.performOCR(on: workingImage, region: nil)
                }
            }
        }

        return workingImage
    }
}
