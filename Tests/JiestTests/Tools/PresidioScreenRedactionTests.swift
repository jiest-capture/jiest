import CoreGraphics
import XCTest
@testable import Jiest

final class PresidioScreenRedactionTests: XCTestCase {
    func testAddressWrapSkipsButtonsAndAdjacentColumn() {
        let rows: [(text: String, box: CGRect)] = [
            ("🧭 地址：杭州市西湖区", CGRect(x: 30, y: 50, width: 245, height: 24)),
            ("复制", CGRect(x: 284, y: 50, width: 46, height: 24)),
            ("库存 8 件", CGRect(x: 540, y: 50, width: 90, height: 24)),
            ("配送方式", CGRect(x: 540, y: 80, width: 94, height: 24)),
            ("风荷街２８号", CGRect(x: 31, y: 91, width: 125, height: 23)),
            ("订单号：179", CGRect(x: 30, y: 125, width: 120, height: 23))
        ]
        let hits = SensitiveEntityScanner.addressLineRanges(in: rows)
        XCTAssertEqual(hits[0].map { String(rows[0].text[$0]) }, ["杭州市西湖区"])
        XCTAssertEqual(hits[4].map { String(rows[4].text[$0]) }, ["风荷街２８号"])
        for i in [1, 2, 3, 5] { XCTAssertTrue(hits[i].isEmpty) }
        let reversed = SensitiveEntityScanner.addressLineRanges(in: Array(rows.reversed()))
        XCTAssertEqual(Array(reversed.reversed()), hits)
    }

    func testAddressWrapUsesValueIndentAndOriginalUTF16Ranges() throws {
        let label = "👩🏽‍💼 住址："
        let rows: [(text: String, box: CGRect)] = [
            (label + "济南市市中区", CGRect(x: 20, y: 20, width: 302, height: 26)),
            ("泉华街8号楼2单", CGRect(x: 156, y: 59, width: 170, height: 24)),
            ("元501室 | 修改", CGRect(x: 156, y: 96, width: 160, height: 24))
        ]
        let hits = SensitiveEntityScanner.addressLineRanges(in: rows) { index, range in
            XCTAssertEqual(index, 0)
            XCTAssertEqual(NSRange(range, in: rows[index].text).location, label.utf16.count)
            return 156
        }
        let first = try XCTUnwrap(hits[0].first)
        XCTAssertEqual(NSRange(first, in: rows[0].text).location, label.utf16.count)
        XCTAssertEqual(hits[1].map { String(rows[1].text[$0]) }, ["泉华街8号楼2单"])
        XCTAssertEqual(hits[2].map { String(rows[2].text[$0]) }, ["元501室"])
    }

    func testSplitAddressFragmentsUseBaselineBeforeLeftToRightOrder() {
        let rows: [(text: String, box: CGRect)] = [
            ("住址：成都市武侯区松林路27号春澜", CGRect(x: 42, y: 55, width: 411, height: 30)),
            ("（默认）", CGRect(x: 44, y: 102, width: 94, height: 27)),
            ("小区8栋3单元702室", CGRect(x: 466, y: 55, width: 233, height: 28)),
            ("复制", CGRect(x: 719, y: 54, width: 50, height: 28))
        ]
        let hits = SensitiveEntityScanner.addressLineRanges(in: rows)
        XCTAssertEqual(hits[0].map { String(rows[0].text[$0]) }, ["成都市武侯区松林路27号春澜"])
        XCTAssertEqual(hits[2].map { String(rows[2].text[$0]) }, [rows[2].text])
        XCTAssertTrue(hits[1].isEmpty && hits[3].isEmpty)
    }

    func testSplitUnitBeforeWrappedRoomSuffixKeepsOriginalIndices() {
        let rows: [(text: String, box: CGRect)] = [
            ("单元１０３", CGRect(x: 475, y: 59, width: 109, height: 27)),
            ("室", CGRect(x: 37, y: 105, width: 24, height: 29)),
            ("📦 地址：武汉市江岸区红枫街87号3栋2", CGRect(x: 37, y: 60, width: 423, height: 29)),
            ("单元402", CGRect(x: 910, y: 58, width: 102, height: 28))
        ]
        let hits = SensitiveEntityScanner.addressLineRanges(in: rows)
        XCTAssertEqual(hits[0].map { String(rows[0].text[$0]) }, [rows[0].text])
        XCTAssertEqual(hits[1].map { String(rows[1].text[$0]) }, ["室"])
        XCTAssertEqual(hits[2].map { String(rows[2].text[$0]) }, ["武汉市江岸区红枫街87号3栋2"])
        XCTAssertTrue(hits[3].isEmpty)
    }

    func testAddressWrapDoesNotBridgeOtherFieldsOrPanels() {
        let head = (text: "南宁市", box: CGRect(x: 32, y: 30, width: 68, height: 20))
        let foot = "明珠街88号"
        for tail in [
            [(foot, CGRect(x: 443, y: 62, width: 120, height: 20))],
            [(foot, CGRect(x: 32, y: 150, width: 120, height: 20))],
            [("联系人：张宁", CGRect(x: 32, y: 55, width: 110, height: 20)),
             (foot, CGRect(x: 33, y: 80, width: 120, height: 20))]
        ] {
            let hits = SensitiveEntityScanner.addressLineRanges(in: [head] + tail)
            XCTAssertTrue(hits[0].isEmpty)
            if tail.count == 2 { XCTAssertTrue(hits[1].isEmpty) }
        }
    }

    func testIndustrialSiteAcrossThreeRowsIgnoresOtherColumn() {
        let rows: [(text: String, box: CGRect)] = [
            ("厂址：惠州市惠城区东湖街道", CGRect(x: 40, y: 20, width: 331, height: 25)),
            ("云舟精密制造", CGRect(x: 41, y: 60, width: 147, height: 25)),
            ("查看详情", CGRect(x: 490, y: 60, width: 96, height: 25)),
            ("基地5号厂房2层", CGRect(x: 41, y: 100, width: 190, height: 25))
        ]
        let hits = SensitiveEntityScanner.addressLineRanges(in: rows)
        let values = zip(rows, hits).flatMap { row, ranges in ranges.map { String(row.text[$0]) } }
        XCTAssertEqual(values, ["惠州市惠城区东湖街道", "云舟精密制造", "基地5号厂房2层"])
    }

    func testVisionAndRustMaskOnlyTheValueAlongsideAnICURule() async throws {
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 900, height: 300, lines: [
                ("Token: GardenWindow", CGPoint(x: 40, y: 35), 40, .black),
                ("PROJECT", CGPoint(x: 40, y: 125), 40, .black),
                ("PUBLIC", CGPoint(x: 40, y: 215), 40, .black)
            ]
        )
        let processing = CoreImageProcessingService()
        let renderer = CanvasRenderer(
            imageProcessing: processing,
            imageEncoding: MultiFormatImageEncodingService(imageProcessing: processing)
        )
        let document = ScreenshotDocument(baseImage: image, scaleFactor: 2)
        let snapshot = try RedactionSnapshot(document: document, renderer: renderer)
        let ocr = VisionOCRService()
        var preferences = AppPreferences(
            primaryOCRLanguage: "en-US",
            autoRedactionConfig: AutoRedactionConfig(enabledKinds: [.apiKey])
        )
        // Lookahead is valid in ICU but unsupported by the Rust regex engine.
        let payload = RedactionRulesPayload(customRedactionRules: [
            CustomRedactionRule(name: "Project", pattern: "PRO(?=JECT)JECT")
        ])
        let value = CGRect(x: 180, y: 35, width: 290, height: 40)
        let custom = CGRect(x: 40, y: 125, width: 190, height: 40)
        let label = CGRect(x: 40, y: 35, width: 112, height: 40)
        let visible = CGRect(x: 40, y: 215, width: 160, height: 40)

        for enabled in [false, true] {
            preferences.autoRedactionConfig.useRustPresidioKernel = enabled
            let regions = try await snapshot.detect(using: ocr, preferences: preferences, customPayload: payload)
            XCTAssertEqual(regions.count, enabled ? 2 : 1)
            XCTAssertTrue(regions.allSatisfy { $0.kind == .apiKey })
            if enabled {
                let hit = try XCTUnwrap(regions.first { $0.imageBoundingBox.intersects(value) })
                XCTAssertTrue(hit.imageBoundingBox.contains(value.insetBy(dx: 10, dy: 10)))
                XCTAssertFalse(hit.imageBoundingBox.intersects(label))
                XCTAssertNotEqual(hit.matchedPreview, "GardenWindow")
            }
            let output = try RedactionSnapshot.renderMasks(
                regions, on: document, config: preferences.autoRedactionConfig, renderer: renderer
            )
            XCTAssertEqual(output.document.annotations.count, regions.count)
            func difference(_ rect: CGRect) -> Double {
                ToolsTestFixtures.meanAbsoluteError(between: image, and: output.image, in: rect)
            }
            if enabled {
                XCTAssertGreaterThan(difference(value), 5)
            } else {
                XCTAssertLessThan(difference(value), 1)
            }
            XCTAssertGreaterThan(difference(custom), 5)
            XCTAssertLessThan(difference(label), 1)
            XCTAssertLessThan(difference(visible), 1)
        }
    }
}
