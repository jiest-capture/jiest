import Combine
import Foundation
import os

private struct WeakLibraryHolder: @unchecked Sendable {
    weak var library: CaptureLibraryService?
}

private final class IndexingConfigBridge: @unchecked Sendable {
    private let snapshotLock: OSAllocatedUnfairLock<IndexingConfigSnapshot>
    private let libraryLock = OSAllocatedUnfairLock(initialState: WeakLibraryHolder())
    private var cancellable: AnyCancellable?

    @MainActor
    init(preferencesStore: PreferencesStore) {
        let initial = Self.makeSnapshot(from: preferencesStore.preferences)
        self.snapshotLock = OSAllocatedUnfairLock(initialState: initial)

        self.cancellable = preferencesStore.$preferences
            .dropFirst()
            .sink { [weak self] updated in
                self?.apply(updated)
            }
    }

    func attachLibrary(_ library: CaptureLibraryService) {
        libraryLock.withLock { $0.library = library }
    }

    func snapshot() -> IndexingConfigSnapshot {
        snapshotLock.withLock { $0 }
    }

    private func apply(_ preferences: AppPreferences) {
        let next = Self.makeSnapshot(from: preferences)
        let spotlightTurnedOff = snapshotLock.withLock { current -> Bool in
            let wasEnabled = current.enableCoreSpotlightIndexing
            current = next
            return wasEnabled && !next.enableCoreSpotlightIndexing
        }

        if spotlightTurnedOff, let library = libraryLock.withLock({ $0.library }) {
            Task {
                await library.clearSpotlightIndex()
            }
        }
    }

    private static func makeSnapshot(from preferences: AppPreferences) -> IndexingConfigSnapshot {
        IndexingConfigSnapshot(
            primaryOCRLanguage: preferences.primaryOCRLanguage,
            enableBackgroundOCRIndexing: preferences.enableBackgroundOCRIndexing,
            privacyPolicy: preferences.ocrIndexPrivacyPolicy,
            excludedBundleIDs: preferences.excludedIndexBundleIDs,
            enableSemanticVisualIndexing: preferences.enableSemanticVisualIndexing,
            enableCoreSpotlightIndexing: preferences.enableCoreSpotlightIndexing
        )
    }
}

/// Module entry point owned by `sys-eng` (`Sources/System/`).
/// Wires all production system services behind `SystemModule.makeServices(preferencesStore:tools:)`:
/// - `GlobalHotkeyManager`
/// - `ExportAndClipboardService`
/// - `S3UploadService` + `CloudUploadRouter`
/// - `SessionHistoryService`
/// - `CaptureLibraryService` (with zero-MainActor-hop config snapshot bridge & Spotlight toggle purge)
/// - `URLCommandRouter`
/// - `LaunchAtLoginManager`
/// - `AutomationRuleEngine`
/// - `LocalIPCServer`
@MainActor
public enum SystemModule {
    public static func makeServices(
        preferencesStore: PreferencesStore,
        tools: ToolsModuleServices
    ) -> SystemModuleServices {
        let historyLimit = preferencesStore.preferences.sessionHistoryLimit
        let s3Upload = S3UploadService()
        let cloudUploadRouter = CloudUploadRouter(s3Service: s3Upload)
        let automationRuleEngine = AutomationRuleEngine()
        let localIPC = LocalIPCServer()
        let redactionRulesVault = RedactionRulesVault(
            hasPendingLegacyPlaintext: preferencesStore.pendingLegacyRedactionPayload != nil
        )

        let configBridge = IndexingConfigBridge(preferencesStore: preferencesStore)
        let library = CaptureLibraryService(
            imageEncoding: tools.imageEncoding,
            ocr: tools.ocr,
            configSnapshotProvider: {
                configBridge.snapshot()
            }
        )
        configBridge.attachLibrary(library)

        return SystemModuleServices(
            hotkeys: GlobalHotkeyManager(),
            exportClipboard: ExportAndClipboardService(
                imageEncoding: tools.imageEncoding,
                imageProcessing: tools.imageProcessing
            ),
            s3Upload: s3Upload,
            sessionHistory: SessionHistoryService(
                maxEntries: historyLimit,
                preferencesStore: preferencesStore
            ),
            library: library,
            urlRouter: URLCommandRouter(),
            launchAtLogin: LaunchAtLoginManager(),
            cloudUploadRouter: cloudUploadRouter,
            automationRuleEngine: automationRuleEngine,
            localIPC: localIPC,
            redactionRulesVault: redactionRulesVault
        )
    }
}
