import Foundation
@testable import Jiest

/// Isolated temporary directory, SQLite DB, and sidecar container for unit tests.
/// Guarantees tests never touch the developer's production `~/Library/Application Support/Jiest/library_index.sqlite3`.
public struct TestLibrarySandbox: Sendable {
    public let rootDirectory: URL
    public let capturesDirectory: URL
    public let databaseURL: URL
    public let sidecarsDirectory: URL

    public init(prefix: String = "JiestTestSandbox") throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let captures = root.appendingPathComponent("Captures", isDirectory: true)
        let sidecars = root.appendingPathComponent("Sidecars", isDirectory: true)
        let db = root.appendingPathComponent("library_index.sqlite3")

        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sidecars, withIntermediateDirectories: true)

        self.rootDirectory = root
        self.capturesDirectory = captures
        self.databaseURL = db
        self.sidecarsDirectory = sidecars
    }

    public func makeLibraryService(
        imageEncoding: any ImageEncodingServicing,
        ocr: (any OCRServicing)? = nil,
        privacyPolicy: OCRIndexPrivacyPolicy = .redactHighRisk,
        excludedBundleIDs: [String] = [],
        enableSemanticVisual: Bool = true,
        enableSpotlight: Bool = false
    ) -> CaptureLibraryService {
        CaptureLibraryService(
            imageEncoding: imageEncoding,
            ocr: ocr,
            databaseURL: databaseURL,
            sidecarsDirectoryURL: sidecarsDirectory,
            primaryLanguageProvider: { "auto" },
            isBackgroundOCREnabledProvider: { true },
            privacyPolicyProvider: { privacyPolicy },
            excludedBundleIDsProvider: { excludedBundleIDs },
            isSemanticVisualEnabledProvider: { enableSemanticVisual },
            isSpotlightEnabledProvider: { enableSpotlight }
        )
    }

    public func cleanup() {
        try? FileManager.default.removeItem(at: rootDirectory)
    }
}
