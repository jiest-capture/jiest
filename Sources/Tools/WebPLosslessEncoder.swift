import CoreGraphics
import Foundation

/// Pure-Swift RFC 9649 WebP Lossless (`VP8X` + `VP8L` + `EXIF`) encoder (`Sendable`, zero external dependencies).
///
/// Apple's `ImageIO` decodes WebP natively via `CGImageSource` on macOS 14+, but does not ship a `CGImageDestination`
/// WebP encoder. This encoder produces 100% spec-compliant lossless WebP files with:
/// - Full sRGB 8-bit lossless fidelity and optional alpha channel preservation
/// - Horizontal RLE backward references (`VP8L` distance code 1) + length-limited canonical Huffman coding
/// - Embedded `VP8X` + `EXIF` TIFF DPI metadata (`144 DPI` Retina / `72 DPI` 1×) readable by `CGImageSource`
enum WebPLosslessEncoder {
    private static let maxDimension = 16_384
    private static let codeLengthOrder: [Int] = [
        17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    ]

    private struct BitWriter {
        private(set) var bytes: [UInt8] = []
        private var buffer: UInt64 = 0
        private var bitCount: Int = 0

        init(capacity: Int = 4096) {
            bytes.reserveCapacity(capacity)
        }

        mutating func write(_ value: UInt32, bits: Int) {
            guard bits > 0 else { return }
            buffer |= UInt64(value) << bitCount
            bitCount += bits
            while bitCount >= 8 {
                bytes.append(UInt8(buffer & 0xFF))
                buffer >>= 8
                bitCount -= 8
            }
        }

        mutating func finish() -> [UInt8] {
            if bitCount > 0 {
                bytes.append(UInt8(buffer & 0xFF))
                buffer = 0
                bitCount = 0
            }
            return bytes
        }
    }

    private enum Token {
        case literal(r: UInt8, g: UInt8, b: UInt8, a: UInt8)
        case runLeft(length: Int) // VP8L backward copy from distance=1 (distSymbol=1)
    }

    private struct PrefixTable {
        let codes: [UInt32]
        let lengths: [Int]
    }

    static func encode(_ image: CGImage, dpi: Double) throws -> Data {
        let width = image.width
        let height = image.height
        guard width >= 1, height >= 1, width <= maxDimension, height <= maxDimension else {
            throw JiestError.imageEncodingFailed(
                "WebP dimensions \(width)×\(height) exceed supported 1...\(maxDimension) range."
            )
        }

        guard let buf = ToolsPixelBuffer(cgImage: image) else {
            throw JiestError.imageEncodingFailed("Could not extract sRGB pixel buffer for WebP encoding.")
        }

        let pixelCount = width * height
        var straightPixels = [ToolsRGBA8Pixel]()
        straightPixels.reserveCapacity(pixelCount)
        var alphaIsUsed = false

        let rawBytes = buf.bytes
        var byteIdx = 0
        let totalBytes = rawBytes.count
        while byteIdx < totalBytes {
            let p = ToolsRGBA8Pixel(
                r: rawBytes[byteIdx],
                g: rawBytes[byteIdx + 1],
                b: rawBytes[byteIdx + 2],
                a: rawBytes[byteIdx + 3]
            ).unpremultiplied
            if p.a < 255 { alphaIsUsed = true }
            straightPixels.append(p)
            byteIdx += 4
        }

        // Tokenize pixels with fast horizontal RLE backward copies (distance = 1 -> VP8L distSymbol = 1).
        var tokens: [Token] = []
        tokens.reserveCapacity(pixelCount / 2 + 16)

        var gFreq = [Int](repeating: 0, count: 280)
        var rFreq = [Int](repeating: 0, count: 256)
        var bFreq = [Int](repeating: 0, count: 256)
        var aFreq = [Int](repeating: 0, count: 256)
        var usesBackRef = false

        var i = 0
        while i < pixelCount {
            let current = straightPixels[i]
            if i > 0 && straightPixels[i - 1] == current {
                var runLen = 1
                let maxRun = min(4096, pixelCount - i)
                while runLen < maxRun && straightPixels[i + runLen] == current {
                    runLen += 1
                }
                if runLen >= 3 {
                    let (lenCode, _, _) = encodeLengthPrefix(runLen)
                    gFreq[256 + lenCode] += 1
                    usesBackRef = true
                    tokens.append(.runLeft(length: runLen))
                    i += runLen
                    continue
                }
            }
            gFreq[Int(current.g)] += 1
            rFreq[Int(current.r)] += 1
            bFreq[Int(current.b)] += 1
            aFreq[Int(current.a)] += 1
            tokens.append(.literal(r: current.r, g: current.g, b: current.b, a: current.a))
            i += 1
        }

        // Write VP8L bitstream.
        var bw = BitWriter(capacity: max(256, tokens.count * 2))
        bw.write(0x2F, bits: 8)
        bw.write(UInt32(width - 1), bits: 14)
        bw.write(UInt32(height - 1), bits: 14)
        bw.write(alphaIsUsed ? 1 : 0, bits: 1)
        bw.write(0, bits: 3) // version = 0
        bw.write(0, bits: 1) // no transforms
        bw.write(0, bits: 1) // no color cache
        bw.write(0, bits: 1) // single meta prefix code group

        let gTable = writePrefixCode(frequencies: gFreq, alphabetSize: 280, bw: &bw)
        let rTable = writePrefixCode(frequencies: rFreq, alphabetSize: 256, bw: &bw)
        let bTable = writePrefixCode(frequencies: bFreq, alphabetSize: 256, bw: &bw)
        let aTable = writePrefixCode(frequencies: aFreq, alphabetSize: 256, bw: &bw)

        // Distance prefix code: either unused (single symbol 0) or single symbol 1 (dist=1 left pixel, 0 bits per run!).
        var dFreq = [Int](repeating: 0, count: 40)
        dFreq[usesBackRef ? 1 : 0] = 1
        _ = writePrefixCode(frequencies: dFreq, alphabetSize: 40, bw: &bw)

        // Emit compressed pixel/RLE tokens.
        for token in tokens {
            switch token {
            case .literal(let r, let g, let b, let a):
                let gi = Int(g), ri = Int(r), bi = Int(b), ai = Int(a)
                bw.write(gTable.codes[gi], bits: gTable.lengths[gi])
                bw.write(rTable.codes[ri], bits: rTable.lengths[ri])
                bw.write(bTable.codes[bi], bits: bTable.lengths[bi])
                bw.write(aTable.codes[ai], bits: aTable.lengths[ai])
            case .runLeft(let length):
                let (lenCode, extraBits, extraValue) = encodeLengthPrefix(length)
                let sym = 256 + lenCode
                bw.write(gTable.codes[sym], bits: gTable.lengths[sym])
                bw.write(extraValue, bits: extraBits)
                // Distance symbol 1 is the sole symbol in dTable -> 0 codeword bits + 0 extra bits!
            }
        }

        let vp8lPayload = bw.finish()
        return buildRIFFContainer(
            vp8lPayload: vp8lPayload,
            width: width,
            height: height,
            alphaIsUsed: alphaIsUsed,
            dpi: dpi
        )
    }

    // MARK: - RIFF / VP8X / EXIF Container Assembly

    private static func buildRIFFContainer(
        vp8lPayload: [UInt8],
        width: Int,
        height: Int,
        alphaIsUsed: Bool,
        dpi: Double
    ) -> Data {
        let dpiInt = UInt32(max(1, min(65_535, Int(dpi.rounded()))))
        let exifPayload = makeTIFFExifDPI(dpi: dpiInt)

        var vp8xFlags: UInt8 = 0x08 // EXIF chunk present
        if alphaIsUsed { vp8xFlags |= 0x10 } // Alpha present

        let cw = UInt32(width - 1)
        let ch = UInt32(height - 1)
        let vp8xPayload: [UInt8] = [
            vp8xFlags, 0, 0, 0,
            UInt8(cw & 0xFF), UInt8((cw >> 8) & 0xFF), UInt8((cw >> 16) & 0xFF),
            UInt8(ch & 0xFF), UInt8((ch >> 8) & 0xFF), UInt8((ch >> 16) & 0xFF)
        ]

        var body: [UInt8] = []
        body.reserveCapacity(4 + 18 + 8 + vp8lPayload.count + 1 + 8 + exifPayload.count)
        body.append(contentsOf: [0x57, 0x45, 0x42, 0x50]) // "WEBP"
        appendChunk(fourCC: [0x56, 0x50, 0x38, 0x58], payload: vp8xPayload, to: &body) // "VP8X"
        appendChunk(fourCC: [0x56, 0x50, 0x38, 0x4C], payload: vp8lPayload, to: &body) // "VP8L"
        appendChunk(fourCC: [0x45, 0x58, 0x49, 0x46], payload: exifPayload, to: &body) // "EXIF"

        var riff: [UInt8] = []
        riff.reserveCapacity(8 + body.count)
        riff.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendUInt32LE(UInt32(body.count), to: &riff)
        riff.append(contentsOf: body)
        return Data(riff)
    }

    private static func appendChunk(fourCC: [UInt8], payload: [UInt8], to out: inout [UInt8]) {
        out.append(contentsOf: fourCC)
        appendUInt32LE(UInt32(payload.count), to: &out)
        out.append(contentsOf: payload)
        if payload.count % 2 == 1 {
            out.append(0)
        }
    }

    private static func appendUInt16LE(_ value: UInt16, to out: inout [UInt8]) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendUInt32LE(_ value: UInt32, to out: inout [UInt8]) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 24) & 0xFF))
    }

    /// Minimal little-endian TIFF block declaring XResolution, YResolution, and ResolutionUnit = inches (2).
    private static func makeTIFFExifDPI(dpi: UInt32) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(66)
        out.append(contentsOf: [0x49, 0x49]) // "II" little-endian
        appendUInt16LE(42, to: &out)
        appendUInt32LE(8, to: &out)          // IFD0 offset
        appendUInt16LE(3, to: &out)          // 3 IFD entries
        // 0x011A XResolution (RATIONAL = 5, count = 1, offset = 50)
        appendUInt16LE(0x011A, to: &out); appendUInt16LE(5, to: &out); appendUInt32LE(1, to: &out); appendUInt32LE(50, to: &out)
        // 0x011B YResolution (RATIONAL = 5, count = 1, offset = 58)
        appendUInt16LE(0x011B, to: &out); appendUInt16LE(5, to: &out); appendUInt32LE(1, to: &out); appendUInt32LE(58, to: &out)
        // 0x0128 ResolutionUnit (SHORT = 3, count = 1, inline value = 2 inches)
        appendUInt16LE(0x0128, to: &out); appendUInt16LE(3, to: &out); appendUInt32LE(1, to: &out); appendUInt16LE(2, to: &out); appendUInt16LE(0, to: &out)
        appendUInt32LE(0, to: &out)          // Next IFD offset = 0
        appendUInt32LE(dpi, to: &out); appendUInt32LE(1, to: &out)
        appendUInt32LE(dpi, to: &out); appendUInt32LE(1, to: &out)
        return out
    }

    // MARK: - VP8L Length Prefix Encoding (RFC 9649 §3.4.1)

    private static func encodeLengthPrefix(_ length: Int) -> (code: Int, extraBits: Int, extraValue: UInt32) {
        if length <= 4 {
            return (length - 1, 0, 0)
        }
        let val = length - 1
        let highestBit = Int.bitWidth - 1 - val.leadingZeroBitCount
        let extraBits = highestBit - 1
        let secondBit = (val >> extraBits) & 1
        let code = 2 * highestBit + secondBit
        let offset = (2 + secondBit) << extraBits
        let extraValue = UInt32(val - offset)
        return (code, extraBits, extraValue)
    }

    // MARK: - Canonical Prefix Code Writing (Simple & Normal Codes)

    private static func writePrefixCode(
        frequencies: [Int],
        alphabetSize: Int,
        bw: inout BitWriter
    ) -> PrefixTable {
        var activeSymbols: [Int] = []
        activeSymbols.reserveCapacity(alphabetSize)
        for s in 0..<alphabetSize where frequencies[s] > 0 {
            activeSymbols.append(s)
        }

        // Simple code path: 0, 1, or 2 active symbols (all symbols must fit in 0...255 for VP8L simple codes).
        if activeSymbols.isEmpty {
            bw.write(1, bits: 1) // simple code
            bw.write(0, bits: 1) // 1 symbol
            bw.write(0, bits: 1) // 1-bit symbol
            bw.write(0, bits: 1) // symbol 0
            return PrefixTable(
                codes: [UInt32](repeating: 0, count: alphabetSize),
                lengths: [Int](repeating: 0, count: alphabetSize)
            )
        }

        if activeSymbols.count == 1 && activeSymbols[0] < 256 {
            let s0 = activeSymbols[0]
            bw.write(1, bits: 1) // simple code
            bw.write(0, bits: 1) // 1 symbol
            if s0 <= 1 {
                bw.write(0, bits: 1)
                bw.write(UInt32(s0), bits: 1)
            } else {
                bw.write(1, bits: 1)
                bw.write(UInt32(s0), bits: 8)
            }
            return PrefixTable(
                codes: [UInt32](repeating: 0, count: alphabetSize),
                lengths: [Int](repeating: 0, count: alphabetSize)
            )
        }

        if activeSymbols.count == 2 && activeSymbols[0] < 256 && activeSymbols[1] < 256 {
            let s0 = activeSymbols[0]
            let s1 = activeSymbols[1]
            bw.write(1, bits: 1) // simple code
            bw.write(1, bits: 1) // 2 symbols
            if s0 <= 1 {
                bw.write(0, bits: 1)
                bw.write(UInt32(s0), bits: 1)
            } else {
                bw.write(1, bits: 1)
                bw.write(UInt32(s0), bits: 8)
            }
            bw.write(UInt32(s1), bits: 8)
            var codes = [UInt32](repeating: 0, count: alphabetSize)
            var lengths = [Int](repeating: 0, count: alphabetSize)
            codes[s0] = 0; lengths[s0] = 1
            codes[s1] = 1; lengths[s1] = 1
            return PrefixTable(codes: codes, lengths: lengths)
        }

        // Normal prefix code path.
        var lengths = buildLimitedHuffmanLengths(frequencies: frequencies, maxBits: 15)
        // Edge case: if activeSymbols.count == 1 with symbol >= 256, VP8L normal code needs length 1 for that symbol.
        if activeSymbols.count == 1 {
            lengths[activeSymbols[0]] = 1
        }
        let codes = buildCanonicalCodes(lengths: lengths)

        // RLE-encode `lengths` into code-length symbols (0...18).
        struct CLEntry {
            let sym: Int
            let extraBits: Int
            let extraVal: UInt32
        }

        var rle: [CLEntry] = []
        rle.reserveCapacity(alphabetSize)
        var prevNonZeroLen = 8
        var idx = 0
        while idx < alphabetSize {
            let cur = lengths[idx]
            var run = 1
            while idx + run < alphabetSize && lengths[idx + run] == cur {
                run += 1
            }

            if cur == 0 {
                var rem = run
                while rem > 0 {
                    if rem >= 11 {
                        let take = min(138, rem)
                        rle.append(CLEntry(sym: 18, extraBits: 7, extraVal: UInt32(take - 11)))
                        rem -= take
                    } else if rem >= 3 {
                        let take = min(10, rem)
                        rle.append(CLEntry(sym: 17, extraBits: 3, extraVal: UInt32(take - 3)))
                        rem -= take
                    } else {
                        rle.append(CLEntry(sym: 0, extraBits: 0, extraVal: 0))
                        rem -= 1
                    }
                }
            } else {
                var rem = run
                if cur != prevNonZeroLen {
                    rle.append(CLEntry(sym: cur, extraBits: 0, extraVal: 0))
                    prevNonZeroLen = cur
                    rem -= 1
                }
                while rem > 0 {
                    if rem >= 3 {
                        let take = min(6, rem)
                        rle.append(CLEntry(sym: 16, extraBits: 2, extraVal: UInt32(take - 3)))
                        rem -= take
                    } else {
                        rle.append(CLEntry(sym: cur, extraBits: 0, extraVal: 0))
                        rem -= 1
                    }
                }
            }
            idx += run
        }

        var clFreq = [Int](repeating: 0, count: 19)
        for entry in rle { clFreq[entry.sym] += 1 }

        let activeCLCount = clFreq.filter { $0 > 0 }.count
        var clLengths = buildLimitedHuffmanLengths(frequencies: clFreq, maxBits: 7)
        if activeCLCount == 1, let sole = clFreq.firstIndex(where: { $0 > 0 }) {
            clLengths[sole] = 1
        }
        let clCodes = buildCanonicalCodes(lengths: clLengths)

        var lastOrderIdx = 3
        for orderIdx in stride(from: codeLengthOrder.count - 1, through: 4, by: -1) {
            if clLengths[codeLengthOrder[orderIdx]] > 0 {
                lastOrderIdx = orderIdx
                break
            }
        }
        let numCodeLengths = lastOrderIdx + 1

        bw.write(0, bits: 1) // normal code
        bw.write(UInt32(numCodeLengths - 4), bits: 4)
        for orderIdx in 0..<numCodeLengths {
            bw.write(UInt32(clLengths[codeLengthOrder[orderIdx]]), bits: 3)
        }
        bw.write(0, bits: 1) // use_max_symbol = 0 (full alphabet)

        // Note: per RFC 9649 / libwebp, a 1-symbol code-length tree consumes 0 bits per entry.
        for entry in rle {
            if activeCLCount > 1 {
                bw.write(clCodes[entry.sym], bits: clLengths[entry.sym])
            }
            if entry.extraBits > 0 {
                bw.write(entry.extraVal, bits: entry.extraBits)
            }
        }

        // If the primary tree has only 1 active symbol, its effective codeword length in VP8L is 0 bits.
        var effectiveLengths = lengths
        if activeSymbols.count == 1 {
            effectiveLengths[activeSymbols[0]] = 0
        }
        return PrefixTable(codes: codes, lengths: effectiveLengths)
    }

    // MARK: - Length-Limited Canonical Huffman Construction

    private static func buildLimitedHuffmanLengths(frequencies: [Int], maxBits: Int) -> [Int] {
        let count = frequencies.count
        var lengths = [Int](repeating: 0, count: count)

        struct Node {
            var weight: Int
            var left: Int
            var right: Int
            var symbol: Int
        }

        var nodes: [Node] = []
        nodes.reserveCapacity(count * 2)
        var activeIndices: [Int] = []
        activeIndices.reserveCapacity(count)

        for sym in 0..<count where frequencies[sym] > 0 {
            let idx = nodes.count
            nodes.append(Node(weight: frequencies[sym], left: -1, right: -1, symbol: sym))
            activeIndices.append(idx)
        }

        if activeIndices.count <= 1 {
            return lengths
        }
        if activeIndices.count == 2 {
            lengths[nodes[activeIndices[0]].symbol] = 1
            lengths[nodes[activeIndices[1]].symbol] = 1
            return lengths
        }

        // Build standard Huffman tree (alphabet size <= 280).
        while activeIndices.count > 1 {
            // Find two smallest-weight nodes.
            var min1Pos = 0
            for p in 1..<activeIndices.count {
                if nodes[activeIndices[p]].weight < nodes[activeIndices[min1Pos]].weight {
                    min1Pos = p
                }
            }
            let n1 = activeIndices.remove(at: min1Pos)

            var min2Pos = 0
            for p in 1..<activeIndices.count {
                if nodes[activeIndices[p]].weight < nodes[activeIndices[min2Pos]].weight {
                    min2Pos = p
                }
            }
            let n2 = activeIndices.remove(at: min2Pos)

            let parentIdx = nodes.count
            nodes.append(Node(weight: nodes[n1].weight + nodes[n2].weight, left: n1, right: n2, symbol: -1))
            activeIndices.append(parentIdx)
        }

        // Compute leaf depths via iterative stack traversal.
        var stack: [(nodeIdx: Int, depth: Int)] = [(activeIndices[0], 0)]
        var maxDepth = 0
        while let top = stack.popLast() {
            let node = nodes[top.nodeIdx]
            if node.symbol >= 0 {
                lengths[node.symbol] = top.depth
                if top.depth > maxDepth { maxDepth = top.depth }
            } else {
                stack.append((node.left, top.depth + 1))
                stack.append((node.right, top.depth + 1))
            }
        }

        guard maxDepth > maxBits else {
            return lengths
        }

        // Enforce maxBits length limit while maintaining exact Kraft equality ∑ 2^(maxBits - L_i) == 2^maxBits.
        let targetKraft = 1 << maxBits
        var activeSyms: [Int] = []
        activeSyms.reserveCapacity(count)
        var kraft = 0
        for s in 0..<count where lengths[s] > 0 {
            if lengths[s] > maxBits { lengths[s] = maxBits }
            activeSyms.append(s)
            kraft += 1 << (maxBits - lengths[s])
        }

        // Pass 1: Lengthen longest eligible codes (< maxBits) until kraft <= targetKraft.
        while kraft > targetKraft {
            var bestSym = -1
            var bestLen = -1
            var bestFreq = Int.max
            for s in activeSyms {
                let l = lengths[s]
                if l < maxBits {
                    if l > bestLen || (l == bestLen && frequencies[s] < bestFreq) {
                        bestLen = l
                        bestFreq = frequencies[s]
                        bestSym = s
                    }
                }
            }
            guard bestSym >= 0 else { break }
            lengths[bestSym] += 1
            kraft -= 1 << (maxBits - lengths[bestSym])
        }

        // Pass 2: If Pass 1 dipped slightly below targetKraft, shorten highest-frequency codes to reach exact Kraft sum.
        if kraft < targetKraft {
            let byFreqDesc = activeSyms.sorted { frequencies[$0] > frequencies[$1] }
            while kraft < targetKraft {
                var shortened = false
                for s in byFreqDesc {
                    let l = lengths[s]
                    guard l > 1 else { continue }
                    let delta = 1 << (maxBits - l)
                    if kraft + delta <= targetKraft {
                        lengths[s] = l - 1
                        kraft += delta
                        shortened = true
                        break
                    }
                }
                if !shortened { break }
            }
        }

        return lengths
    }

    private static func buildCanonicalCodes(lengths: [Int]) -> [UInt32] {
        let maxLen = lengths.max() ?? 0
        guard maxLen > 0 else { return [UInt32](repeating: 0, count: lengths.count) }

        var blCount = [Int](repeating: 0, count: maxLen + 1)
        for l in lengths where l > 0 { blCount[l] += 1 }

        var nextCode = [UInt32](repeating: 0, count: maxLen + 1)
        var code: UInt32 = 0
        for bits in 1...maxLen {
            code = (code + UInt32(blCount[bits - 1])) << 1
            nextCode[bits] = code
        }

        var codes = [UInt32](repeating: 0, count: lengths.count)
        for sym in 0..<lengths.count {
            let len = lengths[sym]
            if len > 0 {
                codes[sym] = reverseBits(nextCode[len], length: len)
                nextCode[len] += 1
            }
        }
        return codes
    }

    private static func reverseBits(_ code: UInt32, length: Int) -> UInt32 {
        var x = code
        var out: UInt32 = 0
        for _ in 0..<length {
            out = (out << 1) | (x & 1)
            x >>= 1
        }
        return out
    }
}
