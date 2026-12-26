import CoreGraphics
import Foundation
import PresidioKernelFFI

// MARK: - Errors

public enum PresidioKernelError: Error, LocalizedError, Sendable {
    case engineInitializationFailed
    case invalidUTF8Response
    case kernelError(String)
    case invalidRegion

    public var errorDescription: String? {
        switch self {
        case .engineInitializationFailed:
            return "Failed to initialize Rust Presidio kernel handle."
        case .invalidUTF8Response:
            return "Rust Presidio kernel returned invalid UTF-8 response."
        case .kernelError(let message):
            return "Presidio kernel error: \(message)"
        case .invalidRegion:
            return "Invalid OCR region."
        }
    }
}

// MARK: - Wire Models (1:1 with Rust `presidio_kernel::types` & `ffi`)

public enum PresidioAllowListMatch: String, Codable, Sendable {
    case exact
    case regex
}

public struct PresidioCustomPatternSpec: Codable, Sendable, Equatable {
    public let entityType: String
    public let name: String
    public let regex: String
    public let score: Double

    enum CodingKeys: String, CodingKey {
        case entityType = "entity_type"
        case name
        case regex
        case score
    }

    public init(entityType: String, name: String, regex: String, score: Double = 0.85) {
        self.entityType = entityType
        self.name = name
        self.regex = regex
        self.score = score
    }
}

public struct PresidioAnalyzeRequest: Codable, Sendable {
    public var text: String
    public var language: String
    public var entities: [String]?
    public var scoreThreshold: Double?
    public var returnDecisionProcess: Bool
    public var context: [String]
    public var allowList: [String]
    public var allowListMatch: PresidioAllowListMatch
    public var customRegexPatterns: [PresidioCustomPatternSpec]
    public var customKeywords: [String]
    public var normalizeText: Bool
    public var chineseAIMask: UInt8?

    enum CodingKeys: String, CodingKey {
        case text
        case language
        case entities
        case scoreThreshold = "score_threshold"
        case returnDecisionProcess = "return_decision_process"
        case context
        case allowList = "allow_list"
        case allowListMatch = "allow_list_match"
        case customRegexPatterns = "custom_regex_patterns"
        case customKeywords = "custom_keywords"
        case normalizeText = "normalize_text"
        case chineseAIMask = "chinese_ai_mask"
    }

    public init(
        text: String,
        language: String = "en",
        entities: [String]? = nil,
        scoreThreshold: Double? = nil,
        returnDecisionProcess: Bool = false,
        context: [String] = [],
        allowList: [String] = [],
        allowListMatch: PresidioAllowListMatch = .exact,
        customRegexPatterns: [PresidioCustomPatternSpec] = [],
        customKeywords: [String] = [],
        normalizeText: Bool = true,
        chineseAIMask: UInt8 = 0
    ) {
        self.text = text
        self.language = language
        self.entities = entities
        self.scoreThreshold = scoreThreshold
        self.returnDecisionProcess = returnDecisionProcess
        self.context = context
        self.allowList = allowList
        self.allowListMatch = allowListMatch
        self.customRegexPatterns = customRegexPatterns
        self.customKeywords = customKeywords
        self.normalizeText = normalizeText
        self.chineseAIMask = chineseAIMask == 0 ? nil : chineseAIMask
    }
}

public struct PresidioAnalysisExplanation: Codable, Sendable, Equatable {
    public let recognizer: String
    public let originalScore: Double
    public let score: Double
    public let patternName: String?
    public let pattern: String?
    public let validationResult: Bool?
    public let supportiveContextWord: String?
    public let textualExplanation: String

    enum CodingKeys: String, CodingKey {
        case recognizer
        case originalScore = "original_score"
        case score
        case patternName = "pattern_name"
        case pattern
        case validationResult = "validation_result"
        case supportiveContextWord = "supportive_context_word"
        case textualExplanation = "textual_explanation"
    }
}

public struct PresidioRecognitionMetadata: Codable, Sendable, Equatable {
    public let recognizerName: String
    public let recognizerIdentifier: String
    public let isScoreEnhancedByContext: Bool

    enum CodingKeys: String, CodingKey {
        case recognizerName = "recognizer_name"
        case recognizerIdentifier = "recognizer_identifier"
        case isScoreEnhancedByContext = "is_score_enhanced_by_context"
    }
}

public struct PresidioRecognizerResult: Codable, Sendable, Equatable {
    public let entityType: String
    public let start: Int
    public let end: Int
    public let score: Double
    public let analysisExplanation: PresidioAnalysisExplanation?
    public let recognitionMetadata: PresidioRecognitionMetadata

    enum CodingKeys: String, CodingKey {
        case entityType = "entity_type"
        case start
        case end
        case score
        case analysisExplanation = "analysis_explanation"
        case recognitionMetadata = "recognition_metadata"
    }
}

public struct PresidioOcrLineInput: Codable, Sendable {
    public let text: String
    public let left: Double
    public let top: Double
    public let width: Double
    public let height: Double
    public let confidence: Float

    public init(text: String, rect: CGRect, confidence: Float = 1.0) {
        self.text = text
        self.left = Double(rect.origin.x)
        self.top = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
        self.confidence = confidence
    }
}

public struct PresidioImageRecognizerResult: Codable, Sendable, Equatable {
    public let entityType: String
    public let start: Int
    public let end: Int
    public let utf16Start: Int
    public let utf16End: Int
    public let lineIndex: Int
    public let lineCharStart: Int
    public let lineCharEnd: Int
    public let lineUtf16Start: Int
    public let lineUtf16End: Int
    public let score: Double
    public let left: Double
    public let top: Double
    public let width: Double
    public let height: Double

    enum CodingKeys: String, CodingKey {
        case entityType = "entity_type"
        case start
        case end
        case utf16Start = "utf16_start"
        case utf16End = "utf16_end"
        case lineIndex = "line_index"
        case lineCharStart = "line_char_start"
        case lineCharEnd = "line_char_end"
        case lineUtf16Start = "line_utf16_start"
        case lineUtf16End = "line_utf16_end"
        case score
        case left
        case top
        case width
        case height
    }

    public var boundingRect: CGRect {
        CGRect(x: left, y: top, width: width, height: height)
    }
}

public enum PresidioAnonymizerOperator: Codable, Sendable, Equatable {
    case replace(newValue: String? = nil)
    case mask(maskingChar: String = "*", charsToMask: Int = Int.max, fromEnd: Bool = false)
    case redact
    case hash
    case keep

    private enum CodingKeys: String, CodingKey {
        case type
        case newValue = "new_value"
        case maskingChar = "masking_char"
        case charsToMask = "chars_to_mask"
        case fromEnd = "from_end"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .replace(let newValue):
            try container.encode("replace", forKey: .type)
            try container.encodeIfPresent(newValue, forKey: .newValue)
        case .mask(let maskingChar, let charsToMask, let fromEnd):
            try container.encode("mask", forKey: .type)
            try container.encode(maskingChar, forKey: .maskingChar)
            try container.encode(charsToMask, forKey: .charsToMask)
            try container.encode(fromEnd, forKey: .fromEnd)
        case .redact:
            try container.encode("redact", forKey: .type)
        case .hash:
            try container.encode("hash", forKey: .type)
        case .keep:
            try container.encode("keep", forKey: .type)
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "replace":
            self = .replace(newValue: try container.decodeIfPresent(String.self, forKey: .newValue))
        case "mask":
            self = .mask(
                maskingChar: try container.decodeIfPresent(String.self, forKey: .maskingChar) ?? "*",
                charsToMask: try container.decodeIfPresent(Int.self, forKey: .charsToMask) ?? Int.max,
                fromEnd: try container.decodeIfPresent(Bool.self, forKey: .fromEnd) ?? false
            )
        case "redact":
            self = .redact
        case "hash":
            self = .hash
        case "keep":
            self = .keep
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown operator")
        }
    }
}

public struct PresidioAnonymizedItem: Codable, Sendable, Equatable {
    public let entityType: String
    public let start: Int
    public let end: Int
    public let operatorName: String
    public let text: String

    enum CodingKeys: String, CodingKey {
        case entityType = "entity_type"
        case start
        case end
        case operatorName = "operator"
        case text
    }
}

public struct PresidioAnonymizerResult: Codable, Sendable, Equatable {
    public let text: String
    public let items: [PresidioAnonymizedItem]
}

// MARK: - Internal FFI Envelopes

private struct OcrAnalyzeFfiRequest: Encodable {
    let lines: [PresidioOcrLineInput]
    let request: PresidioAnalyzeRequest
}

private struct AnonymizeFfiRequest: Encodable {
    let request: PresidioAnalyzeRequest
    let defaultOperator: PresidioAnonymizerOperator
    let perEntityOperators: [String: PresidioAnonymizerOperator]

    enum CodingKeys: String, CodingKey {
        case request
        case defaultOperator = "default_operator"
        case perEntityOperators = "per_entity_operators"
    }
}

private struct KernelEnvelope<Value: Decodable>: Decodable {
    let ok: Bool
    let error: String?
    let results: Value?
    let result: Value?
    let entities: Value?
}

// MARK: - Jiest redaction categories

public enum PresidioEntityMapper {
    // One table controls both the filter sent to Rust and the category shown in the editor.
    private static let kinds: [String: SensitiveEntityKind] = [
        "EMAIL_ADDRESS": .email,
        "PHONE_NUMBER": .phone,
        "IP_ADDRESS": .ipv4,
        "IPV6_ADDRESS": .ipv6,
        "API_KEY": .apiKey,
        "JWT_TOKEN": .jwt,
        "CREDIT_CARD": .creditCard,
        "CARD_SECURITY_CODE": .cardSecurityCode,
        "US_SSN": .idCard,
        "CN_RESIDENT_ID": .idCard,
        "CN_PERSON": .chinesePerson,
        "CN_ORGANIZATION": .chineseOrganization,
        "CN_ADDRESS": .chineseAddress,
        "LOCATION_ADDRESS": .address,
        "PRIVATE_KEY": .privateKey,
        "DATE_OF_BIRTH": .birthday,
        "AUTH_CODE_LICENSE": .authCodesAndLicenses,
        "SIGNED_URL": .signedAndShareLinks,
        "HTTP_AUTH_HEADER": .httpSessionHeaders,
        "CLOUD_SECRET": .cloudAndDevSecrets,
        "MAC_ADDRESS": .cloudAndDevSecrets,
        "LOCAL_PATH_INTRANET": .localPathsAndIntranet,
        "CRYPTO": .cryptoSecretsAndWallets,
        "IBAN_CODE": .bankAndCardDetails,
        "ABA_ROUTING_NUMBER": .bankAndCardDetails,
        "SWIFT_BIC": .bankAndCardDetails,
        "INTERNATIONAL_PHONE_NUMBER": .globalPhoneAndAddress,
        "INTERNATIONAL_ADDRESS": .globalPhoneAndAddress,
        "PASSPORT_NUMBER": .passportAndGlobalIDs,
        "SG_NRIC_FIN": .passportAndGlobalIDs,
        "GEO_COORDINATES": .locationAndVehicles,
        "UUID": .socialAndAccountIDs,
        "UK_NHS": .medicalAndHRRecords
    ]

    public static func sensitiveEntityKind(for entity: String) -> SensitiveEntityKind? {
        kinds[entity]
    }

    public static func presidioEntityTypes(for enabledKinds: Set<SensitiveEntityKind>) -> [String] {
        kinds.compactMap { enabledKinds.contains($0.value) ? $0.key : nil }.sorted()
    }

    static func request(
        text: String = "",
        enabledKinds: Set<SensitiveEntityKind>,
        customKeywords: [String],
        chineseAIMask: UInt8 = 0
    ) -> PresidioAnalyzeRequest? {
        var selected = enabledKinds.intersection(SensitiveEntityKind.ruleKinds)
        if chineseAIMask & 1 != 0 { selected.insert(.chinesePerson) }
        if chineseAIMask & 2 != 0 { selected.insert(.chineseOrganization) }
        if chineseAIMask & 4 != 0 { selected.insert(.chineseAddress) }
        var entities = presidioEntityTypes(for: selected)
        let keywords = customKeywords.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !keywords.isEmpty { entities.append("CUSTOM_KEYWORD") }
        // An empty Presidio filter means "all", whereas it means "none" in Jiest.
        guard !entities.isEmpty else { return nil }
        return PresidioAnalyzeRequest(
            text: text, entities: entities, customKeywords: keywords, chineseAIMask: chineseAIMask & 7
        )
    }
}

extension PresidioAnalyzeRequest {
    func enabledKind(for entityType: String) -> SensitiveEntityKind? {
        guard entities?.contains(entityType) == true else { return nil }
        if entityType == "CUSTOM_KEYWORD" { return .apiKey }
        return PresidioEntityMapper.sensitiveEntityKind(for: entityType)
    }
}

// MARK: - Swift 6 bridge

/// Rust synchronizes lazy model access. Each call owns its own JSON buffers.
public final class PresidioKernelEngine: @unchecked Sendable {
    private static let instance = Result { try PresidioKernelEngine() }
    public static var shared: PresidioKernelEngine {
        get throws { try instance.get() }
    }

    public static var version: String {
        guard let ptr = presidio_version() else { return "unknown" }
        return String(cString: ptr)
    }

    private let handle: OpaquePointer

    public init(
        modelDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent("HanLP", isDirectory: true),
        runtimeURL: URL? = Bundle.main.privateFrameworksURL?.appendingPathComponent("libonnxruntime.dylib"),
        workerURL: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/jiest-ner")
    ) throws {
        guard let ptr = presidio_engine_new() else {
            throw PresidioKernelError.engineInitializationFailed
        }
        handle = ptr
        if let modelDirectory, let runtimeURL, modelDirectory.isFileURL, runtimeURL.isFileURL, workerURL.isFileURL {
            modelDirectory.withUnsafeFileSystemRepresentation { directory in
                runtimeURL.withUnsafeFileSystemRepresentation { runtime in
                    presidio_configure_hanlp(ptr, directory, runtime)
                }
            }
            workerURL.withUnsafeFileSystemRepresentation {
                presidio_set_hanlp_worker(ptr, $0)
            }
        }
    }

    public var isChineseAILoaded: Bool { presidio_hanlp_loaded(handle) != 0 }
    var chineseAIWorkerPID: Int32 { presidio_hanlp_pid(handle) }

    public func releaseChineseAI() {
        presidio_release_hanlp(handle)
    }

    deinit {
        presidio_engine_free(handle)
    }

    public func supportedEntities() throws -> [String] {
        try decode(presidio_supported_entities_json(handle))
    }

    public func analyze(_ request: PresidioAnalyzeRequest) throws -> [PresidioRecognizerResult] {
        try send(request, to: presidio_analyze_json)
    }

    public func analyzeOCRLines(
        _ lines: [PresidioOcrLineInput],
        request: PresidioAnalyzeRequest = PresidioAnalyzeRequest(text: "")
    ) throws -> [PresidioImageRecognizerResult] {
        try send(OcrAnalyzeFfiRequest(lines: lines, request: request), to: presidio_analyze_ocr_lines_json)
    }

    public func anonymize(
        request: PresidioAnalyzeRequest,
        defaultOperator: PresidioAnonymizerOperator = .replace(newValue: nil),
        perEntityOperators: [String: PresidioAnonymizerOperator] = [:]
    ) throws -> PresidioAnonymizerResult {
        let payload = AnonymizeFfiRequest(
            request: request,
            defaultOperator: defaultOperator,
            perEntityOperators: perEntityOperators
        )
        return try send(payload, to: presidio_anonymize_json)
    }

    public func scanOCRBlocks(
        _ blocks: [OCRTextBlock],
        enabledKinds: Set<SensitiveEntityKind> = AutoRedactionConfig.defaultEnabledKinds,
        allowList: [String] = [],
        customKeywords: [String] = [],
        scoreThreshold: Double? = nil,
        chineseAIMask: UInt8 = 0
    ) throws -> [SensitiveRegion] {
        guard !blocks.isEmpty, var request = PresidioEntityMapper.request(
            enabledKinds: enabledKinds, customKeywords: customKeywords, chineseAIMask: chineseAIMask
        ) else { return [] }
        request.allowList = allowList
        request.scoreThreshold = scoreThreshold
        let lines = blocks.map {
            PresidioOcrLineInput(text: $0.text, rect: $0.imageBoundingBox, confidence: $0.confidence)
        }
        return try regions(in: lines, request: request)
    }

    func regions(
        in lines: [PresidioOcrLineInput],
        request: PresidioAnalyzeRequest,
        subBox: (Int, Range<String.Index>) -> CGRect? = { _, _ in nil },
        chineseSubBox: ((Int, Range<String.Index>, SensitiveEntityKind) -> CGRect?)? = nil
    ) throws -> [SensitiveRegion] {
        try analyzeOCRLines(lines, request: request).compactMap { hit in
            guard let kind = request.enabledKind(for: hit.entityType) else { return nil }
            guard lines.indices.contains(hit.lineIndex) else { throw PresidioKernelError.invalidRegion }
            let line = lines[hit.lineIndex]
            guard hit.lineUtf16Start >= 0, hit.lineUtf16End > hit.lineUtf16Start,
                  hit.lineUtf16End <= line.text.utf16.count else { throw PresidioKernelError.invalidRegion }
            let range = NSRange(location: hit.lineUtf16Start, length: hit.lineUtf16End - hit.lineUtf16Start)
            let precise = Range(range, in: line.text).flatMap { localRange in
                if let chineseSubBox, kind == .address || kind.group == .chineseAI {
                    return chineseSubBox(hit.lineIndex, localRange, kind)
                }
                return subBox(hit.lineIndex, localRange)
            }
            // Proportional estimates can expose text in mixed-width fonts. Cover the line on failure.
            let lineBox = CGRect(x: line.left, y: line.top, width: line.width, height: line.height)
            let rect: CGRect
            if let precise, precise.intersection(lineBox).width >= 4, precise.intersection(lineBox).height >= 4 {
                rect = precise
            } else {
                rect = lineBox
            }
            guard !rect.isEmpty, !rect.isInfinite else { throw PresidioKernelError.invalidRegion }
            return SensitiveRegion(kind: kind, imageBoundingBox: rect, confidence: Float(hit.score))
        }
    }

    private func send<Input: Encodable, Output: Decodable>(
        _ request: Input,
        to call: (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    ) throws -> Output {
        var data = try JSONEncoder().encode(request)
        data.append(0)
        let response = data.withUnsafeBytes { bytes in
            call(handle, bytes.bindMemory(to: CChar.self).baseAddress)
        }
        return try decode(response)
    }

    private func decode<Value: Decodable>(_ raw: UnsafeMutablePointer<CChar>?) throws -> Value {
        guard let raw else { throw PresidioKernelError.invalidUTF8Response }
        let data = Data(bytesNoCopy: raw, count: strlen(raw), deallocator: .custom { pointer, _ in
            presidio_free_string(pointer.assumingMemoryBound(to: CChar.self))
        })
        let envelope = try JSONDecoder().decode(KernelEnvelope<Value>.self, from: data)
        guard envelope.ok, let value = envelope.results ?? envelope.result ?? envelope.entities else {
            throw PresidioKernelError.kernelError(envelope.error ?? "invalid response")
        }
        return value
    }
}

/// Model-free grammar shared with the ordinary address scanner.
enum DetailedAddressRules {
    static func ranges(in text: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        var input = text
        var spans = [Range<Int>]()
        input.withUTF8 { bytes in
            withUnsafeMutablePointer(to: &spans) { output in
                presidio_detailed_address_ranges(bytes.baseAddress, bytes.count, output) { context, start, end in
                    guard let context, start >= 0, end > start else { return }
                    context.assumingMemoryBound(to: [Range<Int>].self).pointee.append(start..<end)
                }
            }
        }
        let bytes = text.utf8
        return spans.compactMap { span in
            guard span.upperBound <= bytes.count,
                  let lower = String.Index(bytes.index(bytes.startIndex, offsetBy: span.lowerBound), within: text),
                  let upper = String.Index(bytes.index(bytes.startIndex, offsetBy: span.upperBound), within: text)
            else { return nil }
            return lower..<upper
        }
    }
}
