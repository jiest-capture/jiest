import CoreGraphics
import Foundation

// MARK: - AI Indexing Shared Models & Contracts

/// Lifecycle state of background OCR & AI indexing for a single capture record.
public enum OCRIndexStatus: String, Sendable, Codable, CaseIterable, Hashable {
    case pending
    case processing
    case indexed
    case empty
    case failed
    case skippedPrivacy
}

/// Privacy governance policy controlling how sensitive text is handled before entering the local index.
public enum OCRIndexPrivacyPolicy: String, Sendable, Codable, CaseIterable, Hashable {
    case redactHighRisk
    case skipSensitiveCaptures
    case indexRaw

    public var displayName: String {
        switch self {
        case .redactHighRisk: return L10n.tr("index.privacy.redact_high_risk")
        case .skipSensitiveCaptures: return L10n.tr("index.privacy.skip_sensitive")
        case .indexRaw: return L10n.tr("index.privacy.index_raw")
        }
    }
}

/// Execution profile for Vision OCR requests.
public enum OCRProfile: Sendable, Equatable {
    /// Interactive user-triggered OCR (higher priority, language correction enabled when appropriate).
    case interactive
    /// Background library indexing (inherits utility priority, auto language detection, code-safe).
    case indexing
}

/// Compact quantized OCR bounding box (15 bytes binary when packed) for search-hit highlighting on images.
public struct CompactOCRBox: Sendable, Codable, Equatable {
    public let minX: UInt16
    public let minY: UInt16
    public let width: UInt16
    public let height: UInt16
    public let utf8Offset: UInt32
    public let utf8Length: UInt16
    public let confidenceByte: UInt8

    public init(
        minX: UInt16,
        minY: UInt16,
        width: UInt16,
        height: UInt16,
        utf8Offset: UInt32,
        utf8Length: UInt16,
        confidenceByte: UInt8
    ) {
        self.minX = minX
        self.minY = minY
        self.width = width
        self.height = height
        self.utf8Offset = utf8Offset
        self.utf8Length = utf8Length
        self.confidenceByte = confidenceByte
    }

    public var normalizedTopLeftRect: CGRect {
        let scale = 1.0 / Double(UInt16.max)
        return CGRect(
            x: Double(minX) * scale,
            y: Double(minY) * scale,
            width: Double(width) * scale,
            height: Double(height) * scale
        )
    }
}

/// Structured query parsed from user input (e.g. `app:Xcode type:code is:fav after:7d timeout`).
public struct LibrarySearchQuery: Sendable, Equatable {
    public var rawText: String
    public var textTerms: String
    public var favoritesOnly: Bool
    public var sourceAppFilter: String?
    public var tagFilter: String?
    public var afterDate: Date?
    public var beforeDate: Date?
    public var includedTags: [String]
    public var excludedTags: [String]
    public var excludedApps: [String]
    public var hasQR: Bool?
    public var limit: Int?
    public var offset: Int

    public init(
        rawText: String = "",
        textTerms: String = "",
        favoritesOnly: Bool = false,
        sourceAppFilter: String? = nil,
        tagFilter: String? = nil,
        afterDate: Date? = nil,
        limit: Int? = 120,
        offset: Int = 0,
        beforeDate: Date? = nil,
        includedTags: [String] = [],
        excludedTags: [String] = [],
        excludedApps: [String] = [],
        hasQR: Bool? = nil
    ) {
        self.rawText = rawText
        self.textTerms = textTerms
        self.favoritesOnly = favoritesOnly
        self.sourceAppFilter = sourceAppFilter
        self.tagFilter = tagFilter
        self.afterDate = afterDate
        self.beforeDate = beforeDate
        self.includedTags = includedTags
        self.excludedTags = excludedTags
        self.excludedApps = excludedApps
        self.hasQR = hasQR
        self.limit = limit
        self.offset = max(0, offset)
    }
}

/// Thread-safe snapshot of AI indexing preferences for zero-MainActor-hop background reads.
public struct IndexingConfigSnapshot: Sendable, Equatable {
    public let primaryOCRLanguage: String
    public let enableBackgroundOCRIndexing: Bool
    public let privacyPolicy: OCRIndexPrivacyPolicy
    public let excludedBundleIDs: [String]
    public let enableSemanticVisualIndexing: Bool
    public let enableCoreSpotlightIndexing: Bool

    public init(
        primaryOCRLanguage: String = "auto",
        enableBackgroundOCRIndexing: Bool = true,
        privacyPolicy: OCRIndexPrivacyPolicy = .redactHighRisk,
        excludedBundleIDs: [String] = [],
        enableSemanticVisualIndexing: Bool = true,
        enableCoreSpotlightIndexing: Bool = true
    ) {
        self.primaryOCRLanguage = primaryOCRLanguage
        self.enableBackgroundOCRIndexing = enableBackgroundOCRIndexing
        self.privacyPolicy = privacyPolicy
        self.excludedBundleIDs = excludedBundleIDs
        self.enableSemanticVisualIndexing = enableSemanticVisualIndexing
        self.enableCoreSpotlightIndexing = enableCoreSpotlightIndexing
    }
}

/// Aggregate health & progress statistics for the local AI index dashboard.
public struct LibraryIndexStats: Sendable, Codable, Equatable {
    public let totalRecords: Int
    public let indexedCount: Int
    public let pendingCount: Int
    public let emptyCount: Int
    public let failedCount: Int
    public let skippedPrivacyCount: Int
    public let vectorCount: Int
    public let databaseSizeBytes: Int64

    public init(
        totalRecords: Int = 0,
        indexedCount: Int = 0,
        pendingCount: Int = 0,
        emptyCount: Int = 0,
        failedCount: Int = 0,
        skippedPrivacyCount: Int = 0,
        vectorCount: Int = 0,
        databaseSizeBytes: Int64 = 0
    ) {
        self.totalRecords = totalRecords
        self.indexedCount = indexedCount
        self.pendingCount = pendingCount
        self.emptyCount = emptyCount
        self.failedCount = failedCount
        self.skippedPrivacyCount = skippedPrivacyCount
        self.vectorCount = vectorCount
        self.databaseSizeBytes = databaseSizeBytes
    }
}

/// Enriched search result item pairing a `CaptureHistoryEntry` with snippet, score, and auto-tags.
public struct LibrarySearchHit: Sendable, Equatable, Identifiable {
    public let entry: CaptureHistoryEntry
    public let score: Double
    public let highlightedSnippet: String?
    public let autoTags: [String]

    public var id: UUID { entry.id }

    public init(
        entry: CaptureHistoryEntry,
        score: Double = 0,
        highlightedSnippet: String? = nil,
        autoTags: [String] = []
    ) {
        self.entry = entry
        self.score = score
        self.highlightedSnippet = highlightedSnippet
        self.autoTags = autoTags
    }
}
