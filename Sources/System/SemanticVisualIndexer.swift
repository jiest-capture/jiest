import Accelerate
import CoreGraphics
import Foundation
import NaturalLanguage
import Vision
import os

// MARK: - 1. Compact SQ8 Vector Representation & Accelerate Similarity

/// Scalar-quantized 8-bit vector (`Int8` values + scale) offering 4x storage compression
/// and SIMD-accelerated cosine similarity via `Accelerate`/`vDSP`.
public struct SQ8Vector: Sendable, Equatable {
    public let dimension: Int
    public let scale: Float
    public let quantized: [Int8]

    public init(dimension: Int, scale: Float, quantized: [Int8]) {
        self.dimension = dimension
        self.scale = scale
        self.quantized = quantized
    }

    /// Quantizes a Float32 embedding into L2-normalized SQ8 format.
    public static func quantize(_ floats: [Float]) -> SQ8Vector? {
        guard !floats.isEmpty else { return nil }
        var sumSq: Float = 0
        vDSP_svesq(floats, 1, &sumSq, vDSP_Length(floats.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-7 else { return nil }

        var normalized = [Float](repeating: 0, count: floats.count)
        var divisor = norm
        vDSP_vsdiv(floats, 1, &divisor, &normalized, 1, vDSP_Length(floats.count))

        var maxAbs: Float = 0
        vDSP_maxmgv(normalized, 1, &maxAbs, vDSP_Length(normalized.count))
        let scale = max(maxAbs / 127.0, 1e-7)

        var scaled = [Float](repeating: 0, count: normalized.count)
        var invScale = 1.0 / scale
        vDSP_vsmul(normalized, 1, &invScale, &scaled, 1, vDSP_Length(normalized.count))

        var quantized = [Int8](repeating: 0, count: scaled.count)
        for i in 0..<scaled.count {
            let clamped = max(-127.0, min(127.0, scaled[i].rounded()))
            quantized[i] = Int8(clamped)
        }
        return SQ8Vector(dimension: floats.count, scale: scale, quantized: quantized)
    }

    /// Serializes to compact binary blob: `[UInt16 dim][Float32 scale][Int8... quantized]`.
    public func toData() -> Data {
        var data = Data(capacity: 2 + 4 + quantized.count)
        var dim = UInt16(clamping: dimension).littleEndian
        var scaleBits = scale.bitPattern.littleEndian
        withUnsafeBytes(of: &dim) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &scaleBits) { data.append(contentsOf: $0) }
        quantized.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    public static func fromData(_ data: Data) -> SQ8Vector? {
        guard data.count >= 6 else { return nil }
        let dim = data.withUnsafeBytes { ptr -> Int in
            Int(UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt16.self)))
        }
        guard dim > 0, data.count == 6 + dim else { return nil }
        let scale = data.withUnsafeBytes { ptr -> Float in
            Float(bitPattern: UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 2, as: UInt32.self)))
        }
        var quantized = [Int8](repeating: 0, count: dim)
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            let src = base.advanced(by: 6).assumingMemoryBound(to: Int8.self)
            for i in 0..<dim {
                quantized[i] = src[i]
            }
        }
        return SQ8Vector(dimension: dim, scale: scale, quantized: quantized)
    }

    /// Dequantizes into a caller-provided buffer of at least `dimension` floats (zero heap allocation).
    public func dequantize(into destination: UnsafeMutablePointer<Float>) {
        guard dimension > 0 else { return }
        vDSP_vflt8(quantized, 1, destination, 1, vDSP_Length(dimension))
        var s = scale
        vDSP_vsmul(destination, 1, &s, destination, 1, vDSP_Length(dimension))
    }

    /// Dequantizes to Float32 for fast SIMD dot products.
    public func dequantize() -> [Float] {
        var floats = [Float](repeating: 0, count: dimension)
        floats.withUnsafeMutableBufferPointer { dst in
            if let base = dst.baseAddress {
                dequantize(into: base)
            }
        }
        return floats
    }

    /// Computes cosine similarity in `[-1, 1]` between two SQ8 vectors of identical dimension.
    public static func cosineSimilarity(_ a: SQ8Vector, _ b: SQ8Vector) -> Float {
        guard a.dimension == b.dimension, a.dimension > 0 else { return 0 }
        let fa = a.dequantize()
        let fb = b.dequantize()
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        let count = vDSP_Length(a.dimension)
        vDSP_dotpr(fa, 1, fb, 1, &dot, count)
        vDSP_svesq(fa, 1, &normA, count)
        vDSP_svesq(fb, 1, &normB, count)
        let denom = sqrt(normA * normB)
        guard denom > 1e-7 else { return 0 }
        return max(-1.0, min(1.0, dot / denom))
    }
}

// MARK: - 1B. Contiguous Row-Major Vector Index Shard (vDSP_mmul / AMX Accelerated)

/// In-memory row-major L2-normalized Float32 vector shard for a single `(kind, modelName)` space.
/// Supports O(1) swap-remove and AMX-accelerated batch cosine similarity via `vDSP_mmul`.
public struct VectorIndexShard: Sendable {
    public let modelName: String
    public private(set) var dimension: Int
    private var filePaths: [String] = []
    private var indexByPath: [String: Int] = [:]
    private var matrix: ContiguousArray<Float> = []

    public init(modelName: String, dimension: Int = 0) {
        self.modelName = modelName
        self.dimension = dimension
    }

    public var count: Int { filePaths.count }
    public var isEmpty: Bool { filePaths.isEmpty }

    public mutating func upsert(filePath: String, vector: SQ8Vector) {
        guard vector.dimension > 0 else { return }
        if dimension == 0 {
            dimension = vector.dimension
        }
        guard vector.dimension == dimension else { return }

        var row = vector.dequantize()
        var sumSq: Float = 0
        vDSP_svesq(row, 1, &sumSq, vDSP_Length(dimension))
        let norm = sqrt(sumSq)
        guard norm > 1e-7 else { return }
        var invNorm = 1.0 / norm
        vDSP_vsmul(row, 1, &invNorm, &row, 1, vDSP_Length(dimension))

        if let existingIdx = indexByPath[filePath] {
            let offset = existingIdx * dimension
            matrix.withUnsafeMutableBufferPointer { dst in
                row.withUnsafeBufferPointer { src in
                    guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                    dstBase.advanced(by: offset).update(from: srcBase, count: dimension)
                }
            }
        } else {
            let newIdx = filePaths.count
            filePaths.append(filePath)
            indexByPath[filePath] = newIdx
            matrix.append(contentsOf: row)
        }
    }

    /// O(1) swap-remove keeping the row-major matrix densely packed.
    public mutating func remove(filePath: String) {
        guard let idx = indexByPath.removeValue(forKey: filePath) else { return }
        let lastIdx = filePaths.count - 1
        if idx != lastIdx {
            let movedPath = filePaths[lastIdx]
            filePaths[idx] = movedPath
            indexByPath[movedPath] = idx

            let dstOffset = idx * dimension
            let srcOffset = lastIdx * dimension
            matrix.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                base.advanced(by: dstOffset).update(from: base.advanced(by: srcOffset), count: dimension)
            }
        }
        filePaths.removeLast()
        matrix.removeLast(dimension)
    }

    /// Batch matrix-vector dot product via `vDSP_mmul` returning top-K cosine similarities above `minSimilarity`.
    public func topK(
        query: [Float],
        limit: Int,
        minSimilarity: Float = 0.25,
        excludingFilePath: String? = nil
    ) -> [(filePath: String, similarity: Float)] {
        let rowCount = filePaths.count
        guard rowCount > 0, dimension > 0, query.count == dimension, limit > 0 else { return [] }

        var sumSq: Float = 0
        vDSP_svesq(query, 1, &sumSq, vDSP_Length(dimension))
        let norm = sqrt(sumSq)
        guard norm > 1e-7 else { return [] }

        var queryNorm = [Float](repeating: 0, count: dimension)
        var invNorm = 1.0 / norm
        vDSP_vsmul(query, 1, &invNorm, &queryNorm, 1, vDSP_Length(dimension))

        var scores = [Float](repeating: 0, count: rowCount)
        matrix.withUnsafeBufferPointer { matBuf in
            queryNorm.withUnsafeBufferPointer { qBuf in
                scores.withUnsafeMutableBufferPointer { sBuf in
                    guard let mBase = matBuf.baseAddress,
                          let qBase = qBuf.baseAddress,
                          let sBase = sBuf.baseAddress else { return }
                    vDSP_mmul(
                        mBase, 1,
                        qBase, 1,
                        sBase, 1,
                        vDSP_Length(rowCount),
                        1,
                        vDSP_Length(dimension)
                    )
                }
            }
        }

        var hits: [(filePath: String, similarity: Float)] = []
        hits.reserveCapacity(min(rowCount, limit * 2))
        for i in 0..<rowCount {
            let sim = scores[i]
            guard sim >= minSimilarity else { continue }
            let path = filePaths[i]
            if let excluded = excludingFilePath, path == excluded { continue }
            hits.append((path, max(-1.0, min(1.0, sim))))
        }
        hits.sort { $0.similarity > $1.similarity }
        if hits.count > limit {
            return Array(hits.prefix(limit))
        }
        return hits
    }
}

// MARK: - 2. Pluggable Text Embedding Provider (On-Device NaturalLanguage)

public struct EmbeddingResult: Sendable, Equatable {
    public let vector: [Float]
    public let modelName: String

    public init(vector: [Float], modelName: String) {
        self.vector = vector
        self.modelName = modelName
    }
}

public protocol EmbeddingProviding: Sendable {
    var modelName: String { get }
    func embed(text: String) -> [Float]?
    func embedWithModel(text: String) -> EmbeddingResult?
}

public extension EmbeddingProviding {
    func embedWithModel(text: String) -> EmbeddingResult? {
        guard let vec = embed(text: text) else { return nil }
        return EmbeddingResult(vector: vec, modelName: modelName)
    }
}

/// Thread-safe lock-protected cache for `NLEmbedding` instances per `NLLanguage`.
/// Executes vector lookups inside the lock and returns `Sendable` `[Float]?` results.
private final class NLEmbeddingCache: @unchecked Sendable {
    static let shared = NLEmbeddingCache()
    private let lock = OSAllocatedUnfairLock()
    private var sentenceCache: [NLLanguage: NLEmbedding?] = [:]
    private var wordCache: [NLLanguage: NLEmbedding?] = [:]

    func sentenceVector(for text: String, language: NLLanguage) -> [Float]? {
        lock.withLock {
            let embedding: NLEmbedding?
            if let cached = sentenceCache[language] {
                embedding = cached
            } else {
                let loaded = NLEmbedding.sentenceEmbedding(for: language)
                sentenceCache[language] = loaded
                embedding = loaded
            }
            guard let vector = embedding?.vector(for: text), !vector.isEmpty else { return nil }
            return vector.map { Float($0) }
        }
    }

    func meanWordVector(for tokens: [String], language: NLLanguage) -> [Float]? {
        lock.withLock {
            let embedding: NLEmbedding?
            if let cached = wordCache[language] {
                embedding = cached
            } else {
                let loaded = NLEmbedding.wordEmbedding(for: language)
                wordCache[language] = loaded
                embedding = loaded
            }
            guard let embedding else { return nil }
            var accum: [Float] = []
            var count: Float = 0
            for token in tokens {
                if let vec = embedding.vector(for: token) {
                    if accum.isEmpty {
                        accum = vec.map { Float($0) }
                    } else if accum.count == vec.count {
                        for i in 0..<vec.count { accum[i] += Float(vec[i]) }
                    }
                    count += 1
                    if count >= 64 { break }
                }
            }
            guard count > 0, !accum.isEmpty else { return nil }
            var inv = 1.0 / count
            vDSP_vsmul(accum, 1, &inv, &accum, 1, vDSP_Length(accum.count))
            return accum
        }
    }
}

/// Zero-dependency Apple `NLEmbedding` sentence/word embedding provider with language-scoped model names
/// (`apple-nl-sent-<lang>-<dim>` / `apple-nl-word-<lang>-<dim>`) so incompatible embedding spaces are never mixed.
public struct AppleNaturalLanguageEmbeddingProvider: EmbeddingProviding, Sendable {
    public let modelName = "apple-nl-v2"
    private let fallbackDimension = 128

    public init() {}

    /// Returns a model-scoped real `NLEmbedding` vector, or `nil` when the system language asset is unavailable
    /// (avoiding noisy hashed n-gram pollution in semantic vector shards).
    public func embedWithModel(text: String) -> EmbeddingResult? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(trimmed.prefix(1000)))
        let lang = recognizer.dominantLanguage ?? .english

        if let floats = NLEmbeddingCache.shared.sentenceVector(for: String(trimmed.prefix(1000)), language: lang) {
            return EmbeddingResult(
                vector: floats,
                modelName: "apple-nl-sent-\(lang.rawValue)-\(floats.count)"
            )
        }

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = trimmed
        var tokens: [String] = []
        tokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { range, _ in
            tokens.append(String(trimmed[range]).lowercased())
            return tokens.count < 128
        }
        if let floats = NLEmbeddingCache.shared.meanWordVector(for: tokens, language: lang) {
            return EmbeddingResult(
                vector: floats,
                modelName: "apple-nl-word-\(lang.rawValue)-\(floats.count)"
            )
        }

        return nil
    }

    public func embed(text: String) -> [Float]? {
        if let real = embedWithModel(text: text) {
            return real.vector
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return hashedNGramFallback(for: trimmed)
    }

    private func hashedNGramFallback(for text: String) -> [Float] {
        let lower = text.lowercased()
        let scalars = Array(lower.unicodeScalars)
        var bins = [Float](repeating: 0, count: fallbackDimension)
        guard !scalars.isEmpty else { return bins }

        let n = min(3, scalars.count)
        for i in 0...(scalars.count - n) {
            var hash: UInt64 = 14695981039346656037
            for j in 0..<n {
                hash ^= UInt64(scalars[i + j].value)
                hash &*= 1099511628211
            }
            let idx = Int(hash % UInt64(fallbackDimension))
            let sign: Float = ((hash >> 8) & 1) == 0 ? 1.0 : -1.0
            bins[idx] += sign
        }
        return bins
    }
}

// MARK: - 3. On-Device Vision Visual Embedding & Scene Labels

public struct VisualAnalysisResult: Sendable, Equatable {
    public static let modelName = "vision-featureprint-r2"

    public let featureVector: SQ8Vector?
    public let sceneLabels: [String]

    public init(featureVector: SQ8Vector?, sceneLabels: [String]) {
        self.featureVector = featureVector
        self.sceneLabels = sceneLabels
    }

    private static let desktopStopwords: Set<String> = [
        "screenshot", "screen", "monitor", "computer", "display", "text",
        "font", "window", "rectangle", "black", "white", "gray", "grey",
        "document", "page", "graphics", "line", "pattern", "material"
    ]

    /// Runs `VNGenerateImageFeaturePrintRequest` + `VNClassifyImageRequest` on downscaled images
    /// (with 3-tile mean pooling for tall scrolling screenshots) and filters generic desktop stopwords.
    public static func analyze(image: CGImage) -> VisualAnalysisResult {
        autoreleasepool {
            let w = image.width
            let h = image.height
            guard w > 0, h > 0 else {
                return VisualAnalysisResult(featureVector: nil, sceneLabels: [])
            }

            let isTallScrolling = h > 2400 && Double(h) / Double(w) > 2.4
            let sampleImages: [CGImage]
            if isTallScrolling {
                let tileH = min(h, max(w, h / 3))
                let midY = max(0, (h - tileH) / 2)
                let botY = max(0, h - tileH)
                let rects = [
                    CGRect(x: 0, y: 0, width: w, height: tileH),
                    CGRect(x: 0, y: midY, width: w, height: tileH),
                    CGRect(x: 0, y: botY, width: w, height: tileH)
                ]
                sampleImages = rects.compactMap { image.cropping(to: $0) }.map { downscaleIfNeeded($0, maxDimension: 1024) }
            } else {
                sampleImages = [downscaleIfNeeded(image, maxDimension: 1024)]
            }

            var accumVector: [Float] = []
            var vectorCount: Float = 0
            var labelConfidence: [String: Float] = [:]

            for sample in sampleImages {
                let featureRequest = VNGenerateImageFeaturePrintRequest()
                let classifyRequest = VNClassifyImageRequest()
                let handler = VNImageRequestHandler(cgImage: sample, options: [:])
                do {
                    try handler.perform([featureRequest, classifyRequest])
                } catch {
                    continue
                }

                if let obs = featureRequest.results?.first as? VNFeaturePrintObservation,
                   obs.elementType == .float, obs.elementCount > 0 {
                    let count = obs.elementCount
                    var floats = [Float](repeating: 0, count: count)
                    obs.data.withUnsafeBytes { raw in
                        if let base = raw.bindMemory(to: Float.self).baseAddress {
                            floats.withUnsafeMutableBufferPointer { dst in
                                dst.baseAddress?.update(from: base, count: min(count, raw.count / MemoryLayout<Float>.size))
                            }
                        }
                    }
                    // L2-normalize each tile before mean pooling
                    var sumSq: Float = 0
                    vDSP_svesq(floats, 1, &sumSq, vDSP_Length(count))
                    let norm = sqrt(sumSq)
                    if norm > 1e-7 {
                        var inv = 1.0 / norm
                        vDSP_vsmul(floats, 1, &inv, &floats, 1, vDSP_Length(count))
                        if accumVector.isEmpty {
                            accumVector = floats
                            vectorCount = 1
                        } else if accumVector.count == count {
                            vDSP_vadd(accumVector, 1, floats, 1, &accumVector, 1, vDSP_Length(count))
                            vectorCount += 1
                        }
                    }
                }

                for obs in (classifyRequest.results ?? []) where obs.confidence >= 0.45 {
                    let cleaned = obs.identifier.replacingOccurrences(of: "_", with: " ").lowercased()
                    guard !desktopStopwords.contains(cleaned) else { continue }
                    labelConfidence[cleaned] = max(labelConfidence[cleaned] ?? 0, obs.confidence)
                }
            }

            var sq8: SQ8Vector?
            if vectorCount > 0, !accumVector.isEmpty {
                if vectorCount > 1 {
                    var inv = 1.0 / vectorCount
                    vDSP_vsmul(accumVector, 1, &inv, &accumVector, 1, vDSP_Length(accumVector.count))
                }
                sq8 = SQ8Vector.quantize(accumVector)
            }

            let topLabels = labelConfidence
                .sorted { $0.value > $1.value }
                .prefix(6)
                .map(\.key)

            return VisualAnalysisResult(featureVector: sq8, sceneLabels: Array(topLabels))
        }
    }

    private static func downscaleIfNeeded(_ image: CGImage, maxDimension: Int) -> CGImage {
        let maxSide = max(image.width, image.height)
        guard maxSide > maxDimension, maxSide > 0 else { return image }
        let scale = Double(maxDimension) / Double(maxSide)
        let targetW = max(1, Int((Double(image.width) * scale).rounded()))
        let targetH = max(1, Int((Double(image.height) * scale).rounded()))
        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: targetW,
                  height: targetH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? image
    }
}

// MARK: - 4. Weighted Multi-Signal Zero-Latency Auto-Tag Classifier

public struct AutoTagClassifier: Sendable {
    private static let codeSyntaxRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?m)^\s*(?:public |private |internal |export |async )?(?:func|class|struct|enum|protocol|def|const|let|var|import|package|fn|impl)\s+[A-Za-z_][A-Za-z0-9_]*|\b(?:return\s+|=>\s*\{|\{\s*$|\(\)\s*->)"#,
            options: []
        )
    }()

    private static let errorStatusRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?i)\b(?:http(?:/[0-9.]+)?\s+(?:404|500|502|503|504)|status(?:\s*code)?\s*[:=]?\s*(?:404|500|502|503)|(?:404\s+not\s+found|500\s+internal\s+server\s+error|502\s+bad\s+gateway|503\s+service\s+unavailable))\b"#,
            options: []
        )
    }()

    private static let receiptAmountRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?:¥|\$|€|£|USD|CNY|RMB)\s*\d[\d,]*(?:\.\d{2})?"#,
            options: [.caseInsensitive]
        )
    }()

    public static func classify(
        ocrText: String?,
        sourceAppName: String?,
        sourceBundleID: String?,
        visualLabels: [String],
        hasQRCodes: Bool,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> [String] {
        var tags = Set<String>()
        let text = ocrText ?? ""
        let lowerText = text.lowercased()
        let lowerApp = (sourceAppName ?? "").lowercased()
        let lowerBundle = (sourceBundleID ?? "").lowercased()
        let lowerVisual = visualLabels.joined(separator: " ").lowercased()
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)

        // 1. Code / IDE (weighted multi-signal to prevent "first class" / "import tax" false positives)
        let codeApps = ["xcode", "visual studio code", "vscode", "cursor", "windsurf", "intellij", "pycharm", "webstorm", "sublime", "zed", "neovim", "vim", "goland", "clion"]
        var codeScore = 0
        if codeApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) {
            codeScore += 3
        }
        let syntaxMatches = codeSyntaxRegex.numberOfMatches(in: text, options: [], range: fullRange)
        if syntaxMatches >= 2 { codeScore += 3 } else if syntaxMatches == 1 { codeScore += 1 }
        if text.contains("->") || text.contains("::") || text.contains("===") || text.contains("!==") || text.contains("```") {
            codeScore += 2
        }
        if codeScore >= 3 { tags.insert("code") }

        // 2. Terminal / CLI
        let terminalApps = ["terminal", "iterm", "warp", "ghostty", "alacritty", "kitty", "hyper"]
        var termScore = 0
        if terminalApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) {
            termScore += 3
        }
        let cliHints = ["zsh", "bash", "exit code", "xcodebuild", "cargo ", "npm ", "pnpm ", "git commit", "git status", "docker ", "kubectl ", "brew "]
        let cliMatches = cliHints.filter { lowerText.contains($0) }.count
        termScore += cliMatches * 2
        if termScore >= 3 { tags.insert("terminal") }

        // 3. Error / Stacktrace / Crash (guards against bare "404")
        let strongErrorTokens = [
            "fatal error", "traceback (most recent", "stack trace", "segmentation fault",
            "uncaught exception", "unhandled exception", "panic:", "assertion failed",
            "build failed", "error:", "exception in thread", "nullpointerexception",
            "errno", "exit status"
        ]
        var errorScore = 0
        if strongErrorTokens.contains(where: { lowerText.contains($0) }) {
            errorScore += 3
        }
        if errorStatusRegex.firstMatch(in: text, options: [], range: fullRange) != nil {
            errorScore += 3
        }
        if errorScore >= 3 { tags.insert("error") }

        // 4. Chat / Messaging
        let chatApps = ["slack", "wechat", "weixin", "telegram", "discord", "messages", "feishu", "lark", "dingtalk", "whatsapp", "teams", "qq"]
        if chatApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) {
            tags.insert("chat")
        }

        // 5. Browser / Web
        let browserApps = ["safari", "chrome", "arc", "firefox", "edge", "brave", "opera", "dia", "orion"]
        if browserApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) ||
            lowerText.contains("https://") || lowerText.contains("http://") {
            tags.insert("web")
        }

        // 6. Receipt / Invoice / Finance
        let receiptTokens = ["invoice", "receipt", "subtotal", "total due", "order #", "发票", "收据", "合计", "实付款", "订单号", "税额", "报销"]
        var receiptScore = receiptTokens.filter { lowerText.contains($0) }.count * 2
        if receiptAmountRegex.firstMatch(in: text, options: [], range: fullRange) != nil {
            receiptScore += 1
        }
        if receiptScore >= 2 { tags.insert("receipt") }

        // 7. Design / UI
        let designApps = ["figma", "sketch", "framer", "photoshop", "illustrator", "affinity", "pixelmator"]
        if designApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) {
            tags.insert("design")
        }

        // 8. QR Code
        if hasQRCodes { tags.insert("qr") }

        // 9. Long scrolling capture
        if pixelWidth > 0 && (Double(pixelHeight) / Double(pixelWidth) > 2.4 || pixelHeight > 3000) {
            tags.insert("scrolling")
        }

        // 10. Document / PDF / Notes
        let docApps = ["preview", "notion", "obsidian", "bear", "notes", "pages", "word", "pdf", "craft", "typora"]
        if docApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) {
            tags.insert("doc")
        }

        // 11. Chart / Diagram
        if lowerVisual.contains("chart") || lowerVisual.contains("graph") || lowerVisual.contains("diagram") {
            tags.insert("chart")
        }

        // 12. Table / Spreadsheet
        let tableApps = ["excel", "numbers", "sheets", "tableplus", "datagrip", "postico"]
        if tableApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) ||
            (lowerText.contains("|") && lowerText.components(separatedBy: "|").count >= 8) {
            tags.insert("table")
        }

        // 13. Slide / Presentation
        let slideApps = ["keynote", "powerpoint", "slides", "pitch"]
        if slideApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) {
            tags.insert("slide")
        }

        // 14. Meeting / Video Call
        let meetingApps = ["zoom", "meet", "facetime", "webex", "tencent meeting", "腾讯会议"]
        if meetingApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) {
            tags.insert("meeting")
        }

        // 15. Map / Navigation
        let mapApps = ["maps", "地图", "google earth"]
        if mapApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) || lowerVisual.contains("map") {
            tags.insert("map")
        }

        // 16. Email
        let emailApps = ["mail", "outlook", "spark", "mimestream", "airmail", "superhuman"]
        if emailApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) {
            tags.insert("email")
        }

        // 17. System Settings
        let settingsApps = ["system settings", "system preferences", "系统设置", "系统偏好设置"]
        if settingsApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains("systempreferences") }) {
            tags.insert("settings")
        }

        // 18. Photo / Photography
        let photoHints = ["portrait", "landscape", "outdoor", "nature", "animal", "food", "sunset", "beach", "mountain"]
        if photoHints.contains(where: { lowerVisual.contains($0) }) && text.count < 80 {
            tags.insert("photo")
        }

        // 19. Social Media
        let socialHints = ["twitter.com", "x.com/", "weibo.com", "xiaohongshu", "reddit.com", "instagram.com", "threads.net"]
        if socialHints.contains(where: { lowerText.contains($0) }) {
            tags.insert("social")
        }

        // 20. AI / LLM Tools
        let aiApps = ["chatgpt", "claude", "gemini", "perplexity", "poe", "lm studio", "ollama"]
        let aiTextHints = ["chatgpt", "claude", "gemini", "gpt-4", "system prompt", "token usage", "anthropic", "openai"]
        if aiApps.contains(where: { lowerApp.contains($0) || lowerBundle.contains($0) }) ||
            aiTextHints.filter({ lowerText.contains($0) }).count >= 2 {
            tags.insert("ai")
        }

        return tags.sorted()
    }
}

// MARK: - 5. Structured Query Parser & Bilingual Synonym Expansion

public struct SearchQueryParser: Sendable {
    private static let synonyms: [String: [String]] = [
        "报错": ["error", "exception", "failed", "crash"],
        "错误": ["error", "exception", "failed"],
        "崩溃": ["crash", "fatal error", "panic"],
        "发票": ["invoice", "receipt"],
        "收据": ["receipt", "invoice"],
        "报销": ["receipt", "invoice", "发票"],
        "代码": ["code", "func", "class"],
        "终端": ["terminal", "bash", "zsh"],
        "聊天": ["chat", "message"],
        "二维码": ["qr", "qrcode"],
        "表格": ["table", "spreadsheet"],
        "会议": ["meeting", "zoom"],
        "邮件": ["email", "mail"],
        "设置": ["settings", "preferences"],
        "密码": ["password", "token", "secret"],
        "error": ["报错", "错误", "exception"],
        "crash": ["崩溃", "报错", "fatal"],
        "receipt": ["发票", "收据", "invoice"],
        "invoice": ["发票", "收据", "receipt"],
        "code": ["代码"],
        "terminal": ["终端"],
        "meeting": ["会议"],
        "email": ["邮件"]
    ]

    /// State-machine parser supporting quoted phrases, multi-word `app:"Visual Studio Code"`,
    /// negations (`-app:`, `-tag:`, `-type:`, `-has:qr`), date ranges (`after:`, `before:`), and `has:qr`.
    public static func parse(_ rawInput: String, now: Date = Date()) -> LibrarySearchQuery {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return LibrarySearchQuery(rawText: "", textTerms: "")
        }

        let tokens = tokenizeRespectingQuotes(trimmed)

        var favoritesOnly = false
        var sourceAppFilter: String?
        var tagFilter: String?
        var afterDate: Date?
        var beforeDate: Date?
        var includedTags: [String] = []
        var excludedTags: [String] = []
        var excludedApps: [String] = []
        var hasQR: Bool?
        var remainingTerms: [String] = []

        for token in tokens {
            let lower = token.lowercased()

            if lower == "is:fav" || lower == "is:favorite" || lower == "is:starred" {
                favoritesOnly = true
            } else if lower == "has:qr" || lower == "has:qrcode" {
                hasQR = true
            } else if lower == "-has:qr" || lower == "-has:qrcode" {
                hasQR = false
            } else if lower.hasPrefix("-app:") {
                let value = stripOuterQuotes(String(token.dropFirst(5)))
                if !value.isEmpty { excludedApps.append(value) }
            } else if lower.hasPrefix("app:") {
                let value = stripOuterQuotes(String(token.dropFirst(4)))
                if !value.isEmpty { sourceAppFilter = value }
            } else if lower.hasPrefix("-type:") {
                let value = stripOuterQuotes(String(token.dropFirst(6))).lowercased()
                if !value.isEmpty { excludedTags.append(value) }
            } else if lower.hasPrefix("-tag:") {
                let value = stripOuterQuotes(String(token.dropFirst(5))).lowercased()
                if !value.isEmpty { excludedTags.append(value) }
            } else if lower.hasPrefix("type:") {
                let value = stripOuterQuotes(String(token.dropFirst(5))).lowercased()
                if !value.isEmpty {
                    if tagFilter == nil { tagFilter = value } else { includedTags.append(value) }
                }
            } else if lower.hasPrefix("tag:") {
                let value = stripOuterQuotes(String(token.dropFirst(4))).lowercased()
                if !value.isEmpty {
                    if tagFilter == nil { tagFilter = value } else { includedTags.append(value) }
                }
            } else if lower.hasPrefix("after:") {
                let value = stripOuterQuotes(String(lower.dropFirst(6)))
                if let parsedDate = parseRelativeOrAbsoluteDate(value, now: now, isEndOfDay: false) {
                    afterDate = parsedDate
                }
            } else if lower.hasPrefix("before:") {
                let value = stripOuterQuotes(String(lower.dropFirst(7)))
                if let parsedDate = parseRelativeOrAbsoluteDate(value, now: now, isEndOfDay: true) {
                    beforeDate = parsedDate
                }
            } else {
                let cleaned = stripOuterQuotes(token)
                if !cleaned.isEmpty {
                    remainingTerms.append(cleaned)
                }
            }
        }

        return LibrarySearchQuery(
            rawText: trimmed,
            textTerms: remainingTerms.joined(separator: " "),
            favoritesOnly: favoritesOnly,
            sourceAppFilter: sourceAppFilter,
            tagFilter: tagFilter,
            afterDate: afterDate,
            beforeDate: beforeDate,
            includedTags: includedTags,
            excludedTags: excludedTags,
            excludedApps: excludedApps,
            hasQR: hasQR
        )
    }

    public static func expandSynonyms(for textTerms: String) -> [String] {
        let trimmed = textTerms.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let lower = trimmed.lowercased()

        var expanded: [String] = []
        var seen = Set<String>()

        // 1. Word tokenization (handles both Western words and CJK word boundaries)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = lower
        tokenizer.enumerateTokens(in: lower.startIndex..<lower.endIndex) { range, _ in
            let token = String(lower[range])
            if let mapped = synonyms[token] {
                for item in mapped where seen.insert(item).inserted {
                    expanded.append(item)
                }
            }
            return true
        }

        // 2. CJK substring matching (handles unspaced queries like "微信报错日志" or "报销发票")
        for (key, mapped) in synonyms where key.unicodeScalars.contains(where: { $0.value >= 0x2E80 }) {
            if lower.contains(key) {
                for item in mapped where seen.insert(item).inserted {
                    expanded.append(item)
                }
            }
        }

        return expanded
    }

    /// Builds up to `maxVariants` synonym-expanded query variants for secondary FTS5 recall.
    public static func buildSynonymExpandedQueries(for textTerms: String, maxVariants: Int = 3) -> [String] {
        guard maxVariants > 0 else { return [] }
        let synonyms = expandSynonyms(for: textTerms)
        guard !synonyms.isEmpty else { return [] }
        return Array(synonyms.prefix(maxVariants))
    }

    private static func tokenizeRespectingQuotes(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var escapeNext = false

        for ch in input {
            if escapeNext {
                current.append(ch)
                escapeNext = false
                continue
            }
            if ch == "\\" {
                escapeNext = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func stripOuterQuotes(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2 && trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func parseRelativeOrAbsoluteDate(_ spec: String, now: Date, isEndOfDay: Bool) -> Date? {
        let calendar = Calendar.current
        if spec == "today" {
            let start = calendar.startOfDay(for: now)
            return isEndOfDay ? calendar.date(byAdding: .day, value: 1, to: start) : start
        }
        if spec == "yesterday" {
            guard let start = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)) else { return nil }
            return isEndOfDay ? calendar.startOfDay(for: now) : start
        }
        if spec.hasSuffix("d"), let days = Int(spec.dropLast()), days > 0 {
            return calendar.date(byAdding: .day, value: -days, to: now)
        }
        if spec.hasSuffix("w"), let weeks = Int(spec.dropLast()), weeks > 0 {
            return calendar.date(byAdding: .day, value: -(weeks * 7), to: now)
        }
        if spec.hasSuffix("h"), let hours = Int(spec.dropLast()), hours > 0 {
            return calendar.date(byAdding: .hour, value: -hours, to: now)
        }
        // Parse YYYY-MM-DD in local timezone via Calendar.current
        let parts = spec.split(separator: "-")
        if parts.count == 3,
           let y = Int(parts[0]),
           let m = Int(parts[1]),
           let d = Int(parts[2]) {
            var comps = DateComponents()
            comps.year = y
            comps.month = m
            comps.day = d
            comps.hour = isEndOfDay ? 23 : 0
            comps.minute = isEndOfDay ? 59 : 0
            comps.second = isEndOfDay ? 59 : 0
            return calendar.date(from: comps)
        }
        return nil
    }
}

// MARK: - 6. Reciprocal Rank Fusion (RRF) Hybrid Ranker

public struct HybridRanker: Sendable {
    public struct RankedCandidate: Sendable, Equatable {
        public let filePath: String
        public let score: Double
        public let snippet: String?

        public init(filePath: String, score: Double, snippet: String?) {
            self.filePath = filePath
            self.score = score
            self.snippet = snippet
        }
    }

    /// Merges lexical FTS hits and semantic vector hits via pure-rank RRF (`k = 60`),
    /// then applies multiplicative recency and favorite micro-boosts.
    public static func rank(
        lexicalHits: [(filePath: String, bm25Score: Double, snippet: String?)],
        semanticHits: [(filePath: String, similarity: Float)],
        capturedDates: [String: Date],
        favorites: Set<String>,
        now: Date = Date()
    ) -> [RankedCandidate] {
        let k = 60.0
        var scores: [String: Double] = [:]
        var snippets: [String: String] = [:]

        for (rankIdx, hit) in lexicalHits.enumerated() {
            let rrf = 1.0 / (k + Double(rankIdx + 1))
            scores[hit.filePath, default: 0] += rrf * 1.35
            if let snippet = hit.snippet, !snippet.isEmpty {
                snippets[hit.filePath] = snippet
            }
        }

        for (rankIdx, hit) in semanticHits.enumerated() {
            guard hit.similarity > 0.25 else { continue }
            let rrf = 1.0 / (k + Double(rankIdx + 1))
            scores[hit.filePath, default: 0] += rrf * 1.0
        }

        // Multiplicative recency & favorite micro-boosts (scale-consistent with RRF)
        for path in Array(scores.keys) {
            var multiplier = 1.0
            if let date = capturedDates[path] {
                let ageDays = max(0, now.timeIntervalSince(date) / 86_400.0)
                multiplier += 0.12 * exp(-ageDays / 30.0)
            }
            if favorites.contains(path) {
                multiplier *= 1.08
            }
            scores[path, default: 0] *= multiplier
        }

        return scores
            .map { RankedCandidate(filePath: $0.key, score: $0.value, snippet: snippets[$0.key]) }
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.filePath < $1.filePath
            }
    }
}
