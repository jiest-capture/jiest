import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Custom Floating Panel Supporting Header Reposition + Preview-Area Whole-Window Drag

@MainActor
final class CaptureStackFloatingPanel: NSPanel, NSDraggingSource {
    /// Returns `true` when the transaction has ended (`.committed`) and whole-window drag-out is enabled.
    var isWholeWindowDragEnabled: (@MainActor () -> Bool)?
    /// Returns `true` when the expanded thumbnail list is visible so drags inside the scroll list are not hijacked.
    var isExpandedListVisible: (@MainActor () -> Bool)?
    /// Supplies materialized files + card snapshot + per-item thumbnails when a whole-window drag begins.
    var prepareDragPayload: (@MainActor () -> CaptureStackDragPayload?)?
    var onDragWillBegin: (@MainActor (NSPoint) -> Void)?
    var onDragMoved: (@MainActor (NSPoint) -> Void)?
    var onDragEnded: (@MainActor (NSPoint, NSPoint, NSDragOperation) -> Void)?
    /// Called when the user finishes repositioning the panel via its header bar.
    var onPanelRepositioned: (@MainActor (NSRect) -> Void)?

    private var dragCandidateDownInWindow: NSPoint?
    private var dragGrabOffsetFromOrigin: NSPoint = .zero
    private var isDraggingWholeWindow = false
    private var isRepositioningPanel = false
    private var repositionStartMouseScreen: NSPoint = .zero
    private var repositionStartOrigin: NSPoint = .zero

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let loc = event.locationInWindow
            let panelHeight = contentView?.bounds.height ?? frame.height
            let isInHeaderBand = loc.y >= panelHeight - 40
            let isInBottomBar = loc.y <= 44
            let isInExpandedListBand = (isExpandedListVisible?() == true) && (loc.y > 44 && loc.y < 196)

            if isInHeaderBand && loc.x < (frame.width - 68) {
                isRepositioningPanel = true
                repositionStartMouseScreen = NSEvent.mouseLocation
                repositionStartOrigin = frame.origin
                dragCandidateDownInWindow = nil
            } else if isWholeWindowDragEnabled?() == true && !isInBottomBar && !isInExpandedListBand {
                isRepositioningPanel = false
                dragCandidateDownInWindow = loc
                dragGrabOffsetFromOrigin = loc
            } else {
                isRepositioningPanel = false
                dragCandidateDownInWindow = nil
            }
            super.sendEvent(event)

        case .leftMouseDragged:
            if isRepositioningPanel {
                let now = NSEvent.mouseLocation
                let nextOrigin = NSPoint(
                    x: repositionStartOrigin.x + (now.x - repositionStartMouseScreen.x),
                    y: repositionStartOrigin.y + (now.y - repositionStartMouseScreen.y)
                )
                setFrameOrigin(nextOrigin)
                return
            }

            if !isDraggingWholeWindow,
               isWholeWindowDragEnabled?() == true,
               let downPt = dragCandidateDownInWindow {
                let curPt = event.locationInWindow
                if hypot(curPt.x - downPt.x, curPt.y - downPt.y) >= 4.0 {
                    dragCandidateDownInWindow = nil
                    if startWholeWindowDraggingSession(with: event) {
                        return
                    }
                }
            }
            super.sendEvent(event)

        case .leftMouseUp:
            if isRepositioningPanel {
                isRepositioningPanel = false
                snapFrameToScreenEdges()
                onPanelRepositioned?(frame)
            }
            dragCandidateDownInWindow = nil
            super.sendEvent(event)

        default:
            super.sendEvent(event)
        }
    }

    private func snapFrameToScreenEdges() {
        let threshold: CGFloat = 14
        let current = frame
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(current) }) ?? NSScreen.main else {
            return
        }
        let visible = screen.visibleFrame
        var origin = current.origin
        if abs(origin.x - visible.minX) <= threshold {
            origin.x = visible.minX + 8
        } else if abs(current.maxX - visible.maxX) <= threshold {
            origin.x = visible.maxX - current.width - 8
        }
        if abs(origin.y - visible.minY) <= threshold {
            origin.y = visible.minY + 8
        } else if abs(current.maxY - visible.maxY) <= threshold {
            origin.y = visible.maxY - current.height - 8
        }
        if origin != current.origin {
            setFrameOrigin(origin)
        }
    }

    private func startWholeWindowDraggingSession(with event: NSEvent) -> Bool {
        guard let hostView = contentView,
              let payload = prepareDragPayload?(),
              !payload.files.isEmpty else {
            return false
        }

        let baseBounds = hostView.bounds
        let cardSize = NSSize(
            width: max(180, baseBounds.width),
            height: max(110, baseBounds.height)
        )
        let primaryFrame = NSRect(origin: .zero, size: cardSize)

        var draggingItems: [NSDraggingItem] = []
        draggingItems.reserveCapacity(payload.files.count)

        for (index, file) in payload.files.enumerated() {
            let nsURL = file.fileURL as NSURL
            let item = NSDraggingItem(pasteboardWriter: nsURL)
            if index == 0 {
                let topImage = payload.windowSnapshot
                    ?? payload.thumbnails.first
                    ?? NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: file.filename)
                item.setDraggingFrame(primaryFrame, contents: topImage)
            } else {
                let layerOffset = CGFloat(min(index, 4)) * 4.0
                let thumbSize = NSSize(width: min(140, cardSize.width * 0.65), height: min(96, cardSize.height * 0.55))
                let stackedFrame = NSRect(
                    x: (cardSize.width - thumbSize.width) * 0.5 + layerOffset,
                    y: (cardSize.height - thumbSize.height) * 0.5 - layerOffset,
                    width: thumbSize.width,
                    height: thumbSize.height
                )
                let thumb = index < payload.thumbnails.count ? payload.thumbnails[index] : payload.thumbnails.first
                let fallback = thumb ?? NSImage(systemSymbolName: "photo", accessibilityDescription: file.filename)
                item.setDraggingFrame(stackedFrame, contents: fallback)
            }
            draggingItems.append(item)
        }

        isDraggingWholeWindow = true
        let session = hostView.beginDraggingSession(with: draggingItems, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .none
        return true
    }

    // MARK: - NSDraggingSource

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        _ = (session, context)
        return [.copy, .generic]
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        _ = session
        return true
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        _ = session
        onDragWillBegin?(screenPoint)
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        _ = session
        onDragMoved?(screenPoint)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        _ = session
        isDraggingWholeWindow = false
        onDragEnded?(screenPoint, dragGrabOffsetFromOrigin, operation)
    }
}

struct CaptureStackDragPayload {
    let files: [MaterializedStackFile]
    let windowSnapshot: NSImage?
    let thumbnails: [NSImage]
}

struct BatchUploadState: Equatable {
    var total: Int = 0
    var completed: Int = 0
    var failedCount: Int = 0
    var isRunning: Bool = false
}

// MARK: - Capture Stack ViewModel

@MainActor
final class CaptureStackViewModel: ObservableObject {
    @Published var state: CaptureStackTransactionState = .idle
    @Published var items: [CaptureStackItem] = []
    @Published var selectedItemID: UUID?
    @Published var isListExpanded: Bool = false
    @Published var isUploadingSequentially: Bool = false
    @Published var batchUploadState: BatchUploadState = BatchUploadState()
    @Published var thumbnails: [UUID: NSImage] = [:]

    var selectedIndex: Int? {
        guard let selectedItemID else { return items.isEmpty ? nil : items.count - 1 }
        return items.firstIndex { $0.id == selectedItemID } ?? (items.isEmpty ? nil : items.count - 1)
    }

    var selectedItem: CaptureStackItem? {
        guard let idx = selectedIndex, items.indices.contains(idx) else { return nil }
        return items[idx]
    }

    func moveItem(id: UUID, delta: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + delta
        guard items.indices.contains(destination) else { return }
        items.move(fromOffsets: IndexSet(integer: index), toOffset: destination > index ? destination + 1 : destination)
    }
}

// MARK: - Capture Stack Floating Window & Staging Buffer Manager (`CaptureStackManaging`)

@MainActor
public final class CaptureStackWindowManager: CaptureStackManaging {
    static let compactPanelSize = NSSize(width: 304, height: 228)
    static let expandedPanelSize = NSSize(width: 304, height: 380)
    static let topLeftScreenMargin: CGFloat = 20
    private static let savedAnchorTopLeftKey = "com.jiest.captureStack.anchorTopLeft"

    private let preferencesStore: PreferencesStore
    private let canvas: CanvasModuleServices
    private let tools: ToolsModuleServices
    private let system: SystemModuleServices
    private let browserUploadBridge: BrowserStackUploadBridge
    private let fileManager: FileManager
    private let filenameEngine = FilenameTemplateEngine()

    private weak var coordinator: (any AppCoordinating)?
    let viewModel = CaptureStackViewModel()

    private var panel: CaptureStackFloatingPanel?
    private var hostingController: NSHostingController<CaptureStackFloatingView>?
    public private(set) var initialAnchorOrigin: CGPoint?
    private var anchorScreenTopLeft: CGPoint?
    private var nextSequenceNumber: Int = 1

    private var stagingSessionDirectoryURL: URL?
    private var materializedCache: [UUID: MaterializedStackFile] = [:]
    private var languageCancellable: AnyCancellable?

    // 12-second soft-delete undo buffer
    private struct SoftDeletedItem {
        let item: CaptureStackItem
        let index: Int
        let thumbnail: NSImage?
    }
    private var lastRemovedItem: SoftDeletedItem?
    private var undoClearTask: Task<Void, Never>?
    private var batchUploadTask: Task<Void, Never>?

    /// Count of completed drag sessions (exposed for deterministic unit-test verification).
    public private(set) var completedDragCount: Int = 0
    public private(set) var lastDropOutcome: BrowserStackDropOutcome?

    public var state: CaptureStackTransactionState {
        viewModel.state
    }

    public var items: [CaptureStackItem] {
        viewModel.items
    }

    public var selectedItemID: UUID? {
        get { viewModel.selectedItemID }
        set { viewModel.selectedItemID = newValue }
    }

    public var isFloatingWindowVisible: Bool {
        if UIRuntimeEnvironment.isUnitTestHost {
            return viewModel.state != .idle && panel != nil
        }
        return panel?.isVisible == true
    }

    public var currentWindowFrame: CGRect? {
        panel?.frame
    }

    public init(
        preferencesStore: PreferencesStore,
        canvas: CanvasModuleServices,
        tools: ToolsModuleServices,
        system: SystemModuleServices,
        browserUploadBridge: BrowserStackUploadBridge? = nil,
        fileManager: FileManager = .default
    ) {
        self.preferencesStore = preferencesStore
        self.canvas = canvas
        self.tools = tools
        self.system = system
        self.browserUploadBridge = browserUploadBridge ?? BrowserStackUploadBridge()
        self.fileManager = fileManager

        languageCancellable = NotificationCenter.default.publisher(for: .jiestLanguageDidChange)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.viewModel.objectWillChange.send()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.viewModel.objectWillChange.send()
                    }
                }
            }
    }

    public func configure(coordinator: any AppCoordinating) {
        self.coordinator = coordinator
    }

    // MARK: - Transaction State Machine (`开启事务` / `结束事务`)

    public func toggleTransaction() {
        switch viewModel.state {
        case .idle, .committed:
            startTransaction()
        case .recording:
            finishTransaction()
        }
    }

    public func startTransaction() {
        viewModel.state = .recording
        ensureFloatingPanelPresentedAtTopLeft()
    }

    public func finishTransaction() {
        syncActiveEditorDocumentIfStaged()

        if viewModel.items.isEmpty {
            hideFloatingPanelOnly()
            viewModel.state = .idle
            return
        }

        viewModel.state = .committed
        ensureFloatingPanelPresentedAtTopLeft()
        _ = try? materializeDragFiles()
    }

    // MARK: - Pushing & Live-Editing Screenshots in the Stack

    public func importRecentHistory(limit: Int = 5) {
        if viewModel.state == .idle {
            viewModel.state = .recording
        }
        let existing = Set(viewModel.items.map(\.id))
        let recent = system.sessionHistory.allDocuments().filter { !existing.contains($0.id) }.suffix(limit)
        for document in recent {
            pushCapture(document)
        }
        ensureFloatingPanelPresentedAtTopLeft()
    }

    public func pushCapture(_ document: ScreenshotDocument) {
        if viewModel.state == .idle {
            viewModel.state = .recording
        }

        if let existingIdx = viewModel.items.firstIndex(where: { $0.id == document.id }) {
            viewModel.items[existingIdx].document = document
            viewModel.items[existingIdx].revision += 1
            if let stale = materializedCache.removeValue(forKey: document.id) {
                try? fileManager.removeItem(at: stale.fileURL)
            }
            refreshThumbnail(for: document)
            viewModel.selectedItemID = document.id
            ensureFloatingPanelPresentedAtTopLeft()
            return
        }

        let seq = nextSequenceNumber
        nextSequenceNumber += 1
        let item = CaptureStackItem(
            document: document,
            capturedAt: document.metadata.capturedAt,
            sequenceNumber: seq,
            revision: 1
        )
        viewModel.items.append(item)
        viewModel.selectedItemID = item.id
        refreshThumbnail(for: document)
        ensureFloatingPanelPresentedAtTopLeft()
    }

    public func updateDocument(_ document: ScreenshotDocument) {
        guard let idx = viewModel.items.firstIndex(where: { $0.id == document.id }) else {
            return
        }
        viewModel.items[idx].document = document
        viewModel.items[idx].revision += 1
        if let stale = materializedCache.removeValue(forKey: document.id) {
            try? fileManager.removeItem(at: stale.fileURL)
        }
        refreshThumbnail(for: document)
    }

    /// Removes any screenshot (first, middle, or last) from the stack with a 12-second soft-delete undo buffer.
    @discardableResult
    public func removeItem(id: UUID) -> Bool {
        guard let removedIndex = viewModel.items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let removedItem = viewModel.items[removedIndex]
        let removedThumb = viewModel.thumbnails[id]
        let wasSelected = (viewModel.selectedItem?.id == id)

        lastRemovedItem = SoftDeletedItem(item: removedItem, index: removedIndex, thumbnail: removedThumb)
        undoClearTask?.cancel()
        undoClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.lastRemovedItem = nil
        }

        viewModel.items.remove(at: removedIndex)
        viewModel.thumbnails.removeValue(forKey: id)
        if let stale = materializedCache.removeValue(forKey: id) {
            try? fileManager.removeItem(at: stale.fileURL)
        }

        if viewModel.items.isEmpty {
            viewModel.selectedItemID = nil
            if viewModel.isListExpanded {
                viewModel.isListExpanded = false
                resizeFloatingPanelPreservingTopLeftAnchor(animated: !UIRuntimeEnvironment.isUnitTestHost)
            }
        } else if wasSelected || viewModel.selectedItemID == nil || !viewModel.items.contains(where: { $0.id == viewModel.selectedItemID }) {
            let clampedIndex = min(removedIndex, viewModel.items.count - 1)
            viewModel.selectedItemID = viewModel.items[clampedIndex].id
        }

        coordinator?.uiServices.menuBar.refreshMenu()
        if !UIRuntimeEnvironment.isUnitTestHost {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.stack_removed_item", removedItem.sequenceNumber),
                subtitle: L10n.tr("hud.stack_removed_undo_subtitle"),
                systemImage: "trash",
                actionTitle: L10n.tr("stack.action.undo"),
                onAction: { [weak self] in
                    self?.undoLastRemoval()
                }
            )
        }
        return true
    }

    @discardableResult
    public func undoLastRemoval() -> Bool {
        guard let soft = lastRemovedItem else { return false }
        lastRemovedItem = nil
        undoClearTask?.cancel()
        undoClearTask = nil

        let insertIndex = min(soft.index, viewModel.items.count)
        viewModel.items.insert(soft.item, at: insertIndex)
        if let thumb = soft.thumbnail {
            viewModel.thumbnails[soft.item.id] = thumb
        } else {
            refreshThumbnail(for: soft.item.document)
        }
        viewModel.selectedItemID = soft.item.id
        coordinator?.uiServices.menuBar.refreshMenu()
        return true
    }

    @discardableResult
    public func removeSelectedItem() -> Bool {
        guard let id = viewModel.selectedItem?.id else { return false }
        return removeItem(id: id)
    }

    public func openItemInEditor(id: UUID) {
        syncActiveEditorDocumentIfStaged()
        guard let item = viewModel.items.first(where: { $0.id == id }) else { return }
        viewModel.selectedItemID = id
        coordinator?.uiServices.editorWindows.openEditor(for: item.document)
    }

    public func selectPreviousItem() {
        guard !viewModel.items.isEmpty else { return }
        let current = viewModel.selectedIndex ?? (viewModel.items.count - 1)
        let prev = (current - 1 + viewModel.items.count) % viewModel.items.count
        viewModel.selectedItemID = viewModel.items[prev].id
    }

    public func selectNextItem() {
        guard !viewModel.items.isEmpty else { return }
        let current = viewModel.selectedIndex ?? 0
        let next = (current + 1) % viewModel.items.count
        viewModel.selectedItemID = viewModel.items[next].id
    }

    public func toggleExpandedList() {
        viewModel.isListExpanded.toggle()
        resizeFloatingPanelPreservingTopLeftAnchor(animated: !UIRuntimeEnvironment.isUnitTestHost)
    }

    // MARK: - Collage & Before/After Composition Export (`CollageCompositor`)

    public func composeCollageAndOpenEditor(layout: CollageLayout) {
        syncActiveEditorDocumentIfStaged()
        guard viewModel.items.count >= 2 else {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.stack_collage_min_items"),
                subtitle: nil,
                systemImage: "rectangle.split.2x2",
                actionTitle: nil,
                onAction: nil
            )
            return
        }

        do {
            let images = try viewModel.items.map { try renderFullDocument($0.document) }
            let config = CollageConfig(layout: layout)
            let composed = try CollageCompositor.compose(images: images, config: config)
            let scale = viewModel.items.first?.document.scaleFactor ?? 2.0
            let metadata = CaptureMetadata(
                capturedAt: Date(),
                mode: .area,
                sourceWindowTitle: "Collage (\(images.count))",
                backingScaleFactor: scale
            )
            let result = CaptureResult(image: composed, scaleFactor: scale, metadata: metadata)
            let doc = ScreenshotDocument(
                captureResult: result,
                defaultBackdrop: preferencesStore.preferences.defaultBackdrop
            )
            coordinator?.uiServices.editorWindows.openEditor(for: doc)
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.stack_collage_failed"),
                subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    // MARK: - Cloud Batch Upload with Progress, Cancel & Retry

    public func uploadAllToCloud() {
        syncActiveEditorDocumentIfStaged()
        guard !viewModel.items.isEmpty, !viewModel.batchUploadState.isRunning else { return }

        let prefs = preferencesStore.preferences
        var cloudConfig = prefs.cloudUploadConfig
        if (cloudConfig.activeProvider == .s3Compatible || cloudConfig.activeProvider == .cloudflareR2),
           !cloudConfig.s3Config.isConfigured,
           prefs.s3UploadConfig.isConfigured {
            cloudConfig.s3Config = prefs.s3UploadConfig
        }

        let finalCloudConfig = cloudConfig
        let itemsSnapshot = viewModel.items
        viewModel.batchUploadState = BatchUploadState(
            total: itemsSnapshot.count,
            completed: 0,
            failedCount: 0,
            isRunning: true
        )

        batchUploadTask?.cancel()
        batchUploadTask = Task { @MainActor [weak self] in
            await self?.performBatchUpload(
                itemsSnapshot: itemsSnapshot,
                prefs: prefs,
                cloudConfig: finalCloudConfig
            )
        }
    }

    private func performBatchUpload(
        itemsSnapshot: [CaptureStackItem],
        prefs: AppPreferences,
        cloudConfig: CloudUploadConfig
    ) async {
        var copiedLines: [String] = []
        for item in itemsSnapshot {
            if Task.isCancelled { break }
            do {
                guard viewModel.items.contains(where: { $0.id == item.id && $0.revision == item.revision }) else {
                    throw JiestError.imageProcessingFailed(L10n.tr("redact.output_changed"))
                }
                let rendered = try renderFullDocument(item.document)
                let encoded = try tools.imageEncoding.encode(
                    rendered,
                    format: prefs.saveFormat,
                    quality: prefs.lossyQuality,
                    scaleFactor: max(item.document.scaleFactor, 1.0),
                    downscaleTo1x: prefs.downscaleRetinaTo1x
                )
                let ctx = FilenameTemplateEngine.Context(
                    date: item.capturedAt,
                    metadata: item.document.metadata,
                    pixelSize: CGSize(width: rendered.width, height: rendered.height)
                )
                let base = filenameEngine.renderBaseName(template: prefs.filenameTemplate, context: ctx)
                let filename = "\(base)-\(item.sequenceNumber).\(encoded.resolvedFormat.fileExtension)"
                let outcome = try await system.cloudUploadRouter.upload(
                    data: encoded.data,
                    filename: filename,
                    contentType: encoded.resolvedFormat.mimeType,
                    config: cloudConfig
                )
                copiedLines.append(outcome.formattedClipboardText)
                viewModel.batchUploadState.completed += 1
            } catch {
                viewModel.batchUploadState.failedCount += 1
            }
        }

        viewModel.batchUploadState.isRunning = false
        if !copiedLines.isEmpty {
            system.exportClipboard.copyTextToClipboard(copiedLines.joined(separator: "\n"))
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            let failed = viewModel.batchUploadState.failedCount
            let retryAction: (@MainActor () -> Void)? = failed > 0 ? { @MainActor [weak self] in
                guard let self else { return }
                self.uploadAllToCloud()
            } : nil
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: failed == 0
                    ? L10n.tr("hud.stack_batch_upload_done", copiedLines.count)
                    : L10n.tr("hud.stack_batch_upload_partial", copiedLines.count, failed),
                subtitle: L10n.tr("hud.stack_batch_upload_subtitle"),
                systemImage: "icloud.and.arrow.up",
                actionTitle: failed > 0 ? L10n.tr("stack.action.retry") : nil,
                onAction: retryAction
            )
        } else if !Task.isCancelled {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.stack_batch_upload_failed"),
                subtitle: L10n.tr("hud.stack_batch_upload_failed_subtitle"),
                systemImage: "exclamationmark.triangle",
                actionTitle: L10n.tr("stack.action.retry"),
                onAction: { [weak self] in self?.uploadAllToCloud() }
            )
        }
    }

    public func cancelBatchUpload() {
        batchUploadTask?.cancel()
        batchUploadTask = nil
        viewModel.batchUploadState.isRunning = false
    }

    // MARK: - Materializing Drag Files for Web Uploads & Native Apps

    public func materializeDragFiles() throws -> [MaterializedStackFile] {
        syncActiveEditorDocumentIfStaged()
        guard !viewModel.items.isEmpty else { return [] }

        let dirURL = try ensureStagingDirectory()
        let prefs = preferencesStore.preferences
        let dragRequestedFormat: ImageExportFormat = {
            switch prefs.saveFormat {
            case .png: return .png
            case .jpeg: return .jpeg
            case .autoPngJpeg, .webp, .heic, .pdf: return .autoPngJpeg
            }
        }()

        var results: [MaterializedStackFile] = []
        results.reserveCapacity(viewModel.items.count)
        var usedFilenames = Set<String>()

        for item in viewModel.items {
            try item.document.requireOutputReady()
            if let cached = materializedCache[item.id],
               cached.revision == item.revision,
               fileManager.fileExists(atPath: cached.fileURL.path) {
                usedFilenames.insert(cached.filename)
                results.append(cached)
                continue
            }

            let rendered = try renderFullDocument(item.document)
            let encoded = try tools.imageEncoding.encode(
                rendered,
                format: dragRequestedFormat,
                quality: prefs.lossyQuality,
                scaleFactor: max(item.document.scaleFactor, 1.0),
                downscaleTo1x: prefs.downscaleRetinaTo1x
            )

            let context = FilenameTemplateEngine.Context(
                date: item.capturedAt,
                metadata: item.document.metadata,
                pixelSize: CGSize(width: rendered.width, height: rendered.height)
            )
            let base = filenameEngine.renderBaseName(template: prefs.filenameTemplate, context: context)
            let ext = encoded.resolvedFormat.fileExtension

            var candidateName = "\(base)-\(item.sequenceNumber).\(ext)"
            var collisionCounter = 2
            while usedFilenames.contains(candidateName) {
                candidateName = "\(base)-\(item.sequenceNumber)-\(collisionCounter).\(ext)"
                collisionCounter += 1
            }
            usedFilenames.insert(candidateName)

            let rawFileURL = dirURL.appendingPathComponent(candidateName, isDirectory: false)
            try encoded.data.write(to: rawFileURL, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: rawFileURL.path)
            let canonicalFileURL = Self.resolveKernelRealPath(for: rawFileURL, isDirectory: false)

            let materialized = MaterializedStackFile(
                itemID: item.id,
                revision: item.revision,
                filename: candidateName,
                mimeType: encoded.resolvedFormat.mimeType,
                fileURL: canonicalFileURL,
                byteCount: encoded.data.count
            )
            materializedCache[item.id] = materialized
            results.append(materialized)
        }

        return results
    }

    // MARK: - Batch Save All Screenshots to User-Selected Directory

    @discardableResult
    public func saveAll(to directoryURL: URL) throws -> [URL] {
        syncActiveEditorDocumentIfStaged()
        guard !viewModel.items.isEmpty else { return [] }

        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let prefs = preferencesStore.preferences
        var savedURLs: [URL] = []
        savedURLs.reserveCapacity(viewModel.items.count)

        for item in viewModel.items {
            let rendered = try renderFullDocument(item.document)
            let requestedFormat = prefs.saveFormat
            let encoded = try tools.imageEncoding.encode(
                rendered,
                format: requestedFormat,
                quality: prefs.lossyQuality,
                scaleFactor: max(item.document.scaleFactor, 1.0),
                downscaleTo1x: prefs.downscaleRetinaTo1x
            )

            let context = FilenameTemplateEngine.Context(
                date: item.capturedAt,
                metadata: item.document.metadata,
                pixelSize: CGSize(width: rendered.width, height: rendered.height)
            )
            let targetURL = filenameEngine.makeUniqueFileURL(
                in: directoryURL,
                template: prefs.filenameTemplate,
                format: encoded.resolvedFormat,
                context: context,
                fileManager: fileManager
            )
            try encoded.data.write(to: targetURL, options: .atomic)
            savedURLs.append(targetURL)
        }

        coordinator?.uiServices.menuBar.flashConfirmationIcon()
        coordinator?.uiServices.editorWindows.showHUDNotification(
            title: L10n.tr("hud.stack_saved_all", savedURLs.count),
            subtitle: directoryURL.lastPathComponent,
            systemImage: "folder.badge.plus",
            actionTitle: nil,
            onAction: nil
        )
        return savedURLs
    }

    public func promptAndSaveAll() {
        guard !viewModel.items.isEmpty else { return }
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }

        let openPanel = NSOpenPanel()
        openPanel.title = L10n.tr("stack.save_panel.title")
        openPanel.prompt = L10n.tr("stack.save_panel.prompt")
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.canCreateDirectories = true
        openPanel.allowsMultipleSelection = false

        let defaultFolder = (preferencesStore.preferences.saveFolderPath as NSString).expandingTildeInPath
        let defaultURL = URL(fileURLWithPath: defaultFolder, isDirectory: true)
        if fileManager.fileExists(atPath: defaultURL.path) {
            openPanel.directoryURL = defaultURL
        }

        NSApp.activate(ignoringOtherApps: true)
        openPanel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self, response == .OK, let folderURL = openPanel.url else { return }
                do {
                    _ = try self.saveAll(to: folderURL)
                } catch {
                    self.coordinator?.uiServices.editorWindows.showHUDNotification(
                        title: L10n.tr("hud.save_failed"),
                        subtitle: error.localizedDescription,
                        systemImage: "exclamationmark.triangle",
                        actionTitle: nil,
                        onAction: nil
                    )
                }
            }
        }
    }

    // MARK: - Snap-Back After Drag & Manual Close Destruction

    public func resetFloatingWindowToInitialPosition(animated: Bool) {
        guard let panel else { return }
        let targetOrigin = computeCurrentAnchorOrigin(for: panel.frame.size)
        initialAnchorOrigin = targetOrigin
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1.0

        if animated && !UIRuntimeEnvironment.isUnitTestHost {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.26
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrameOrigin(targetOrigin)
            }
        } else {
            panel.setFrameOrigin(targetOrigin)
        }
    }

    @discardableResult
    public func handleCompletedWholeWindowDrag(
        endedAt dropScreenPoint: NSPoint,
        grabOffset: NSPoint = .zero,
        operation: NSDragOperation = .copy,
        animatedSnapBack: Bool = true
    ) async -> BrowserStackDropOutcome {
        let files = (try? materializeDragFiles()) ?? []

        if let panel {
            let releaseOrigin = NSPoint(
                x: dropScreenPoint.x - grabOffset.x,
                y: dropScreenPoint.y - grabOffset.y
            )
            panel.setFrameOrigin(releaseOrigin)
            panel.alphaValue = 1.0
            panel.ignoresMouseEvents = false
        }

        resetFloatingWindowToInitialPosition(animated: animatedSnapBack)
        completedDragCount += 1

        viewModel.isUploadingSequentially = true
        let outcome = await browserUploadBridge.finalizeDrop(
            atAppKitScreenPoint: dropScreenPoint,
            files: files,
            operation: operation
        )
        viewModel.isUploadingSequentially = false
        lastDropOutcome = outcome

        switch outcome {
        case .webSequentialSingleFile(let count):
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.stack_uploaded_sequential", count),
                subtitle: L10n.tr("hud.stack_uploaded_sequential_subtitle"),
                systemImage: "arrow.up.doc.on.clipboard",
                actionTitle: nil,
                onAction: nil
            )
        case .webNativeFallback(let appleEventsDisabled) where appleEventsDisabled && files.count > 1:
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.stack_browser_js_tip_title"),
                subtitle: L10n.tr("hud.stack_browser_js_tip_subtitle"),
                systemImage: "info.circle",
                actionTitle: nil,
                onAction: nil
            )
        case .webBatchMultiFile, .nativeAppPassThrough, .webNativeFallback:
            break
        }

        return outcome
    }

    public func closeFloatingWindowAndDestroyData() {
        batchUploadTask?.cancel()
        batchUploadTask = nil
        undoClearTask?.cancel()
        undoClearTask = nil
        lastRemovedItem = nil

        hideFloatingPanelOnly()
        panel?.close()
        panel = nil
        hostingController = nil
        initialAnchorOrigin = nil
        anchorScreenTopLeft = nil

        viewModel.items.removeAll()
        viewModel.thumbnails.removeAll()
        viewModel.selectedItemID = nil
        viewModel.isListExpanded = false
        viewModel.isUploadingSequentially = false
        viewModel.batchUploadState = BatchUploadState()
        viewModel.state = .idle
        nextSequenceNumber = 1
        materializedCache.removeAll()

        if let dir = stagingSessionDirectoryURL {
            try? fileManager.removeItem(at: dir)
            stagingSessionDirectoryURL = nil
        }
    }

    // MARK: - Internal Window & Rendering Helpers

    private func ensureFloatingPanelPresentedAtTopLeft() {
        let size = viewModel.isListExpanded ? Self.expandedPanelSize : Self.compactPanelSize

        if let existingPanel = panel {
            if initialAnchorOrigin == nil {
                let frame = Self.restoredOrDefaultFrame(size: size)
                anchorScreenTopLeft = CGPoint(x: frame.minX, y: frame.maxY)
                initialAnchorOrigin = frame.origin
                existingPanel.setFrame(frame, display: true)
            }
            if !UIRuntimeEnvironment.isUnitTestHost {
                existingPanel.alphaValue = 1.0
                existingPanel.ignoresMouseEvents = false
                existingPanel.orderFrontRegardless()
            }
            return
        }

        let frame = Self.restoredOrDefaultFrame(size: size)
        anchorScreenTopLeft = CGPoint(x: frame.minX, y: frame.maxY)
        initialAnchorOrigin = frame.origin

        let newPanel = CaptureStackFloatingPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .floating
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.isMovableByWindowBackground = false
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false

        newPanel.isWholeWindowDragEnabled = { [weak self] in
            guard let self else { return false }
            return self.viewModel.state == .committed && !self.viewModel.items.isEmpty
        }
        newPanel.isExpandedListVisible = { [weak self] in
            self?.viewModel.isListExpanded == true
        }
        newPanel.prepareDragPayload = { [weak self] in
            self?.buildWholeWindowDragPayload()
        }
        newPanel.onDragWillBegin = { [weak self] screenPoint in
            guard let self else { return }
            self.panel?.ignoresMouseEvents = true
            self.panel?.alphaValue = 0.0
            self.browserUploadBridge.armIfHoveringBrowser(
                atAppKitScreenPoint: screenPoint,
                expectedFileCount: self.viewModel.items.count
            )
        }
        newPanel.onDragMoved = { [weak self] screenPoint in
            guard let self else { return }
            self.browserUploadBridge.armIfHoveringBrowser(
                atAppKitScreenPoint: screenPoint,
                expectedFileCount: self.viewModel.items.count
            )
        }
        newPanel.onDragEnded = { [weak self] screenPoint, grabOffset, operation in
            guard let self else { return }
            Task { @MainActor [weak self] in
                _ = await self?.handleCompletedWholeWindowDrag(
                    endedAt: screenPoint,
                    grabOffset: grabOffset,
                    operation: operation
                )
            }
        }
        newPanel.onPanelRepositioned = { [weak self] updatedFrame in
            guard let self else { return }
            let topLeft = CGPoint(x: updatedFrame.minX, y: updatedFrame.maxY)
            self.anchorScreenTopLeft = topLeft
            self.initialAnchorOrigin = updatedFrame.origin
            Self.saveAnchorTopLeft(topLeft)
        }

        let rootView = CaptureStackFloatingView(
            viewModel: viewModel,
            onToggleTransaction: { [weak self] in
                self?.coordinator?.toggleCaptureStackTransaction()
            },
            onEditSelected: { [weak self] in
                guard let self, let id = self.viewModel.selectedItem?.id else { return }
                self.openItemInEditor(id: id)
            },
            onEditItem: { [weak self] id in
                self?.openItemInEditor(id: id)
            },
            onRemoveSelected: { [weak self] in
                _ = self?.removeSelectedItem()
            },
            onRemoveItem: { [weak self] id in
                _ = self?.removeItem(id: id)
            },
            onSelectPrevious: { [weak self] in
                self?.selectPreviousItem()
            },
            onSelectNext: { [weak self] in
                self?.selectNextItem()
            },
            onToggleExpand: { [weak self] in
                self?.toggleExpandedList()
            },
            onSaveAll: { [weak self] in
                self?.promptAndSaveAll()
            },
            onImportRecent: { [weak self] in
                self?.importRecentHistory()
            },
            onComposeCollage: { [weak self] layout in
                self?.composeCollageAndOpenEditor(layout: layout)
            },
            onBatchUpload: { [weak self] in
                self?.uploadAllToCloud()
            },
            onCancelBatchUpload: { [weak self] in
                self?.cancelBatchUpload()
            },
            onManualClose: { [weak self] in
                self?.coordinator?.closeCaptureStack()
            }
        )

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        newPanel.contentViewController = hosting
        newPanel.setFrame(frame, display: true)

        self.panel = newPanel
        self.hostingController = hosting

        if !UIRuntimeEnvironment.isUnitTestHost {
            newPanel.orderFrontRegardless()
        }
    }

    private func hideFloatingPanelOnly() {
        panel?.orderOut(nil)
    }

    private func resizeFloatingPanelPreservingTopLeftAnchor(animated: Bool) {
        guard let panel else { return }
        let nextSize = viewModel.isListExpanded ? Self.expandedPanelSize : Self.compactPanelSize
        let origin = computeCurrentAnchorOrigin(for: nextSize)
        initialAnchorOrigin = origin
        let nextFrame = NSRect(origin: origin, size: nextSize)
        panel.setFrame(nextFrame, display: true, animate: animated)
    }

    private func computeCurrentAnchorOrigin(for size: NSSize) -> CGPoint {
        if let topLeft = anchorScreenTopLeft {
            return CGPoint(x: topLeft.x, y: topLeft.y - size.height)
        }
        return Self.defaultTopLeftFrame(size: size).origin
    }

    private static func saveAnchorTopLeft(_ point: CGPoint) {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        UserDefaults.standard.set([Double(point.x), Double(point.y)], forKey: savedAnchorTopLeftKey)
    }

    private static func restoredOrDefaultFrame(size: NSSize) -> NSRect {
        if !UIRuntimeEnvironment.isUnitTestHost,
           let saved = UserDefaults.standard.array(forKey: savedAnchorTopLeftKey) as? [Double],
           saved.count == 2 {
            let candidate = NSRect(x: saved[0], y: saved[1] - size.height, width: size.width, height: size.height)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(candidate) }) {
                return candidate
            }
        }
        return defaultTopLeftFrame(size: size)
    }

    static func defaultTopLeftFrame(size: NSSize) -> NSRect {
        let targetScreen = NSScreen.main ?? NSScreen.screens.first
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSRect(
            x: visible.minX + topLeftScreenMargin,
            y: visible.maxY - size.height - topLeftScreenMargin,
            width: size.width,
            height: size.height
        )
    }

    private func buildWholeWindowDragPayload() -> CaptureStackDragPayload? {
        guard let files = try? materializeDragFiles(), !files.isEmpty else {
            return nil
        }
        let snapshot = captureFloatingCardSnapshot()
        let thumbs: [NSImage] = viewModel.items.compactMap { item in
            viewModel.thumbnails[item.id]
        }
        return CaptureStackDragPayload(
            files: files,
            windowSnapshot: snapshot,
            thumbnails: thumbs
        )
    }

    private func captureFloatingCardSnapshot() -> NSImage? {
        guard let contentView = panel?.contentView else { return nil }
        let bounds = contentView.bounds
        guard bounds.width > 2, bounds.height > 2,
              let rep = contentView.bitmapImageRepForCachingDisplay(in: bounds) else {
            return nil
        }
        contentView.cacheDisplay(in: bounds, to: rep)
        let img = NSImage(size: bounds.size)
        img.addRepresentation(rep)
        return img
    }

    private func syncActiveEditorDocumentIfStaged() {
        guard let activeDoc = coordinator?.uiServices.editorWindows.activeSession?.document else {
            return
        }
        if viewModel.items.contains(where: { $0.id == activeDoc.id }) {
            updateDocument(activeDoc)
        }
    }

    private func renderFullDocument(_ document: ScreenshotDocument) throws -> CGImage {
        try document.requireOutputReady()
        return try canvas.renderer.renderDocument(
            document, includeBackdrop: document.backdrop.isEnabled, downscaleTo1x: false
        )
    }

    private func refreshThumbnail(for document: ScreenshotDocument) {
        guard let composite = try? renderFullDocument(document) else {
            viewModel.thumbnails.removeValue(forKey: document.id)
            return
        }
        let thumbCG = canvas.renderer.renderThumbnail(for: composite, maxPixelDimension: 420) ?? composite
        let nsImage = NSImage(
            cgImage: thumbCG,
            size: NSSize(width: thumbCG.width, height: thumbCG.height)
        )
        viewModel.thumbnails[document.id] = nsImage
    }

    private func ensureStagingDirectory() throws -> URL {
        if let existing = stagingSessionDirectoryURL,
           fileManager.fileExists(atPath: existing.path) {
            return existing
        }
        let sessionFolder = fileManager.temporaryDirectory
            .appendingPathComponent("JiestStack", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(
            at: sessionFolder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let canonical = Self.resolveKernelRealPath(for: sessionFolder, isDirectory: true)
        stagingSessionDirectoryURL = canonical
        return canonical
    }

    private static func resolveKernelRealPath(for url: URL, isDirectory: Bool) -> URL {
        if let cPath = realpath(url.path, nil) {
            defer { free(cPath) }
            return URL(fileURLWithPath: String(cString: cPath), isDirectory: isDirectory)
        }
        return url.resolvingSymlinksInPath()
    }
}

// MARK: - SwiftUI Floating Stack Card View

private struct CaptureStackFloatingView: View {
    @ObservedObject var viewModel: CaptureStackViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    let onToggleTransaction: @MainActor () -> Void
    let onEditSelected: @MainActor () -> Void
    let onEditItem: @MainActor (UUID) -> Void
    let onRemoveSelected: @MainActor () -> Void
    let onRemoveItem: @MainActor (UUID) -> Void
    let onSelectPrevious: @MainActor () -> Void
    let onSelectNext: @MainActor () -> Void
    let onToggleExpand: @MainActor () -> Void
    let onSaveAll: @MainActor () -> Void
    let onImportRecent: @MainActor () -> Void
    let onComposeCollage: @MainActor (CollageLayout) -> Void
    let onBatchUpload: @MainActor () -> Void
    let onCancelBatchUpload: @MainActor () -> Void
    let onManualClose: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.45)
            stackPreviewArea
            if viewModel.isListExpanded && !viewModel.items.isEmpty {
                Divider().opacity(0.45)
                expandedItemsList
            }
            if viewModel.batchUploadState.isRunning {
                Divider().opacity(0.45)
                batchUploadProgressBar
            }
            Divider().opacity(0.45)
            bottomActionBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous)
                .strokeBorder(borderTint, lineWidth: viewModel.state.isRecording ? 1.5 : 1.0)
        )
        .padding(4)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }

    private var borderTint: Color {
        if viewModel.state.isRecording {
            return Color.orange.opacity(0.75)
        }
        return Color.accentColor.opacity(0.45)
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(viewModel.state.isRecording ? Color.orange : Color.green)
                .frame(width: 7, height: 7)

            Text(headerTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)

            Text("\(viewModel.items.count)")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(
                    Capsule().fill(viewModel.state.isRecording ? Color.orange : Color.accentColor)
                )

            Spacer(minLength: 4)

            Button(action: onImportRecent) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(L10n.tr("stack.action.import_recent"))

            if !viewModel.items.isEmpty {
                Button(action: onToggleExpand) {
                    Image(systemName: viewModel.isListExpanded ? "chevron.up" : "list.bullet")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(BSToolbarIconButtonStyle(isSelected: viewModel.isListExpanded, compact: true))
                .help(L10n.tr(viewModel.isListExpanded ? "stack.action.collapse_list" : "stack.action.expand_list"))
            }

            Button(action: onManualClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(L10n.tr("stack.action.close_and_destroy"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var headerTitle: String {
        if viewModel.isUploadingSequentially || viewModel.batchUploadState.isRunning {
            return L10n.tr("stack.status.uploading")
        }
        return viewModel.state.isRecording
            ? L10n.tr("stack.status.recording")
            : L10n.tr("stack.status.committed")
    }

    private var batchUploadProgressBar: some View {
        HStack(spacing: 8) {
            ProgressView(
                value: Double(viewModel.batchUploadState.completed),
                total: Double(max(1, viewModel.batchUploadState.total))
            )
            .progressViewStyle(.linear)
            Text("\(viewModel.batchUploadState.completed)/\(viewModel.batchUploadState.total)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            Button(L10n.tr("common.cancel"), action: onCancelBatchUpload)
                .buttonStyle(.borderless)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.red)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private var stackPreviewArea: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.14))

            if let selected = viewModel.selectedItem {
                if viewModel.items.count >= 3 {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.10))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .offset(y: -6)
                }
                if viewModel.items.count >= 2 {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.16))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .offset(y: -3)
                }

                if let preview = viewModel.thumbnails[selected.id] {
                    Image(nsImage: preview)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                        .padding(6)
                }

                VStack {
                    HStack {
                        if viewModel.state.isCommitted {
                            Label(L10n.tr("stack.drag_badge"), systemImage: "hand.draw.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.88), in: Capsule())
                        }
                        Spacer()
                        HStack(spacing: 4) {
                            if selected.annotationCount > 0 {
                                Label("\(selected.annotationCount)", systemImage: "pencil.tip")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            if let idx = viewModel.selectedIndex {
                                Text("\(idx + 1)/\(viewModel.items.count)")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Color.black.opacity(0.62), in: Capsule())
                    }
                    .padding(6)

                    Spacer()

                    if viewModel.items.count > 1 {
                        HStack {
                            Button(action: onSelectPrevious) {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(Color.black.opacity(0.55), in: Circle())
                            }
                            .buttonStyle(.plain)

                            Spacer()

                            Button(action: onSelectNext) {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(Color.black.opacity(0.55), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 6)
                        .padding(.bottom, 6)
                    }
                }
            } else {
                VStack(spacing: 5) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(L10n.tr(viewModel.state.isRecording ? "stack.empty.title" : "stack.empty_committed.title"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(L10n.tr(viewModel.state.isRecording ? "stack.empty.subtitle" : "stack.empty_committed.subtitle"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 126)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var expandedItemsList: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { idx, item in
                    let isSelected = item.id == viewModel.selectedItem?.id
                    HStack(spacing: 8) {
                        Text("#\(idx + 1)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            .frame(width: 22, alignment: .leading)

                        if let thumb = viewModel.thumbnails[item.id] {
                            Image(nsImage: thumb)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 36, height: 24)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(Int(item.pixelSize.width))×\(Int(item.pixelSize.height)) px")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .lineLimit(1)
                            if item.annotationCount > 0 {
                                Text(L10n.tr("stack.item.annotations_count", item.annotationCount))
                                    .font(.system(size: 9))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }

                        Spacer(minLength: 2)

                        HStack(spacing: 2) {
                            Button {
                                onEditItem(item.id)
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                            .help(L10n.tr("stack.action.edit"))

                            Button {
                                viewModel.moveItem(id: item.id, delta: -1)
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 10, weight: .bold))
                                    .frame(width: 18, height: 20)
                            }
                            .buttonStyle(BSToolbarIconButtonStyle(compact: true))

                            Button {
                                onRemoveItem(item.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.red.opacity(0.85))
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                            .help(L10n.tr("stack.action.remove_item_help"))
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04))
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        viewModel.selectedItemID = item.id
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .frame(maxHeight: 146)
    }

    private var bottomActionBar: some View {
        HStack(spacing: 4) {
            Button(action: onEditSelected) {
                Image(systemName: "pencil.and.outline")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .disabled(viewModel.items.isEmpty)
            .help(L10n.tr("stack.action.edit_help"))

            Button(action: onRemoveSelected) {
                Image(systemName: "trash")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(viewModel.items.isEmpty ? Color.secondary : Color.red.opacity(0.85))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .disabled(viewModel.items.isEmpty)
            .help(L10n.tr("stack.action.remove_selected_help"))

            Button(action: onSaveAll) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .disabled(viewModel.items.isEmpty)
            .help(L10n.tr("stack.action.save_all_help"))

            Menu {
                Button(L10n.tr("stack.collage.horizontal")) { onComposeCollage(.horizontal) }
                Button(L10n.tr("stack.collage.vertical")) { onComposeCollage(.vertical) }
                Button(L10n.tr("stack.collage.grid2x2")) { onComposeCollage(.grid2x2) }
                Button(L10n.tr("stack.collage.before_after")) { onComposeCollage(.beforeAfterSplit) }
                Divider()
                Button(L10n.tr("stack.action.batch_upload")) { onBatchUpload() }
            } label: {
                Image(systemName: "rectangle.split.2x2")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 18, height: 18)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(viewModel.items.isEmpty)
            .help(L10n.tr("stack.action.stitch_and_batch_upload"))

            Spacer(minLength: 2)

            if viewModel.state.isRecording {
                Button(action: onToggleTransaction) {
                    Label(L10n.tr("stack.action.finish"), systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                }
                .buttonStyle(BSToolbarIconButtonStyle(isProminent: true, compact: true))
                .help(L10n.tr("stack.action.finish_help"))
            } else {
                Button(action: onToggleTransaction) {
                    Label(L10n.tr("stack.action.resume"), systemImage: "plus.square.on.square")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                }
                .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                .help(L10n.tr("stack.action.resume_help"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }
}
