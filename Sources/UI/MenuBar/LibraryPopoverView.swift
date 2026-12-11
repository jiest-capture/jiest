import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Library Popover ViewModel

@MainActor
final class LibraryPopoverViewModel: ObservableObject {
    @Published var entries: [CaptureHistoryEntry] = []
    @Published var searchQuery: String = "" {
        didSet {
            scheduleSearchReload()
        }
    }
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
    @Published var isLoading: Bool = false
    @Published var statusMessage: String?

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
    private var thumbnailCache: [UUID: NSImage] = [:]
    private var reloadTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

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

    func refreshLocalizedStatusMessage() {
        guard statusMessage != nil else { return }
        statusMessage = Self.formattedItemCount(entries.count)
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

    func reload() {
        reloadTask?.cancel()
        let folderPath = preferencesStore.preferences.saveFolderPath
        let folderURL = URL(fileURLWithPath: (folderPath as NSString).expandingTildeInPath, isDirectory: true)
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let libraryService = system.library

        isLoading = true
        reloadTask = Task { @MainActor [weak self] in
            let fetched = await libraryService.listEntries(
                in: folderURL,
                searchQuery: query.isEmpty ? nil : query,
                limit: 120
            )
            guard let self, !Task.isCancelled else { return }
            self.entries = fetched
            self.isLoading = false
            self.statusMessage = Self.formattedItemCount(fetched.count)
        }
    }

    private func scheduleSearchReload() {
        reloadTask?.cancel()
        reloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    func thumbnailImage(for entry: CaptureHistoryEntry) -> NSImage? {
        if let cached = thumbnailCache[entry.id] {
            return cached
        }
        let sourceURL = entry.thumbnailURL ?? entry.fileURL
        if let decoded = try? tools.imageEncoding.decodeImage(from: sourceURL) {
            let thumbCG = canvas.renderer.renderThumbnail(for: decoded.image, maxPixelDimension: 320) ?? decoded.image
            let nsImage = NSImage(cgImage: thumbCG, size: NSSize(width: thumbCG.width, height: thumbCG.height))
            thumbnailCache[entry.id] = nsImage
            return nsImage
        }
        if let loaded = NSImage(contentsOf: sourceURL) {
            thumbnailCache[entry.id] = loaded
            return loaded
        }
        return nil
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
        if FileManager.default.fileExists(atPath: entry.fileURL.path) {
            coordinator?.openImageFile(entry.fileURL)
            return
        }
        let libraryService = system.library
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let capture = try? await libraryService.loadCapture(for: entry) {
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

    func deleteEntry(_ entry: CaptureHistoryEntry, deleteFromDisk: Bool = true) {
        let libraryService = system.library
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await libraryService.deleteEntry(entry, deleteFileFromDisk: deleteFromDisk)
                self.thumbnailCache.removeValue(forKey: entry.id)
                self.entries.removeAll { $0.id == entry.id }
                self.statusMessage = Self.formattedItemCount(self.entries.count)
            } catch {
                self.coordinator?.uiServices.editorWindows.showHUDNotification(
                    title: L10n.tr("hud.delete_failed"),
                    subtitle: error.localizedDescription,
                    systemImage: "exclamationmark.triangle",
                    actionTitle: nil,
                    onAction: nil
                )
            }
        }
    }

    func makeFilePromisePayload(for entry: CaptureHistoryEntry) -> (provider: NSFilePromiseProvider, previewImage: NSImage?) {
        let preview = thumbnailImage(for: entry)
        if let decoded = try? tools.imageEncoding.decodeImage(from: entry.fileURL) {
            let meta = CaptureMetadata(
                capturedAt: entry.capturedAt,
                mode: entry.mode,
                sourceAppName: entry.sourceAppName,
                backingScaleFactor: decoded.scaleFactor,
                fileURL: entry.fileURL
            )
            let provider = system.exportClipboard.makeFilePromiseProvider(
                for: decoded.image,
                metadata: meta,
                preferences: preferencesStore.preferences
            )
            return (provider, preview)
        }
        let fallbackProvider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: ExistingFilePromiseDelegate(sourceURL: entry.fileURL))
        return (fallbackProvider, preview)
    }
}

private final class ExistingFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    let sourceURL: URL

    init(sourceURL: URL) {
        self.sourceURL = sourceURL
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        sourceURL.lastPathComponent
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            try FileManager.default.copyItem(at: sourceURL, to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}

// MARK: - Library Popover SwiftUI View

struct LibraryPopoverView: View {
    @ObservedObject var viewModel: LibraryPopoverViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    private func relativeDateString(for date: Date) -> String {
        let fmt = RelativeDateTimeFormatter()
        fmt.unitsStyle = .abbreviated
        fmt.locale = localization.resolvedLanguage.locale
        return fmt.localizedString(for: date, relativeTo: Date())
    }

    var body: some View {
        VStack(spacing: 0) {
            quickCaptureActionBar
            Divider().opacity(0.6)
            searchAndLayoutBar
            Divider().opacity(0.6)
            galleryContent
            Divider().opacity(0.6)
            footerBar
        }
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
                quickActionButton("uiwindow.split.2x1", tooltip: L10n.tr("library.tooltip.any_window")) {
                    viewModel.triggerCapture(.anyWindow)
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

    // MARK: - Search & Layout Switcher

    private var searchAndLayoutBar: some View {
        HStack(spacing: 8) {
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

            Picker(L10n.tr("library.layout"), selection: $viewModel.layoutMode) {
                ForEach(LibraryLayoutMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 120)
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

    // MARK: - Gallery Content

    @ViewBuilder
    private var galleryContent: some View {
        if viewModel.entries.isEmpty && !viewModel.isLoading {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "photo.stack")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(viewModel.searchQuery.isEmpty ? L10n.tr("library.empty_title") : L10n.tr("library.empty_search_title"))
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
                        ForEach(viewModel.entries) { entry in
                            fileListRow(for: entry)
                        }
                    }
                    .padding(8)
                case .smallTiles:
                    tileGrid(minWidth: 84, height: 68)
                case .mediumTiles:
                    tileGrid(minWidth: 148, height: 108)
                case .largeTiles:
                    tileGrid(minWidth: 250, height: 170)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func tileGrid(minWidth: CGFloat, height: CGFloat) -> some View {
        let columns = [GridItem(.adaptive(minimum: minWidth, maximum: minWidth + 110), spacing: 8)]
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(viewModel.entries) { entry in
                galleryTile(for: entry, height: height)
            }
        }
        .padding(10)
    }

    private func galleryTile(for entry: CaptureHistoryEntry, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                if let nsImg = viewModel.thumbnailImage(for: entry) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .padding(3)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 20))
                        .foregroundStyle(.tertiary)
                }

                DragOutOverlayRepresentable(
                    tooltip: L10n.tr("library.drag_export_tooltip", entry.fileURL.lastPathComponent),
                    providerFactory: { viewModel.makeFilePromisePayload(for: entry) },
                    onClick: { viewModel.openEntryInEditor(entry) }
                )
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
        }
        .contextMenu { entryContextMenu(for: entry) }
    }

    private func fileListRow(for entry: CaptureHistoryEntry) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                if let nsImg = viewModel.thumbnailImage(for: entry) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .clipped()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 44, height: 32)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.fileURL.lastPathComponent)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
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
            }
            Spacer()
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
                onClick: { viewModel.openEntryInEditor(entry) }
            )
        }
        .contextMenu { entryContextMenu(for: entry) }
    }

    @ViewBuilder
    private func entryContextMenu(for entry: CaptureHistoryEntry) -> some View {
        Button(L10n.tr("library.context.open_in_editor")) { viewModel.openEntryInEditor(entry) }
        Button(L10n.tr("library.context.copy_image")) { viewModel.copyEntry(entry) }
        Button(L10n.tr("library.context.pin_to_screen")) { viewModel.pinEntry(entry) }
        Divider()
        Button(L10n.tr("library.context.reveal_in_finder")) { viewModel.revealInFinder(entry) }
        Divider()
        Button(L10n.tr("common.delete"), role: .destructive) { viewModel.deleteEntry(entry, deleteFromDisk: true) }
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
