import Foundation

/// Module entry point owned by `sys-eng` (`Sources/System/`).
/// Wires all 7 production system services behind `SystemModule.makeServices(preferencesStore:tools:)`:
/// - `GlobalHotkeyManager` (Carbon `RegisterEventHotKey` / `InstallEventHandler` for all 11 actions)
/// - `ExportAndClipboardService` (PNG+TIFF DPI clipboard, Base64, atomic Save w/ template deduplication, Save As, `NSFilePromiseProvider`, Print, Share, Finder/Trash)
/// - `S3UploadService` (AWS SigV4 `CryptoKit` signing, Keychain secret storage, persistent `uploads.json` log)
/// - `SessionHistoryService` (bounded editable `ScreenshotDocument` ring buffer)
/// - `CaptureLibraryService` (disk scanner for PNG/JPEG/WebP/HEIC/GIF with live search & header metadata cache)
/// - `URLCommandRouter` (`jiest://` parser/dispatcher w/ `?then=` chaining & `enableDeeplinks` gate)
/// - `LaunchAtLoginManager` (`SMAppService.mainApp`)
@MainActor
public enum SystemModule {
    public static func makeServices(
        preferencesStore: PreferencesStore,
        tools: ToolsModuleServices
    ) -> SystemModuleServices {
        let historyLimit = preferencesStore.preferences.sessionHistoryLimit
        return SystemModuleServices(
            hotkeys: GlobalHotkeyManager(),
            exportClipboard: ExportAndClipboardService(
                imageEncoding: tools.imageEncoding,
                imageProcessing: tools.imageProcessing
            ),
            s3Upload: S3UploadService(),
            sessionHistory: SessionHistoryService(
                maxEntries: historyLimit,
                preferencesStore: preferencesStore
            ),
            library: CaptureLibraryService(
                imageEncoding: tools.imageEncoding,
                ocr: tools.ocr
            ),
            urlRouter: URLCommandRouter(),
            launchAtLogin: LaunchAtLoginManager()
        )
    }
}
