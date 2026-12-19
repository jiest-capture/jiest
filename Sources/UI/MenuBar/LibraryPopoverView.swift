import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI

// MARK: - Library Popover ViewModel

@MainActor
enum LibraryGroupFilter: String, CaseIterable {
    case all
    case today
    case week
    case app

    var title: String {
        switch self {
        case .all: return L10n.tr("library.group.all")
        case .today: return L10n.tr("library.group.today")
        case .week: return L10n.tr("library.group.week")
        case .app: return L10n.tr("library.group.app")
        }
    }
}

private extension CaptureHistoryEntry {
    var thumbnailKey: String { id.uuidString + "-" + (libraryFile?.identity ?? "") }
}

@MainActor
final class LibraryPopoverViewModel: ObservableObject {
    @Published var entries: [CaptureHistoryEntry] = [] {
        didSet {
            let keys = Set(entries.map(\.thumbnailKey))
            for entry in oldValue where !keys.contains(entry.thumbnailKey) {
                thumbnailCache.removeObject(forKey: entry.thumbnailKey as NSString)
            }
        }
    }
    @Published var searchQuery: String = "" {
        didSet {
            clearSelection()
            guard !suppressSearchDidSet else { return }
            scheduleSearchReload()
        }
    }
    @Published var showFavoritesOnly: Bool = false {
        didSet {
            reload()
        }
    }
    @Published var selectedTagFilter: String? = nil {
        didSet {
            reload()
        }
    }
    @Published var similarReferenceEntry: CaptureHistoryEntry? = nil
    @Published var layoutMode: LibraryLayoutMode {
        didSet {
            if preferencesStore.preferences.libraryLayoutMode != layoutMode {
                preferencesStore.update { $0.libraryLayoutMode = layoutMode }
            }
        }
    }
    @Published var isExpanded: Bool = false {
        didSet {
            onPopoverSizeChanged?(popoverSize)
        }
    }
    @Published var selectedEntryIDs: Set<UUID> = []
    @Published var libraryGroup: LibraryGroupFilter = .all {
        didSet {
            clearSelection()
            statusMessage = Self.formattedItemCount(displayedEntries.count)
        }
    }
    @Published var pendingRemoval: LibraryRemovalRequest?
    @Published var removalFeedback: LibraryRemovalFeedback?
    @Published private(set) var isRemoving = false
    @Published private(set) var pendingUndo: [LibraryRemovalReceipt] = []
    @Published var isLoading: Bool = false
    @Published var statusMessage: String?
    let thumbnailLoadedPublisher = PassthroughSubject<String, Never>()
    private var suppressSearchDidSet = false

    static let quickTagFilters: [String] = ["code", "error", "terminal", "web", "chat", "receipt", "qr", "design", "doc", "scrolling", "chart"]

    var displayedEntries: [CaptureHistoryEntry] {
        let calendar = Calendar.current
        let now = Date()
        switch libraryGroup {
        case .all:
            return entries
        case .today:
            return entries.filter { calendar.isDateInToday($0.capturedAt) }
        case .week:
            return entries.filter { calendar.isDate($0.capturedAt, equalTo: now, toGranularity: .weekOfYear) }
        case .app:
            return entries.sorted {
                ($0.sourceAppName ?? "") < ($1.sourceAppName ?? "")
            }
        }
    }

    func toggleSelection(_ id: UUID) {
        guard !isRemoving, !isLoading else { return }
        if selectedEntryIDs.contains(id) {
            selectedEntryIDs.remove(id)
        } else {
            selectedEntryIDs.insert(id)
        }
    }

    var selectedVisibleEntries: [CaptureHistoryEntry] {
        displayedEntries.filter { selectedEntryIDs.contains($0.id) }
    }

    func clearSelection() {
        selectedEntryIDs.removeAll()
        pendingRemoval = nil
    }

    func activate(_ entry: CaptureHistoryEntry) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) || flags.contains(.shift) || !selectedEntryIDs.isEmpty {
            toggleSelection(entry.id)
        } else {
            openEntryInEditor(entry)
        }
    }

    func collageSelected(layout: CollageLayout) {
        let targets = selectedVisibleEntries
        guard targets.count >= 2 else { return }
        let libraryService = system.library
        Task { @MainActor [weak self] in
            guard let self else { return }
            var images: [CGImage] = []
            for entry in targets {
                if let capture = try? await libraryService.loadCapture(for: entry) {
                    images.append(capture.image)
                }
            }
            guard images.count >= 2 else { return }
            do {
                let composed = try CollageCompositor.compose(images: images, config: CollageConfig(layout: layout))
                let result = CaptureResult(image: composed, scaleFactor: 2)
                self.onDismissPopover?()
                self.coordinator?.handleCaptureCompletion(result, mode: .area, overridePostActions: [.show])
            } catch {
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("hud.copy_failed"),
                    subtitle: error.localizedDescription,
                    systemImage: "exclamationmark.triangle",
                    actionTitle: nil,
                    onAction: nil
                )
            }
        }
    }

    var popoverSize: NSSize {
        isExpanded
            ? NSSize(width: BSTheme.popoverWidthExpanded, height: BSTheme.popoverHeightExpanded)
            : NSSize(width: BSTheme.popoverWidthCompact, height: BSTheme.popoverHeightCompact)
    }

    var onPopoverSizeChanged: (@MainActor (NSSize) -> Void)?
    var onDismissPopover: (@MainActor () -> Void)?

    private let preferencesStore: PreferencesStore
    private let canvas: CanvasModuleServices
    private let tools: ToolsModuleServices
    private let system: SystemModuleServices
    private weak var coordinator: (any AppCoordinating)?
    private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 80
        return cache
    }()
    private var inFlightThumbnailIDs: Set<String> = []
    private var reloadTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private static let legacyFavoritesDefaultsKey = "com.jiest.library.favorites"
    private static let legacyFavoritesMigratedKey = "com.jiest.library.favorites.migrated.v2"

    init(
        preferencesStore: PreferencesStore,
        canvas: CanvasModuleServices,
        tools: ToolsModuleServices,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?
    ) {
        self.preferencesStore = preferencesStore
        self.canvas = canvas
        self.tools = tools
        self.system = system
        self.coordinator = coordinator
        self.layoutMode = preferencesStore.preferences.libraryLayoutMode

        migrateLegacyFavoritesIfNeeded()

        preferencesStore.$preferences
            .map(\.libraryLayoutMode)
            .removeDuplicates()
            .sink { [weak self] mode in
                guard let self, self.layoutMode != mode else { return }
                self.layoutMode = mode
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .jiestLanguageDidChange)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.refreshLocalizedStatusMessage()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.refreshLocalizedStatusMessage()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func migrateLegacyFavoritesIfNeeded() {
        let defaults = preferencesStore.backingUserDefaults
        guard !defaults.bool(forKey: Self.legacyFavoritesMigratedKey) else { return }
        let saved = Set(defaults.stringArray(forKey: Self.legacyFavoritesDefaultsKey) ?? [])
        defaults.set(true, forKey: Self.legacyFavoritesMigratedKey)
        guard !saved.isEmpty else { return }
        let libraryService = system.library
        Task {
            await libraryService.migrateLegacyFavorites(saved)
        }
    }

    func refreshLocalizedStatusMessage() {
        guard statusMessage != nil else { return }
        statusMessage = Self.formattedItemCount(displayedEntries.count)
    }

    private static func formattedItemCount(_ count: Int) -> String {
        count == 1
            ? L10n.tr("library.item_count_singular", count)
            : L10n.tr("library.item_count_plural", count)
    }

    func updateCoordinator(_ coordinator: (any AppCoordinating)?) {
        self.coordinator = coordinator
    }

    func toggleExpanded() {
        isExpanded.toggle()
    }

    func isFavorite(_ entry: CaptureHistoryEntry) -> Bool {
        entry.isFavorite
    }

    func toggleFavorite(_ entry: CaptureHistoryEntry) {
        let libraryService = system.library
        Task { @MainActor [weak self] in
            guard let self else { return }
            let nextState = await libraryService.toggleFavorite(for: entry.id)
            if let idx = self.entries.firstIndex(where: { $0.id == entry.id }) {
                self.entries[idx].isFavorite = nextState
                if self.showFavoritesOnly && !nextState {
                    self.entries.remove(at: idx)
                    self.clearSelection()
                }
            }
            self.statusMessage = Self.formattedItemCount(self.displayedEntries.count)
        }
    }

    func hasEditableSidecar(_ entry: CaptureHistoryEntry) -> Bool {
        entry.hasEditableSidecar
    }

    func toggleTagFilter(_ tag: String) {
        similarReferenceEntry = nil
        if selectedTagFilter == tag {
            selectedTagFilter = nil
        } else {
            selectedTagFilter = tag
        }
    }

    func applyInitialSearchQuery(_ query: String?) {
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        reloadTask?.cancel()
        reloadTask = nil
        similarReferenceEntry = nil

        suppressSearchDidSet = true
        searchQuery = trimmed
        suppressSearchDidSet = false

        reload()
    }

    func clearSimilarMode() {
        similarReferenceEntry = nil
        reload()
    }

    func findSimilar(to entry: CaptureHistoryEntry) {
        clearSelection()
        reloadTask?.cancel()
        let folderPath = preferencesStore.preferences.saveFolderPath
        let folderURL = URL(fileURLWithPath: (folderPath as NSString).expandingTildeInPath, isDirectory: true)
        let libraryService = system.library

        similarReferenceEntry = entry
        isLoading = true
        reloadTask = Task { @MainActor [weak self] in
            let matches = await libraryService.findSimilarEntries(for: entry, in: folderURL, limit: 24)
            guard let self, !Task.isCancelled else { return }
            self.entries = matches
            self.isLoading = false
            self.statusMessage = L10n.tr("library.similar_count", matches.count)
        }
    }

    func copyOCRText(for entry: CaptureHistoryEntry) {
        guard entry.matchesCurrentFile,
              let text = entry.ocrPreviewText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.no_text_or_qr"),
                subtitle: nil,
                systemImage: "text.viewfinder",
                actionTitle: nil,
                onAction: nil
            )
            return
        }
        system.exportClipboard.copyTextToClipboard(text)
        coordinator?.uiServices.menuBar.flashConfirmationIcon()
        coordinator?.uiServices.editorWindows.showHUDNotification(
            title: L10n.tr("hud.text_copied"),
            subtitle: String(text.prefix(80)),
            systemImage: "text.viewfinder",
            actionTitle: nil,
            onAction: nil
        )
    }

    func reindexEntry(_ entry: CaptureHistoryEntry) {
        let libraryService = system.library
        let lang = preferencesStore.preferences.primaryOCRLanguage
        Task { @MainActor [weak self] in
            await libraryService.reindexEntry(entry, primaryLanguage: lang)
            self?.reload()
            self?.coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.ocr_rebuild_complete"),
                subtitle: entry.fileURL.lastPathComponent,
                systemImage: "checkmark.circle.fill",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    func reload() {
        clearSelection()
        reloadTask?.cancel()
        similarReferenceEntry = nil
        let folderPath = preferencesStore.preferences.saveFolderPath
        let folderURL = URL(fileURLWithPath: (folderPath as NSString).expandingTildeInPath, isDirectory: true)
        var parsedQuery = SearchQueryParser.parse(searchQuery)
        if showFavoritesOnly {
            parsedQuery.favoritesOnly = true
        }
        if let selectedTagFilter, !selectedTagFilter.isEmpty {
            if !parsedQuery.includedTags.contains(selectedTagFilter) {
                parsedQuery.includedTags.append(selectedTagFilter)
            }
            if parsedQuery.tagFilter == nil {
                parsedQuery.tagFilter = selectedTagFilter
            }
        }
        parsedQuery.limit = 120
        let libraryService = system.library

        isLoading = true
        reloadTask = Task { @MainActor [weak self] in
            let fetched = await libraryService.searchEntries(in: folderURL, query: parsedQuery)
            guard let self, !Task.isCancelled else { return }
            self.entries = fetched
            self.isLoading = false
            self.statusMessage = Self.formattedItemCount(self.displayedEntries.count)
        }
    }

    private func scheduleSearchReload() {
        reloadTask?.cancel()
        isLoading = true
        reloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    /// Non-blocking thumbnail lookup: returns cached NSImage immediately or schedules background ImageIO thumbnail decode.
    func cachedThumbnailImage(for entry: CaptureHistoryEntry) -> NSImage? {
        let key = entry.thumbnailKey as NSString
        guard entry.matchesCurrentFile else {
            thumbnailCache.removeObject(forKey: key)
            return nil
        }
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }
        requestThumbnailLoadIfNeeded(for: entry)
        return nil
    }

    private func requestThumbnailLoadIfNeeded(for entry: CaptureHistoryEntry) {
        let key = entry.thumbnailKey
        guard inFlightThumbnailIDs.insert(key).inserted else { return }
        let sourceURL = entry.thumbnailURL ?? entry.fileURL

        Task.detached(priority: .utility) {
            let cgThumb = Self.decodeThumbnailCGImage(at: sourceURL, maxPixelSize: 320)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlightThumbnailIDs.remove(key)
                guard entry.matchesCurrentFile else { return }
                if let cgThumb {
                    let nsImage = NSImage(
                        cgImage: cgThumb,
                        size: NSSize(width: cgThumb.width, height: cgThumb.height)
                    )
                    self.thumbnailCache.setObject(nsImage, forKey: key as NSString)
                    self.thumbnailLoadedPublisher.send(key)
                }
            }
        }
    }

    private nonisolated static func decodeThumbnailCGImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: - Quick Capture Actions

    func triggerCapture(_ mode: CaptureMode) {
        onDismissPopover?()
        coordinator?.triggerCapture(mode, overridePostActions: nil)
    }

    func triggerDelayedCapture() {
        onDismissPopover?()
        let delay = preferencesStore.preferences.defaultDelaySeconds
        coordinator?.triggerCapture(.delayed(seconds: delay, target: .area), overridePostActions: nil)
    }

    func triggerScreenRecording() {
        onDismissPopover?()
        if coordinator?.isScreenRecording == true {
            coordinator?.stopScreenRecording()
        } else {
            let fmt = preferencesStore.preferences.recordingConfig.format
            coordinator?.startScreenRecording(format: fmt, fullscreen: false)
        }
    }

    var isScreenRecording: Bool {
        coordinator?.isScreenRecording == true
    }

    var isCaptureStackRecording: Bool {
        coordinator?.uiServices.captureStack.state.isRecording == true
    }

    func toggleCaptureStack() {
        onDismissPopover?()
        coordinator?.toggleCaptureStackTransaction()
    }

    func openUploads() {
        onDismissPopover?()
        coordinator?.showUploadsWindow()
    }

    func openPreferences() {
        onDismissPopover?()
        coordinator?.showPreferences(tab: .general)
    }

    // MARK: - Gallery Item Actions

    func openEntryInEditor(_ entry: CaptureHistoryEntry) {
        onDismissPopover?()
        let libraryService = system.library
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let editableDoc = try? await libraryService.loadEditableDocument(for: entry) {
                self.coordinator?.uiServices.editorWindows.openEditor(for: editableDoc)
            } else if FileManager.default.fileExists(atPath: entry.fileURL.path) {
                self.coordinator?.openImageFile(entry.fileURL)
            } else if let capture = try? await libraryService.loadCapture(for: entry) {
                self.coordinator?.uiServices.editorWindows.openEditor(for: capture)
            }
        }
    }

    func copyEntry(_ entry: CaptureHistoryEntry) {
        let libraryService = system.library
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let capture = try await libraryService.loadCapture(for: entry)
                try self.coordinator?.copyRenderedImage(capture.image, scaleFactor: capture.scaleFactor)
                self.coordinator?.uiServices.menuBar.flashConfirmationIcon()
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("hud.copied_to_clipboard"),
                    subtitle: entry.fileURL.lastPathComponent,
                    systemImage: "doc.on.clipboard",
                    actionTitle: nil,
                    onAction: nil
                )
            } catch {
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("hud.copy_failed"),
                    subtitle: error.localizedDescription,
                    systemImage: "exclamationmark.triangle",
                    actionTitle: nil,
                    onAction: nil
                )
            }
        }
    }

    func pinEntry(_ entry: CaptureHistoryEntry) {
        let libraryService = system.library
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let capture = try? await libraryService.loadCapture(for: entry) {
                self.onDismissPopover?()
                self.coordinator?.pinImage(
                    capture.image,
                    scaleFactor: capture.scaleFactor,
                    title: entry.fileURL.lastPathComponent
                )
            }
        }
    }

    func revealInFinder(_ entry: CaptureHistoryEntry) {
        system.exportClipboard.revealInFinder(entry.fileURL)
    }

    func requestRemoval(_ action: LibraryRemovalAction, entry: CaptureHistoryEntry? = nil) {
        guard !isRemoving, !isLoading else { return }
        let targets = entry.map { candidate in
            displayedEntries.filter { $0.id == candidate.id && $0.fileURL == candidate.fileURL }
        } ?? selectedVisibleEntries
        guard !targets.isEmpty,
              action != .moveToTrash || targets.allSatisfy(\.canMoveToTrash) else { return }
        pendingRemoval = LibraryRemovalRequest(action: action, entries: targets)
    }

    func confirmRemoval() async {
        guard !isRemoving, !isLoading, let request = pendingRemoval else { return }
        let visible = displayedEntries
        guard request.entries.allSatisfy({ visible.contains($0) }) else {
            clearSelection()
            return
        }
        isRemoving = true
        defer { isRemoving = false }
        clearSelection()
        var removed: [LibraryRemovalReceipt] = []
        var failures: [String] = []
        for entry in request.entries {
            do {
                let receipt = try await system.library.removeEntry(entry, action: request.action)
                removed.append(receipt)
                thumbnailCache.removeObject(forKey: entry.thumbnailKey as NSString)
                entries.removeAll { $0.id == entry.id && $0.fileURL == entry.fileURL }
            } catch {
                failures.append("\(entry.fileURL.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        if !removed.isEmpty { pendingUndo = removed }
        statusMessage = Self.formattedItemCount(displayedEntries.count)
        removalFeedback = LibraryRemovalFeedback(
            title: request.action.resultTitle(count: removed.count), failures: failures
        )
        if !failures.isEmpty {
            if let ref = similarReferenceEntry { findSimilar(to: ref) } else { reload() }
        }
    }

    func undoRemoval() async {
        guard !isRemoving, !pendingUndo.isEmpty else { return }
        isRemoving = true
        defer { isRemoving = false }
        var remaining: [LibraryRemovalReceipt] = []
        var failures: [String] = []
        for receipt in pendingUndo {
            do {
                try await system.library.undoRemoval(receipt)
            } catch {
                failures.append("\(receipt.entry.fileURL.lastPathComponent) — \(error.localizedDescription)")
                remaining.append(receipt)
            }
        }
        removalFeedback = LibraryRemovalFeedback(
            title: L10n.tr("library.removal.restored", pendingUndo.count - remaining.count),
            failures: failures
        )
        pendingUndo = remaining
        if let ref = similarReferenceEntry { findSimilar(to: ref) } else { reload() }
    }

    func makeFilePromisePayload(for entry: CaptureHistoryEntry) -> (provider: NSFilePromiseProvider, previewImage: NSImage?)? {
        guard entry.matchesCurrentFile,
              let decoded = try? tools.imageEncoding.decodeImage(from: entry.fileURL),
              entry.matchesCurrentFile else {
            statusMessage = L10n.tr("redact.output_changed")
            return nil
        }
        let meta = CaptureMetadata(
            capturedAt: entry.capturedAt, mode: entry.mode, sourceAppName: entry.sourceAppName,
            backingScaleFactor: decoded.scaleFactor, fileURL: entry.fileURL
        )
        let provider = system.exportClipboard.makeFilePromiseProvider(
            for: decoded.image, metadata: meta, preferences: preferencesStore.preferences
        )
        return (provider, thumbnailCache.object(forKey: entry.thumbnailKey as NSString))
    }
}

// MARK: - Library Popover SwiftUI View

struct LibraryPopoverView: View {
    @ObservedObject var viewModel: LibraryPopoverViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    @MainActor
    private static var cachedRelativeFormatters: [String: RelativeDateTimeFormatter] = [:]

    private func relativeDateString(for date: Date) -> String {
        let locale = localization.resolvedLanguage.locale
        let key = locale.identifier
        let fmt: RelativeDateTimeFormatter
        if let existing = Self.cachedRelativeFormatters[key] {
            fmt = existing
        } else {
            let created = RelativeDateTimeFormatter()
            created.unitsStyle = .abbreviated
            created.locale = locale
            Self.cachedRelativeFormatters[key] = created
            fmt = created
        }
        return fmt.localizedString(for: date, relativeTo: Date())
    }

    /// Renders FTS sentinel (`\u{001E}...\u{001F}`) or legacy `<b>...</b>` highlighted snippets safely.
    private func attributedSnippet(from raw: String) -> AttributedString {
        var result = AttributedString()
        let cleaned = raw.replacingOccurrences(of: "\n", with: " ")

        func appendSegment(_ text: String, highlighted: Bool) {
            guard !text.isEmpty else { return }
            var attr = AttributedString(text)
            if highlighted {
                attr.font = .system(size: 9.5, weight: .bold)
                attr.foregroundColor = .accentColor
            }
            result.append(attr)
        }

        if cleaned.contains("\u{001E}") {
            var buffer = ""
            var highlighted = false
            for scalar in cleaned.unicodeScalars {
                switch scalar {
                case "\u{001E}":
                    appendSegment(buffer, highlighted: highlighted)
                    buffer.removeAll(keepingCapacity: true)
                    highlighted = true
                case "\u{001F}":
                    appendSegment(buffer, highlighted: highlighted)
                    buffer.removeAll(keepingCapacity: true)
                    highlighted = false
                default:
                    if scalar.value < 0x20 && scalar != "\t" {
                        continue
                    }
                    buffer.unicodeScalars.append(scalar)
                }
            }
            appendSegment(buffer, highlighted: highlighted)
            return result
        }

        let parts = cleaned.components(separatedBy: "<b>")
        for (idx, part) in parts.enumerated() {
            if idx == 0 {
                appendSegment(part, highlighted: false)
            } else {
                let sub = part.components(separatedBy: "</b>")
                if let boldText = sub.first, !boldText.isEmpty {
                    appendSegment(boldText, highlighted: true)
                }
                if sub.count > 1 {
                    appendSegment(sub.dropFirst().joined(separator: "</b>"), highlighted: false)
                }
            }
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            if let request = viewModel.pendingRemoval {
                LibraryRemovalReview(request: request, viewModel: viewModel)
            } else {
                quickCaptureActionBar
                Divider().opacity(0.6)
                searchAndLayoutBar
                tagFilterBar
                libraryBatchBar
                if let ref = viewModel.similarReferenceEntry {
                    similarModeBanner(for: ref)
                }
                Divider().opacity(0.6)
                if let feedback = viewModel.removalFeedback {
                    LibraryRemovalBanner(feedback: feedback, viewModel: viewModel)
                }
                galleryContent
                Divider().opacity(0.6)
                footerBar
            }
        }
        .disabled(viewModel.isRemoving)
        .overlay { if viewModel.isRemoving { ProgressView().controlSize(.small) } }
        .background(BSVisualEffectView(material: .popover, blendingMode: .behindWindow))
        .environment(\.locale, localization.resolvedLanguage.locale)
        .onAppear {
            viewModel.reload()
        }
    }

    // MARK: - Quick Capture Action Bar

    private var quickCaptureActionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                quickActionButton("viewfinder", tooltip: L10n.tr("library.tooltip.area_capture")) {
                    viewModel.triggerCapture(.area)
                }
                quickActionButton("macwindow.on.rectangle", tooltip: L10n.tr("library.tooltip.fullscreen_capture")) {
                    viewModel.triggerCapture(.fullscreen)
                }
                quickActionButton("macwindow", tooltip: L10n.tr("library.tooltip.active_window")) {
                    viewModel.triggerCapture(.activeWindow)
                }
                quickActionButton("arrow.down.doc", tooltip: L10n.tr("library.tooltip.scrolling_capture")) {
                    viewModel.triggerCapture(.scrollingDown)
                }
                quickActionButton("arrow.up.doc", tooltip: L10n.tr("library.tooltip.reverse_scrolling")) {
                    viewModel.triggerCapture(.scrollingUp)
                }
                quickActionButton("arrow.counterclockwise", tooltip: L10n.tr("library.tooltip.repeat_last_area")) {
                    viewModel.triggerCapture(.repeatArea)
                }
                quickActionButton("timer", tooltip: L10n.tr("library.tooltip.delayed_capture")) {
                    viewModel.triggerDelayedCapture()
                }
                Button {
                    viewModel.triggerScreenRecording()
                } label: {
                    Image(systemName: viewModel.isScreenRecording ? "stop.circle.fill" : "record.circle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(viewModel.isScreenRecording ? Color.red : Color.primary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(BSToolbarIconButtonStyle(isSelected: viewModel.isScreenRecording, compact: true))
                .help(viewModel.isScreenRecording ? L10n.tr("recording.hud.stop") : L10n.tr("library.tooltip.screen_recording"))

                Button {
                    viewModel.toggleCaptureStack()
                } label: {
                    Image(systemName: viewModel.isCaptureStackRecording ? "square.stack.3d.up.fill" : "square.stack.3d.up")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(BSToolbarIconButtonStyle(isSelected: viewModel.isCaptureStackRecording, compact: true))
                .help(L10n.tr(viewModel.isCaptureStackRecording ? "library.tooltip.capture_stack_finish" : "library.tooltip.capture_stack_start"))
                Divider().frame(height: 18).padding(.horizontal, 2)
                quickActionButton("text.viewfinder", tooltip: L10n.tr("library.tooltip.ocr")) {
                    viewModel.triggerCapture(.ocrArea)
                }
                quickActionButton("eyedropper", tooltip: L10n.tr("library.tooltip.color_picker")) {
                    viewModel.triggerCapture(.colorPicker)
                }
                quickActionButton("ruler", tooltip: L10n.tr("library.tooltip.pixel_ruler")) {
                    viewModel.triggerCapture(.pixelRuler)
                }
                quickActionButton("doc.on.clipboard", tooltip: L10n.tr("library.tooltip.clipboard")) {
                    viewModel.triggerCapture(.clipboard)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func quickActionButton(_ systemImage: String, tooltip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(BSToolbarIconButtonStyle(compact: true))
        .help(tooltip)
    }

    // MARK: - Search, Favorites, Auto-Tags & Layout Switcher

    private var searchAndLayoutBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(L10n.tr("library.search_placeholder"), text: $viewModel.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !viewModel.searchQuery.isEmpty {
                    Button {
                        viewModel.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )

            Button {
                viewModel.showFavoritesOnly.toggle()
            } label: {
                Image(systemName: viewModel.showFavoritesOnly ? "star.fill" : "star")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(viewModel.showFavoritesOnly ? Color.yellow : Color.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(BSToolbarIconButtonStyle(isSelected: viewModel.showFavoritesOnly, compact: true))
            .help(L10n.tr("library.favorites_only_help"))

            Picker(L10n.tr("library.layout"), selection: $viewModel.layoutMode) {
                ForEach(LibraryLayoutMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 110)
            .controlSize(.small)
            .id(localization.revision)

            Button {
                viewModel.toggleExpanded()
            } label: {
                Image(systemName: viewModel.isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(viewModel.isExpanded ? L10n.tr("library.collapse_help") : L10n.tr("library.expand_help"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var tagFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(LibraryPopoverViewModel.quickTagFilters, id: \.self) { tag in
                    let selected = viewModel.selectedTagFilter == tag
                    Button {
                        viewModel.toggleTagFilter(tag)
                    } label: {
                        Text("#\(tag)")
                            .font(.system(size: 10, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.white : Color.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.06))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
    }

    private func similarModeBanner(for entry: CaptureHistoryEntry) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 10.5))
                .foregroundStyle(Color.accentColor)
            Text(L10n.tr("library.similar_to", entry.fileURL.lastPathComponent))
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button(L10n.tr("common.clear")) {
                viewModel.clearSimilarMode()
            }
            .font(.system(size: 10.5))
            .buttonStyle(.link)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.accentColor.opacity(0.08))
    }

    // MARK: - Gallery Content

    @ViewBuilder
    private var galleryContent: some View {
        let items = viewModel.displayedEntries
        if items.isEmpty && !viewModel.isLoading {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: viewModel.showFavoritesOnly ? "star.slash" : "photo.stack")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(viewModel.showFavoritesOnly
                     ? L10n.tr("library.empty_favorites_title")
                     : (viewModel.searchQuery.isEmpty ? L10n.tr("library.empty_title") : L10n.tr("library.empty_search_title")))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(viewModel.searchQuery.isEmpty ? L10n.tr("library.empty_subtitle") : L10n.tr("library.empty_search_subtitle"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                switch viewModel.layoutMode {
                case .fileList:
                    LazyVStack(spacing: 4) {
                        ForEach(items) { entry in
                            fileListRow(for: entry)
                        }
                    }
                    .padding(8)
                case .smallTiles:
                    tileGrid(items: items, minWidth: 84, height: 68)
                case .mediumTiles:
                    tileGrid(items: items, minWidth: 148, height: 108)
                case .largeTiles:
                    tileGrid(items: items, minWidth: 250, height: 170)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func tileGrid(items: [CaptureHistoryEntry], minWidth: CGFloat, height: CGFloat) -> some View {
        let columns = [GridItem(.adaptive(minimum: minWidth, maximum: minWidth + 110), spacing: 8)]
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(items) { entry in
                galleryTile(for: entry, height: height)
            }
        }
        .padding(10)
    }

    private func galleryTile(for entry: CaptureHistoryEntry, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                LibraryThumbnailImageView(
                    entry: entry,
                    viewModel: viewModel,
                    contentMode: .fit,
                    placeholderIconSize: 20,
                    imageCornerRadius: 4,
                    imagePadding: 3
                )

                DragOutOverlayRepresentable(
                    tooltip: L10n.tr("library.drag_export_tooltip", entry.fileURL.lastPathComponent),
                    providerFactory: { viewModel.makeFilePromisePayload(for: entry) },
                    onClick: { viewModel.activate(entry) }
                )

                HStack(spacing: 3) {
                    if viewModel.hasEditableSidecar(entry) {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(3)
                            .background(Color.accentColor.opacity(0.85), in: Circle())
                            .help(L10n.tr("library.editable_sidecar_help"))
                    }
                    if viewModel.isFavorite(entry) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.yellow)
                            .padding(3)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                }
                .padding(4)
                .allowsHitTesting(false)
            }
            .frame(height: height)
            .overlay(
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
            )

            HStack(spacing: 4) {
                Text(entry.fileURL.lastPathComponent)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 2)
                Text("\(entry.pixelWidth)×\(entry.pixelHeight)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 2)

            if let snippet = entry.highlightedSnippet, !snippet.isEmpty {
                Text(attributedSnippet(from: snippet))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 2)
            }
        }
        .contextMenu { entryContextMenu(for: entry) }
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                .strokeBorder(viewModel.selectedEntryIDs.contains(entry.id) ? Color.accentColor : Color.clear, lineWidth: 2)
        )
        .onTapGesture { viewModel.activate(entry) }
    }

    private var libraryBatchBar: some View {
        HStack(spacing: 6) {
            Picker("", selection: $viewModel.libraryGroup) {
                ForEach(LibraryGroupFilter.allCases, id: \.self) { group in
                    Text(group.title).tag(group)
                }
            }
            .labelsHidden()
            .frame(width: 110)
            let selected = viewModel.selectedVisibleEntries
            if !selected.isEmpty {
                Text("\(selected.count)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                Button(L10n.tr("library.batch.collage")) { viewModel.collageSelected(layout: .horizontal) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                Button(L10n.tr("library.batch.diff")) { viewModel.collageSelected(layout: .beforeAfterSplit) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                Menu {
                    removalButtons(for: nil, canTrash: selected.allSatisfy(\.canMoveToTrash))
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(L10n.tr("library.removal.actions"))
                Button { viewModel.clearSelection() } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.plain)
                .help(L10n.tr("common.cancel"))
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private func fileListRow(for entry: CaptureHistoryEntry) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                LibraryThumbnailImageView(
                    entry: entry,
                    viewModel: viewModel,
                    contentMode: .fill,
                    placeholderIconSize: 12,
                    imageCornerRadius: 0,
                    imagePadding: 0
                )
            }
            .frame(width: 44, height: 32)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(entry.fileURL.lastPathComponent)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if viewModel.hasEditableSidecar(entry) {
                        Text("EDITABLE")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    }
                    ForEach(entry.autoTags.prefix(2), id: \.self) { tag in
                        Text("#\(tag)")
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                    }
                }
                HStack(spacing: 6) {
                    Text("\(entry.pixelWidth)×\(entry.pixelHeight) px")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text("•")
                        .foregroundStyle(.tertiary)
                    Text(relativeDateString(for: entry.capturedAt))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                if let snippet = entry.highlightedSnippet, !snippet.isEmpty {
                    Text(attributedSnippet(from: snippet))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let ocrPreview = entry.ocrPreviewText?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !ocrPreview.isEmpty {
                    Text(ocrPreview.replacingOccurrences(of: "\n", with: " "))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer()

            Button {
                viewModel.toggleFavorite(entry)
            } label: {
                Image(systemName: viewModel.isFavorite(entry) ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(viewModel.isFavorite(entry) ? Color.yellow : Color.secondary.opacity(0.5))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay {
            DragOutOverlayRepresentable(
                tooltip: L10n.tr("library.drag_drop_tooltip", entry.fileURL.lastPathComponent),
                providerFactory: { viewModel.makeFilePromisePayload(for: entry) },
                onClick: { viewModel.activate(entry) }
            )
            .padding(.trailing, 26)
        }
        .background(viewModel.selectedEntryIDs.contains(entry.id) ? Color.accentColor.opacity(0.16) : Color.clear)
        .contextMenu { entryContextMenu(for: entry) }
    }

    @ViewBuilder
    private func entryContextMenu(for entry: CaptureHistoryEntry) -> some View {
        Button(L10n.tr("library.context.open_in_editor")) { viewModel.openEntryInEditor(entry) }
        Button(L10n.tr("library.context.copy_image")) { viewModel.copyEntry(entry) }
        if let ocr = entry.ocrPreviewText, !ocr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button(L10n.tr("library.context.copy_ocr_text")) { viewModel.copyOCRText(for: entry) }
        }
        Button(L10n.tr("library.context.pin_to_screen")) { viewModel.pinEntry(entry) }
        Button(viewModel.isFavorite(entry) ? L10n.tr("library.context.remove_favorite") : L10n.tr("library.context.add_favorite")) {
            viewModel.toggleFavorite(entry)
        }
        Divider()
        Button(L10n.tr("library.context.find_similar")) { viewModel.findSimilar(to: entry) }
        Button(L10n.tr("library.context.reindex_ocr")) { viewModel.reindexEntry(entry) }
        Button(L10n.tr("library.context.reveal_in_finder")) { viewModel.revealInFinder(entry) }
        Divider()
        removalButtons(for: entry, canTrash: entry.canMoveToTrash)
    }

    @ViewBuilder
    private func removalButtons(for entry: CaptureHistoryEntry?, canTrash: Bool) -> some View {
        Button(L10n.tr("library.removal.remove")) {
            viewModel.requestRemoval(.removeFromLibrary, entry: entry)
        }
        if canTrash {
            Button(L10n.tr("library.removal.trash"), role: .destructive) {
                viewModel.requestRemoval(.moveToTrash, entry: entry)
            }
        } else {
            Text(L10n.tr("library.removal.external"))
        }
    }

    // MARK: - Footer Bar

    private var footerBar: some View {
        HStack(spacing: 8) {
            if viewModel.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            }
            Text(viewModel.statusMessage ?? L10n.tr("library.title"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            if !viewModel.pendingUndo.isEmpty {
                Button(L10n.tr("main_menu.edit.undo")) {
                    Task { await viewModel.undoRemoval() }
                }
                .controlSize(.small)
            }
            Button {
                viewModel.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(L10n.tr("library.refresh_help"))

            Button {
                viewModel.openUploads()
            } label: {
                Image(systemName: "icloud.and.arrow.up")
                    .font(.system(size: 11))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(L10n.tr("library.uploads_help"))

            Button {
                viewModel.openPreferences()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 11))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(L10n.tr("library.preferences_help"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

@MainActor
private struct LibraryThumbnailImageView: View {
    let entry: CaptureHistoryEntry
    let viewModel: LibraryPopoverViewModel
    let contentMode: ContentMode
    let placeholderIconSize: CGFloat
    let imageCornerRadius: CGFloat
    let imagePadding: CGFloat

    @State private var image: NSImage?

    init(
        entry: CaptureHistoryEntry,
        viewModel: LibraryPopoverViewModel,
        contentMode: ContentMode,
        placeholderIconSize: CGFloat,
        imageCornerRadius: CGFloat,
        imagePadding: CGFloat
    ) {
        self.entry = entry
        self.viewModel = viewModel
        self.contentMode = contentMode
        self.placeholderIconSize = placeholderIconSize
        self.imageCornerRadius = imageCornerRadius
        self.imagePadding = imagePadding
        _image = State(initialValue: viewModel.cachedThumbnailImage(for: entry))
    }

    var body: some View {
        let targetID = entry.thumbnailKey
        ZStack {
            if let image {
                if imageCornerRadius > 0 {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                        .clipShape(RoundedRectangle(cornerRadius: imageCornerRadius, style: .continuous))
                        .padding(imagePadding)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                        .clipped()
                }
            } else {
                Image(systemName: "photo")
                    .font(.system(size: placeholderIconSize))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if image == nil {
                image = viewModel.cachedThumbnailImage(for: entry)
            }
        }
        .onChange(of: entry.thumbnailKey) { _, _ in
            image = viewModel.cachedThumbnailImage(for: entry)
        }
        .onReceive(viewModel.thumbnailLoadedPublisher.filter { $0 == targetID }) { _ in
            image = viewModel.cachedThumbnailImage(for: entry)
        }
    }
}
