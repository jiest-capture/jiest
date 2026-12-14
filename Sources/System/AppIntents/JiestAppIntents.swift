import AppIntents
import Foundation

/// Shared runtime bridge allowing macOS Shortcuts (`AppIntents`) to invoke the running `AppCoordinating` instance.
@MainActor
public final class JiestIntentBridge {
    public static let shared = JiestIntentBridge()
    public weak var coordinator: (any AppCoordinating)?
    private init() {}
}

// MARK: - Library Screenshot Entity & Query

public struct ScreenshotEntity: AppEntity, Sendable {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Screenshot")
    public static let defaultQuery = ScreenshotEntityQuery()

    public let id: String
    public let filename: String
    public let filePath: String
    public let sourceAppName: String?
    public let ocrPreview: String?
    public let autoTags: [String]
    public let capturedAt: Date
    public let isFavorite: Bool

    public var displayRepresentation: DisplayRepresentation {
        let subtitleText = ocrPreview?.prefix(80).description ?? sourceAppName ?? filePath
        return DisplayRepresentation(
            title: "\(filename)",
            subtitle: "\(subtitleText)"
        )
    }

    public init(from entry: CaptureHistoryEntry) {
        self.id = entry.fileURL.standardizedFileURL.path
        self.filename = entry.fileURL.lastPathComponent
        self.filePath = entry.fileURL.standardizedFileURL.path
        self.sourceAppName = entry.sourceAppName
        self.ocrPreview = entry.ocrPreviewText
        self.autoTags = entry.autoTags
        self.capturedAt = entry.capturedAt
        self.isFavorite = entry.isFavorite
    }
}

public struct ScreenshotEntityQuery: EntityStringQuery, Sendable {
    public init() {}

    public func entities(for identifiers: [String]) async throws -> [ScreenshotEntity] {
        guard !identifiers.isEmpty else { return [] }
        guard let library = await MainActor.run(body: { () -> (any CaptureLibraryServicing)? in
            JiestIntentBridge.shared.coordinator?.systemServices.library
        }) else {
            return []
        }

        let entries = await library.fetchEntries(forPaths: identifiers)
        return entries.map(ScreenshotEntity.init(from:))
    }

    public func entities(matching string: String) async throws -> [ScreenshotEntity] {
        guard let (library, folderURL) = await MainActor.run(body: { () -> ((any CaptureLibraryServicing), URL)? in
            guard let coordinator = JiestIntentBridge.shared.coordinator else { return nil }
            let path = (coordinator.preferencesStore.preferences.saveFolderPath as NSString).expandingTildeInPath
            return (coordinator.systemServices.library, URL(fileURLWithPath: path))
        }) else {
            return []
        }

        let parsed = SearchQueryParser.parse(string)
        let entries = await library.searchEntries(in: folderURL, query: parsed)
        return entries.prefix(20).map(ScreenshotEntity.init(from:))
    }

    public func suggestedEntities() async throws -> [ScreenshotEntity] {
        try await entities(matching: "")
    }
}

public struct SearchScreenshotsIntent: AppIntent {
    public static let title: LocalizedStringResource = "Search Screenshots in Jiest"
    public static let description = IntentDescription("Searches Jiest's local AI screenshot library by OCR text, app name, or tags.")
    public static let openAppWhenRun: Bool = false

    @Parameter(title: "Query")
    public var query: String

    public init() {
        self.query = ""
    }

    public init(query: String) {
        self.query = query
    }

    public func perform() async throws -> some IntentResult & ReturnsValue<[ScreenshotEntity]> {
        let matches = try await ScreenshotEntityQuery().entities(matching: query)
        return .result(value: matches)
    }
}

public struct CaptureAreaIntent: AppIntent {
    public static let title: LocalizedStringResource = "Capture Area with Jiest"
    public static let description = IntentDescription("Starts an interactive area screenshot in Jiest.")
    public static let openAppWhenRun: Bool = true

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        JiestIntentBridge.shared.coordinator?.triggerCapture(.area, overridePostActions: nil)
        return .result()
    }
}

public struct CaptureFullscreenIntent: AppIntent {
    public static let title: LocalizedStringResource = "Capture Fullscreen with Jiest"
    public static let description = IntentDescription("Captures the active display in Jiest.")
    public static let openAppWhenRun: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        JiestIntentBridge.shared.coordinator?.triggerCapture(.fullscreen, overridePostActions: nil)
        return .result()
    }
}

public struct OCRClipboardIntent: AppIntent {
    public static let title: LocalizedStringResource = "OCR Clipboard Image"
    public static let description = IntentDescription("Recognizes text from the current clipboard image using Jiest's on-device Vision OCR.")
    public static let openAppWhenRun: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let coordinator = JiestIntentBridge.shared.coordinator,
              let clip = coordinator.systemServices.exportClipboard.readImageFromClipboard() else {
            return .result(value: "")
        }
        let prefs = coordinator.preferencesStore.preferences
        let result = try await coordinator.toolsServices.ocr.recognizeText(
            in: clip.image,
            regionOfInterest: nil,
            primaryLanguage: prefs.primaryOCRLanguage,
            removeLineBreaks: prefs.ocrRemoveLineBreaks,
            detectQRCodes: true
        )
        if !result.fullText.isEmpty {
            coordinator.systemServices.exportClipboard.copyTextToClipboard(result.fullText)
        }
        return .result(value: result.fullText)
    }
}

public struct ToggleCaptureStackIntent: AppIntent {
    public static let title: LocalizedStringResource = "Toggle Capture Stack Mode"
    public static let description = IntentDescription("Starts or finishes Jiest's transactional Capture Stack mode.")
    public static let openAppWhenRun: Bool = false

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        JiestIntentBridge.shared.coordinator?.toggleCaptureStackTransaction()
        return .result()
    }
}

public struct JiestAppShortcutsProvider: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CaptureAreaIntent(),
            phrases: [
                "Capture area with \(.applicationName)",
                "Take a screenshot with \(.applicationName)"
            ],
            shortTitle: "Capture Area",
            systemImageName: "viewfinder"
        )
        AppShortcut(
            intent: CaptureFullscreenIntent(),
            phrases: [
                "Capture fullscreen with \(.applicationName)"
            ],
            shortTitle: "Capture Fullscreen",
            systemImageName: "macwindow"
        )
        AppShortcut(
            intent: OCRClipboardIntent(),
            phrases: [
                "OCR clipboard with \(.applicationName)"
            ],
            shortTitle: "OCR Clipboard",
            systemImageName: "text.viewfinder"
        )
        AppShortcut(
            intent: SearchScreenshotsIntent(),
            phrases: [
                "Search screenshots in \(.applicationName)"
            ],
            shortTitle: "Search Screenshots",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: ToggleCaptureStackIntent(),
            phrases: [
                "Toggle capture stack in \(.applicationName)"
            ],
            shortTitle: "Toggle Capture Stack",
            systemImageName: "square.stack.3d.up"
        )
    }
}
