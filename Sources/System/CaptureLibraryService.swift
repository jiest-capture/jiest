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

/// Manages `NotificationCenter` tokens safely across Swift 6 actor boundaries.
private final class SystemStateObserverBox: @unchecked Sendable {
    private var tokens: [NSObjectProtocol] = []

    func add(_ token: NSObjectProtocol) {
        tokens.append(token)
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// Disk-backed screenshot Library scanner, Dual-Track SQLite+FTS5 & SQ8 multimodal indexer,
/// privacy-hardened sidecar manager, and CoreSpotlight bridge (SPEC §10.2 + M1-4).
public actor CaptureLibraryService: CaptureLibraryServicing {
    public static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "gif"
    ]

    /// Lightweight zero-`CGImage` queue descriptor so background OCR never retains full uncompressed bitmaps in RAM.
    private struct OCRJobDescriptor: Sendable, Equatable {
        let fileURL: URL
        let sourceApp: String?
        let bundleID: String?
        let generation: Int
        let pixelWidth: Int
        let pixelHeight: Int
    }

    /// Output of off-actor CPU/Vision indexing pipeline so the `CaptureLibraryService` actor is never blocked.
    private struct IndexPipelineOutput: Sendable {
        enum Outcome: Sendable {
            case skippedPrivacy
            case decodeFailed
            case completed(
                searchableText: String,
                displayText: String,
                autoTags: [String],
                visualLabels: [String],
                layoutBlob: Data?,
                textVector: (modelName: String, sq8: SQ8Vector)?,
                visualVector: (modelName: String, sq8: SQ8Vector)?,
                pixelWidth: Int,
                pixelHeight: Int
            )
        }
        let outcome: Outcome
    }

    private let imageEncoding: any ImageEncodingServicing
    private let ocrService: (any OCRServicing)?
    private let sqliteStore: LibrarySQLiteStore
    private let spotlightIndexer: CoreSpotlightIndexer
    private let embeddingProvider: any EmbeddingProviding
    private let sidecarsDirectoryURL: URL
    private let moveToTrash: @Sendable (URL) throws -> URL
    private var changingFiles: Set<URL> = []

    private let configSnapshotProvider: (@Sendable () -> IndexingConfigSnapshot)?
    private let primaryLanguageProvider: (@Sendable () async -> String)?
    private let isBackgroundOCREnabledProvider: (@Sendable () async -> Bool)?
    private let privacyPolicyProvider: (@Sendable () async -> OCRIndexPrivacyPolicy)?
    private let excludedBundleIDsProvider: (@Sendable () async -> [String])?
    private let isSemanticVisualEnabledProvider: (@Sendable () async -> Bool)?
    private let isSpotlightEnabledProvider: (@Sendable () async -> Bool)?

    private var activeBackgroundOCRCount = 0
    private var pendingOCRJobs: [OCRJobDescriptor] = []
    private var activeBackgroundTasks: [UUID: Task<Void, Never>] = [:]
    private var activeRebuildTask: Task<Int, Never>?
    private var systemStateObservers: SystemStateObserverBox?

    /// In-memory AMX-accelerated vector shards keyed by `modelName` (lazy-loaded from SQLite).
    private var textVectorShards: [String: VectorIndexShard] = [:]
    private var visualVectorShards: [String: VectorIndexShard] = [:]
    private var hasLoadedTextShards = false
    private var hasLoadedVisualShards = false

    /// Cached header metadata keyed by standardized file URL.
    private var metadataCache: [URL: CaptureFileMetadata] = [:]
    /// Stable UUIDs per file URL so SwiftUI galleries do not flicker across refreshes.
    private var stableIDsByPath: [URL: (identity: String?, id: UUID)] = [:]
    /// Session-recorded enrichment metadata (app name, capture mode, OCR text, pin flag) keyed by file URL.
    private var recordedByPath: [URL: CaptureHistoryEntry] = [:]
    /// Fallback in-memory captures for entries recorded before saving to disk.
    private var inMemoryCaptures: [UUID: CaptureResult] = [:]
    /// Optional OCR preview text indexed by standardized file URL.
    private var ocrPreviewByPath: [URL: (identity: String?, text: String)] = [:]

    public init(
        imageEncoding: any ImageEncodingServicing,
        ocr: (any OCRServicing)? = nil,
        databaseURL: URL? = nil,
        sidecarsDirectoryURL: URL? = nil,
        embeddingProvider: any EmbeddingProviding = AppleNaturalLanguageEmbeddingProvider(),
        primaryLanguageProvider: (@Sendable () async -> String)? = nil,
        isBackgroundOCREnabledProvider: (@Sendable () async -> Bool)? = nil,
        privacyPolicyProvider: (@Sendable () async -> OCRIndexPrivacyPolicy)? = nil,
        excludedBundleIDsProvider: (@Sendable () async -> [String])? = nil,
        isSemanticVisualEnabledProvider: (@Sendable () async -> Bool)? = nil,
        isSpotlightEnabledProvider: (@Sendable () async -> Bool)? = nil,
        configSnapshotProvider: (@Sendable () -> IndexingConfigSnapshot)? = nil,
        trashHandler: (@Sendable (URL) throws -> URL)? = nil
    ) {
        self.imageEncoding = imageEncoding
        self.moveToTrash = trashHandler ?? { url in
            var result: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
            guard let result else { throw LibraryRemovalError.unavailable }
            return result as URL
        }
        self.ocrService = ocr
        self.embeddingProvider = embeddingProvider
        self.spotlightIndexer = CoreSpotlightIndexer()
        self.primaryLanguageProvider = primaryLanguageProvider
        self.isBackgroundOCREnabledProvider = isBackgroundOCREnabledProvider
        self.privacyPolicyProvider = privacyPolicyProvider
        self.excludedBundleIDsProvider = excludedBundleIDsProvider
        self.isSemanticVisualEnabledProvider = isSemanticVisualEnabledProvider
        self.isSpotlightEnabledProvider = isSpotlightEnabledProvider
        self.configSnapshotProvider = configSnapshotProvider

        let resolvedDBURL: URL?
        let resolvedSidecarURL: URL
        #if DEBUG
        let isXCTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #endif

        if let databaseURL {
            resolvedDBURL = databaseURL
        } else {
            #if DEBUG
            if isXCTest {
                let sandboxDir = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("JiestTestSandbox-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: sandboxDir, withIntermediateDirectories: true)
                resolvedDBURL = sandboxDir.appendingPathComponent("library_index.sqlite3")
            } else {
                resolvedDBURL = nil
            }
            #else
            resolvedDBURL = nil
            #endif
        }

        let defaultSidecarURL = {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            return appSupport
                .appendingPathComponent("Jiest", isDirectory: true)
                .appendingPathComponent("Sidecars", isDirectory: true)
        }

        if let sidecarsDirectoryURL {
            resolvedSidecarURL = sidecarsDirectoryURL
        } else {
            #if DEBUG
            if isXCTest, let dbDir = resolvedDBURL?.deletingLastPathComponent() {
                resolvedSidecarURL = dbDir.appendingPathComponent("Sidecars", isDirectory: true)
            } else {
                resolvedSidecarURL = defaultSidecarURL()
            }
            #else
            resolvedSidecarURL = defaultSidecarURL()
            #endif
        }

        self.sqliteStore = LibrarySQLiteStore(databaseURL: resolvedDBURL)
        self.sidecarsDirectoryURL = resolvedSidecarURL
    }

    // MARK: - Config Snapshot & Thermal/Power Observers

    private func readConfigSnapshot() async -> IndexingConfigSnapshot {
        if let provider = configSnapshotProvider {
            return provider()
        }
        async let lang = primaryLanguageProvider?() ?? "auto"
        async let bgEnabled = isBackgroundOCREnabledProvider?() ?? true
        async let policy = privacyPolicyProvider?() ?? .redactHighRisk
        async let excluded = excludedBundleIDsProvider?() ?? []
        async let semantic = isSemanticVisualEnabledProvider?() ?? true
        async let spotlight = isSpotlightEnabledProvider?() ?? true
        return await IndexingConfigSnapshot(
            primaryOCRLanguage: lang,
            enableBackgroundOCRIndexing: bgEnabled,
            privacyPolicy: policy,
            excludedBundleIDs: excluded,
            enableSemanticVisualIndexing: semantic,
            enableCoreSpotlightIndexing: spotlight
        )
    }

    private func installSystemStateObserversIfNeeded() {
        guard systemStateObservers == nil else { return }
        let box = SystemStateObserverBox()
        let center = NotificationCenter.default
        let thermalToken = center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.drainBackgroundOCRQueue() }
        }
        let powerToken = center.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.drainBackgroundOCRQueue() }
        }
        box.add(thermalToken)
        box.add(powerToken)
        systemStateObservers = box
    }

    // MARK: - Vector Shard Cache Management

    private func ensureTextShardsLoaded() async {
        guard !hasLoadedTextShards else { return }
        hasLoadedTextShards = true
        let rows = await sqliteStore.fetchVectorsWithModel(kind: "text")
        for row in rows {
            guard let sq8 = SQ8Vector.fromData(row.blob) else { continue }
            var shard = textVectorShards[row.modelName] ?? VectorIndexShard(modelName: row.modelName, dimension: sq8.dimension)
            shard.upsert(filePath: row.filePath, vector: sq8)
            textVectorShards[row.modelName] = shard
        }
    }

    private func ensureVisualShardsLoaded() async {
        guard !hasLoadedVisualShards else { return }
        hasLoadedVisualShards = true
        let rows = await sqliteStore.fetchVectorsWithModel(kind: "visual")
        for row in rows {
            guard let sq8 = SQ8Vector.fromData(row.blob) else { continue }
            var shard = visualVectorShards[row.modelName] ?? VectorIndexShard(modelName: row.modelName, dimension: sq8.dimension)
            shard.upsert(filePath: row.filePath, vector: sq8)
            visualVectorShards[row.modelName] = shard
        }
    }

    private func cacheTextVector(filePath: String, modelName: String, vector: SQ8Vector) {
        guard hasLoadedTextShards else { return }
        for key in Array(textVectorShards.keys) where key != modelName {
            textVectorShards[key]?.remove(filePath: filePath)
        }
        var shard = textVectorShards[modelName] ?? VectorIndexShard(modelName: modelName, dimension: vector.dimension)
        shard.upsert(filePath: filePath, vector: vector)
        textVectorShards[modelName] = shard
    }

    private func cacheVisualVector(filePath: String, modelName: String, vector: SQ8Vector) {
        guard hasLoadedVisualShards else { return }
        for key in Array(visualVectorShards.keys) where key != modelName {
            visualVectorShards[key]?.remove(filePath: filePath)
        }
        var shard = visualVectorShards[modelName] ?? VectorIndexShard(modelName: modelName, dimension: vector.dimension)
        shard.upsert(filePath: filePath, vector: vector)
        visualVectorShards[modelName] = shard
    }

    private func removeCachedVectors(forFilePath filePath: String) {
        if hasLoadedTextShards {
            for key in Array(textVectorShards.keys) {
                textVectorShards[key]?.remove(filePath: filePath)
            }
        }
        if hasLoadedVisualShards {
            for key in Array(visualVectorShards.keys) {
                visualVectorShards[key]?.remove(filePath: filePath)
            }
        }
    }

    // MARK: - Direct Entry Lookup & Spotlight Clearing

    public func fetchEntries(forPaths paths: [String]) async -> [CaptureHistoryEntry] {
        guard !paths.isEmpty else { return [] }
        let standardizedPaths = paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let recordsByPath = await sqliteStore.fetchRecords(forPaths: standardizedPaths)
        var results: [CaptureHistoryEntry] = []
        results.reserveCapacity(standardizedPaths.count)

        for path in standardizedPaths {
            let fileURL = URL(fileURLWithPath: path).standardizedFileURL
            let state = await sqliteStore.fileStates(path: path)[path]
            guard !changingFiles.contains(fileURL),
                  let identity = try? LibraryFileState.identity(at: fileURL),
                  state.map({ !$0.hidden && $0.identity == identity }) ?? true else { continue }
            if let record = recordsByPath[path] {
                var entry = makeEntry(from: record, fileURL: fileURL)
                entry.libraryFile = state ?? LibraryFileState(identity: identity, managed: false, hidden: false)
                results.append(entry)
            } else if let recorded = recordedByPath[fileURL] {
                results.append(recorded)
            }
        }
        return results
    }

    public func clearSpotlightIndex() async {
        await spotlightIndexer.removeAllEntries()
    }

    public func recoverPendingIndexingJobs() async {
        guard ocrService != nil else { return }
        let config = await readConfigSnapshot()
        guard config.enableBackgroundOCRIndexing else { return }

        installSystemStateObserversIfNeeded()
        let pending = await sqliteStore.fetchPendingOCRPaths(limit: 200)
        guard !pending.isEmpty else { return }

        let records = await sqliteStore.fetchRecords(forPaths: pending.map(\.filePath))
        for item in pending {
            guard FileManager.default.fileExists(atPath: item.filePath) else { continue }
            let rec = records[item.filePath]
            enqueueBackgroundOCR(
                OCRJobDescriptor(
                    fileURL: URL(fileURLWithPath: item.filePath).standardizedFileURL,
                    sourceApp: rec?.sourceAppName,
                    bundleID: rec?.sourceBundleID,
                    generation: item.generation,
                    pixelWidth: rec?.pixelWidth ?? 0,
                    pixelHeight: rec?.pixelHeight ?? 0
                )
            )
        }
    }

    // MARK: - Listing & Hybrid Search

    public func listEntries(
        in folderURL: URL,
        searchQuery: String?,
        limit: Int?
    ) async -> [CaptureHistoryEntry] {
        var parsed = SearchQueryParser.parse(searchQuery ?? "")
        parsed.limit = limit
        return await searchEntries(in: folderURL, query: parsed)
    }

    public func searchEntries(
        in folderURL: URL,
        query: LibrarySearchQuery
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

        // Lightweight projection skips ocr_layout_blob to save memory and I/O
        let storedByPath = await sqliteStore.fetchLightRecordsByPath()
        let fileStates = await sqliteStore.fileStates()

        var replacedPaths = Set<String>()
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
            guard let identity = try? LibraryFileState.identity(at: fileURL) else { continue }
            let registration = fileStates[fileURL.path]
            let previous = storedByPath[fileURL.path]
            let createdAt = values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast
            let modifiedAt = values?.contentModificationDate ?? createdAt
            let fileSize = Int64(values?.fileSize ?? 0)
            let replaced = registration.map { $0.identity != identity }
                ?? previous.map { ($0.fileSize > 0 && $0.fileSize != fileSize)
                    || ($0.fileMtime > 0 && $0.fileMtime != modifiedAt.timeIntervalSince1970) }
                ?? false
            let state = !replaced ? registration : nil
            guard state?.hidden != true, !changingFiles.contains(fileURL) else { continue }
            presentStandardizedURLs.insert(fileURL)
            if replaced { replacedPaths.insert(fileURL.path) }
            if replaced || recordedByPath[fileURL].map({ $0.libraryFile?.identity != identity }) == true {
                clearFileCaches(at: fileURL)
            }

            let metadata = resolveMetadata(
                for: fileURL,
                createdAt: createdAt,
                modifiedAt: modifiedAt,
                fileSizeBytes: fileSize
            )

            let recorded = replaced ? nil : recordedByPath[fileURL]
            let stored = replaced ? nil : storedByPath[fileURL.path]
            let entryID = recorded?.id ?? stored?.id ?? stableID(for: fileURL, identity: identity)
            let preview = ocrPreviewByPath[fileURL]
            let ocrPreview = preview?.identity == identity ? preview?.text
                : recorded?.ocrPreviewText ?? stored?.ocrDisplayText ?? stored?.ocrText
            let hasSidecar = (recorded?.hasEditableSidecar ?? false)
                || (stored?.hasEditableSidecar ?? false)
                || (!replaced && sidecarManifestExists(for: fileURL, identity: identity))

            var entry = CaptureHistoryEntry(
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
                autoTags: stored?.autoTags ?? recorded?.autoTags ?? [],
                hasEditableSidecar: hasSidecar,
                ocrPreviewText: ocrPreview,
                highlightedSnippet: nil
            )
            entry.libraryFile = state ?? LibraryFileState(identity: identity, managed: false, hidden: false)
            if replaced, let previous {
                try? await persistRecord(
                    entry, prior: nil, mtime: modifiedAt.timeIntervalSince1970,
                    fileSize: fileSize, generation: previous.ocrGeneration + 1, replacing: previous.id
                )
                await spotlightIndexer.removeEntry(fileURL: fileURL)
            }
            entries.append(entry)
        }

        metadataCache = metadataCache.filter { url, _ in
            url.deletingLastPathComponent().standardizedFileURL != standardizedFolder
                || presentStandardizedURLs.contains(url)
        }

        // Apply all structured filters (favorites, app, excludedApps, tags, includedTags, excludedTags, afterDate, beforeDate, hasQR)
        var filtered = entries.filter { entry in
            if query.favoritesOnly && !entry.isFavorite {
                return false
            }
            if let appFilter = query.sourceAppFilter, !appFilter.isEmpty {
                let appMatch = entry.sourceAppName?.localizedCaseInsensitiveContains(appFilter) ?? false
                let bundleMatch = entry.sourceBundleID?.localizedCaseInsensitiveContains(appFilter) ?? false
                if !appMatch && !bundleMatch { return false }
            }
            if !query.excludedApps.isEmpty {
                for excludedApp in query.excludedApps where !excludedApp.isEmpty {
                    let appMatch = entry.sourceAppName?.localizedCaseInsensitiveContains(excludedApp) ?? false
                    let bundleMatch = entry.sourceBundleID?.localizedCaseInsensitiveContains(excludedApp) ?? false
                    if appMatch || bundleMatch { return false }
                }
            }
            let allTags = entry.tags + entry.autoTags
            if let tagFilter = query.tagFilter, !tagFilter.isEmpty {
                if !allTags.contains(where: { $0.localizedCaseInsensitiveContains(tagFilter) }) {
                    return false
                }
            }
            if !query.includedTags.isEmpty {
                for reqTag in query.includedTags where !reqTag.isEmpty {
                    if !allTags.contains(where: { $0.localizedCaseInsensitiveContains(reqTag) }) {
                        return false
                    }
                }
            }
            if !query.excludedTags.isEmpty {
                for exclTag in query.excludedTags where !exclTag.isEmpty {
                    if allTags.contains(where: { $0.localizedCaseInsensitiveContains(exclTag) }) {
                        return false
                    }
                }
            }
            if let afterDate = query.afterDate, entry.capturedAt < afterDate {
                return false
            }
            if let beforeDate = query.beforeDate, entry.capturedAt > beforeDate {
                return false
            }
            if let hasQR = query.hasQR {
                let entryHasQR = allTags.contains(where: { $0.caseInsensitiveCompare("qr") == .orderedSame })
                if entryHasQR != hasQR { return false }
            }
            return true
        }

        let trimmedTerms = query.textTerms.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTerms.isEmpty {
            filtered.sort { lhs, rhs in
                if lhs.capturedAt != rhs.capturedAt {
                    return lhs.capturedAt > rhs.capturedAt
                }
                return lhs.fileURL.lastPathComponent.localizedStandardCompare(rhs.fileURL.lastPathComponent) == .orderedDescending
            }
        } else {
            // Dual-track FTS5 lexical search + bilingual synonym expansion
            var lexicalHits = await sqliteStore.searchRanked(query: trimmedTerms, limit: 250)
            let expandedQueries = SearchQueryParser.buildSynonymExpandedQueries(for: trimmedTerms, maxVariants: 3)
            if !expandedQueries.isEmpty {
                var existingPaths = Set(lexicalHits.map(\.filePath))
                for synQuery in expandedQueries {
                    let synHits = await sqliteStore.searchRanked(query: synQuery, limit: 60)
                    for hit in synHits where existingPaths.insert(hit.filePath).inserted {
                        lexicalHits.append(
                            LibrarySQLiteStore.RankedMatch(
                                filePath: hit.filePath,
                                bm25Score: hit.bm25Score * 0.65,
                                snippet: hit.snippet
                            )
                        )
                    }
                }
            }

            // Semantic vector recall via in-memory AMX VectorIndexShard (matching model space only)
            var semanticHits: [(filePath: String, similarity: Float)] = []
            let config = await readConfigSnapshot()
            if config.enableSemanticVisualIndexing,
               let embedded = embeddingProvider.embedWithModel(text: trimmedTerms) {
                await ensureTextShardsLoaded()
                if let shard = textVectorShards[embedded.modelName] {
                    semanticHits = shard.topK(query: embedded.vector, limit: 80, minSimilarity: 0.25)
                }
            }

            let datesByPath = Dictionary(uniqueKeysWithValues: filtered.map { ($0.fileURL.path, $0.capturedAt) })
            let favPaths = Set(filtered.filter(\.isFavorite).map { $0.fileURL.path })

            let rrfRanked = HybridRanker.rank(
                lexicalHits: lexicalHits.map { ($0.filePath, $0.bm25Score, $0.snippet) },
                semanticHits: semanticHits,
                capturedDates: datesByPath,
                favorites: favPaths
            )
            let rrfScoreByPath = Dictionary(uniqueKeysWithValues: rrfRanked.map { ($0.filePath, $0) })

            // Tokenized fallback terms so multi-word unindexed captures still match
            let fallbackTokens = trimmedTerms.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            var matchedEntries: [(entry: CaptureHistoryEntry, score: Double)] = []
            for var entry in filtered {
                let path = entry.fileURL.path
                if !replacedPaths.contains(path), let candidate = rrfScoreByPath[path] {
                    entry.highlightedSnippet = candidate.snippet
                    matchedEntries.append((entry, candidate.score))
                } else if !fallbackTokens.isEmpty && fallbackTokens.allSatisfy({ tok in
                    entry.fileURL.lastPathComponent.localizedCaseInsensitiveContains(tok)
                        || (entry.sourceAppName?.localizedCaseInsensitiveContains(tok) ?? false)
                        || (entry.ocrPreviewText?.localizedCaseInsensitiveContains(tok) ?? false)
                        || entry.tags.contains(where: { $0.localizedCaseInsensitiveContains(tok) })
                        || entry.autoTags.contains(where: { $0.localizedCaseInsensitiveContains(tok) })
                        || entry.mode.displayName.localizedCaseInsensitiveContains(tok)
                }) {
                    matchedEntries.append((entry, 0.005))
                }
            }

            matchedEntries.sort { lhs, rhs in
                if abs(lhs.score - rhs.score) > 1e-6 {
                    return lhs.score > rhs.score
                }
                return lhs.entry.capturedAt > rhs.entry.capturedAt
            }
            filtered = matchedEntries.map(\.entry)
        }

        let start = min(query.offset, filtered.count)
        let sliced = filtered[start...]
        if let limit = query.limit {
            return Array(sliced.prefix(max(0, limit)))
        }
        return Array(sliced)
    }

    // MARK: - Record & Zero-CGImage Background Indexing Queue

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

        let identity = try savedURL.map { _ in try LibraryFileState.identity(at: resolvedURL) }
        let fileAttrs = try? FileManager.default.attributesOfItem(atPath: resolvedURL.path)
        let mtime = (fileAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        let fileSize = (fileAttrs?[.size] as? NSNumber)?.int64Value ?? 0

        guard changingFiles.insert(resolvedURL).inserted else { throw LibraryRemovalError.changed }
        defer { changingFiles.remove(resolvedURL) }
        let previous = await sqliteStore.fetchRecord(forPath: resolvedURL.path)
        let registration = await sqliteStore.fileStates(path: resolvedURL.path)[resolvedURL.path]
        if let identity, (try? LibraryFileState.identity(at: resolvedURL)) != identity {
            throw LibraryRemovalError.changed
        }
        let replaced = savedURL != nil && registration?.identity != identity
        if replaced { clearFileCaches(at: resolvedURL) }
        let existing = replaced ? nil : previous
        let nextGeneration = (previous?.ocrGeneration ?? 0) + 1
        let preview = ocrPreviewByPath[resolvedURL].flatMap { $0.identity == identity ? $0.text : nil }
        var entry = CaptureHistoryEntry(
            id: existing?.id ?? (savedURL == nil ? capture.id : UUID()),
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
            isFavorite: existing?.isFavorite ?? false,
            tags: existing?.tags ?? [],
            autoTags: existing?.autoTags ?? [],
            hasEditableSidecar: sidecarManifestExists(for: resolvedURL, identity: identity),
            ocrPreviewText: preview ?? existing?.ocrDisplayText ?? existing?.ocrText
        )

        if let identity {
            entry.libraryFile = LibraryFileState(identity: identity, managed: true, hidden: false)
        }
        try await persistRecord(entry, prior: existing, mtime: mtime, fileSize: fileSize, generation: nextGeneration)
        stableIDsByPath[resolvedURL] = (identity, entry.id)
        recordedByPath[resolvedURL] = entry
        metadataCache.removeValue(forKey: resolvedURL)
        if replaced, previous != nil { await spotlightIndexer.removeEntry(fileURL: resolvedURL) }

        if savedURL != nil, ocrService != nil {
            installSystemStateObserversIfNeeded()
            let config = await readConfigSnapshot()
            if config.enableBackgroundOCRIndexing {
                enqueueBackgroundOCR(
                    OCRJobDescriptor(
                        fileURL: resolvedURL,
                        sourceApp: capture.metadata.sourceAppName,
                        bundleID: capture.metadata.sourceBundleID,
                        generation: nextGeneration,
                        pixelWidth: entry.pixelWidth,
                        pixelHeight: entry.pixelHeight
                    )
                )
            }
        }

        return entry
    }

    private func persistRecord(
        _ entry: CaptureHistoryEntry, prior existing: LibrarySQLiteStore.StoredRecord?,
        mtime: Double, fileSize: Int64, generation: Int, replacing: UUID? = nil
    ) async throws {
        let storedRecord = LibrarySQLiteStore.StoredRecord(
            id: entry.id,
            filePath: entry.fileURL.path,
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
            ocrText: existing?.ocrText,
            fileMtime: mtime,
            fileSize: fileSize,
            autoTags: entry.autoTags,
            ocrStatus: entry.libraryFile != nil ? .pending : .empty,
            ocrGeneration: generation,
            ocrDisplayText: entry.ocrPreviewText
        )
        try await sqliteStore.upsert(storedRecord, fileState: entry.libraryFile, replacing: replacing)
    }

    private func clearFileCaches(at url: URL) {
        pendingOCRJobs.removeAll { $0.fileURL.standardizedFileURL == url }
        recordedByPath.removeValue(forKey: url)
        metadataCache.removeValue(forKey: url)
        ocrPreviewByPath.removeValue(forKey: url)
        removeCachedVectors(forFilePath: url.path)
    }

    private func effectiveMaxConcurrency() -> Int {
        let processInfo = ProcessInfo.processInfo
        if processInfo.isLowPowerModeEnabled {
            return 1
        }
        switch processInfo.thermalState {
        case .nominal:
            return 2
        case .fair:
            return 1
        case .serious, .critical:
            return 0
        @unknown default:
            return 1
        }
    }

    private func enqueueBackgroundOCR(_ job: OCRJobDescriptor) {
        pendingOCRJobs.removeAll { $0.fileURL == job.fileURL }
        if pendingOCRJobs.count >= 64 {
            pendingOCRJobs.removeFirst()
        }
        pendingOCRJobs.append(job)
        drainBackgroundOCRQueue()
    }

    private func drainBackgroundOCRQueue() {
        guard ocrService != nil else {
            pendingOCRJobs.removeAll()
            return
        }
        let maxConcurrency = effectiveMaxConcurrency()
        guard maxConcurrency > 0 else { return }

        while activeBackgroundOCRCount < maxConcurrency, !pendingOCRJobs.isEmpty {
            let job = pendingOCRJobs.removeFirst()
            activeBackgroundOCRCount += 1
            let taskID = UUID()
            let task = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.processSingleIndexJob(job, explicitLanguage: nil, deferSpotlight: false)
                await self.finishBackgroundOCRTask(taskID: taskID)
            }
            activeBackgroundTasks[taskID] = task
        }
    }

    private func finishBackgroundOCRTask(taskID: UUID) {
        activeBackgroundTasks.removeValue(forKey: taskID)
        activeBackgroundOCRCount = max(0, activeBackgroundOCRCount - 1)
        drainBackgroundOCRQueue()
    }

    /// Runs decode + Vision OCR + privacy sanitization + visual analysis + embeddings OFF-ACTOR
    /// inside an `autoreleasepool` so `CaptureLibraryService` never blocks UI/search callers.
    private nonisolated static func executeIndexPipeline(
        job: OCRJobDescriptor,
        config: IndexingConfigSnapshot,
        explicitLanguage: String?,
        imageEncoding: any ImageEncodingServicing,
        ocr: any OCRServicing,
        embeddingProvider: any EmbeddingProviding
    ) async throws -> IndexPipelineOutput {
        let filePath = job.fileURL.standardizedFileURL.path
        if OCRRedactionGateway.shouldSkipIndexing(
            bundleID: job.bundleID,
            sourceAppName: job.sourceApp,
            userExcludedBundleIDs: config.excludedBundleIDs
        ) {
            return IndexPipelineOutput(outcome: .skippedPrivacy)
        }

        guard FileManager.default.fileExists(atPath: filePath),
              let decoded = try? imageEncoding.decodeImage(from: job.fileURL) else {
            return IndexPipelineOutput(outcome: .decodeFailed)
        }

        let primaryLanguage = explicitLanguage ?? config.primaryOCRLanguage
        let (ocrResult, _) = try await ocr.recognizeForIndexing(
            in: decoded.image,
            primaryLanguage: primaryLanguage,
            detectQRCodes: true
        )
        if Task.isCancelled {
            throw CancellationError()
        }

        return autoreleasepool {
            // Merge QR payloads into searchable text (also passed through privacy redaction gateway)
            let qrText = ocrResult.qrCodes.map { $0.payload }.joined(separator: "\n")
            let rawCombined = qrText.isEmpty ? ocrResult.fullText : (ocrResult.fullText.isEmpty ? qrText : "\(ocrResult.fullText)\n\(qrText)")

            let sanitized = OCRRedactionGateway.sanitizeForIndex(
                rawText: rawCombined,
                policy: config.privacyPolicy
            )
            if sanitized.shouldSkipEntirely {
                return IndexPipelineOutput(outcome: .skippedPrivacy)
            }

            // Sanitize individual OCR blocks before encoding compact layout blob (prevents unredacted box offsets)
            let sanitizedBlocksResult = OCRRedactionGateway.sanitizeBlocksForIndex(
                blocks: ocrResult.blocks,
                policy: config.privacyPolicy
            )
            let safeLayoutBlob = VisionOCRService.encodeCompactBoxes(
                from: sanitizedBlocksResult.safeBlocks,
                inText: sanitized.displayText,
                imageWidth: decoded.image.width,
                imageHeight: decoded.image.height
            )

            var visualLabels: [String] = []
            var visualVecPair: (modelName: String, sq8: SQ8Vector)?
            if config.enableSemanticVisualIndexing {
                let visual = VisualAnalysisResult.analyze(image: decoded.image)
                visualLabels = visual.sceneLabels
                if let fv = visual.featureVector {
                    visualVecPair = (VisualAnalysisResult.modelName, fv)
                }
            }

            let autoTags = AutoTagClassifier.classify(
                ocrText: sanitized.searchableText,
                sourceAppName: job.sourceApp,
                sourceBundleID: job.bundleID,
                visualLabels: visualLabels,
                hasQRCodes: !ocrResult.qrCodes.isEmpty,
                pixelWidth: decoded.image.width,
                pixelHeight: decoded.image.height
            )

            var textVecPair: (modelName: String, sq8: SQ8Vector)?
            if config.enableSemanticVisualIndexing,
               !sanitized.searchableText.isEmpty,
               let embedded = embeddingProvider.embedWithModel(text: sanitized.searchableText),
               let sq8 = SQ8Vector.quantize(embedded.vector) {
                textVecPair = (embedded.modelName, sq8)
            }

            return IndexPipelineOutput(
                outcome: .completed(
                    searchableText: sanitized.searchableText,
                    displayText: sanitized.displayText,
                    autoTags: autoTags,
                    visualLabels: visualLabels,
                    layoutBlob: safeLayoutBlob,
                    textVector: textVecPair,
                    visualVector: visualVecPair,
                    pixelWidth: decoded.image.width,
                    pixelHeight: decoded.image.height
                )
            )
        }
    }

    @discardableResult
    private func processSingleIndexJob(
        _ job: OCRJobDescriptor,
        explicitLanguage: String?,
        deferSpotlight: Bool
    ) async -> (entry: CaptureHistoryEntry, searchableOCRText: String?)? {
        guard !Task.isCancelled else { return nil }
        guard let ocr = ocrService else { return nil }

        let filePath = job.fileURL.standardizedFileURL.path
        guard let identity = try? LibraryFileState.identity(at: job.fileURL) else { return nil }
        let config = await readConfigSnapshot()
        let imgEnc = imageEncoding
        let embedder = embeddingProvider

        do {
            let output = try await Task.detached(priority: .utility) {
                try await Self.executeIndexPipeline(
                    job: job,
                    config: config,
                    explicitLanguage: explicitLanguage,
                    imageEncoding: imgEnc,
                    ocr: ocr,
                    embeddingProvider: embedder
                )
            }.value

            guard !Task.isCancelled, !changingFiles.contains(job.fileURL),
                  (try? LibraryFileState.identity(at: job.fileURL)) == identity else { return nil }

            switch output.outcome {
            case .skippedPrivacy:
                await sqliteStore.updateOCRAtomic(
                    for: filePath,
                    expectedGeneration: job.generation,
                    ocrText: nil,
                    status: .skippedPrivacy,
                    autoTags: [],
                    visualLabels: nil,
                    layoutBlob: nil,
                    sourceApp: job.sourceApp,
                    bundleID: job.bundleID,
                    ocrDisplayText: nil
                )
                await sqliteStore.deleteVectors(forFilePath: filePath)
                removeCachedVectors(forFilePath: filePath)
                await spotlightIndexer.removeEntry(fileURL: job.fileURL)
                return nil

            case .decodeFailed:
                await sqliteStore.updateOCRAtomic(
                    for: filePath,
                    expectedGeneration: job.generation,
                    ocrText: nil,
                    status: .failed,
                    autoTags: [],
                    visualLabels: nil,
                    layoutBlob: nil,
                    sourceApp: job.sourceApp,
                    bundleID: job.bundleID,
                    ocrDisplayText: nil
                )
                return nil

            case let .completed(
                searchableText,
                displayText,
                autoTags,
                visualLabels,
                layoutBlob,
                textVector,
                visualVector,
                pixelWidth,
                pixelHeight
            ):
                let finalStatus: OCRIndexStatus = (searchableText.isEmpty && displayText.isEmpty && visualLabels.isEmpty) ? .empty : .indexed
                let visualLabelsString = visualLabels.isEmpty ? nil : visualLabels.joined(separator: ", ")

                // Store searchableText (placeholders stripped) in ocr_text for FTS5, and displayText (with placeholders) in ocr_display_text
                let applied = await sqliteStore.updateOCRAtomic(
                    for: filePath,
                    expectedGeneration: job.generation,
                    ocrText: searchableText.isEmpty ? nil : searchableText,
                    status: finalStatus,
                    autoTags: autoTags,
                    visualLabels: visualLabelsString,
                    layoutBlob: layoutBlob,
                    sourceApp: job.sourceApp,
                    bundleID: job.bundleID,
                    ocrDisplayText: displayText.isEmpty ? nil : displayText
                )
                guard applied, !changingFiles.contains(job.fileURL),
                      (try? LibraryFileState.identity(at: job.fileURL)) == identity else { return nil }

                if !displayText.isEmpty {
                    ocrPreviewByPath[job.fileURL] = (identity, displayText)
                } else {
                    ocrPreviewByPath.removeValue(forKey: job.fileURL)
                }
                if var existing = recordedByPath[job.fileURL] {
                    existing.ocrPreviewText = displayText.isEmpty ? nil : displayText
                    existing.autoTags = autoTags
                    recordedByPath[job.fileURL] = existing
                }

                if let textVector {
                    await sqliteStore.upsertVector(
                        filePath: filePath,
                        kind: "text",
                        modelName: textVector.modelName,
                        vectorData: textVector.sq8.toData()
                    )
                    cacheTextVector(filePath: filePath, modelName: textVector.modelName, vector: textVector.sq8)
                }
                if let visualVector {
                    await sqliteStore.upsertVector(
                        filePath: filePath,
                        kind: "visual",
                        modelName: visualVector.modelName,
                        vectorData: visualVector.sq8.toData()
                    )
                    cacheVisualVector(filePath: filePath, modelName: visualVector.modelName, vector: visualVector.sq8)
                }

                if config.enableCoreSpotlightIndexing, let record = await sqliteStore.fetchRecord(forPath: filePath),
                   record.ocrGeneration == job.generation,
                   (try? LibraryFileState.identity(at: job.fileURL)) == identity {
                    let entry = CaptureHistoryEntry(
                        id: record.id,
                        fileURL: job.fileURL,
                        capturedAt: record.capturedAt,
                        pixelWidth: record.pixelWidth > 0 ? record.pixelWidth : pixelWidth,
                        pixelHeight: record.pixelHeight > 0 ? record.pixelHeight : pixelHeight,
                        scaleFactor: CGFloat(record.scaleFactor),
                        sourceAppName: record.sourceAppName,
                        sourceBundleID: record.sourceBundleID,
                        isFavorite: record.isFavorite,
                        tags: record.tags,
                        autoTags: record.autoTags,
                        hasEditableSidecar: record.hasEditableSidecar,
                        ocrPreviewText: record.ocrDisplayText ?? record.ocrText
                    )
                    if deferSpotlight {
                        return (entry, searchableText)
                    } else {
                        await spotlightIndexer.indexEntry(entry, searchableOCRText: searchableText)
                    }
                }
                return nil
            }
        } catch is CancellationError {
            return nil
        } catch {
            await sqliteStore.updateOCRAtomic(
                for: filePath,
                expectedGeneration: job.generation,
                ocrText: nil,
                status: .failed,
                autoTags: [],
                visualLabels: nil,
                layoutBlob: nil,
                sourceApp: job.sourceApp,
                bundleID: job.bundleID,
                ocrDisplayText: nil
            )
            return nil
        }
    }

    // MARK: - Rebuild, Re-index, Cancel, Clear, Stats, Similar, GC

    public func rebuildOCRIndex(
        in folderURL: URL,
        primaryLanguage: String,
        incremental: Bool,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async -> Int {
        guard ocrService != nil else {
            progress?(0, 0)
            return 0
        }

        // Cancel any in-flight rebuild before starting a new one
        activeRebuildTask?.cancel()
        activeRebuildTask = nil

        _ = await runOrphanGarbageCollection(in: folderURL)

        let entries = await listEntries(in: folderURL, searchQuery: nil, limit: nil)
        let storedByPath = await sqliteStore.fetchLightRecordsByPath()

        let targets: [(entry: CaptureHistoryEntry, mtime: Double, size: Int64)]
        if incremental {
            targets = entries.compactMap { entry in
                let path = entry.fileURL.path
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                guard let rec = storedByPath[path] else {
                    return (entry, mtime, size)
                }
                let fileChanged = (rec.fileSize > 0 && rec.fileSize != size)
                    || (rec.fileMtime > 0 && abs(rec.fileMtime - mtime) > 1.0)
                if rec.ocrStatus == .pending || rec.ocrStatus == .failed || fileChanged {
                    return (entry, mtime, size)
                }
                return nil
            }
        } else {
            targets = entries.map { entry in
                let attrs = try? FileManager.default.attributesOfItem(atPath: entry.fileURL.path)
                let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                return (entry, mtime, size)
            }
        }

        let total = targets.count
        progress?(0, total)
        guard total > 0 else { return 0 }

        var jobs: [OCRJobDescriptor] = []
        jobs.reserveCapacity(total)
        for target in targets {
            let entry = target.entry
            let path = entry.fileURL.path
            let gen: Int
            if let existing = storedByPath[path] {
                let needsBump = !incremental
                    || (existing.fileSize > 0 && existing.fileSize != target.size)
                    || (existing.fileMtime > 0 && abs(existing.fileMtime - target.mtime) > 1.0)
                gen = needsBump
                    ? await sqliteStore.bumpGenerationAndMarkPending(for: path, fileMtime: target.mtime, fileSize: target.size)
                    : existing.ocrGeneration
            } else {
                do {
                    try await persistRecord(entry, prior: nil, mtime: target.mtime, fileSize: target.size, generation: 1)
                } catch {
                    continue
                }
                gen = 1
            }
            jobs.append(
                OCRJobDescriptor(
                    fileURL: entry.fileURL,
                    sourceApp: entry.sourceAppName,
                    bundleID: entry.sourceBundleID,
                    generation: gen,
                    pixelWidth: entry.pixelWidth,
                    pixelHeight: entry.pixelHeight
                )
            )
        }

        let concurrency = max(1, effectiveMaxConcurrency())
        let rebuildTask = Task<Int, Never> { [weak self] in
            guard let self else { return 0 }
            var completed = 0
            var indexedCount = 0
            var spotlightBatch: [(entry: CaptureHistoryEntry, searchableOCRText: String?)] = []
            var iterator = jobs.makeIterator()

            await withTaskGroup(of: (Bool, (entry: CaptureHistoryEntry, searchableOCRText: String?)?).self) { group in
                for _ in 0..<concurrency {
                    guard let job = iterator.next() else { break }
                    group.addTask(priority: .utility) {
                        let spotlightItem = await self.processSingleIndexJob(job, explicitLanguage: primaryLanguage, deferSpotlight: true)
                        let updated = await self.sqliteStore.fetchRecord(forPath: job.fileURL.path)
                        return (updated?.ocrStatus == .indexed, spotlightItem)
                    }
                }

                while let (didIndex, spotlightItem) = await group.next() {
                    completed += 1
                    if didIndex { indexedCount += 1 }
                    if let spotlightItem {
                        spotlightBatch.append(spotlightItem)
                        if spotlightBatch.count >= 50 {
                            let flush = spotlightBatch
                            spotlightBatch.removeAll(keepingCapacity: true)
                            await self.spotlightIndexer.indexEntries(flush, batchSize: 50)
                        }
                    }
                    progress?(completed, total)

                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    if let nextJob = iterator.next() {
                        group.addTask(priority: .utility) {
                            let nextSpotlight = await self.processSingleIndexJob(nextJob, explicitLanguage: primaryLanguage, deferSpotlight: true)
                            let updated = await self.sqliteStore.fetchRecord(forPath: nextJob.fileURL.path)
                            return (updated?.ocrStatus == .indexed, nextSpotlight)
                        }
                    }
                }
            }

            if !spotlightBatch.isEmpty && !Task.isCancelled {
                await self.spotlightIndexer.indexEntries(spotlightBatch, batchSize: 50)
            }
            return indexedCount
        }

        activeRebuildTask = rebuildTask
        let result = await rebuildTask.value
        activeRebuildTask = nil
        return result
    }

    public func indexStats() async -> LibraryIndexStats {
        await sqliteStore.fetchStats()
    }

    public func clearIndex() async {
        await cancelBackgroundIndexing()
        ocrPreviewByPath.removeAll()
        textVectorShards.removeAll()
        visualVectorShards.removeAll()
        hasLoadedTextShards = false
        hasLoadedVisualShards = false
        await sqliteStore.clearAllIndexData()
        await spotlightIndexer.removeAllEntries()
    }

    public func cancelBackgroundIndexing() async {
        pendingOCRJobs.removeAll()
        for task in activeBackgroundTasks.values {
            task.cancel()
        }
        activeBackgroundTasks.removeAll()
        activeBackgroundOCRCount = 0
        activeRebuildTask?.cancel()
        activeRebuildTask = nil
    }

    public func reindexEntry(_ entry: CaptureHistoryEntry, primaryLanguage: String) async {
        let path = entry.fileURL.standardizedFileURL.path
        let gen = await sqliteStore.bumpGenerationAndMarkPending(for: path)
        let job = OCRJobDescriptor(
            fileURL: entry.fileURL.standardizedFileURL,
            sourceApp: entry.sourceAppName,
            bundleID: entry.sourceBundleID,
            generation: gen,
            pixelWidth: entry.pixelWidth,
            pixelHeight: entry.pixelHeight
        )
        await processSingleIndexJob(job, explicitLanguage: primaryLanguage, deferSpotlight: false)
    }

    public func findSimilarEntries(
        for entry: CaptureHistoryEntry,
        in folderURL: URL,
        limit: Int
    ) async -> [CaptureHistoryEntry] {
        let targetPath = entry.fileURL.standardizedFileURL.path
        let allEntries = await listEntries(in: folderURL, searchQuery: nil, limit: nil)
        let entriesByPath = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.fileURL.path, $0) })

        let targetVisualRow = await sqliteStore.fetchVectorWithModel(filePath: targetPath, kind: "visual")
        let targetTextRow = await sqliteStore.fetchVectorWithModel(filePath: targetPath, kind: "text")

        var scores: [String: Float] = [:]
        if let tvRow = targetVisualRow, let tv = SQ8Vector.fromData(tvRow.blob) {
            await ensureVisualShardsLoaded()
            if let shard = visualVectorShards[tvRow.modelName] {
                for hit in shard.topK(query: tv.dequantize(), limit: max(limit * 4, 40), minSimilarity: 0.25, excludingFilePath: targetPath) {
                    scores[hit.filePath, default: 0] += hit.similarity * 0.65
                }
            }
        }
        if let ttRow = targetTextRow, let tt = SQ8Vector.fromData(ttRow.blob) {
            await ensureTextShardsLoaded()
            if let shard = textVectorShards[ttRow.modelName] {
                for hit in shard.topK(query: tt.dequantize(), limit: max(limit * 4, 40), minSimilarity: 0.25, excludingFilePath: targetPath) {
                    scores[hit.filePath, default: 0] += hit.similarity * 0.35
                }
            }
        }

        if scores.isEmpty && !entry.autoTags.isEmpty {
            let targetTags = Set(entry.autoTags)
            for candidate in allEntries where candidate.fileURL.path != targetPath {
                let overlap = targetTags.intersection(candidate.autoTags).count
                if overlap > 0 {
                    scores[candidate.fileURL.path] = Float(overlap) / Float(max(1, targetTags.count))
                }
            }
        }

        return scores
            .sorted { $0.value > $1.value }
            .prefix(max(1, limit))
            .compactMap { entriesByPath[$0.key] }
    }

    @discardableResult
    public func runOrphanGarbageCollection(in folderURL: URL) async -> Int {
        let standardizedFolder = folderURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardizedFolder.path) else { return 0 }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: standardizedFolder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        )) ?? []
        let existingPaths = Set(urls.map { $0.standardizedFileURL.path })
        let deletedPaths = await sqliteStore.deleteMissingPathsReturningDeleted(
            inDirectory: standardizedFolder.path,
            existingPaths: existingPaths
        )
        guard !deletedPaths.isEmpty else { return 0 }

        for path in deletedPaths {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            metadataCache.removeValue(forKey: url)
            recordedByPath.removeValue(forKey: url)
            ocrPreviewByPath.removeValue(forKey: url)
            stableIDsByPath.removeValue(forKey: url)
            removeCachedVectors(forFilePath: path)
        }
        await spotlightIndexer.removeEntries(filePaths: deletedPaths)
        return deletedPaths.count
    }

    public func migrateLegacyFavorites(_ paths: Set<String>) async {
        guard !paths.isEmpty else { return }
        for path in paths {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL
            await sqliteStore.setFavorite(true, for: standardized.path)
            if var existing = recordedByPath[standardized] {
                existing.isFavorite = true
                recordedByPath[standardized] = existing
            }
        }
    }

    // MARK: - Direct OCR Indexing & Favorites

    public func indexOCR(for fileURL: URL, text: String, sourceApp: String?, bundleID: String?) async {
        let standardized = fileURL.standardizedFileURL
        guard let identity = try? LibraryFileState.identity(at: standardized) else { return }
        let config = await readConfigSnapshot()
        let state = await sqliteStore.fileStates(path: standardized.path)[standardized.path]
        guard !changingFiles.contains(standardized),
              state.map({ !$0.hidden && $0.identity == identity }) ?? true,
              (try? LibraryFileState.identity(at: standardized)) == identity else { return }
        if state == nil {
            let external = LibraryFileState(identity: identity, managed: false, hidden: false)
            do {
                try await sqliteStore.setFileState(external, for: standardized.path)
            } catch { return }
        }

        let skipByApp = OCRRedactionGateway.shouldSkipIndexing(
            bundleID: bundleID,
            sourceAppName: sourceApp,
            userExcludedBundleIDs: config.excludedBundleIDs
        )
        let sanitized = OCRRedactionGateway.sanitizeForIndex(rawText: text, policy: config.privacyPolicy)

        if skipByApp || sanitized.shouldSkipEntirely {
            ocrPreviewByPath.removeValue(forKey: standardized)
            if var existing = recordedByPath[standardized] {
                existing.ocrPreviewText = nil
                recordedByPath[standardized] = existing
            }
            let gen = await sqliteStore.bumpGenerationAndMarkPending(for: standardized.path)
            await sqliteStore.updateOCRAtomic(
                for: standardized.path,
                expectedGeneration: gen,
                ocrText: nil,
                status: .skippedPrivacy,
                autoTags: [],
                visualLabels: nil,
                layoutBlob: nil,
                sourceApp: sourceApp,
                bundleID: bundleID,
                ocrDisplayText: nil
            )
            await sqliteStore.deleteVectors(forFilePath: standardized.path)
            removeCachedVectors(forFilePath: standardized.path)
            await spotlightIndexer.removeEntry(fileURL: standardized)
            return
        }

        let trimmedDisplay = sanitized.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSearchable = sanitized.searchableText.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedDisplay.isEmpty {
            ocrPreviewByPath.removeValue(forKey: standardized)
        } else {
            ocrPreviewByPath[standardized] = (identity, trimmedDisplay)
        }
        if var existing = recordedByPath[standardized] {
            existing.ocrPreviewText = trimmedDisplay.isEmpty ? nil : trimmedDisplay
            recordedByPath[standardized] = existing
        }
        if !trimmedSearchable.isEmpty || !trimmedDisplay.isEmpty {
            await sqliteStore.updateOCR(
                for: standardized.path,
                ocrText: trimmedSearchable.isEmpty ? trimmedDisplay : trimmedSearchable,
                sourceApp: sourceApp,
                bundleID: bundleID,
                ocrDisplayText: trimmedDisplay.isEmpty ? nil : trimmedDisplay
            )
            if config.enableSemanticVisualIndexing,
               !trimmedSearchable.isEmpty,
               let embedded = embeddingProvider.embedWithModel(text: trimmedSearchable),
               let sq8 = SQ8Vector.quantize(embedded.vector) {
                await sqliteStore.upsertVector(
                    filePath: standardized.path,
                    kind: "text",
                    modelName: embedded.modelName,
                    vectorData: sq8.toData()
                )
                cacheTextVector(filePath: standardized.path, modelName: embedded.modelName, vector: sq8)
            }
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

    // MARK: - Privacy-Safe Editable Sidecars

    public func saveEditableSidecar(for document: ScreenshotDocument, imageURL: URL) async throws {
        try await saveEditableSidecar(for: document, imageURL: imageURL, renderedImage: nil)
    }

    public func saveEditableSidecar(
        for document: ScreenshotDocument,
        imageURL: URL,
        renderedImage: CGImage?
    ) async throws {
        let safeSelection = try OCRRedactionGateway.requireSafeSidecarBaseImage(
            for: document,
            renderedImage: renderedImage
        )

        let standardized = imageURL.standardizedFileURL
        let fileIdentity = try LibraryFileState.identity(at: standardized)
        if let recorded = recordedByPath[standardized]?.libraryFile, recorded.identity != fileIdentity {
            throw LibraryRemovalError.changed
        }
        let key = sidecarKey(for: standardized)
        let dir = sidecarsDirectoryURL.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // A redacted render already includes every layer and canvas transform.
        let snapshot = safeSelection.strippedRedactionAnnotations
            ? ScreenshotDocument(
                id: document.id,
                baseImage: safeSelection.image,
                scaleFactor: document.scaleFactor,
                metadata: CaptureMetadata(
                    capturedAt: document.metadata.capturedAt,
                    backingScaleFactor: document.scaleFactor
                )
            )
            : document

        let baseImageName = "base.png"
        let baseImageURL = dir.appendingPathComponent(baseImageName)
        let encoded = try imageEncoding.encode(
            safeSelection.image,
            format: .png,
            quality: 1.0,
            scaleFactor: document.scaleFactor,
            downscaleTo1x: false
        )
        try encoded.data.write(to: baseImageURL, options: .atomic)

        var sidecar = EditableDocumentSidecar(
            documentID: snapshot.id,
            baseImageFileName: baseImageName,
            scaleFactor: snapshot.scaleFactor,
            cropRect: snapshot.cropRect,
            rotation: snapshot.rotation,
            extendedCanvas: snapshot.extendedCanvas,
            annotations: snapshot.annotations,
            backdrop: snapshot.backdrop,
            metadata: snapshot.metadata,
            nextCounterValue: snapshot.nextCounterValue
        )
        sidecar.savedFileIdentity = fileIdentity
        let manifestURL = dir.appendingPathComponent("document.jiest.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(sidecar)
        try manifestData.write(to: manifestURL, options: .atomic)

        OCRRedactionGateway.hardenStorageLocation(
            directoryURL: dir,
            fileURLs: [baseImageURL, manifestURL]
        )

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

        let state = await sqliteStore.fileStates(path: standardized.path)[standardized.path]
        guard entry.matchesCurrentFile else { throw LibraryRemovalError.changed }
        if let identity = try? LibraryFileState.identity(at: standardized),
           state == nil || state?.identity == identity,
           FileManager.default.fileExists(atPath: manifestURL.path),
           let manifestData = try? Data(contentsOf: manifestURL),
           let sidecar = try? JSONDecoder().decode(EditableDocumentSidecar.self, from: manifestData),
           sidecar.savedFileIdentity == nil || sidecar.savedFileIdentity == identity,
           sidecar.baseImageFileName == "base.png",
           let decoded = try? imageEncoding.decodeImage(from: dir.appendingPathComponent(sidecar.baseImageFileName)),
           entry.matchesCurrentFile {
            let document = CanvasModule.restoreDocument(from: sidecar, baseImage: decoded.image, savedURL: standardized)
            if sidecar.schemaVersion == EditableDocumentSidecar.currentSchemaVersion,
               sidecar.savedFileIdentity == identity {
                return document
            }
            if sidecar.schemaVersion == 1, legacyLayersMatchExport(document, at: standardized) {
                return document
            }
        }

        let result = try await loadCapture(for: entry)
        return ScreenshotDocument(captureResult: result)
    }

    // V1 did not mark flattened redactions. Restore only layers proven to reproduce a distinct export.
    private func legacyLayersMatchExport(_ document: ScreenshotDocument, at url: URL) -> Bool {
        guard !OCRRedactionGateway.hasRedactionAnnotations(in: document),
              let saved = try? imageEncoding.decodeImage(from: url).image,
              let pixels = Self.rgbaData(saved) else { return false }
        if document.baseImage.width == saved.width, document.baseImage.height == saved.height {
            guard let basePixels = Self.rgbaData(document.baseImage), basePixels != pixels else { return false }
        }
        let renderer = CanvasRenderer(imageProcessing: CoreImageProcessingService(), imageEncoding: imageEncoding)
        guard let rendered = try? renderer.renderDocument(document, includeBackdrop: true, downscaleTo1x: false),
              rendered.width == saved.width, rendered.height == saved.height else { return false }
        return Self.rgbaData(rendered) == pixels
    }

    private static func rgbaData(_ image: CGImage) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ), let bytes = context.data else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: bytes, count: context.bytesPerRow * image.height)
    }

    public func loadCapture(for entry: CaptureHistoryEntry) async throws -> CaptureResult {
        let standardizedURL = entry.fileURL.standardizedFileURL
        guard entry.matchesCurrentFile else { throw LibraryRemovalError.changed }
        if FileManager.default.fileExists(atPath: standardizedURL.path) {
            let decoded = try imageEncoding.decodeImage(from: standardizedURL)
            guard entry.matchesCurrentFile else { throw LibraryRemovalError.changed }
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
        _ = try await removeEntry(entry, action: deleteFileFromDisk ? .moveToTrash : .removeFromLibrary)
    }

    public func removeEntry(
        _ entry: CaptureHistoryEntry,
        action: LibraryRemovalAction
    ) async throws -> LibraryRemovalReceipt {
        let url = entry.fileURL.standardizedFileURL
        guard let state = entry.libraryFile, changingFiles.insert(url).inserted else {
            throw LibraryRemovalError.changed
        }
        defer { changingFiles.remove(url) }
        let previous = await sqliteStore.fileStates(path: url.path)[url.path]
        let record = await sqliteStore.fetchRecord(forPath: url.path)
        guard try LibraryFileState.identity(at: url) == state.identity,
              previous?.identity != state.identity || previous == state else {
            throw LibraryRemovalError.changed
        }

        let trashURL: URL?
        switch action {
        case .moveToTrash:
            guard state.managed, previous == state else { throw LibraryRemovalError.external }
            // Preserve the sidecar at the original path. Only the original file may load it.
            trashURL = try moveToTrash(url)
        case .removeFromLibrary:
            var hidden = state
            hidden.hidden = true
            try await sqliteStore.setFileState(hidden, for: url.path)
            trashURL = nil
        }

        clearFileCaches(at: url)
        stableIDsByPath.removeValue(forKey: url)
        inMemoryCaptures.removeValue(forKey: entry.id)
        await sqliteStore.delete(filePath: url.path)
        await spotlightIndexer.removeEntry(fileURL: url)
        return LibraryRemovalReceipt(entry: entry, previousState: state, record: record, trashedURL: trashURL)
    }

    public func undoRemoval(_ receipt: LibraryRemovalReceipt) async throws {
        let entry = receipt.entry
        let url = entry.fileURL.standardizedFileURL
        guard changingFiles.insert(url).inserted else { throw LibraryRemovalError.changed }
        defer { changingFiles.remove(url) }
        let current = await sqliteStore.fileStates(path: url.path)[url.path]
        guard current?.identity == receipt.previousState.identity else { throw LibraryRemovalError.changed }
        if let trashURL = receipt.trashedURL {
            guard !FileManager.default.fileExists(atPath: url.path) else { throw LibraryRemovalError.conflict }
            guard try LibraryFileState.identity(at: trashURL) == receipt.previousState.identity else {
                throw LibraryRemovalError.changed
            }
            try FileManager.default.moveItem(at: trashURL, to: url)
        } else {
            guard current?.hidden == true,
                  try LibraryFileState.identity(at: url) == receipt.previousState.identity else {
                throw LibraryRemovalError.changed
            }
            try await sqliteStore.setFileState(receipt.previousState, for: url.path)
        }
        stableIDsByPath[url] = (receipt.previousState.identity, entry.id)
        recordedByPath[url] = entry
        if let record = receipt.record {
            await sqliteStore.upsert(record)
            let config = await readConfigSnapshot()
            if config.enableCoreSpotlightIndexing && record.ocrStatus == .indexed {
                await spotlightIndexer.indexEntry(entry, searchableOCRText: record.ocrText)
            }
            if config.enableBackgroundOCRIndexing, ocrService != nil {
                let generation = await sqliteStore.bumpGenerationAndMarkPending(for: url.path)
                enqueueBackgroundOCR(OCRJobDescriptor(
                    fileURL: url, sourceApp: entry.sourceAppName, bundleID: entry.sourceBundleID,
                    generation: generation, pixelWidth: entry.pixelWidth, pixelHeight: entry.pixelHeight
                ))
            }
        }
    }

    // MARK: - Additional Library Utilities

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

    public func updateOCRPreview(for fileURL: URL, text: String) {
        let standardized = fileURL.standardizedFileURL
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            ocrPreviewByPath.removeValue(forKey: standardized)
        } else {
            ocrPreviewByPath[standardized] = (try? LibraryFileState.identity(at: standardized), trimmed)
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

    private func makeEntry(from record: LibrarySQLiteStore.StoredRecord, fileURL: URL) -> CaptureHistoryEntry {
        CaptureHistoryEntry(
            id: record.id,
            fileURL: fileURL,
            thumbnailURL: nil,
            capturedAt: record.capturedAt,
            pixelWidth: record.pixelWidth,
            pixelHeight: record.pixelHeight,
            scaleFactor: CGFloat(record.scaleFactor),
            mode: .file(fileURL),
            sourceAppName: record.sourceAppName,
            sourceBundleID: record.sourceBundleID,
            isPinned: false,
            isFavorite: record.isFavorite,
            tags: record.tags,
            autoTags: record.autoTags,
            hasEditableSidecar: record.hasEditableSidecar || sidecarManifestExists(for: fileURL),
            ocrPreviewText: record.ocrDisplayText ?? record.ocrText
        )
    }

    private func sidecarKey(for standardizedURL: URL) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in standardizedURL.path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "%016llx", hash)
    }

    private func sidecarManifestExists(for standardizedURL: URL, identity: String? = nil) -> Bool {
        struct Header: Decodable {
            let schemaVersion: Int
            let savedFileIdentity: String?
        }
        let manifest = sidecarsDirectoryURL
            .appendingPathComponent(sidecarKey(for: standardizedURL), isDirectory: true)
            .appendingPathComponent("document.jiest.json")
        guard let data = try? Data(contentsOf: manifest, options: .mappedIfSafe),
              let header = try? JSONDecoder().decode(Header.self, from: data),
              let current = identity ?? (try? LibraryFileState.identity(at: standardizedURL)) else { return false }
        return header.schemaVersion == EditableDocumentSidecar.currentSchemaVersion && header.savedFileIdentity == current
    }

    private func stableID(for standardizedURL: URL, identity: String) -> UUID {
        if let existing = stableIDsByPath[standardizedURL], existing.identity == identity {
            return existing.id
        }
        let created = UUID()
        stableIDsByPath[standardizedURL] = (identity, created)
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
