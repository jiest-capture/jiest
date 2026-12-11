import CoreGraphics
import Foundation
import Vision

/// High-precision sensitive entity scanner combining Apple Vision substring-level bounding boxes
/// (`VNRecognizedText.boundingBox(for:)`) and `VNDetectFaceRectanglesRequest` for one-click Auto-Redaction.
enum SensitiveEntityScanner {
    private struct CompiledRule {
        let kind: SensitiveEntityKind
        let regex: NSRegularExpression
        let requiresLuhn: Bool
    }

    private static let compiledRules: [CompiledRule] = {
        let specs: [(SensitiveEntityKind, String, Bool)] = [
            // JWT tokens (3 dot-separated base64url segments starting with eyJ)
            (.jwt, #"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#, false),
            // High-confidence API keys / secrets / Bearer tokens
            (.apiKey, #"\b(?:AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9_]{24,}|sk-[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{16,}|(?:sk|pk)_(?:live|test)_[A-Za-z0-9]{16,}|AIza[0-9A-Za-z_-]{30,})\b"#, false),
            (.apiKey, #"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{16,}"#, false),
            // Email addresses
            (.email, #"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b"#, false),
            // IPv4 addresses
            (.ipv4, #"\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\b"#, false),
            // IPv6 addresses (standard multi-group form)
            (.ipv6, #"\b(?:[0-9A-Fa-f]{1,4}:){3,7}[0-9A-Fa-f]{1,4}\b"#, false),
            // 18-digit Mainland China Resident ID
            (.idCard, #"\b[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx]\b"#, false),
            // Credit / debit card numbers (validated via Luhn checksum)
            (.creditCard, #"\b(?:\d[ -]*?){13,19}\b"#, true),
            // Phone numbers (CN mobile + international E.164 / US / HK formats)
            (.phone, #"(?<!\d)(?:\+?86[- ]?)?1[3-9]\d{9}(?!\d)"#, false),
            (.phone, #"(?<!\d)(?:\+\d{1,3}[-.\s]?)?(?:\(\d{2,4}\)|\d{3})[-.\s]\d{3,4}[-.\s]\d{4}(?!\d)"#, false),
        ]

        return specs.compactMap { kind, pattern, luhn in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
                return nil
            }
            return CompiledRule(kind: kind, regex: regex, requiresLuhn: luhn)
        }
    }()

    static func scan(
        in image: CGImage,
        config: AutoRedactionConfig,
        primaryLanguage: String
    ) throws -> [SensitiveRegion] {
        guard !config.enabledKinds.isEmpty, image.width > 0, image.height > 0 else {
            return []
        }

        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        let wantFaces = config.enabledKinds.contains(.face)
        let textKinds = config.enabledKinds.subtracting([.face])

        var requests: [VNRequest] = []
        var textRequest: VNRecognizeTextRequest?
        var faceRequest: VNDetectFaceRectanglesRequest?

        if !textKinds.isEmpty {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false // Preserve exact tokens, keys, IPs, and digits
            let trimmed = primaryLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == "auto" {
                req.automaticallyDetectsLanguage = true
            } else {
                var langs = [trimmed]
                if trimmed.lowercased() != "en-us" {
                    langs.append("en-US")
                }
                req.recognitionLanguages = langs
            }
            textRequest = req
            requests.append(req)
        }

        if wantFaces {
            let req = VNDetectFaceRectanglesRequest()
            faceRequest = req
            requests.append(req)
        }

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        do {
            try handler.perform(requests)
        } catch {
            throw JiestError.ocrFailed(error.localizedDescription)
        }

        var results: [SensitiveRegion] = []

        // 1. Substring-precise text entity hits
        if let observations = textRequest?.results {
            let activeRules = compiledRules.filter { textKinds.contains($0.kind) }
            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let text = candidate.string
                guard !text.isEmpty else { continue }
                let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)

                for rule in activeRules {
                    let matches = rule.regex.matches(in: text, options: [], range: nsRange)
                    for match in matches {
                        guard let swiftRange = Range(match.range, in: text) else { continue }
                        let matchedString = String(text[swiftRange])

                        if rule.requiresLuhn && !passesLuhnCheck(matchedString) {
                            continue
                        }

                        // Compute substring-precise normalized bounding box when Vision provides it;
                        // fall back to full observation box if unavailable.
                        let normBox: CGRect
                        if let subBox = try? candidate.boundingBox(for: swiftRange) {
                            normBox = subBox.boundingBox
                        } else {
                            normBox = observation.boundingBox
                        }

                        let pixelBox = CGRect(
                            x: normBox.minX * imageWidth,
                            y: (1.0 - normBox.maxY) * imageHeight,
                            width: normBox.width * imageWidth,
                            height: normBox.height * imageHeight
                        ).insetBy(dx: -3.0, dy: -2.0)
                            .intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))

                        guard pixelBox.width >= 4, pixelBox.height >= 4 else { continue }

                        results.append(
                            SensitiveRegion(
                                kind: rule.kind,
                                imageBoundingBox: pixelBox.integral,
                                matchedPreview: maskPreview(matchedString),
                                confidence: candidate.confidence
                            )
                        )
                    }
                }
            }
        }

        // 2. Face detections (with slight padding around chin/forehead)
        if let faces = faceRequest?.results {
            for face in faces {
                let vb = face.boundingBox
                let rawBox = CGRect(
                    x: vb.minX * imageWidth,
                    y: (1.0 - vb.maxY) * imageHeight,
                    width: vb.width * imageWidth,
                    height: vb.height * imageHeight
                )
                let padX = rawBox.width * 0.08
                let padY = rawBox.height * 0.08
                let padded = rawBox.insetBy(dx: -padX, dy: -padY)
                    .intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
                guard padded.width >= 8, padded.height >= 8 else { continue }
                results.append(
                    SensitiveRegion(
                        kind: .face,
                        imageBoundingBox: padded.integral,
                        matchedPreview: nil,
                        confidence: face.confidence
                    )
                )
            }
        }

        return deduplicate(results)
    }

    // MARK: - Helpers

    /// Pure-Swift regex scanner for unit testing & text-only validation.
    static func matchTextEntities(in text: String, enabledKinds: Set<SensitiveEntityKind>) -> [(kind: SensitiveEntityKind, match: String)] {
        let activeRules = compiledRules.filter { enabledKinds.contains($0.kind) }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var hits: [(SensitiveEntityKind, String)] = []
        for rule in activeRules {
            for match in rule.regex.matches(in: text, options: [], range: nsRange) {
                guard let range = Range(match.range, in: text) else { continue }
                let str = String(text[range])
                if rule.requiresLuhn && !passesLuhnCheck(str) { continue }
                hits.append((rule.kind, str))
            }
        }
        return hits
    }

    static func passesLuhnCheck(_ raw: String) -> Bool {
        let digits = raw.compactMap(\.wholeNumberValue)
        guard (13...19).contains(digits.count) else { return false }
        var sum = 0
        let parity = digits.count % 2
        for (idx, digit) in digits.enumerated() {
            var d = digit
            if idx % 2 == parity {
                d *= 2
                if d > 9 { d -= 9 }
            }
            sum += d
        }
        return sum % 10 == 0
    }

    private static func maskPreview(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 6 else { return "••••" }
        let prefix = trimmed.prefix(3)
        let suffix = trimmed.suffix(2)
        return "\(prefix)•••\(suffix)"
    }

    private static func deduplicate(_ regions: [SensitiveRegion]) -> [SensitiveRegion] {
        var kept: [SensitiveRegion] = []
        for candidate in regions {
            let overlapsExisting = kept.contains { existing in
                let inter = existing.imageBoundingBox.intersection(candidate.imageBoundingBox)
                guard !inter.isNull && !inter.isEmpty else { return false }
                let interArea = inter.width * inter.height
                let candArea = max(1, candidate.imageBoundingBox.width * candidate.imageBoundingBox.height)
                return (interArea / candArea) > 0.72
            }
            if !overlapsExisting {
                kept.append(candidate)
            }
        }
        return kept
    }
}
