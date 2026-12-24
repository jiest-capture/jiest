import AppKit
import CoreGraphics
import Foundation

/// Top-level coordinator interface consumed by UI, MenuBar, Hotkeys, and URL routing.
@MainActor
public protocol AppCoordinating: AnyObject {
    var preferencesStore: PreferencesStore { get }
    var captureServices: CaptureModuleServices { get }
    var canvasServices: CanvasModuleServices { get }
    var toolsServices: ToolsModuleServices { get }
    var uiServices: UIModuleServices { get }
    var systemServices: SystemModuleServices { get }
    var lastCaptureResult: CaptureResult? { get }
    var isScreenRecording: Bool { get }

    func start(isUnitTestHost: Bool)
    func triggerCapture(_ mode: CaptureMode, overridePostActions: PostCaptureActions?)
    func triggerHotkey(_ action: HotkeyAction)
    func handleIncomingURL(_ url: URL)
    func openImageFile(_ url: URL?)
    func openFromClipboard()
    func bringEditorToFront()
    func handleApplicationReopen(hasVisibleWindows: Bool)
    func restorePreviousPic()
    func goToNextPic()
    func showPreferences(tab: PreferencesTab?)
    func showPermissionCheckSheet()
    func showLibraryPopover()
    func showLibraryPopover(initialQuery: String?)
    func showUploadsWindow()
    func pinImage(_ image: CGImage, scaleFactor: CGFloat, title: String?)
    func saveRenderedImage(_ image: CGImage, metadata: CaptureMetadata, customURL: URL?) throws -> URL
    func saveDocument(
        _ document: ScreenshotDocument,
        renderedImage: CGImage,
        customURL: URL?,
        formatOverride: ImageExportFormat?,
        destinationFolderURL: URL?
    ) throws -> URL
    func saveRenderedImageAs(
        _ image: CGImage, document: ScreenshotDocument, formatOverride: ImageExportFormat?,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    )
    func copyRenderedImage(_ image: CGImage, scaleFactor: CGFloat) throws
    func copyRenderedImageAsBase64(_ image: CGImage, scaleFactor: CGFloat) throws
    func uploadRenderedImage(_ image: CGImage, metadata: CaptureMetadata)
    func performQuickOCR()
    func performOCR(on image: CGImage, region: CGRect?)
    func startColorPicker()
    func startPixelRuler()
    func appendCaptureToActiveEditor()
    func toggleCaptureStackTransaction()
    func startCaptureStackTransaction()
    func finishCaptureStackTransaction()
    @discardableResult
    func removeCaptureStackItem(id: UUID) -> Bool
    func saveAllCaptureStackItems()
    func closeCaptureStack()
    func startScreenRecording(format: RecordingFormat, fullscreen: Bool)
    func startWindowScreenRecording(format: RecordingFormat)
    func handleCaptureCompletion(
        _ result: CaptureResult,
        mode: CaptureMode?,
        overridePostActions: PostCaptureActions?
    )
    func composeCollage(from urls: [URL], layout: CollageLayout)
    func arrangeAllPinnedWindows()
    func pushCaptureToStack(_ result: CaptureResult)
    func stopScreenRecording()
    func toggleScreenRecordingPause()
    func prepareForTermination()
    func disableAllClickThrough()
    func rebuildLibraryOCRIndex(
        incremental: Bool,
        progress: (@MainActor (Int, Int) -> Void)?
    ) async
    @discardableResult
    func unlockRedactionRulesVault() async -> Bool
}

public extension AppCoordinating {
    var isScreenRecording: Bool { false }

    func handleApplicationReopen(hasVisibleWindows: Bool) {
        if !hasVisibleWindows {
            bringEditorToFront()
        }
    }

    func showPermissionCheckSheet() {}

    func startScreenRecording(format: RecordingFormat, fullscreen: Bool) {
        _ = (format, fullscreen)
    }

    func startWindowScreenRecording(format: RecordingFormat) {
        _ = format
    }

    func handleCaptureCompletion(
        _ result: CaptureResult,
        mode: CaptureMode?,
        overridePostActions: PostCaptureActions?
    ) {
        _ = (result, mode, overridePostActions)
    }

    func composeCollage(from urls: [URL], layout: CollageLayout) {
        _ = (urls, layout)
    }

    func arrangeAllPinnedWindows() {}

    func pushCaptureToStack(_ result: CaptureResult) {
        _ = result
    }

    func stopScreenRecording() {}

    func toggleScreenRecordingPause() {}

    func prepareForTermination() {}

    func disableAllClickThrough() {
        uiServices.pinnedWindows.disableAllClickThrough()
    }

    func saveDocument(
        _ document: ScreenshotDocument,
        renderedImage: CGImage,
        customURL: URL?,
        formatOverride: ImageExportFormat?
    ) throws -> URL {
        try saveDocument(
            document,
            renderedImage: renderedImage,
            customURL: customURL,
            formatOverride: formatOverride,
            destinationFolderURL: nil
        )
    }

    func saveDocument(
        _ document: ScreenshotDocument,
        renderedImage: CGImage,
        customURL: URL?,
        formatOverride: ImageExportFormat?,
        destinationFolderURL: URL?
    ) throws -> URL {
        _ = formatOverride
        _ = destinationFolderURL
        return try saveRenderedImage(renderedImage, metadata: document.metadata, customURL: customURL)
    }

    func rebuildLibraryOCRIndex(
        incremental: Bool,
        progress: (@MainActor (Int, Int) -> Void)?
    ) async {
        _ = (incremental, progress)
    }

    @discardableResult
    func unlockRedactionRulesVault() async -> Bool {
        false
    }

    func toggleCaptureStackTransaction() {
        uiServices.captureStack.toggleTransaction()
    }

    func startCaptureStackTransaction() {
        uiServices.captureStack.startTransaction()
    }

    func finishCaptureStackTransaction() {
        uiServices.captureStack.finishTransaction()
    }

    @discardableResult
    func removeCaptureStackItem(id: UUID) -> Bool {
        uiServices.captureStack.removeItem(id: id)
    }

    func saveAllCaptureStackItems() {
        uiServices.captureStack.promptAndSaveAll()
    }

    func closeCaptureStack() {
        uiServices.captureStack.closeFloatingWindowAndDestroyData()
    }

    func showLibraryPopover(initialQuery: String?) {
        _ = initialQuery
        showLibraryPopover()
    }
}

/// Status bar item, menu, and Library popover trigger implemented by `ui-sys-eng` in `Sources/UI/` (SPEC §10).
@MainActor
public protocol MenuBarManaging: AnyObject {
    func install(coordinator: any AppCoordinating)
    func updateVisibility(isHidden: Bool)
    func refreshMenu()
    func flashConfirmationIcon()
    func showLibraryPopover()
    func showLibraryPopover(initialQuery: String?)
}

public extension MenuBarManaging {
    func showLibraryPopover(initialQuery: String?) {
        _ = initialQuery
        showLibraryPopover()
    }
}

/// Editor, Quick Preview Thumbnail, Preferences, Uploads, Library, Onboarding, and HUD notifications implemented by `ui-sys-eng` in `Sources/UI/` (SPEC §4, §9, §10, §13, §15).
@MainActor
public protocol EditorWindowManaging: AnyObject {
    var activeSession: (any CanvasSessionControlling)? { get }
    var activeSessionID: UUID? { get }

    func configure(coordinator: any AppCoordinating)
    func openEditor(for result: CaptureResult)
    func openEditor(for document: ScreenshotDocument)
    func bringEditorToFront()
    @discardableResult
    func bringAnyOpenStandaloneWindowToFront() -> Bool
    func setEditorHidden(_ hidden: Bool)
    func openPreferences(initialTab: PreferencesTab?)
    func openUploadsWindow()
    func showQuickPreviewThumbnail(for result: CaptureResult)
    func dismissQuickPreviewThumbnail()
    func showHUDNotification(
        title: String,
        subtitle: String?,
        systemImage: String?,
        actionTitle: String?,
        onAction: (@MainActor () -> Void)?
    )
    func showPermissionSheet(missingScreenRecording: Bool, missingAccessibility: Bool)
}

public extension EditorWindowManaging {
    @discardableResult
    func bringAnyOpenStandaloneWindowToFront() -> Bool {
        false
    }

    func setEditorHidden(_ hidden: Bool) {
        _ = hidden
    }
}

/// Always-on-top floating pinned screenshot windows implemented by `ui-sys-eng` in `Sources/UI/` (SPEC §8).
@MainActor
public protocol PinnedWindowManaging: AnyObject {
    var pinnedWindowIDs: [UUID] { get }
    var arePinnedWindowsVisible: Bool { get }
    var activeClickThroughCount: Int { get }

    func configure(coordinator: any AppCoordinating)
    @discardableResult
    func pinImage(
        _ image: CGImage,
        scaleFactor: CGFloat,
        initialFrame: CGRect?,
        title: String?
    ) -> UUID
    func closePinnedWindow(id: UUID)
    func closeAllPinnedWindows()
    func togglePinnedWindowsVisibility()
    func setClickThrough(_ enabled: Bool, for id: UUID)
    func disableAllClickThrough()
    func setOpacity(_ opacity: CGFloat, for id: UUID)
    func restorePersistedPinnedWindows() async
}

public extension PinnedWindowManaging {
    var activeClickThroughCount: Int { 0 }
    func setClickThrough(_ enabled: Bool, for id: UUID) { _ = (enabled, id) }
    func disableAllClickThrough() {}
    func setOpacity(_ opacity: CGFloat, for id: UUID) { _ = (opacity, id) }
    func restorePersistedPinnedWindows() async {}
}

/// Global keyboard shortcut registry implemented by `ui-sys-eng` in `Sources/System/` (SPEC §12.1).
@MainActor
public protocol GlobalHotkeyManaging: AnyObject {
    func registerHotkeys(
        _ mapping: [HotkeyAction: KeyCombo],
        handler: @escaping @MainActor (HotkeyAction) -> Void
    )
    func unregisterAll()
    func isRegistered(_ action: HotkeyAction) -> Bool
    func openSystemKeyboardSettings()

    func registrationStatus(for action: HotkeyAction) -> HotkeyRegistrationStatus
    func detectConflicts(
        for combo: KeyCombo,
        excluding action: HotkeyAction?,
        currentMapping: [HotkeyAction: KeyCombo]
    ) -> [HotkeyConflict]
    func unbindSystemConflict(_ conflict: HotkeyConflict) async -> HotkeyUnbindResult
    func restoreDisabledSystemShortcut(symbolicHotKeyID: Int) async -> Bool
    func probeMacOSScreenshotShortcuts() -> [MacOSScreenshotPresetStatus]
    func openSystemKeyboardShortcutsSettings()
}

public extension GlobalHotkeyManaging {
    func registrationStatus(for action: HotkeyAction) -> HotkeyRegistrationStatus {
        isRegistered(action) ? .registered : .unassigned
    }

    func detectConflicts(
        for combo: KeyCombo,
        excluding action: HotkeyAction?,
        currentMapping: [HotkeyAction: KeyCombo]
    ) -> [HotkeyConflict] {
        currentMapping
            .filter { $0.key != action && $0.value == combo }
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { conflictingAction, _ in
                HotkeyConflict(
                    id: "internal-\(conflictingAction.rawValue)-\(combo.keyCode)-\(combo.modifiers.rawValue)",
                    combo: combo,
                    source: .internalAction(conflictingAction),
                    canAutoUnbind: true,
                    summary: L10n.tr("hotkey_conflict.internal.summary", conflictingAction.displayName),
                    detail: L10n.tr("hotkey_conflict.internal.detail", combo.displayString, conflictingAction.displayName),
                    tutorialSteps: [
                        L10n.tr("hotkey_conflict.internal.step1", conflictingAction.displayName, combo.displayString),
                        L10n.tr("hotkey_conflict.internal.step2", conflictingAction.displayName)
                    ],
                    systemSettingsURL: nil
                )
            }
    }

    func unbindSystemConflict(_ conflict: HotkeyConflict) async -> HotkeyUnbindResult {
        .requiresManualSteps(
            reason: L10n.tr("hotkey_conflict.unbind.unavailable"),
            tutorialSteps: conflict.tutorialSteps,
            settingsURL: conflict.systemSettingsURL
        )
    }

    func restoreDisabledSystemShortcut(symbolicHotKeyID: Int) async -> Bool {
        _ = symbolicHotKeyID
        return false
    }

    func probeMacOSScreenshotShortcuts() -> [MacOSScreenshotPresetStatus] {
        []
    }

    func openSystemKeyboardShortcutsSettings() {
        openSystemKeyboardSettings()
    }
}

/// Clipboard, disk save, Save As, Drag-out NSFilePromiseProvider, Print, and Share Sheet implemented by `ui-sys-eng` in `Sources/System/` (SPEC §11).
@MainActor
public protocol ExportAndClipboardServicing: AnyObject {
    func copyImageToClipboard(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences
    ) throws

    func copyTextToClipboard(_ text: String)

    func copyBase64ToClipboard(
        _ image: CGImage,
        scaleFactor: CGFloat,
        preferences: AppPreferences
    ) throws

    func readImageFromClipboard() -> (image: CGImage, scaleFactor: CGFloat)?

    func saveImage(
        _ image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences,
        customURL: URL?
    ) throws -> URL

    func presentSaveAsPanel(
        for image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences,
        completion: @escaping @MainActor (Result<URL, Error>) -> Void
    )

    func makeFilePromiseProvider(
        for image: CGImage,
        metadata: CaptureMetadata,
        preferences: AppPreferences
    ) -> NSFilePromiseProvider

    func printImage(_ image: CGImage, scaleFactor: CGFloat)
    func revealInFinder(_ url: URL)
    func presentShareSheet(for image: CGImage, fileURL: URL?, relativeTo view: NSView?)
}

/// S3-compatible upload service with AWS SigV4 signing & Keychain secret storage implemented by `ui-sys-eng` in `Sources/System/` (SPEC §11.5).
public protocol S3UploadServicing: Sendable {
    func upload(
        data: Data,
        filename: String,
        contentType: String,
        config: S3UploadConfig
    ) async throws -> UploadRecord

    func testConnection(config: S3UploadConfig) async throws
    func saveSecretAccessKey(_ secret: String) async throws
    func loadSecretAccessKey() async throws -> String?
    func listUploadRecords() async -> [UploadRecord]
    func deleteUploadRecord(id: UUID) async
    func recordUpload(_ record: UploadRecord) async
}

public extension S3UploadServicing {
    func recordUpload(_ record: UploadRecord) async {
        _ = record
    }
}

/// Editable in-session ring buffer for `Restore Previous Pic` / `Go to Next Pic` implemented by `ui-sys-eng` in `Sources/System/` (SPEC §10.3).
@MainActor
public protocol SessionHistoryServicing: AnyObject {
    var canRestorePrevious: Bool { get }
    var canGoToNext: Bool { get }
    var currentIndex: Int? { get }
    var count: Int { get }

    func record(_ document: ScreenshotDocument)
    func updateCurrent(_ document: ScreenshotDocument)
    func restorePrevious() -> ScreenshotDocument?
    func goToNext() -> ScreenshotDocument?
    func allDocuments() -> [ScreenshotDocument]
}

/// Disk-backed screenshot Library browser service implemented by `ui-sys-eng` in `Sources/System/` (SPEC §10.2).
public protocol CaptureLibraryServicing: Sendable {
    func listEntries(in folderURL: URL, searchQuery: String?, limit: Int?) async -> [CaptureHistoryEntry]
    func searchEntries(in folderURL: URL, query: LibrarySearchQuery) async -> [CaptureHistoryEntry]
    func record(capture: CaptureResult, savedURL: URL?) async throws -> CaptureHistoryEntry
    func loadCapture(for entry: CaptureHistoryEntry) async throws -> CaptureResult
    func deleteEntry(_ entry: CaptureHistoryEntry, deleteFileFromDisk: Bool) async throws
    func removeEntry(_ entry: CaptureHistoryEntry, action: LibraryRemovalAction) async throws -> LibraryRemovalReceipt
    func undoRemoval(_ receipt: LibraryRemovalReceipt) async throws
    func indexOCR(for fileURL: URL, text: String, sourceApp: String?, bundleID: String?) async
    func toggleFavorite(for id: UUID) async -> Bool
    func saveEditableSidecar(for document: ScreenshotDocument, imageURL: URL) async throws
    func saveEditableSidecar(for document: ScreenshotDocument, imageURL: URL, renderedImage: CGImage?) async throws
    func loadEditableDocument(for entry: CaptureHistoryEntry) async throws -> ScreenshotDocument
    func rebuildOCRIndex(
        in folderURL: URL,
        primaryLanguage: String,
        incremental: Bool,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async -> Int
    func indexStats() async -> LibraryIndexStats
    func clearIndex() async
    func cancelBackgroundIndexing() async
    func reindexEntry(_ entry: CaptureHistoryEntry, primaryLanguage: String) async
    func findSimilarEntries(for entry: CaptureHistoryEntry, in folderURL: URL, limit: Int) async -> [CaptureHistoryEntry]
    func runOrphanGarbageCollection(in folderURL: URL) async -> Int
    func migrateLegacyFavorites(_ paths: Set<String>) async
    func fetchEntries(forPaths paths: [String]) async -> [CaptureHistoryEntry]
    func clearSpotlightIndex() async
    func recoverPendingIndexingJobs() async
}

public extension CaptureLibraryServicing {
    func removeEntry(_ entry: CaptureHistoryEntry, action: LibraryRemovalAction) async throws -> LibraryRemovalReceipt {
        throw LibraryRemovalError.unavailable
    }
    func undoRemoval(_ receipt: LibraryRemovalReceipt) async throws {
        throw LibraryRemovalError.unavailable
    }
    func searchEntries(in folderURL: URL, query: LibrarySearchQuery) async -> [CaptureHistoryEntry] {
        await listEntries(in: folderURL, searchQuery: query.rawText, limit: query.limit)
    }
    func indexOCR(for fileURL: URL, text: String, sourceApp: String?, bundleID: String?) async {
        _ = (fileURL, text, sourceApp, bundleID)
    }
    func toggleFavorite(for id: UUID) async -> Bool { _ = id; return false }
    func saveEditableSidecar(for document: ScreenshotDocument, imageURL: URL) async throws {
        _ = (document, imageURL)
    }
    func saveEditableSidecar(for document: ScreenshotDocument, imageURL: URL, renderedImage: CGImage?) async throws {
        _ = renderedImage
        try await saveEditableSidecar(for: document, imageURL: imageURL)
    }
    func loadEditableDocument(for entry: CaptureHistoryEntry) async throws -> ScreenshotDocument {
        let result = try await loadCapture(for: entry)
        return ScreenshotDocument(captureResult: result)
    }
    func rebuildOCRIndex(
        in folderURL: URL,
        primaryLanguage: String,
        incremental: Bool,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async -> Int {
        _ = (folderURL, primaryLanguage, incremental, progress)
        return 0
    }
    func indexStats() async -> LibraryIndexStats { LibraryIndexStats() }
    func clearIndex() async {}
    func cancelBackgroundIndexing() async {}
    func reindexEntry(_ entry: CaptureHistoryEntry, primaryLanguage: String) async {
        _ = (entry, primaryLanguage)
    }
    func findSimilarEntries(for entry: CaptureHistoryEntry, in folderURL: URL, limit: Int) async -> [CaptureHistoryEntry] {
        _ = (entry, folderURL, limit)
        return []
    }
    func runOrphanGarbageCollection(in folderURL: URL) async -> Int {
        _ = folderURL
        return 0
    }
    func migrateLegacyFavorites(_ paths: Set<String>) async {
        _ = paths
    }
    func fetchEntries(forPaths paths: [String]) async -> [CaptureHistoryEntry] {
        _ = paths
        return []
    }
    func clearSpotlightIndex() async {}
    func recoverPendingIndexingJobs() async {}
}

/// `jiest://` URL scheme parser and router implemented by `ui-sys-eng` in `Sources/System/` (SPEC §12.2).
@MainActor
public protocol URLCommandRouting: AnyObject {
    func parse(url: URL) -> URLCommand?
    func handle(url: URL, coordinator: any AppCoordinating) async -> Bool
}

/// Launch-at-Login controller (`SMAppService.mainApp`) implemented by `ui-sys-eng` in `Sources/System/` (SPEC §13 Tab 1).
@MainActor
public protocol LaunchAtLoginManaging: AnyObject {
    var isEnabled: Bool { get }
    func setEnabled(_ enabled: Bool) throws
}

/// Transactional Capture Stack Staging floating window & multi-screenshot buffer manager (`堆栈暂存模式`).
@MainActor
public protocol CaptureStackManaging: AnyObject {
    var state: CaptureStackTransactionState { get }
    var items: [CaptureStackItem] { get }
    var selectedItemID: UUID? { get set }
    var isFloatingWindowVisible: Bool { get }
    var initialAnchorOrigin: CGPoint? { get }

    func configure(coordinator: any AppCoordinating)
    func toggleTransaction()
    func startTransaction()
    func finishTransaction()
    func pushCapture(_ document: ScreenshotDocument)
    func updateDocument(_ document: ScreenshotDocument)
    @discardableResult
    func removeItem(id: UUID) -> Bool
    func openItemInEditor(id: UUID)
    func materializeDragFiles() throws -> [MaterializedStackFile]
    @discardableResult
    func saveAll(to directoryURL: URL) throws -> [URL]
    func promptAndSaveAll()
    func closeFloatingWindowAndDestroyData()
    func resetFloatingWindowToInitialPosition(animated: Bool)
}

/// Default no-op implementation preserving backward compatibility for lightweight unit-test service containers.
@MainActor
public final class NoopCaptureStackManager: CaptureStackManaging {
    public private(set) var state: CaptureStackTransactionState = .idle
    public private(set) var items: [CaptureStackItem] = []
    public var selectedItemID: UUID?
    public var isFloatingWindowVisible: Bool { false }
    public var initialAnchorOrigin: CGPoint? { nil }

    public init() {}

    public func configure(coordinator: any AppCoordinating) { _ = coordinator }
    public func toggleTransaction() {
        state = (state == .recording) ? (items.isEmpty ? .idle : .committed) : .recording
    }
    public func startTransaction() { state = .recording }
    public func finishTransaction() { state = items.isEmpty ? .idle : .committed }
    public func pushCapture(_ document: ScreenshotDocument) {
        items.append(CaptureStackItem(document: document, sequenceNumber: items.count + 1))
        selectedItemID = document.id
    }
    public func updateDocument(_ document: ScreenshotDocument) {
        if let idx = items.firstIndex(where: { $0.id == document.id }) {
            items[idx].document = document
            items[idx].revision += 1
        }
    }
    @discardableResult
    public func removeItem(id: UUID) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items.remove(at: idx)
        if selectedItemID == id {
            selectedItemID = items.isEmpty ? nil : items[min(idx, items.count - 1)].id
        }
        return true
    }
    public func openItemInEditor(id: UUID) { _ = id }
    public func materializeDragFiles() throws -> [MaterializedStackFile] { [] }
    public func saveAll(to directoryURL: URL) throws -> [URL] { _ = directoryURL; return [] }
    public func promptAndSaveAll() {}
    public func closeFloatingWindowAndDestroyData() {
        items.removeAll()
        selectedItemID = nil
        state = .idle
    }
    public func resetFloatingWindowToInitialPosition(animated: Bool) { _ = animated }
}

/// Dependency container returned by `UIModule.makeServices(...)` in `Sources/UI/`.
@MainActor
public struct UIModuleServices {
    public let menuBar: any MenuBarManaging
    public let editorWindows: any EditorWindowManaging
    public let pinnedWindows: any PinnedWindowManaging
    public let captureStack: any CaptureStackManaging

    public init(
        menuBar: any MenuBarManaging,
        editorWindows: any EditorWindowManaging,
        pinnedWindows: any PinnedWindowManaging,
        captureStack: any CaptureStackManaging = NoopCaptureStackManager()
    ) {
        self.menuBar = menuBar
        self.editorWindows = editorWindows
        self.pinnedWindows = pinnedWindows
        self.captureStack = captureStack
    }
}

/// Dependency container returned by `SystemModule.makeServices(...)` in `Sources/System/`.
@MainActor
public struct SystemModuleServices {
    public let hotkeys: any GlobalHotkeyManaging
    public let exportClipboard: any ExportAndClipboardServicing
    public let s3Upload: any S3UploadServicing
    public let sessionHistory: any SessionHistoryServicing
    public let library: any CaptureLibraryServicing
    public let urlRouter: any URLCommandRouting
    public let launchAtLogin: any LaunchAtLoginManaging
    public let cloudUploadRouter: CloudUploadRouter
    public let automationRuleEngine: AutomationRuleEngine
    public let localIPC: LocalIPCServer
    public let redactionRulesVault: RedactionRulesVault

    public init(
        hotkeys: any GlobalHotkeyManaging,
        exportClipboard: any ExportAndClipboardServicing,
        s3Upload: any S3UploadServicing,
        sessionHistory: any SessionHistoryServicing,
        library: any CaptureLibraryServicing,
        urlRouter: any URLCommandRouting,
        launchAtLogin: any LaunchAtLoginManaging,
        cloudUploadRouter: CloudUploadRouter? = nil,
        automationRuleEngine: AutomationRuleEngine = AutomationRuleEngine(),
        localIPC: LocalIPCServer = LocalIPCServer(),
        redactionRulesVault: RedactionRulesVault = RedactionRulesVault()
    ) {
        self.hotkeys = hotkeys
        self.exportClipboard = exportClipboard
        self.s3Upload = s3Upload
        self.sessionHistory = sessionHistory
        self.library = library
        self.urlRouter = urlRouter
        self.launchAtLogin = launchAtLogin
        self.cloudUploadRouter = cloudUploadRouter ?? CloudUploadRouter(s3Service: s3Upload)
        self.automationRuleEngine = automationRuleEngine
        self.localIPC = localIPC
        self.redactionRulesVault = redactionRulesVault
    }
}
