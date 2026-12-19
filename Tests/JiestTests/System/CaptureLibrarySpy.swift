import XCTest
@testable import Jiest

actor CaptureLibrarySpy: CaptureLibraryServicing {
    private let unsavedDirectory: URL?
    private(set) var captureID: UUID?
    private(set) var sidecar: ScreenshotDocument?
    private(set) var sidecarURL: URL?

    init(unsavedDirectory: URL? = nil) {
        self.unsavedDirectory = unsavedDirectory
    }

    func record(capture: CaptureResult, savedURL: URL?) async throws -> CaptureHistoryEntry {
        captureID = capture.id
        let url = try XCTUnwrap(savedURL ?? unsavedDirectory?.appendingPathComponent("\(capture.id).png"))
        return CaptureHistoryEntry(
            id: capture.id, fileURL: url, pixelWidth: capture.image.width, pixelHeight: capture.image.height
        )
    }
    func saveEditableSidecar(for document: ScreenshotDocument, imageURL: URL) async throws {
        sidecar = document
        sidecarURL = imageURL
    }
    func listEntries(in folderURL: URL, searchQuery: String?, limit: Int?) async -> [CaptureHistoryEntry] { [] }
    func loadCapture(for entry: CaptureHistoryEntry) async throws -> CaptureResult { throw JiestError.captureCancelled }
    func deleteEntry(_ entry: CaptureHistoryEntry, deleteFileFromDisk: Bool) async throws { XCTFail("Unexpected delete") }
}
