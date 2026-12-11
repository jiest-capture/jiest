import CoreGraphics
import XCTest
@testable import Jiest

final class ToolsOCRAndQRTests: XCTestCase {
    private let ocrService = VisionOCRService()

    func testSupportedLanguagesIncludesEnglish() {
        let langs = ocrService.supportedLanguages()
        XCTAssertFalse(langs.isEmpty)
        XCTAssertTrue(langs.contains("en-US"))
    }

    func testRecognizeTextExtractsCoreTextLinesWithTopLeftBoundingBoxes() async throws {
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 640,
            height: 240,
            background: .white,
            lines: [
                (text: "Hello Jiest", topLeftOrigin: CGPoint(x: 40, y: 36), fontSize: 36, color: .black),
                (text: "Native macOS Capture", topLeftOrigin: CGPoint(x: 40, y: 150), fontSize: 36, color: .black)
            ]
        )

        let result = try await ocrService.recognizeText(
            in: image,
            regionOfInterest: nil,
            primaryLanguage: "en-US",
            removeLineBreaks: false,
            detectQRCodes: false
        )

        XCTAssertFalse(result.isEmpty)
        XCTAssertTrue(result.fullText.localizedCaseInsensitiveContains("Hello"))
        XCTAssertTrue(result.fullText.localizedCaseInsensitiveContains("Jiest"))
        XCTAssertTrue(result.fullText.localizedCaseInsensitiveContains("Native"))
        XCTAssertGreaterThanOrEqual(result.blocks.count, 2)

        // Verify top-left pixel coordinate ordering: first block is in upper half, second block is in lower half.
        let topBlock = try XCTUnwrap(result.blocks.first { $0.text.localizedCaseInsensitiveContains("Hello") })
        let bottomBlock = try XCTUnwrap(result.blocks.first { $0.text.localizedCaseInsensitiveContains("Native") })
        XCTAssertLessThan(topBlock.imageBoundingBox.midY, 120)
        XCTAssertGreaterThan(bottomBlock.imageBoundingBox.midY, 120)
        XCTAssertLessThan(topBlock.imageBoundingBox.minY, bottomBlock.imageBoundingBox.minY)
    }

    func testRemoveLineBreaksMergesSoftWrapAndPreservesParagraphBreak() async throws {
        // Two closely spaced lines forming paragraph 1, then a large vertical gap before paragraph 2.
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 720,
            height: 360,
            background: .white,
            lines: [
                (text: "The quick brown fox jumps", topLeftOrigin: CGPoint(x: 40, y: 30), fontSize: 30, color: .black),
                (text: "over the lazy dog today.", topLeftOrigin: CGPoint(x: 40, y: 70), fontSize: 30, color: .black),
                (text: "Second paragraph starts here.", topLeftOrigin: CGPoint(x: 40, y: 210), fontSize: 30, color: .black)
            ]
        )

        let preserved = try await ocrService.recognizeText(
            in: image,
            regionOfInterest: nil,
            primaryLanguage: "en-US",
            removeLineBreaks: false,
            detectQRCodes: false
        )
        let joined = try await ocrService.recognizeText(
            in: image,
            regionOfInterest: nil,
            primaryLanguage: "en-US",
            removeLineBreaks: true,
            detectQRCodes: false
        )

        // Without removeLineBreaks: 3 lines separated by single newlines.
        XCTAssertGreaterThanOrEqual(preserved.fullText.components(separatedBy: "\n").count, 3)

        // With removeLineBreaks: paragraph 1 soft-wrap merged into one line; paragraph 2 separated by blank line.
        XCTAssertTrue(joined.fullText.contains("\n\n"), "Expected true paragraph break preserved: \(joined.fullText)")
        let paragraphs = joined.fullText.components(separatedBy: "\n\n")
        XCTAssertEqual(paragraphs.count, 2)
        XCTAssertFalse(paragraphs[0].contains("\n"), "Expected soft-wrapped paragraph 1 joined: \(paragraphs[0])")
        XCTAssertTrue(paragraphs[0].localizedCaseInsensitiveContains("quick brown fox"))
        XCTAssertTrue(paragraphs[0].localizedCaseInsensitiveContains("lazy dog"))
        XCTAssertTrue(paragraphs[1].localizedCaseInsensitiveContains("Second paragraph"))
    }

    func testRecognizeTextWithRegionOfInterestAndAutoLanguage() async throws {
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 640,
            height: 300,
            background: .white,
            lines: [
                (text: "TOP HEADER TEXT", topLeftOrigin: CGPoint(x: 40, y: 30), fontSize: 34, color: .black),
                (text: "BOTTOM TARGET 42", topLeftOrigin: CGPoint(x: 40, y: 190), fontSize: 34, color: .black)
            ]
        )

        let bottomROI = CGRect(x: 0, y: 150, width: 640, height: 150)
        let result = try await ocrService.recognizeText(
            in: image,
            regionOfInterest: bottomROI,
            primaryLanguage: "auto",
            removeLineBreaks: false,
            detectQRCodes: false
        )

        XCTAssertFalse(result.fullText.localizedCaseInsensitiveContains("TOP HEADER"))
        XCTAssertTrue(result.fullText.localizedCaseInsensitiveContains("BOTTOM TARGET"))

        let block = try XCTUnwrap(result.blocks.first)
        // Bounding box must be mapped back to full-image top-left pixel coordinates (y >= 150).
        XCTAssertGreaterThanOrEqual(block.imageBoundingBox.minY, 150)
        XCTAssertLessThanOrEqual(block.imageBoundingBox.maxY, 300)
    }

    func testDetectQRCodesURLAndPlainTextPayloads() async throws {
        let urlPayload = "https://jiest.example/docs?tab=ocr"
        let qrURLImage = ToolsTestFixtures.makeQRCodeImage(payload: urlPayload, pixelSize: 280)

        let detected = try await ocrService.detectQRCodes(in: qrURLImage, regionOfInterest: nil)
        XCTAssertEqual(detected.count, 1)
        let first = try XCTUnwrap(detected.first)
        XCTAssertEqual(first.payload, urlPayload)
        XCTAssertEqual(first.url?.absoluteString, urlPayload)
        XCTAssertGreaterThan(first.imageBoundingBox.width, 100)
        XCTAssertGreaterThan(first.imageBoundingBox.height, 100)
        XCTAssertGreaterThanOrEqual(first.imageBoundingBox.minX, 0)
        XCTAssertLessThanOrEqual(first.imageBoundingBox.maxX, 280)

        // Plain-text QR via recognizeText(..., detectQRCodes: true)
        let plainPayload = "JIEST-TOKEN-9876"
        let qrPlainImage = ToolsTestFixtures.makeQRCodeImage(payload: plainPayload, pixelSize: 280)
        let combined = try await ocrService.recognizeText(
            in: qrPlainImage,
            regionOfInterest: nil,
            primaryLanguage: "en-US",
            removeLineBreaks: false,
            detectQRCodes: true
        )
        XCTAssertEqual(combined.qrCodes.first?.payload, plainPayload)
        XCTAssertNil(combined.qrCodes.first?.url)
    }
}
