import CoreGraphics
import Foundation

/// Privacy & redaction gateway protecting SQLite OCR index, Spotlight metadata, and editable sidecars
/// from leaking secrets, credentials, financial data, or redacted pixels.
public struct OCRRedactionGateway: Sendable {
    public struct SanitizedOCRResult: Sendable, Equatable {
        public let displayText: String
        public let searchableText: String
        public let hadSensitiveContent: Bool
        public let redactedCount: Int
        public let shouldSkipEntirely: Bool

        public init(
            displayText: String,
            searchableText: String,
            hadSensitiveContent: Bool,
            redactedCount: Int,
            shouldSkipEntirely: Bool
        ) {
            self.displayText = displayText
            self.searchableText = searchableText
            self.hadSensitiveContent = hadSensitiveContent
            self.redactedCount = redactedCount
            self.shouldSkipEntirely = shouldSkipEntirely
        }
    }

    /// Default privacy-sensitive bundle IDs (password managers, keychains, crypto wallets, banking/auth).
    public static let defaultExcludedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "org.keepassxc.keepassxc",
        "com.dashlane.dashlane",
        "com.lastpass.lastpass",
        "com.authy.desktop",
        "com.ledger.live",
        "io.metamask.desktop",
        "com.apple.systempreferences"
    ]

    private struct CompiledRule: Sendable {
        let name: String
        let regex: NSRegularExpression
        let replacement: String
        let validator: (@Sendable (String) -> Bool)?

        init(
            name: String,
            regex: NSRegularExpression,
            replacement: String,
            validator: (@Sendable (String) -> Bool)? = nil
        ) {
            self.name = name
            self.regex = regex
            self.replacement = replacement
            self.validator = validator
        }

        init(
            name: String,
            pattern: String,
            replacement: String,
            options: NSRegularExpression.Options = [],
            validator: (@Sendable (String) -> Bool)? = nil
        ) {
            self.name = name
            self.replacement = replacement
            self.validator = validator
            do {
                self.regex = try NSRegularExpression(pattern: pattern, options: options)
            } catch {
                preconditionFailure("Invalid regex for OCR redaction rule '\(name)': \(error)")
            }
        }
    }

    private static let compiledRules: [CompiledRule] = [
        // JWT tokens
        CompiledRule(
            name: "jwt",
            pattern: #"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#,
            replacement: "[REDACTED_TOKEN]"
        ),
        // Database connection strings with embedded credentials
        CompiledRule(
            name: "db_connection",
            pattern: #"(?:postgres(?:ql)?|mysql|mongodb(?:\+srv)?|redis|amqp)://[^:\s/@]+:[^@\s]+@[^\s]+"#,
            replacement: "[REDACTED_SECRET]",
            options: [.caseInsensitive]
        ),
        // OpenAI / Anthropic / general sk-xxxx / GitHub / Stripe / AWS / Slack / Google API keys
        CompiledRule(
            name: "api_key",
            pattern: #"\b(?:sk-(?!ssh-|ecdsa-)[A-Za-z0-9_-]{4,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|xox[baprs]-[0-9A-Za-z-]{10,}|pk_(?:live|test)_[0-9A-Za-z]{16,}|sk_(?:live|test)_[0-9A-Za-z]{16,})\b"#,
            replacement: "[REDACTED_KEY]"
        ),
        // Bearer / Authorization headers & explicit password/secret assignments
        CompiledRule(
            name: "secret_assignment",
            pattern: #"\b(?:Bearer\s+(?!\[REDACTED_)[A-Za-z0-9._~+/=-]{16,}|(?:aws_secret_access_key|password|passwd|pwd|secret|api[_-]?key|access[_-]?token|refresh[_-]?token)\s*[:=]\s*['"]?(?!\[REDACTED_)[^\s'",;]{6,}['"]?)"#,
            replacement: "[REDACTED_SECRET]",
            options: [.caseInsensitive]
        ),
        // Credit / debit cards (hardened non-backtracking pattern + Luhn check)
        CompiledRule(
            name: "credit_card",
            pattern: #"(?<!\d)\d(?:[ -]?\d){12,18}(?!\d)"#,
            replacement: "[REDACTED_CARD]",
            validator: { passesLuhnCheck($0) }
        ),
        // China resident ID: 6 digits + YYYYMMDD + 4 digits, bounded by non-digits
        CompiledRule(
            name: "cn_id",
            pattern: #"(?<!\d)\d{6}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{4}(?!\d)"#,
            replacement: "[REDACTED_ID]",
            validator: { SensitiveEntityScanner.isValidIDCardBirthday($0) }
        ),
        // US SSN
        CompiledRule(
            name: "us_ssn",
            pattern: #"\b(?!000|666|9\d{2})\d{3}-(?!00)\d{2}-(?!0000)\d{4}\b"#,
            replacement: "[REDACTED_ID]"
        ),
        // IPv4 (excluding loopback 127.0.0.1 and unspecified 0.0.0.0)
        CompiledRule(
            name: "ipv4",
            pattern: #"\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\b"#,
            replacement: "[REDACTED_IP]",
            validator: { $0 != "127.0.0.1" && $0 != "0.0.0.0" }
        ),
        // Email addresses (skip OpenSSH key/cert algorithm names such as `sk-ssh-ed25519@openssh.com`
        // and `ssh-ed25519-cert-v01@openssh.com` so the key-type identifier stays intact while the key
        // blob is masked by `maskPrivateKeys`).
        CompiledRule(
            name: "email",
            pattern: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#,
            replacement: "[REDACTED_EMAIL]",
            validator: { !SensitiveEntityScanner.isOpenSSHAlgorithmIdentifier($0) }
        ),
        // Mainland China mobile: non-digit or start, 1[3-9] + 9 digits, non-digit or end
        CompiledRule(
            name: "phone",
            pattern: #"(?<!\d)1[3456789]\d{9}(?!\d)"#,
            replacement: "[REDACTED_PHONE]"
        )
    ]

    private static let placeholderStripRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\[REDACTED_[A-Z0-9_]+\]"#, options: [])
    }()

    private static let whitespaceCollapseRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\s+"#, options: [])
    }()

    private static let sensitiveAppKeywords: [String] = [
        "1password", "bitwarden", "keychain", "keepass", "dashlane", "lastpass",
        "钥匙串访问", "钥匙串", "密码"
    ]

    private static let exactSensitiveAppNames: Set<String> = [
        "passwords"
    ]

    /// Determines whether a capture should be skipped from indexing based on its source bundle ID or app name.
    public static func shouldSkipIndexing(
        bundleID: String?,
        sourceAppName: String?,
        userExcludedBundleIDs: [String]
    ) -> Bool {
        if let rawBundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawBundleID.isEmpty {
            for pattern in defaultExcludedBundleIDs {
                if matchesDotBoundaryBundleID(rawBundleID, pattern: pattern) {
                    return true
                }
            }
            for rawPattern in userExcludedBundleIDs {
                if matchesDotBoundaryBundleID(rawBundleID, pattern: rawPattern) {
                    return true
                }
            }
        }

        if let appName = sourceAppName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !appName.isEmpty {
            if exactSensitiveAppNames.contains(appName) {
                return true
            }
            if sensitiveAppKeywords.contains(where: { appName.contains($0) }) {
                return true
            }
        }

        return false
    }

    private static func matchesDotBoundaryBundleID(_ bundleID: String, pattern rawPattern: String) -> Bool {
        let normalized = rawPattern
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        // Reject top-level fragments without a dot (e.g. "com") so users cannot accidentally exclude all apps.
        guard !normalized.isEmpty, normalized.contains(".") else { return false }
        return bundleID == normalized || bundleID.hasPrefix(normalized + ".")
    }

    /// Sanitizes raw OCR text before writing to SQLite or Spotlight according to the active privacy policy.
    public static func sanitizeForIndex(
        rawText: String,
        policy: OCRIndexPrivacyPolicy,
        customRegexPatterns: [String] = [],
        customKeywords: [String] = []
    ) -> SanitizedOCRResult {
        guard !rawText.isEmpty else {
            return SanitizedOCRResult(
                displayText: "",
                searchableText: "",
                hadSensitiveContent: false,
                redactedCount: 0,
                shouldSkipEntirely: false
            )
        }

        if policy == .indexRaw {
            return SanitizedOCRResult(
                displayText: rawText,
                searchableText: rawText,
                hadSensitiveContent: false,
                redactedCount: 0,
                shouldSkipEntirely: false
            )
        }

        let customRules = compileCustomRules(customRegexPatterns: customRegexPatterns, customKeywords: customKeywords)
        let (working, totalRedactions) = applyCompiledRules(to: rawText, extraRules: customRules, maskPrivateKeys: true)
        let hadSensitive = totalRedactions > 0

        if hadSensitive && policy == .skipSensitiveCaptures {
            return SanitizedOCRResult(
                displayText: "",
                searchableText: "",
                hadSensitiveContent: true,
                redactedCount: totalRedactions,
                shouldSkipEntirely: true
            )
        }

        let searchable = totalRedactions > 0 ? stripPlaceholders(from: working) : working

        return SanitizedOCRResult(
            displayText: working,
            searchableText: searchable,
            hadSensitiveContent: hadSensitive,
            redactedCount: totalRedactions,
            shouldSkipEntirely: false
        )
    }

    /// Block-level sanitization that omits sensitive blocks from `safeBlocks` so `ocr_layout_blob`
    /// never leaks bounding boxes of redacted secrets while preserving accurate offsets for safe text.
    public static func sanitizeBlocksForIndex(
        blocks: [OCRTextBlock],
        policy: OCRIndexPrivacyPolicy,
        customRegexPatterns: [String] = [],
        customKeywords: [String] = []
    ) -> (result: SanitizedOCRResult, safeBlocks: [OCRTextBlock]) {
        guard !blocks.isEmpty else {
            return (
                SanitizedOCRResult(
                    displayText: "",
                    searchableText: "",
                    hadSensitiveContent: false,
                    redactedCount: 0,
                    shouldSkipEntirely: false
                ),
                []
            )
        }

        if policy == .indexRaw {
            let joined = blocks.map(\.text).joined(separator: "\n")
            return (
                SanitizedOCRResult(
                    displayText: joined,
                    searchableText: joined,
                    hadSensitiveContent: false,
                    redactedCount: 0,
                    shouldSkipEntirely: false
                ),
                blocks
            )
        }

        var safeBlocks: [OCRTextBlock] = []
        safeBlocks.reserveCapacity(blocks.count)
        var displayLines: [String] = []
        displayLines.reserveCapacity(blocks.count)
        var searchableLines: [String] = []
        searchableLines.reserveCapacity(blocks.count)
        let customRules = compileCustomRules(customRegexPatterns: customRegexPatterns, customKeywords: customKeywords)
        var totalRedactions = 0

        for block in blocks {
            let (redactedLine, count) = applyCompiledRules(to: block.text, extraRules: customRules, maskPrivateKeys: false)
            if count > 0 {
                if policy == .skipSensitiveCaptures {
                    return (
                        SanitizedOCRResult(
                            displayText: "",
                            searchableText: "",
                            hadSensitiveContent: true,
                            redactedCount: count,
                            shouldSkipEntirely: true
                        ),
                        []
                    )
                }
                totalRedactions += count
                displayLines.append(redactedLine)
                let cleaned = stripPlaceholders(from: redactedLine)
                if !cleaned.isEmpty {
                    searchableLines.append(cleaned)
                }
            } else {
                safeBlocks.append(block)
                displayLines.append(block.text)
                searchableLines.append(block.text)
            }
        }

        var finalDisplay = displayLines.joined(separator: "\n")
        var finalSearchable = searchableLines.joined(separator: "\n")

        // Second pass on joined text to catch multi-line secrets (e.g. PEM private keys split across lines).
        let (crossLineRedacted, crossCount) = applyCompiledRules(to: finalDisplay, extraRules: customRules, maskPrivateKeys: true)
        if crossCount > 0 {
            totalRedactions += crossCount
            if policy == .skipSensitiveCaptures {
                return (
                    SanitizedOCRResult(
                        displayText: "",
                        searchableText: "",
                        hadSensitiveContent: true,
                        redactedCount: totalRedactions,
                        shouldSkipEntirely: true
                    ),
                    []
                )
            }
            finalDisplay = crossLineRedacted
            finalSearchable = stripPlaceholders(from: crossLineRedacted)
            safeBlocks = safeBlocks.filter { block in
                let trimmed = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && finalSearchable.contains(trimmed)
            }
        }

        return (
            SanitizedOCRResult(
                displayText: finalDisplay,
                searchableText: finalSearchable,
                hadSensitiveContent: totalRedactions > 0,
                redactedCount: totalRedactions,
                shouldSkipEntirely: false
            ),
            safeBlocks
        )
    }

    /// Returns true if the document contains any conceal (blur/mosaic/erase) redaction annotations.
    public static func hasRedactionAnnotations(in document: ScreenshotDocument) -> Bool {
        document.annotations.contains { annotation in
            if case .conceal = annotation.kind {
                return true
            }
            return false
        }
    }

    public static func selectSafeSidecarBaseImage(
        for document: ScreenshotDocument,
        renderedImage: CGImage?
    ) throws -> (image: CGImage, strippedRedactionAnnotations: Bool) {
        try requireSafeSidecarBaseImage(for: document, renderedImage: renderedImage)
    }

    /// Strict sidecar enforcement: refuses to persist unredacted base pixels when conceal annotations exist
    /// and no pre-rendered redacted image was supplied.
    public static func requireSafeSidecarBaseImage(
        for document: ScreenshotDocument,
        renderedImage: CGImage?
    ) throws -> (image: CGImage, strippedRedactionAnnotations: Bool) {
        try document.requireOutputReady()
        if hasRedactionAnnotations(in: document) {
            guard let renderedImage else {
                throw JiestError.fileWriteFailed(
                    "Refusing to persist unredacted base image for document with conceal annotations"
                )
            }
            return (renderedImage, true)
        }
        return (document.baseImage, false)
    }

    /// Hardens permissions (`0700` on directory, `0600` on files) and excludes storage from Time Machine / iCloud backup.
    public static func hardenStorageLocation(directoryURL: URL, fileURLs: [URL] = []) {
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)

        var mutableDir = directoryURL
        var dirValues = URLResourceValues()
        dirValues.isExcludedFromBackup = true
        try? mutableDir.setResourceValues(dirValues)

        for url in fileURLs where fm.fileExists(atPath: url.path) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            var mutableFile = url
            var fileValues = URLResourceValues()
            fileValues.isExcludedFromBackup = true
            try? mutableFile.setResourceValues(fileValues)
        }
    }

    // MARK: - Helpers

    private static func compileCustomRules(
        customRegexPatterns: [String],
        customKeywords: [String]
    ) -> [CompiledRule] {
        var rules: [CompiledRule] = []
        rules.reserveCapacity(customRegexPatterns.count + customKeywords.count)

        for (index, rawPattern) in customRegexPatterns.enumerated() {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let regex = try? NSRegularExpression(pattern: trimmed, options: []) else {
                continue
            }
            rules.append(CompiledRule(name: "custom_regex_\(index)", regex: regex, replacement: "[REDACTED_CUSTOM]", validator: nil))
        }

        for (index, rawKeyword) in customKeywords.enumerated() {
            let trimmed = rawKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: trimmed)
            guard let regex = try? NSRegularExpression(pattern: escaped, options: [.caseInsensitive]) else {
                continue
            }
            rules.append(CompiledRule(name: "custom_keyword_\(index)", regex: regex, replacement: "[REDACTED_CUSTOM]", validator: nil))
        }

        return rules
    }

    private static func applyCompiledRules(
        to rawText: String,
        extraRules: [CompiledRule] = [],
        maskPrivateKeys: Bool = true
    ) -> (String, Int) {
        var working = rawText
        var totalRedactions = 0
        if maskPrivateKeys {
            let maskedKeys = SensitiveEntityScanner.maskPrivateKeys(in: working)
            working = maskedKeys.0
            totalRedactions += maskedKeys.1
        }
        let maskedAddresses = SensitiveEntityScanner.maskAddresses(in: working)
        working = maskedAddresses.0
        totalRedactions += maskedAddresses.1
        let maskedCVVs = SensitiveEntityScanner.maskCardSecurityCodes(in: working)
        working = maskedCVVs.0
        totalRedactions += maskedCVVs.1
        let activeRules = extraRules.isEmpty ? compiledRules : (compiledRules + extraRules)

        for rule in activeRules {
            let nsRange = NSRange(working.startIndex..<working.endIndex, in: working)
            let matches = rule.regex.matches(in: working, options: [], range: nsRange)
            guard !matches.isEmpty else { continue }

            for match in matches.reversed() {
                guard let range = Range(match.range, in: working) else { continue }
                let candidate = String(working[range])
                if let validator = rule.validator, !validator(candidate) {
                    continue
                }
                working.replaceSubrange(range, with: rule.replacement)
                totalRedactions += 1
            }
        }

        return (working, totalRedactions)
    }

    private static func stripPlaceholders(from text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let stripped = placeholderStripRegex.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: " "
        )
        let strippedRange = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
        return whitespaceCollapseRegex.stringByReplacingMatches(
            in: stripped,
            options: [],
            range: strippedRange,
            withTemplate: " "
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func passesLuhnCheck(_ raw: String) -> Bool {
        let digits = raw.compactMap { $0.wholeNumberValue }
        guard digits.count >= 13 && digits.count <= 19 else { return false }
        guard digits.contains(where: { $0 != 0 }) else { return false }
        var sum = 0
        var shouldDouble = false
        for digit in digits.reversed() {
            var value = digit
            if shouldDouble {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
            shouldDouble.toggle()
        }
        return sum % 10 == 0
    }
}
