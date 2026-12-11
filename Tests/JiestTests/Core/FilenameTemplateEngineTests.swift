import CoreGraphics
import XCTest
@testable import Jiest

final class FilenameTemplateEngineTests: XCTestCase {
    func testDefaultTemplateAndCustomTokens() {
        let engine = FilenameTemplateEngine()
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 6
        components.hour = 9
        components.minute = 5
        components.second = 42
        components.timeZone = TimeZone(secondsFromGMT: 0)
        var calendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        calendar.timeZone = utc
        let fixedDate = calendar.date(from: components)!

        let metadata = CaptureMetadata(
            capturedAt: fixedDate,
            mode: .activeWindow,
            sourceAppName: "Safari/Tech:Preview"
        )
        let context = FilenameTemplateEngine.Context(
            date: fixedDate,
            metadata: metadata,
            pixelSize: CGSize(width: 2560, height: 1440)
        )

        let defaultName = engine.renderBaseName(
            template: FilenameTemplateEngine.defaultTemplate,
            context: context,
            calendar: calendar,
            timeZone: utc
        )
        XCTAssertEqual(defaultName, "JIEST-20261206-090542")

        let customName = engine.renderBaseName(
            template: "JIEST-%Y-%Q-%n-%wx%h-%t",
            context: context,
            calendar: calendar,
            timeZone: utc
        )
        XCTAssertEqual(customName, "JIEST-2026-Q4-Safari-Tech-Preview-2560x1440-\(Int(fixedDate.timeIntervalSince1970))")
        XCTAssertFalse(customName.contains("/"))
        XCTAssertFalse(customName.contains(":"))

        let fallbackName = engine.renderBaseName(
            template: "///:::",
            context: context,
            calendar: calendar,
            timeZone: utc
        )
        XCTAssertEqual(fallbackName, "JIEST-\(Int(fixedDate.timeIntervalSince1970))")
    }

    func testUniqueFileURLAppendsNumericSuffixStartingAtOne() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = FilenameTemplateEngine()
        let context = FilenameTemplateEngine.Context(
            date: Date(timeIntervalSince1970: 1_700_000_000),
            metadata: CaptureMetadata(mode: .area),
            pixelSize: CGSize(width: 100, height: 100)
        )

        let first = engine.makeUniqueFileURL(in: tempDir, template: "shot", format: .png, context: context)
        XCTAssertEqual(first.lastPathComponent, "shot.png")
        try Data("stub".utf8).write(to: first)

        let second = engine.makeUniqueFileURL(in: tempDir, template: "shot", format: .png, context: context)
        XCTAssertEqual(second.lastPathComponent, "shot-1.png")
        try Data("stub".utf8).write(to: second)

        let third = engine.makeUniqueFileURL(in: tempDir, template: "shot", format: .png, context: context)
        XCTAssertEqual(third.lastPathComponent, "shot-2.png")
    }
}
