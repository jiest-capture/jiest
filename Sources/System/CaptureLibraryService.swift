import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// Extracted on-disk file metadata for an image inside the Capture Library.
public struct CaptureFileMetadata: Sendable, Equatable {
    public let fileURL: URL
    public let fileSizeBytes: Int64
    public let createdAt: Date
    public let modifiedAt: Date
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: CGFloat

    public init(
        fileURL: URL,
        fileSizeBytes: Int64,
        createdAt: Date,
        modifiedAt: Date,
        pixelWidth: Int,
        pixelHeight: Int,
        scaleFactor: CGFloat
    ) {
        self.fileURL = fileURL
        self.fileSizeBytes = fileSizeBytes
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scaleFactor = scaleFactor
    }
}

/// Disk-backed screenshot Library scanner, SQLite+FTS5 indexer, sidecar manager, and loader (SPEC §10.2 + M1-4).
///
/// Scans configured folders for PNG, JPEG, WebP, HEIC, and GIF files using fast header-only
/// `CGImageSourceCopyPropertiesAtIndex` inspection (zero full bitmap decode during listing),
/// persists OCR full-text index, favorites, tags, and editable vector sidecars in SQLite3 + FTS5.
public actor CaptureLibraryService: CaptureLibraryServicing {
    public static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "gif"
    ]

    private let imageEncoding: any ImageEncodingServicing
    private let ocrService: (any OCRServicing)?
    private let sqliteStore: LibrarySQLiteStore
    private let sidecarsDirectoryURL: URL

    /// Cached header metadata keyed by standardized file URL.
    private var metadataCache: [URL: CaptureFileMetadata] = [:]
    /// Stable UUIDs per file URL so SwiftUI galleries do not flicker across refreshes.
    private var stableIDsByPath: [URL: UUID] = [:]
    /// Session-recorded enrichment metadata (app name, capture mode, OCR text, pin flag) keyed by file URL.
    private var recordedByPath: [URL: CaptureHistoryEntry] = [:]
    /// Fallback in-memory captures for entries recorded before saving to disk.
    private var inMemoryCaptures: [UUID: CaptureResult] = [:]
    /// Optional OCR preview text indexed by standardized file URL.
    private var ocrPreviewByPath: [URL: String] = [:]

    public init(
        imageEncoding: any ImageEncodingServicing,
        ocr: (any OCRServicing)? = nil,
        databaseURL: URL? = nil,
        sidecarsDirectoryURL: URL? = nil
    ) {
        self.imageEncoding = imageEncoding
        self.ocrService = ocr
        self.sqliteStore = LibrarySQLiteStore(databaseURL: databaseURL)
        if let sidecarsDirectoryURL {
            self.sidecarsDirectoryURL = sidecarsDirectoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.sidecarsDirectoryURL = appSupport
                .appendingPathComponent("Jiest", isDirectory: true)
                .appendingPathComponent("Sidecars", isDirectory: true)
        }
    }

    public func listEntries(
        in folderURL: URL,
        searchQuery: String?,
        limit: Int?
    ) async -> [CaptureHistoryEntry] {
        let standardizedFolder = folderURL.standardizedFileURL
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: standardizedFolder.path) else {
            return []
        }

        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isHiddenKey,
            .creationDateKey,
            .contentModificationDateKey,
            .fileSizeKey
        ]

        let urls: [URL]
        do {
            urls = try fileManager.contentsOfDirectory(
                at: standardizedFolder,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            )
        } catch {
            BSLog.system.error("Failed to scan capture library folder \(standardizedFolder.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }

        let storedByPath = await sqliteStore.fetchAllRecordsByPath()
        let trimmedQuery = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ftsMatchedPaths: Set<String> = trimmedQuery.isEmpty
            ? []
            : await sqliteStore.searchFilePaths(query: trimmedQuery)

        var presentStandardizedURLs: Set<URL> = []
        var entries: [CaptureHistoryEntry] = []
        entries.reserveCapacity(urls.count)

        for rawURL in urls {
            let ext = rawURL.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else { continue }

            let values = try? rawURL.resourceValues(forKeys: Set(keys))
            if values?.isRegularFile == false || values?.isHidden == true {
                continue
            }

            let fileURL = rawURL.standardizedFileURL
            presentStandardizedURLs.insert(fileURL)

            let createdAt = values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast
            let modifiedAt = values?.contentModificationDate ?? createdAt
            let fileSize = Int64(values?.fileSize ?? 0)

            let metadata = resolveMetadata(
                for: fileURL,
                createdAt: createdAt,
                modifiedAt: modifiedAt,
                fileSizeBytes: fileSize
            )

            let recorded = recordedByPath[fileURL]
            let stored = storedByPath[fileURL.path]
            let entryID = recorded?.id ?? stored?.id ?? stableID(for: fileURL)
            let ocrPreview = ocrPreviewByPath[fileURL] ?? recorded?.ocrPreviewText ?? stored?.ocrText
            let hasSidecar = (recorded?.hasEditableSidecar ?? false)
                || (stored?.hasEditableSidecar ?? false)
                || sidecarManifestExists(for: fileURL)

            let entry = CaptureHistoryEntry(
                id: entryID,
                fileURL: fileURL,
                thumbnailURL: recorded?.thumbnailURL,
                capturedAt: recorded?.capturedAt ?? stored?.capturedAt ?? metadata.createdAt,
                pixelWidth: metadata.pixelWidth > 0 ? metadata.pixelWidth : (recorded?.pixelWidth ?? stored?.pixelWidth ?? 0),
                pixelHeight: metadata.pixelHeight > 0 ? metadata.pixelHeight : (recorded?.pixelHeight ?? stored?.pixelHeight ?? 0),
                scaleFactor: recorded?.scaleFactor ?? CGFloat(stored?.scaleFactor ?? Double(metadata.scaleFactor)),
                mode: recorded?.mode ?? .file(fileURL),
                sourceAppName: recorded?.sourceAppName ?? stored?.sourceAppName,
                sourceBundleID: recorded?.sourceBundleID ?? stored?.sourceBundleID,
                isPinned: recorded?.isPinned ?? false,
                isFavorite: stored?.isFavorite ?? recorded?.isFavorite ?? false,
                tags: stored?.tags ?? recorded?.tags ?? [],
                hasEditableSidecar: hasSidecar,
                ocrPreviewText: ocrPreview
            )
            entries.append(entry)
        }

        // Prune cached metadata for files that were removed from this folder externally.
        metadataCache = metadataCache.filter { url, _ in
            url.deletingLastPathComponent().standardizedFileURL != standardizedFolder
                || presentStandardizedURLs.contains(url)
        }

        // Sort newest first, with deterministic filename tie-breaker.
        entries.sort { lhs, rhs in
            if lhs.capturedAt != rhs.capturedAt {
                return lhs.capturedAt > rhs.capturedAt
            }
            return lhs.fileURL.lastPathComponent.localizedStandardCompare(rhs.fileURL.lastPathComponent) == .orderedDescending
        }

        let filtered: [CaptureHistoryEntry]
        if !trimmedQuery.isEmpty {
            filtered = entries.filter { entry in
                ftsMatchedPaths.contains(entry.fileURL.path)
                    || entry.fileURL.lastPathComponent.localizedCaseInsensitiveContains(trimmedQuery)
                    || (entry.sourceAppName?.localizedCaseInsensitiveContains(trimmedQuery) ?? false)
                    || (entry.ocrPreviewText?.localizedCaseInsensitiveContains(trimmedQuery) ?? false)
                    || entry.tags.contains(where: { $0.localizedCaseInsensitiveContains(trimmedQuery) })
                    || entry.mode.displayName.localizedCaseInsensitiveContains(trimmedQuery)
            }
        } else {
            filtered = entries
        }

        if let limit {
            return Array(filtered.prefix(max(0, limit)))
        }
        return filtered
    }

    public func record(capture: CaptureResult, savedURL: URL?) async throws -> CaptureHistoryEntry {
        let resolvedURL: URL
        if let savedURL {
            resolvedURL = savedURL.standardizedFileURL
        } else {
            resolvedURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("Jiest-Unsaved-\(capture.id.uuidString).png")
                .standardizedFileURL
            inMemoryCaptures[capture.id] = capture
        }

        let entry = CaptureHistoryEntry(
            id: capture.id,
            fileURL: resolvedURL,
            thumbnailURL: nil,
            capturedAt: capture.metadata.capturedAt,
            pixelWidth: capture.image.width,
            pixelHeight: capture.image.height,
            scaleFactor: capture.scaleFactor,
            mode: capture.metadata.mode,
            sourceAppName: capture.metadata.sourceAppName,
            sourceBundleID: capture.metadata.sourceBundleID,
            isPinned: false,
            isFavorite: false,
            tags: [],
            hasEditableSidecar: sidecarManifestExists(for: resolvedURL),
            ocrPreviewText: ocrPreviewByPath[resolvedURL]
        )

        stableIDsByPath[resolvedURL] = entry.id
        recordedByPath[resolvedURL] = entry
        metadataCache.removeValue(forKey: resolvedURL)

        let storedRecord = LibrarySQLiteStore.StoredRecord(
            id: entry.id,
            filePath: resolvedURL.path,
            capturedAt: entry.capturedAt,
            pixelWidth: entry.pixelWidth,
            pixelHeight: entry.pixelHeight,
            scaleFactor: Double(entry.scaleFactor),
            modeRaw: entry.mode.displayName,
            sourceAppName: entry.sourceAppName,
            sourceBundleID: entry.sourceBundleID,
            isFavorite: entry.isFavorite,
            tags: entry.tags,
            hasEditableSidecar: entry.hasEditableSidecar,
            ocrText: entry.ocrPreviewText
        )
        await sqliteStore.upsert(storedRecord)

        // Dispatch low-priority background OCR indexing if OCR service is wired and image was persisted.
        if savedURL != nil, let ocr = ocrService {
            let image = capture.image
            let sourceApp = capture.metadata.sourceAppName
            let bundleID = capture.metadata.sourceBundleID
            let store = sqliteStore
            Task.detached(priority: .utility) {
                guard let result = try? await ocr.recognizeText(
                    in: image,
                    regionOfInterest: nil,
                    primaryLanguage: "en-US",
                    removeLineBreaks: false,
                    detectQRCodes: false
                ) else {
                    return
                }
                let text = result.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                await store.updateOCR(
                    for: resolvedURL.path,
                    ocrText: text,
                    sourceApp: sourceApp,
                    bundleID: bundleID
                )
            }
        }

        return entry
    }

    public func indexOCR(for fileURL: URL, text: String, sourceApp: String?, bundleID: String?) async {
        let standardized = fileURL.standardizedFileURL
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            ocrPreviewByPath.removeValue(forKey: standardized)
        } else {
            ocrPreviewByPath[standardized] = trimmed
        }
        if var existing = recordedByPath[standardized] {
            existing.ocrPreviewText = trimmed.isEmpty ? nil : trimmed
            recordedByPath[standardized] = existing
        }
        if !trimmed.isEmpty {
            await sqliteStore.updateOCR(
                for: standardized.path,
                ocrText: trimmed,
                sourceApp: sourceApp,
                bundleID: bundleID
            )
        }
    }

    public func toggleFavorite(for id: UUID) async -> Bool {
        let next = await sqliteStore.toggleFavorite(for: id)
        for (url, var entry) in recordedByPath where entry.id == id {
            entry.isFavorite = next
            recordedByPath[url] = entry
        }
        return next
    }

    public func saveEditableSidecar(for document: ScreenshotDocument, imageURL: URL) async throws {
        let standardized = imageURL.standardizedFileURL
        let key = sidecarKey(for: standardized)
        let dir = sidecarsDirectoryURL.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let baseImageName = "base.png"
        let baseImageURL = dir.appendingPathComponent(baseImageName)
        let encoded = try imageEncoding.encode(
            document.baseImage,
            format: .png,
            quality: 1.0,
            scaleFactor: document.scaleFactor,
            downscaleTo1x: false
        )
        try encoded.data.write(to: baseImageURL, options: .atomic)

        let sidecar = EditableDocumentSidecar(
            documentID: document.id,
            baseImageFileName: baseImageName,
            scaleFactor: document.scaleFactor,
            cropRect: document.cropRect,
            rotation: document.rotation,
            extendedCanvas: document.extendedCanvas,
            annotations: document.annotations,
            backdrop: document.backdrop,
            metadata: document.metadata,
            nextCounterValue: document.nextCounterValue
        )
        let manifestURL = dir.appendingPathComponent("document.jiest.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(sidecar)
        try manifestData.write(to: manifestURL, options: .atomic)

        if var existing = recordedByPath[standardized] {
            existing.hasEditableSidecar = true
            recordedByPath[standardized] = existing
        }
        await sqliteStore.markHasSidecar(for: standardized.path, hasSidecar: true)
    }

    public func loadEditableDocument(for entry: CaptureHistoryEntry) async throws -> ScreenshotDocument {
        let standardized = entry.fileURL.standardizedFileURL
        let dir = sidecarsDirectoryURL.appendingPathComponent(sidecarKey(for: standardized), isDirectory: true)
        let manifestURL = dir.appendingPathComponent("document.jiest.json")

        if FileManager.default.fileExists(atPath: manifestURL.path),
           let manifestData = try? Data(contentsOf: manifestURL),
           let sidecar = try? JSONDecoder().decode(EditableDocumentSidecar.self, from: manifestData) {
            let baseURL = dir.appendingPathComponent(sidecar.baseImageFileName)
            if FileManager.default.fileExists(atPath: baseURL.path),
               let decoded = try? imageEncoding.decodeImage(from: baseURL) {
                return ScreenshotDocument(
                    id: sidecar.documentID,
                    baseImage: decoded.image,
                    scaleFactor: sidecar.scaleFactor,
                    cropRect: sidecar.cropRect,
                    rotation: sidecar.rotation,
                    extendedCanvas: sidecar.extendedCanvas,
                    annotations: sidecar.annotations,
                    backdrop: sidecar.backdrop,
                    metadata: sidecar.metadata,
                    isDirty: false,
                    lastSavedURL: standardized,
                    nextCounterValue: sidecar.nextCounterValue
                )
            }
        }

        let result = try await loadCapture(for: entry)
        return ScreenshotDocument(captureResult: result)
    }

    public func loadCapture(for entry: CaptureHistoryEntry) async throws -> CaptureResult {
        let standardizedURL = entry.fileURL.standardizedFileURL
        if FileManager.default.fileExists(atPath: standardizedURL.path) {
            let decoded = try imageEncoding.decodeImage(from: standardizedURL)
            let headerInfo = Self.readImageHeader(at: standardizedURL)
            let effectiveScale = max(decoded.scaleFactor, headerInfo?.scaleFactor ?? entry.scaleFactor, 1.0)
            let metadata = CaptureMetadata(
                capturedAt: entry.capturedAt,
                mode: entry.mode,
                sourceAppName: entry.sourceAppName,
                sourceBundleID: entry.sourceBundleID,
                sourceWindowTitle: standardizedURL.lastPathComponent,
                backingScaleFactor: effectiveScale,
                fileURL: standardizedURL
            )
            return CaptureResult(
                id: entry.id,
                image: decoded.image,
                scaleFactor: effectiveScale,
                metadata: metadata
            )
        }

        if let cached = inMemoryCaptures[entry.id] {
            return cached
        }

        throw JiestError.imageDecodingFailed(
            L10n.tr("error.screenshot_file_missing", entry.fileURL.lastPathComponent)
        )
    }

    public func deleteEntry(_ entry: CaptureHistoryEntry, deleteFileFromDisk: Bool) async throws {
        let standardizedURL = entry.fileURL.standardizedFileURL
        recordedByPath.removeValue(forKey: standardizedURL)
        metadataCache.removeValue(forKey: standardizedURL)
        stableIDsByPath.removeValue(forKey: standardizedURL)
        ocrPreviewByPath.removeValue(forKey: standardizedURL)
        inMemoryCaptures.removeValue(forKey: entry.id)

        await sqliteStore.delete(filePath: standardizedURL.path)

        let sidecarDir = sidecarsDirectoryURL.appendingPathComponent(sidecarKey(for: standardizedURL), isDirectory: true)
        if FileManager.default.fileExists(atPath: sidecarDir.path) {
            try? FileManager.default.removeItem(at: sidecarDir)
        }

        guard deleteFileFromDisk else { return }
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: standardizedURL.path) else { return }

        do {
            try fileManager.trashItem(at: standardizedURL, resultingItemURL: nil)
        } catch {
            // Volumes without a Trash (such as ephemeral temp mounts) fall back to direct removal.
            do {
                try fileManager.removeItem(at: standardizedURL)
            } catch {
                throw JiestError.fileWriteFailed(error.localizedDescription)
            }
        }
    }

    // MARK: - Additional Library Utilities

    /// Returns cached or freshly scanned on-disk metadata (including file size in bytes) for `fileURL`.
    public func fileMetadata(for fileURL: URL) -> CaptureFileMetadata? {
        let standardized = fileURL.standardizedFileURL
        if let cached = metadataCache[standardized] {
            return cached
        }
        guard FileManager.default.fileExists(atPath: standardized.path) else { return nil }
        let keys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey, .fileSizeKey]
        let values = try? standardized.resourceValues(forKeys: keys)
        let createdAt = values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast
        let modifiedAt = values?.contentModificationDate ?? createdAt
        let fileSize = Int64(values?.fileSize ?? 0)
        return resolveMetadata(for: standardized, createdAt: createdAt, modifiedAt: modifiedAt, fileSizeBytes: fileSize)
    }

    /// Invalidates cached metadata for `folderURL` (or all folders when `nil`) so the next scan re-reads disk fresh.
    public func refreshCache(for folderURL: URL? = nil) {
        guard let folderURL else {
            metadataCache.removeAll()
            return
        }
        let targetFolder = folderURL.standardizedFileURL
        metadataCache = metadataCache.filter { url, _ in
            url.deletingLastPathComponent().standardizedFileURL != targetFolder
        }
    }

    /// Associates recognized OCR text with an image file so live library search matches its text contents.
    public func updateOCRPreview(for fileURL: URL, text: String) {
        let standardized = fileURL.standardizedFileURL
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            ocrPreviewByPath.removeValue(forKey: standardized)
        } else {
            ocrPreviewByPath[standardized] = trimmed
        }
        if var existing = recordedByPath[standardized] {
            existing.ocrPreviewText = trimmed.isEmpty ? nil : trimmed
            recordedByPath[standardized] = existing
        }
    }

    @MainActor
    public static func revealInFinder(_ entry: CaptureHistoryEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([entry.fileURL])
    }

    // MARK: - Private Helpers

    private func sidecarKey(for standardizedURL: URL) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in standardizedURL.path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "%016llx", hash)
    }

    private func sidecarManifestExists(for standardizedURL: URL) -> Bool {
        let manifest = sidecarsDirectoryURL
            .appendingPathComponent(sidecarKey(for: standardizedURL), isDirectory: true)
            .appendingPathComponent("document.jiest.json")
        return FileManager.default.fileExists(atPath: manifest.path)
    }

    private func stableID(for standardizedURL: URL) -> UUID {
        if let existing = stableIDsByPath[standardizedURL] {
            return existing
        }
        let created = UUID()
        stableIDsByPath[standardizedURL] = created
        return created
    }

    private func resolveMetadata(
        for standardizedURL: URL,
        createdAt: Date,
        modifiedAt: Date,
        fileSizeBytes: Int64
    ) -> CaptureFileMetadata {
        if let cached = metadataCache[standardizedURL],
           cached.modifiedAt == modifiedAt,
           cached.fileSizeBytes == fileSizeBytes {
            return cached
        }

        let header = Self.readImageHeader(at: standardizedURL)
        let metadata = CaptureFileMetadata(
            fileURL: standardizedURL,
            fileSizeBytes: fileSizeBytes,
            createdAt: createdAt,
            modifiedAt: modifiedAt,
            pixelWidth: header?.width ?? 0,
            pixelHeight: header?.height ?? 0,
            scaleFactor: header?.scaleFactor ?? 1.0
        )
        metadataCache[standardizedURL] = metadata
        return metadata
    }

    private static func readImageHeader(at url: URL) -> (width: Int, height: Int, scaleFactor: CGFloat)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }

        var width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        var height = props[kCGImagePropertyPixelHeight] as? Int ?? 0

        // Respect EXIF orientations 5...8 (90°/270° rotations swap visual width & height).
        if let orientation = props[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) {
            swap(&width, &height)
        }

        let scaleFactor: CGFloat
        if let dpiWidth = props[kCGImagePropertyDPIWidth] as? Double, dpiWidth > 0 {
            let raw = dpiWidth / 72.0
            let rounded = raw.rounded()
            if abs(raw - rounded) < 0.15 {
                scaleFactor = max(1.0, CGFloat(rounded))
            } else {
                scaleFactor = max(1.0, CGFloat(raw))
            }
        } else {
            scaleFactor = 1.0
        }

        return (width, height, scaleFactor)
    }
}
