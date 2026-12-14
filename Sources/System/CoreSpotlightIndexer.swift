import CoreSpotlight
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Bridges Jiest's local library index with macOS CoreSpotlight so users can find screenshots
/// directly from Spotlight (`⌘Space`) using OCR text, source app names, and auto-tags.
public actor CoreSpotlightIndexer {
    public static let domainIdentifier = "com.jiest.library.screenshots"
    public static let itemIdentifierPrefix = "jiest-capture://"

    private static let maxThumbnailPixelSize = 256
    private static let thumbnailCompressionQuality: CGFloat = 0.7
    private static let deleteBatchSize = 200

    public init() {}

    public func indexEntry(_ entry: CaptureHistoryEntry, searchableOCRText: String?) async {
        await indexEntries([(entry: entry, searchableOCRText: searchableOCRText)], batchSize: 1)
    }

    public func indexEntries(
        _ items: [(entry: CaptureHistoryEntry, searchableOCRText: String?)],
        batchSize: Int = 80
    ) async {
        guard CSSearchableIndex.isIndexingAvailable(), !items.isEmpty else { return }

        let effectiveBatchSize = max(1, batchSize)
        let searchableItems = items.map { makeSearchableItem(for: $0.entry, searchableOCRText: $0.searchableOCRText) }
        let index = CSSearchableIndex.default()

        for start in stride(from: 0, to: searchableItems.count, by: effectiveBatchSize) {
            let end = min(start + effectiveBatchSize, searchableItems.count)
            let chunk = Array(searchableItems[start..<end])
            do {
                try await index.indexSearchableItems(chunk)
            } catch {
                BSLog.system.error("CoreSpotlight batch index failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    public func removeEntry(fileURL: URL) async {
        await removeEntries(filePaths: [fileURL.standardizedFileURL.path])
    }

    public func removeEntries(filePaths: [String]) async {
        guard CSSearchableIndex.isIndexingAvailable(), !filePaths.isEmpty else { return }

        let identifiers = filePaths.map { Self.itemIdentifierPrefix + $0 }
        let index = CSSearchableIndex.default()

        for start in stride(from: 0, to: identifiers.count, by: Self.deleteBatchSize) {
            let end = min(start + Self.deleteBatchSize, identifiers.count)
            let chunk = Array(identifiers[start..<end])
            do {
                try await index.deleteSearchableItems(withIdentifiers: chunk)
            } catch {
                BSLog.system.error("CoreSpotlight batch delete failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    public func removeAllEntries() async {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        do {
            try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier])
        } catch {
            BSLog.system.error("CoreSpotlight removeAllEntries failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    public static func makeIdentifier(for fileURL: URL) -> String {
        itemIdentifierPrefix + fileURL.standardizedFileURL.path
    }

    public static func filePath(fromSpotlightIdentifier identifier: String) -> String? {
        guard identifier.hasPrefix(itemIdentifierPrefix) else { return nil }
        let path = String(identifier.dropFirst(itemIdentifierPrefix.count))
        return path.isEmpty ? nil : path
    }

    private func makeSearchableItem(
        for entry: CaptureHistoryEntry,
        searchableOCRText: String?
    ) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .image)
        attributes.title = entry.fileURL.lastPathComponent
        attributes.displayName = entry.fileURL.lastPathComponent
        attributes.contentURL = entry.fileURL
        attributes.contentCreationDate = entry.capturedAt
        attributes.contentModificationDate = entry.capturedAt
        attributes.pixelWidth = NSNumber(value: entry.pixelWidth)
        attributes.pixelHeight = NSNumber(value: entry.pixelHeight)

        var keywords = entry.tags + entry.autoTags
        if let appName = entry.sourceAppName, !appName.isEmpty {
            keywords.append(appName)
            attributes.creator = appName
        }
        attributes.keywords = Array(Set(keywords))

        if let text = searchableOCRText, !text.isEmpty {
            let truncated = String(text.prefix(4000))
            attributes.textContent = truncated
            attributes.contentDescription = String(text.prefix(240))
        } else if let preview = entry.ocrPreviewText, !preview.isEmpty {
            attributes.contentDescription = String(preview.prefix(240))
        }

        if let thumbnailData = makeThumbnailData(for: entry.fileURL) {
            attributes.thumbnailData = thumbnailData
        }

        let identifier = Self.makeIdentifier(for: entry.fileURL)
        let item = CSSearchableItem(
            uniqueIdentifier: identifier,
            domainIdentifier: Self.domainIdentifier,
            attributeSet: attributes
        )
        item.expirationDate = Date.distantFuture
        return item
    }

    private func makeThumbnailData(for fileURL: URL) -> Data? {
        guard let imageSource = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
            return nil
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maxThumbnailPixelSize
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            imageSource,
            0,
            thumbnailOptions as CFDictionary
        ) else {
            return nil
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let encodeOptions: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: Self.thumbnailCompressionQuality
        ]
        CGImageDestinationAddImage(destination, cgImage, encodeOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }
}
