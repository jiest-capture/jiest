import AppIntents
import Foundation

/// Shared runtime bridge allowing macOS Shortcuts (`AppIntents`) to invoke the running `AppCoordinating` instance.
@MainActor
public final class JiestIntentBridge {
    public static let shared = JiestIntentBridge()
    public weak var coordinator: (any AppCoordinating)?
    private init() {}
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
            intent: ToggleCaptureStackIntent(),
            phrases: [
                "Toggle capture stack in \(.applicationName)"
            ],
            shortTitle: "Toggle Capture Stack",
            systemImageName: "square.stack.3d.up"
        )
    }
}
