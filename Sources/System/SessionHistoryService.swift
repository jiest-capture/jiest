import CoreGraphics
import Foundation

/// Editable in-session ring buffer powering `Restore Previous Pic` / `Go to Next Pic` (SPEC §10.3).
///
/// Stores complete `ScreenshotDocument` snapshots — preserving non-destructive crop, rotation,
/// extended canvas, backdrop configuration, and editable vector annotations — within both an entry
/// count cap and a bounded memory budget.
@MainActor
public final class SessionHistoryService: SessionHistoryServicing {
    /// Default memory ceiling (256 MiB) guarding against unbounded RAM growth from tall scrolling captures.
    public static let defaultMaxMemoryBytes: Int = 256 * 1024 * 1024

    private var items: [ScreenshotDocument] = []
    public private(set) var currentIndex: Int?

    private weak var preferencesStore: PreferencesStore?
    private let fallbackMaxEntries: Int
    public let maxMemoryBytes: Int

    public init(
        maxEntries: Int = 20,
        maxMemoryBytes: Int = SessionHistoryService.defaultMaxMemoryBytes,
        preferencesStore: PreferencesStore? = nil
    ) {
        self.fallbackMaxEntries = max(1, maxEntries)
        self.maxMemoryBytes = max(1, maxMemoryBytes)
        self.preferencesStore = preferencesStore
    }

    public var maxEntries: Int {
        max(1, preferencesStore?.preferences.sessionHistoryLimit ?? fallbackMaxEntries)
    }

    public var count: Int {
        items.count
    }

    public var canRestorePrevious: Bool {
        guard let idx = currentIndex else { return false }
        return idx > 0
    }

    public var canGoToNext: Bool {
        guard let idx = currentIndex else { return false }
        return idx < items.count - 1
    }

    public var currentDocument: ScreenshotDocument? {
        guard let idx = currentIndex, items.indices.contains(idx) else { return nil }
        return items[idx]
    }

    /// Approximate aggregate memory footprint of all retained documents in bytes.
    public var estimatedMemoryBytes: Int {
        items.reduce(into: 0) { total, doc in
            total += Self.estimatedByteCount(of: doc)
        }
    }

    public func record(_ document: ScreenshotDocument) {
        if let idx = currentIndex, items.indices.contains(idx), items[idx].id == document.id {
            items[idx] = document
            enforceLimits()
            return
        }

        // Recording a fresh capture after stepping backward discards the forward branch.
        if let idx = currentIndex, idx < items.count - 1 {
            items = Array(items.prefix(idx + 1))
        }

        items.append(document)
        currentIndex = items.count - 1
        enforceLimits()
    }

    public func updateCurrent(_ document: ScreenshotDocument) {
        guard let idx = currentIndex, items.indices.contains(idx) else { return }
        if items[idx].id == document.id {
            items[idx] = document
        } else if let matchingIndex = items.firstIndex(where: { $0.id == document.id }) {
            items[matchingIndex] = document
        } else {
            items[idx] = document
        }
        enforceLimits()
    }

    public func restorePrevious() -> ScreenshotDocument? {
        guard canRestorePrevious, let idx = currentIndex else { return nil }
        let previousIndex = idx - 1
        currentIndex = previousIndex
        return items[previousIndex]
    }

    public func goToNext() -> ScreenshotDocument? {
        guard canGoToNext, let idx = currentIndex else { return nil }
        let nextIndex = idx + 1
        currentIndex = nextIndex
        return items[nextIndex]
    }

    public func allDocuments() -> [ScreenshotDocument] {
        items
    }

    public func remove(id: UUID) {
        guard let removedIndex = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: removedIndex)
        if items.isEmpty {
            currentIndex = nil
            return
        }
        guard let idx = currentIndex else { return }
        if removedIndex < idx {
            currentIndex = idx - 1
        } else if removedIndex == idx {
            currentIndex = min(idx, items.count - 1)
        }
    }

    public func clear() {
        items.removeAll()
        currentIndex = nil
    }

    /// Estimates backing bitmap + overlay image memory for a `ScreenshotDocument`.
    public static func estimatedByteCount(of document: ScreenshotDocument) -> Int {
        let baseBitmapBytes = max(1, document.baseImage.bytesPerRow * document.baseImage.height)
        let overlayBytes = document.annotations.reduce(into: 0) { sum, annotation in
            if case .imageOverlay(_, let pngData, _, _) = annotation.kind {
                sum += pngData.count
            }
        }
        return baseBitmapBytes + overlayBytes
    }

    private func enforceLimits() {
        let entryCap = maxEntries
        var totalBytes = estimatedMemoryBytes

        while items.count > 1 && (items.count > entryCap || totalBytes > maxMemoryBytes) {
            if let idx = currentIndex, idx == 0 {
                // Keep the currently viewed document at index 0; trim furthest forward entry instead.
                let removed = items.removeLast()
                totalBytes -= Self.estimatedByteCount(of: removed)
            } else {
                let removed = items.removeFirst()
                totalBytes -= Self.estimatedByteCount(of: removed)
                if let idx = currentIndex {
                    currentIndex = max(0, idx - 1)
                }
            }
        }
    }
}
