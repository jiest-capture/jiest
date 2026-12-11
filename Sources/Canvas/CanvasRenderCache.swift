import CoreGraphics
import Foundation

/// Thread-safe, bounded render cache for expensive cropped/rotated/extended base image stages,
/// preventing full-pipeline CPU recomputation on 20,000px scrolling screenshots during interactive edits.
final class CanvasRenderCache: @unchecked Sendable {
    struct PreparedBaseKey: Hashable {
        let baseImageID: ObjectIdentifier
        let baseWidth: Int
        let baseHeight: Int
        let cropRect: CGRect?
        let rotation: DocumentRotation
        let extendedCanvas: ExtendedCanvasInsets
        let scaleFactor: CGFloat
    }

    struct PreparedBaseEntry {
        let canvasBase: CGImage
        let originOffset: CGPoint
    }

    private let lock = NSLock()
    private var entries: [PreparedBaseKey: PreparedBaseEntry] = [:]
    private var insertionOrder: [PreparedBaseKey] = []
    private let maxEntries: Int

    init(maxEntries: Int = 8) {
        self.maxEntries = max(1, maxEntries)
    }

    func preparedBase(for key: PreparedBaseKey) -> PreparedBaseEntry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func storePreparedBase(_ entry: PreparedBaseEntry, for key: PreparedBaseKey) {
        lock.lock()
        defer { lock.unlock() }
        if entries[key] == nil {
            insertionOrder.append(key)
        }
        entries[key] = entry
        while insertionOrder.count > maxEntries {
            let evicted = insertionOrder.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
        insertionOrder.removeAll()
    }
}
