import CoreGraphics
import Darwin
import XCTest
@testable import Jiest

final class HanLPBridgeTests: XCTestCase {
    func testSplitNameCoversOCRMiddleDotButDoesNotAbsorbListBullets() throws {
        let line = CGRect(x: 0, y: 10, width: 400, height: 24)
        for separator in ["·", "•", "・", "‧", " • "] {
            let text = "👩🏽‍💻 联系人：阿图\(separator)木森 已确认"
            for part in ["阿图", "木森"] {
                let range = try XCTUnwrap(text.range(of: part))
                var probed = ""
                _ = SensitiveEntityScanner.chineseProjection(in: text, range: range, kind: .chinesePerson, line: line) {
                    if probed.isEmpty { probed = String(text[$0]) }
                    return CGRect(x: 75, y: 10, width: 55, height: 24)
                }
                let joined = part == "阿图" ? part + separator : separator + part
                XCTAssertEqual(probed, separator.count == 1 ? joined : part)
            }
        }
    }

    func testShortNameUnionsGlyphEdgesWithoutMaskingAdjacentText() throws {
        let text = "审批人：林苏 已确认"
        let range = try XCTUnwrap(text.range(of: "林苏"))
        let line = CGRect(x: 40, y: 20, width: 280, height: 24)
        let rect = SensitiveEntityScanner.chineseProjection(in: text, range: range, kind: .chinesePerson, line: line) {
            switch text[$0] {
            case "林": return CGRect(x: 132, y: 21, width: 22, height: 23)
            case "苏": return CGRect(x: 154, y: 20, width: 22, height: 23)
            default: return CGRect(x: 140, y: 23, width: 33, height: 18)
            }
        }
        XCTAssertEqual(rect, CGRect(x: 132, y: 20, width: 44, height: 24))
    }

    func testWrappedAddressAnchorsEachEdgeAndKeepsNarrowRoomDigitsLocal() throws {
        let line = CGRect(x: 60, y: 20, width: 260, height: 24)
        func project(_ text: String, _ fragment: String, _ vision: CGRect?) throws -> CGRect? {
            let range = try XCTUnwrap(text.range(of: fragment))
            return SensitiveEntityScanner.chineseProjection(in: text, range: range, kind: .chineseAddress, line: line) { _ in vision }
        }
        let end = try project("寄往：紫竹路16号1", "紫竹路16号1", CGRect(x: 132, y: 21, width: 178, height: 21))
        XCTAssertEqual(end, CGRect(x: 132, y: 20, width: 188, height: 24))
        let start = try project("单元203室 备注", "单元203室", CGRect(x: 66, y: 21, width: 102, height: 21))
        XCTAssertEqual(start, CGRect(x: 60, y: 20, width: 108, height: 24))
        let digit = try project("1  备注：门卫代收", "1", CGRect(x: 60, y: 20, width: 1, height: 24))
        XCTAssertEqual(digit, CGRect(x: 60, y: 20, width: 4, height: 24))
        XCTAssertEqual(try project("  单元203室 ", "单元203室", nil), line)
        XCTAssertNil(try project("寄往：紫竹路16号", "紫竹路16号", nil))
    }

    func testAddressCompletionMergesNativeFragmentsWithoutDroppingEdgesOrNextLine() {
        let first = SensitiveRegion(kind: .address, imageBoundingBox: CGRect(x: 20, y: 22, width: 102, height: 30))
        let second = SensitiveRegion(kind: .address, imageBoundingBox: CGRect(x: 143, y: 22, width: 85, height: 30))
        let nextLine = SensitiveRegion(kind: .address, imageBoundingBox: CGRect(x: 20, y: 54, width: 143, height: 30))
        let ai = SensitiveRegion(kind: .chineseAddress, imageBoundingBox: CGRect(x: 24, y: 21, width: 242, height: 32))
        let merged = SensitiveEntityScanner.mergingKernelRegions([ai], into: [first, second, nextLine])
        XCTAssertEqual(merged.map(\.kind), [.chineseAddress, .address])
        XCTAssertEqual(merged.first?.imageBoundingBox, first.imageBoundingBox.union(ai.imageBoundingBox))
        XCTAssertEqual(merged.last, nextLine)
    }

    func testChineseCategoriesRequireTheirOwnMaskEvenWhenAllRulesAreSelected() throws {
        let aiKinds: Set<SensitiveEntityKind> = [.chinesePerson, .chineseOrganization, .chineseAddress]
        XCTAssertNil(PresidioEntityMapper.request(enabledKinds: aiKinds, customKeywords: []))
        for mask in UInt8(0)...7 {
            let request = try XCTUnwrap(PresidioEntityMapper.request(
                enabledKinds: aiKinds.union([.email, .address]), customKeywords: [], chineseAIMask: mask
            ))
            var expected = Set(["EMAIL_ADDRESS", "LOCATION_ADDRESS"])
            if mask & 1 != 0 { expected.insert("CN_PERSON") }
            if mask & 2 != 0 { expected.insert("CN_ORGANIZATION") }
            if mask & 4 != 0 { expected.insert("CN_ADDRESS") }
            XCTAssertEqual(Set(request.entities ?? []), expected)
            let encoded = try JSONEncoder().encode(request)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(payload["chinese_ai_mask"] as? Int ?? 0, Int(mask))
        }
    }

    func testMissingModelPreservesRustRulesAndOriginalOffsets() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine = try PresidioKernelEngine(modelDirectory: missing)
        let email = "ａｌｉｃｅ＠ｅｘａｍｐｌｅ．ｃｏｍ"
        let text = "👨‍👩‍👧‍👦 联系人：张三  \(email)"
        let request = try XCTUnwrap(PresidioEntityMapper.request(
            enabledKinds: [.email], customKeywords: [], chineseAIMask: 7
        ))
        let rect = CGRect(x: 0, y: 0, width: 640, height: 32)
        let lines = [PresidioOcrLineInput(text: text, rect: rect)]
        let hits = try engine.regions(in: lines, request: request) { _, range in
            XCTAssertEqual(String(text[range]), email)
            return nil
        }
        XCTAssertEqual(hits.map(\.kind), [.email])
        XCTAssertEqual(hits.map(\.imageBoundingBox), [rect])
        XCTAssertFalse(engine.isChineseAILoaded)
    }

    func testMissingWorkerKeepsRulesAndDoesNotLoadModelInsideApp() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine = try PresidioKernelEngine(workerURL: missing)
        let request = try XCTUnwrap(PresidioEntityMapper.request(
            text: "联系人：王小明 \n demo@example.test", enabledKinds: [.email], customKeywords: [], chineseAIMask: 7
        ))
        XCTAssertEqual(try engine.analyze(request).map(\.entityType), ["EMAIL_ADDRESS"])
        XCTAssertFalse(engine.isChineseAILoaded)
        XCTAssertLessThanOrEqual(engine.chineseAIWorkerPID, 0)
    }

    @MainActor
    func testSettingsInvalidateObsoleteScans() throws {
        let suite = "Jiest.AI.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PreferencesStore(userDefaults: defaults)
        let activation = ChineseAIActivation(preferencesStore: store)
        XCTAssertNoThrow(try activation.validate(0))
        store.update { $0.autoRedactionConfig.useChineseAI = true }
        XCTAssertNoThrow(try activation.validate(7))
        store.update { $0.autoRedactionConfig.chineseAIAddress = false }
        XCTAssertThrowsError(try activation.validate(7))
        XCTAssertNoThrow(try activation.validate(3))
        store.resetToDefaults()
        XCTAssertThrowsError(try activation.validate(3))
        XCTAssertNoThrow(try activation.validate(0))
    }

    @MainActor
    func testBundledInferenceProjectsUTF16AndReleasesWhenDisabled() async throws {
        let model = try XCTUnwrap(Bundle.main.resourceURL?.appendingPathComponent("HanLP/model.onnx"))
        try XCTSkipUnless(FileManager.default.fileExists(atPath: model.path), "Build with the offline HanLP model")
        let suite = "Jiest.AI.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PreferencesStore(userDefaults: defaults)
        let activation = ChineseAIActivation(preferencesStore: store)
        store.update {
            $0.autoRedactionConfig = AutoRedactionConfig(
                useChineseAI: true, chineseAIOrganization: false, chineseAIAddress: false, enabledKinds: []
            )
        }
        let mask = store.preferences.autoRedactionConfig.chineseAIMask
        let engine = try await Task.detached { try PresidioKernelEngine() }.value
        XCTAssertFalse(engine.isChineseAILoaded)
        XCTAssertLessThanOrEqual(engine.chineseAIWorkerPID, 0)
        let result = try await Task.detached {
            try activation.validate(mask, using: engine)
            let text = "👩‍💻 Cafe\u{301} 联系人：王小明"
            let line = PresidioOcrLineInput(text: text, rect: CGRect(x: 0, y: 0, width: 420, height: 36))
            let request = try XCTUnwrap(PresidioEntityMapper.request(
                enabledKinds: [], customKeywords: [], chineseAIMask: mask
            ))
            let subBox = CGRect(x: 330, y: 2, width: 90, height: 32)
            let hits = try engine.regions(in: [line], request: request) { index, range in
                XCTAssertEqual(index, 0)
                XCTAssertEqual(String(text[range]), "王小明")
                return subBox
            }
            XCTAssertEqual(hits.map(\.imageBoundingBox), [subBox])
            return hits
        }.value
        XCTAssertEqual(result.map(\.kind), [.chinesePerson])
        XCTAssertNil(result.first?.matchedPreview)
        XCTAssertTrue(engine.isChineseAILoaded)
        let pid = engine.chineseAIWorkerPID
        XCTAssertGreaterThan(pid, 0)
        store.update { $0.autoRedactionConfig.useChineseAI = false }
        XCTAssertFalse(engine.isChineseAILoaded)
        XCTAssertLessThanOrEqual(engine.chineseAIWorkerPID, 0)
        XCTAssertThrowsError(try activation.validate(mask))
        guard pid > 0 else { return }
        for _ in 0..<100 {
            if kill(pid, 0) == -1 && errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("HanLP worker remained alive after disabling Chinese AI")
    }
}
