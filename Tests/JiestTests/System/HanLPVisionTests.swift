import CoreGraphics
import Foundation
import Vision
import XCTest
@testable import Jiest

final class HanLPVisionTests: XCTestCase {
    private enum Mode: String {
        case all, rules, ai

        var config: AutoRedactionConfig {
            AutoRedactionConfig(
                useRustPresidioKernel: true, useChineseAI: self != .rules,
                chineseAIPerson: self == .all, chineseAIOrganization: self == .all, chineseAIAddress: true,
                enabledKinds: self == .all ? AutoRedactionConfig.defaultEnabledKinds : [.address]
            )
        }
    }

    private struct Box: Encodable {
        let x, y, width, height: CGFloat

        init(_ rect: CGRect) {
            (x, y, width, height) = (rect.minX, rect.minY, rect.width, rect.height)
        }
    }

    private struct OCRLine: Encodable {
        let text: String
        let confidence: Float
        let box: Box
    }

    private struct Mask: Encodable {
        let kind: String
        let box: Box
    }

    private struct Residual: Encodable {
        let glyphIndex: Int
        let scalarOffset: Int
        let box: Box
        let ink, changed, outside: Int
    }

    private struct EntityScore: Encodable {
        let kind: String
        let start, end: Int
        var unmasked: [Residual] = []
        var glyphs = 0
        var masked = 0
        var ink = 0
        var changed = 0
        var outside = 0
        var readableBefore = false
        var readableAfter = false
    }

    private struct Score: Encodable {
        let id: String
        let scenario: String
        let regions: Int
        var entities: [EntityScore]
        var addressMode: String?
        var subtype: String?
        var file = ""
        var visionLines: [OCRLine] = []
        var masks: [Mask] = []
        var publicGlyphs = 0
        var publicMasked = 0
        var milliseconds = 0.0
    }

    // Re-run the scanner's Vision configuration on the generated fixture only, outside the timer.
    private func syntheticLines(_ screen: HanLPVisionFixture) throws -> [OCRLine] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        let image = screen.image
        try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]).perform([request])
        let rows = SensitiveEntityScanner.recoveringAddressRows(request.results ?? [], in: image)
        return rows.compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, !candidate.string.isEmpty else { return nil }
            let rect = VNImageRectForNormalizedRect(observation.boundingBox, image.width, image.height)
            return OCRLine(text: candidate.string, confidence: candidate.confidence,
                           box: Box(ToolsTestFixtures.cgRect(rect, height: image.height)))
        }
    }

    private func measureMasks(
        _ screen: HanLPVisionFixture, sample: HanLPVisionSample, result: CGImage,
        regions: [SensitiveRegion]
    ) throws -> Score {
        let before = try XCTUnwrap(ToolsPixelBuffer(cgImage: screen.image))
        let after = try XCTUnwrap(ToolsPixelBuffer(cgImage: result))
        guard before.width == after.width, before.height == after.height else {
            throw HanLPVisionSample.FixtureError.invalidLayout
        }
        var score = Score(id: sample.id, scenario: sample.scenario, regions: regions.count,
                          entities: sample.entities.map { EntityScore(kind: $0.kind, start: $0.start, end: $0.end) })
        score.masks = regions.map { Mask(kind: $0.kind.rawValue, box: Box($0.imageBoundingBox)) }
        var scalarOffsets: [Int] = []
        var scalar = 0
        for character in sample.text {
            if !character.isWhitespace { scalarOffsets.append(scalar) }
            scalar += character.unicodeScalars.count
        }
        guard scalarOffsets.count == screen.glyphs.count else { throw HanLPVisionSample.FixtureError.invalidLayout }
        for (ordinal, glyph) in screen.glyphs.enumerated() {
            let rect = glyph.rect
            let masks = regions.map(\.imageBoundingBox).filter { rect.intersects($0) }
            var ink = 0, changed = 0, outside = 0
            for y in Int(rect.minY)..<Int(rect.maxY) {
                for x in Int(rect.minX)..<Int(rect.maxX) {
                    let p = before.pixel(x: x, y: y)
                    let luminance = (Int(p.r) + 2 * Int(p.g) + Int(p.b)) / 4
                    guard screen.dark ? luminance > 157 : luminance < 112 else { continue }
                    ink += 1
                    guard masks.contains(where: { $0.contains(CGPoint(x: x, y: y)) }) else {
                        outside += 1
                        continue
                    }
                    let q = after.pixel(x: x, y: y)
                    if abs(Int(p.r) - Int(q.r)) + abs(Int(p.g) - Int(q.g)) + abs(Int(p.b) - Int(q.b)) >= 24 {
                        changed += 1
                    }
                }
            }
            // A box alone does not prove redaction. Require complete ink coverage AND a rendered pixel change.
            let masked = ink > 0 && outside == 0 && changed * 100 >= ink * 95
            if let i = glyph.entity {
                guard ink > 0 else { throw HanLPVisionSample.FixtureError.invalidLayout }
                if !masked {
                    let detail = Residual(glyphIndex: score.entities[i].glyphs, scalarOffset: scalarOffsets[ordinal],
                                          box: Box(rect), ink: ink, changed: changed, outside: outside)
                    score.entities[i].unmasked.append(detail)
                }
                score.entities[i].glyphs += 1
                score.entities[i].masked += masked ? 1 : 0
                score.entities[i].ink += ink
                score.entities[i].outside += outside
                score.entities[i].changed += changed
            } else if ink > 0 {
                score.publicGlyphs += 1
                score.publicMasked += masked ? 1 : 0
            }
        }
        guard score.entities.allSatisfy({ $0.glyphs > 0 }) else {
            throw HanLPVisionSample.FixtureError.invalidLayout
        }
        return score
    }

    private func renderer() -> CanvasRenderer {
        let processing = CoreImageProcessingService()
        return CanvasRenderer(imageProcessing: processing,
                              imageEncoding: MultiFormatImageEncodingService(imageProcessing: processing))
    }

    func testPixelScoringRejectsPartialAndUnrenderedMasks() throws {
        let sample = HanLPVisionSample(id: "probe", scenario: "form", text: "📦姓名：孙丽",
                                       entities: [.init(kind: "person", start: 4, end: 6)])
        let screen = try HanLPVisionFixture(sample: sample, index: 0)
        let document = ScreenshotDocument(baseImage: screen.image, scaleFactor: 2)
        let name = screen.glyphs.filter { $0.entity == 0 }
        XCTAssertEqual(name.count, 2)
        let regions = name.map { SensitiveRegion(kind: .address, imageBoundingBox: $0.rect) }
        for count in 0...2 {
            let boxes = Array(regions.prefix(count))
            let result = try RedactionSnapshot.renderMasks(boxes, on: document, config: .init(), renderer: renderer())
            let score = try measureMasks(screen, sample: sample, result: result.image, regions: boxes)
            XCTAssertEqual(score.entities.first?.masked, count)
            XCTAssertEqual(score.entities.first?.unmasked.map(\.scalarOffset), Array((4 + count)..<6))
            XCTAssertEqual(score.publicMasked, 0)
        }
        let unchanged = try measureMasks(screen, sample: sample, result: screen.image, regions: regions)
        XCTAssertEqual(unchanged.entities.first?.masked, 0)
    }

    func testAddressRecoveryRequiresEvidenceOfContinuation() {
        XCTAssertTrue(SensitiveEntityScanner.needsAddressRecovery("（首层）青溪科创基地A3栋"))
        XCTAssertTrue(SensitiveEntityScanner.needsAddressRecovery("新桥东村第六组"))
        XCTAssertFalse(SensitiveEntityScanner.needsAddressRecovery("编辑 收货地址"))
        XCTAssertFalse(SensitiveEntityScanner.needsAddressRecovery("园区发展规划"))
        XCTAssertFalse(SensitiveEntityScanner.needsAddressRecovery("版本 2026.3"))
        XCTAssertTrue(SensitiveEntityScanner.mixedScriptCandidate("Ж-21: *Ж"))
        XCTAssertFalse(SensitiveEntityScanner.mixedScriptCandidate("Device: A-20"))
        XCTAssertFalse(SensitiveEntityScanner.mixedScriptCandidate("楼号: 27"))
        XCTAssertFalse(SensitiveEntityScanner.mixedScriptCandidate("안녕하세요"))
    }

    func testAddressModesIsolateRulesAndAI() {
        for mode in [Mode.rules, .ai] {
            let config = mode.config
            XCTAssertEqual(config.enabledKinds, [.address])
            XCTAssertTrue(config.useRustPresidioKernel)
            XCTAssertEqual(config.useChineseAI, mode == .ai)
            XCTAssertEqual(config.chineseAIMask, mode == .ai ? 4 : 0)
        }
        XCTAssertEqual(Mode.all.config.chineseAIMask, 7)
        XCTAssertEqual(Mode.all.config.enabledKinds, AutoRedactionConfig.defaultEnabledKinds)
    }

    /// Private local replay. The pipe supplies only the value, with the original line breaks.
    /// No screenshot, recognized text or match value is saved.
    func testLocalAddressReplay() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["JIEST_ADDRESS_REPLAY"] ?? env["TEST_RUNNER_JIEST_ADDRESS_REPLAY"] else {
            throw XCTSkip("Optional local address replay")
        }
        let root = URL(fileURLWithPath: dir, isDirectory: true)
        let input = try FileHandle(forReadingFrom: root.appendingPathComponent("input"))
        defer { try? input.close() }
        let value = String(decoding: input.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw HanLPVisionSample.FixtureError.invalidLayout }
        let engine = try PresidioKernelEngine.shared
        defer { engine.releaseChineseAI() }
        let canvas = renderer()
        let ocr = VisionOCRService()
        var measurements = [[String: Int]]()
        for (layout, text) in [value.replacingOccurrences(of: "\n", with: ""), value].enumerated() {
            let sample = HanLPVisionSample(id: "local", scenario: "directory", text: text,
                                           entities: [.init(kind: "address", start: 0, end: text.unicodeScalars.count)])
            let screen = try HanLPVisionFixture(sample: sample, index: 0)
            let document = ScreenshotDocument(baseImage: screen.image, scaleFactor: 2)
            for (i, config) in [
                AutoRedactionConfig(enabledKinds: [.address]),
                Mode.rules.config,
                Mode.ai.config,
                AutoRedactionConfig(useChineseAI: true, chineseAIPerson: false, chineseAIOrganization: false,
                                    chineseAIAddress: true, enabledKinds: []),
                AutoRedactionConfig(useRustPresidioKernel: true, useChineseAI: true)
            ].enumerated() {
                if !config.useChineseAI { engine.releaseChineseAI() }
                let settings = AppPreferences(primaryOCRLanguage: "zh-Hans", autoRedactionConfig: config)
                let snapshot = try RedactionSnapshot(document: document, renderer: canvas)
                let regions = try await snapshot.detect(using: ocr, preferences: settings)
                let result = try RedactionSnapshot.renderMasks(regions, on: document, config: config, renderer: canvas)
                let score = try measureMasks(screen, sample: sample, result: result.image, regions: regions)
                let entity = try XCTUnwrap(score.entities.first)
                XCTAssertEqual(engine.isChineseAILoaded, config.useChineseAI)
                measurements.append(["layout": layout, "mode": i, "masked": entity.masked, "glyphs": entity.glyphs,
                                     "outside": entity.outside, "loaded": engine.isChineseAILoaded ? 1 : 0,
                                     "masks": regions.count, "firstMiss": entity.unmasked.first?.scalarOffset ?? -1])
            }
        }
        try JSONEncoder().encode(measurements).write(to: root.appendingPathComponent("counts.json"), options: .atomic)
    }

    func testBundledModelOnSyntheticScreens() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let variant = env["JIEST_HANLP_VISION"] ?? env["TEST_RUNNER_JIEST_HANLP_VISION"],
              ["fp32", "int8"].contains(variant) else {
            throw XCTSkip("Run scripts/hanlp/vision.py to evaluate the bundled model")
        }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let root = repo.appendingPathComponent(".build/hanlp")
        let fm = FileManager.default
        let model = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("HanLP/model.onnx")
        let expected = root.appendingPathComponent("models/\(variant)/model.onnx")
        guard fm.fileExists(atPath: model.path), fm.contentsEqual(atPath: model.path, andPath: expected.path) else {
            XCTFail("Test host does not contain the requested model")
            return
        }
        func configured(_ key: String, default fallback: URL) -> URL {
            guard let value = env[key] ?? env["TEST_RUNNER_" + key], !value.isEmpty else { return fallback }
            return URL(fileURLWithPath: value, relativeTo: repo).standardizedFileURL
        }
        let corpus = configured("JIEST_HANLP_VISION_CORPUS", default: root.appendingPathComponent("corpus.jsonl"))
        let base = configured("JIEST_HANLP_VISION_OUTPUT", default: root.appendingPathComponent("vision"))
        let source = base.appendingPathComponent("source")
        let output = base.appendingPathComponent(variant)
        for folder in [source, output] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let mode = try XCTUnwrap(Mode(rawValue: env["JIEST_HANLP_VISION_ADDRESS_MODE"]
            ?? env["TEST_RUNNER_JIEST_HANLP_VISION_ADDRESS_MODE"] ?? "all"))
        let samples = try HanLPVisionSample.stratified(from: corpus, addressOnly: mode != .all)
        let config = mode.config
        let preferences = AppPreferences(primaryOCRLanguage: "zh-Hans", autoRedactionConfig: config)
        let canvas = renderer()
        let ocr = VisionOCRService()
        var rows: [Score] = []
        var workerPID: Int32?
        for (index, sample) in samples.enumerated() {
            let screen = try HanLPVisionFixture(sample: sample, index: index)
            let file = String(format: "%03d.png", index + 1)
            try HanLPVisionFixture.write(screen.image, to: source.appendingPathComponent(file))
            let document = ScreenshotDocument(baseImage: screen.image, scaleFactor: 2)
            let start = DispatchTime.now().uptimeNanoseconds
            let snapshot = try RedactionSnapshot(document: document, renderer: canvas)
            let regions = try await snapshot.detect(using: ocr, preferences: preferences)
            let result = try RedactionSnapshot.renderMasks(regions, on: document, config: config, renderer: canvas)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            let engine = try PresidioKernelEngine.shared
            let pid = engine.chineseAIWorkerPID
            if mode != .all {
                let allowed: Set<SensitiveEntityKind> = mode == .rules ? [.address] : [.address, .chineseAddress]
                XCTAssertTrue(regions.allSatisfy { allowed.contains($0.kind) })
            }
            if mode == .rules {
                XCTAssertFalse(engine.isChineseAILoaded)
                XCTAssertLessThanOrEqual(pid, 0)
            } else if !engine.isChineseAILoaded || pid <= 0 || (workerPID != nil && workerPID != pid) {
                XCTFail("Model worker missing or restarted at screen \(index + 1)")
                return
            }
            workerPID = pid
            try HanLPVisionFixture.write(result.image, to: output.appendingPathComponent(file))
            var score = try measureMasks(screen, sample: sample, result: result.image, regions: regions)
            if mode != .all {
                score.addressMode = mode.rawValue
                score.subtype = sample.subtype
            }
            score.milliseconds = elapsed
            score.file = file
            score.visionLines = try syntheticLines(screen)

            // Independent readability checks keep the same production OCR service and scoring.
            if !sample.entities.isEmpty {
                func read(_ image: CGImage) async throws -> String {
                    let text = try await ocr.recognizeText(in: image, regionOfInterest: nil,
                                                           primaryLanguage: "zh-Hans", removeLineBreaks: false,
                                                           detectQRCodes: false)
                    return text.fullText.filter { !$0.isWhitespace }
                }
                let original = try await read(screen.image)
                let rendered = try await read(result.image)
                for (i, entity) in sample.entities.enumerated() {
                    let scalars = sample.text.unicodeScalars
                    let range = scalars.index(scalars.startIndex, offsetBy: entity.start)..<scalars.index(scalars.startIndex, offsetBy: entity.end)
                    let value = String(scalars[range]).filter { !$0.isWhitespace }
                    score.entities[i].readableBefore = original.contains(value)
                    score.entities[i].readableAfter = rendered.contains(value)
                }
            }
            rows.append(score)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(rows).write(to: output.appendingPathComponent("result.json"), options: .atomic)
    }
}
