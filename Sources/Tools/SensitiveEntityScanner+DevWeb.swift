import Foundation

extension SensitiveEntityScanner {
    // MARK: - Auth Codes & Licenses

    private static let otpKeywordRegex = regex(
        #"(?i)(?:\b(?:OTP|2FA|MFA|verification\s+code|security\s+code|authenticator|one-time|passcode)\b|验证码|动态码|校验码|安全码|短信码)"#
    )
    private static let otpDigitsRegex = regex(#"(?<![A-Za-z0-9])\d{4,8}(?![A-Za-z0-9])"#)

    private static let recoveryKeywordRegex = regex(
        #"(?i)(?:\b(?:recovery|backup|scratch|emergency)\b|恢复码|备用码)"#
    )
    private static let recoveryCodeRegex = regex(
        #"(?<![A-Za-z0-9])[A-Za-z0-9]{4,5}-[A-Za-z0-9]{4,5}(?:-[A-Za-z0-9]{4,5})?(?![A-Za-z0-9])"#
    )
    private static let repeatedRecoveryPairRegex = regex(
        #"(?<![A-Za-z0-9])[A-Za-z0-9]{4}-[A-Za-z0-9]{4}(?![A-Za-z0-9])"#
    )

    private static let licenseKeyRegex = regex(
        #"\b[A-Z0-9]{4,5}(?:-[A-Z0-9]{4,5}){3,4}\b"#
    )

    // MARK: - Signed & Share Links

    private static let signedCloudParamRegexes: [NSRegularExpression] = [
        regex(#"X-Amz-(?:Signature|Credential|Security-Token)=[^&\s"']+"#),
        regex(#"(?:Key-Pair-Id|Policy|Signature|GoogleAccessId)=[^&\s"']{12,}"#),
        regex(#"[?&]sig=[^&\s"']{16,}"#)
    ].compactMap { $0 }

    private static let oauthSessionParamRegex = regex(
        #"[?&;](?:jsessionid|PHPSESSID|ASPSESSIONID|connect\.sid|sid|oobCode|code|magic_token|client_secret)=[^&\s;"']{10,}"#
    )

    private static let unlistedShareLinkRegexes: [NSRegularExpression] = [
        regex(#"docs\.google\.com/(?:document|spreadsheets|presentation)/d/[A-Za-z0-9_-]{20,}"#),
        regex(#"figma\.com/(?:file|design|board)/[A-Za-z0-9]{10,}"#),
        regex(#"discord\.(?:gg|com/invite)/[A-Za-z0-9-]+"#),
        regex(#"notion\.so/[^\s]*[0-9a-f]{32}"#)
    ].compactMap { $0 }

    private static let videoMeetingURLRegexes: [NSRegularExpression] = [
        regex(#"(?:[a-z0-9-]+\.)?zoom\.(?:us|com)/(?:j|w|s|wc|my)/[^\s"']+"#),
        regex(#"meet\.google\.com/[a-z]{3}-[a-z]{4}-[a-z]{3}"#),
        regex(#"teams\.microsoft\.com/(?:l/meetup-join|meet)/[^\s"']+"#),
        regex(#"(?:meeting\.tencent\.com|voovmeeting\.com)/(?:dm|p|r)/[^\s"']+"#)
    ].compactMap { $0 }

    private static let meetingLabelValueRegex = regex(
        #"(?i)(?:Meeting\s*ID|会议号|Passcode|入会密码)\s*[:：=]?\s*([A-Za-z0-9][A-Za-z0-9 -]{4,24})"#
    )

    // MARK: - HTTP Session Headers

    private static let httpSessionHeaderRegex = regex(
        #"(?i)\b(?:Authorization:\s*Basic\s+[A-Za-z0-9+/=]{8,}|(?:Proxy-Authorization|Cookie|Set-Cookie|X-API-Key|X-Auth-Token|X-CSRF-Token|X-XSRF-TOKEN|X-Amz-Security-Token|Private-Token|CF-Access-Client-Secret)\s*:\s*[^\r\n]{6,})"#
    )

    // MARK: - Cloud & Dev Secrets

    private static let awsArnRegex = regex(
        #"\barn:aws(?:-[a-z-]+)?:[a-z0-9-]+:[a-z0-9-]*:\d{12}:[^\s"']+"#
    )
    private static let awsStsKeyRegex = regex(#"\bASIA[0-9A-Z]{16}\b"#)

    private static let paasDevTokenRegex = regex(
        #"\b(?:npm_[A-Za-z0-9]{20,}|pypi-[A-Za-z0-9_-]{30,}|dckr_pat_[A-Za-z0-9_-]{16,}|hf_[A-Za-z0-9]{20,}|vercel_[A-Za-z0-9_-]{16,}|sbp_[a-f0-9]{32,}|whsec_[A-Za-z0-9]{20,}|glpat-[A-Za-z0-9_-]{16,}|tskey-(?:auth|api)-[A-Za-z0-9_-]{16,}|SG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{20,}|LTAI[A-Za-z0-9]{12,20}|AKID[A-Za-z0-9]{24,36}|AKLT[A-Za-z0-9_-]{16,})\b"#
    )

    private static let webhookAndDsnRegexes: [NSRegularExpression] = [
        regex(#"hooks\.slack\.com/services/[A-Za-z0-9/_-]+"#),
        regex(#"discord\.com/api/webhooks/\d+/[A-Za-z0-9_-]+"#),
        regex(#"open\.feishu\.cn/open-apis/bot/v2/hook/[A-Za-z0-9-]+"#),
        regex(#"oapi\.dingtalk\.com/robot/send\?access_token=[A-Za-z0-9]+"#),
        regex(#"webhook\.office\.com/webhookb2/[^\s"']+"#),
        regex(#"https?://[a-f0-9]{16,}@[^\s/]*sentry\.io/\d+"#)
    ].compactMap { $0 }

    private static let wireGuardKeyRegex = regex(
        #"(?:PrivateKey|PresharedKey)\s*=\s*[A-Za-z0-9+/]{43}="#
    )

    private static let macAddressRegex = regex(
        #"\b(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b"#
    )

    private static let envSecretAssignmentRegex = regex(
        #"\b[A-Z][A-Z0-9_]*_(?:KEY|SECRET|TOKEN|DSN|HASH|SALT|WEBHOOK|CREDENTIAL|PASS|PRIVATE)\s*[:=]\s*['"]?([^\s'",;]{8,})['"]?"#
    )

    private static let envPlaceholderSubstrings: [String] = [
        "your_", "changeme", "example", "placeholder", "replace_me", "xxx", "***"
    ]

    private static let envPlaceholderExactValues: Set<String> = [
        "true", "false", "null", "none", "nil"
    ]

    // MARK: - Local Paths & Intranet

    private static let localUserPathRegex = regex(
        #"(?:/Users/|/home/|C:\\Users\\)([A-Za-z0-9._-]+)"#
    )

    private static let excludedSystemUsers: Set<String> = [
        "root", "admin", "shared", "public", "default", "ubuntu", "ec2-user", "runner"
    ]

    private static let genericHostNames: Set<String> = [
        "root", "admin", "localhost", "localhost.localdomain"
    ]

    private static let internalHostnameRegex = regex(
        #"\b[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*\.(?:corp|local|internal|intranet|lan|home\.arpa|ts\.net|svc\.cluster\.local|ec2\.internal)\b"#
    )

    private static let fileShareRegex = regex(#"(?:smb|afp|nfs|cifs)://[^\s"']+"#)
    private static let sshTargetRegex = regex(
        #"\b(?:ssh|scp|rsync)\s+[A-Za-z0-9._-]+@[A-Za-z0-9.-]+"#
    )

    private static let hardwareIdRegex = regex(
        #"(?i)(?:Serial\s*Number|序列号|Hardware\s*UUID|Provisioning\s*UDID)\s*[:：=]?\s*([A-Za-z0-9-]{10,40})\b"#
    )

    // MARK: - Public Entry Point

    static func matchDevWebEntities(
        in text: String,
        enabledKinds: Set<SensitiveEntityKind>
    ) -> [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] {
        guard !text.isEmpty, !enabledKinds.isEmpty else {
            return []
        }

        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var results: [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] = []

        if enabledKinds.contains(.authCodesAndLicenses) {
            appendAuthCodesAndLicenses(in: text, fullRange: fullRange, into: &results)
        }

        if enabledKinds.contains(.signedAndShareLinks) {
            appendSignedAndShareLinks(in: text, fullRange: fullRange, into: &results)
        }

        if enabledKinds.contains(.httpSessionHeaders) {
            appendMatches(
                of: httpSessionHeaderRegex,
                in: text,
                range: fullRange,
                kind: .httpSessionHeaders,
                into: &results
            )
        }

        if enabledKinds.contains(.cloudAndDevSecrets) {
            appendCloudAndDevSecrets(in: text, fullRange: fullRange, into: &results)
        }

        if enabledKinds.contains(.localPathsAndIntranet) {
            appendLocalPathsAndIntranet(in: text, fullRange: fullRange, into: &results)
        }

        return results
    }

    // MARK: - Category Matchers

    private static func appendAuthCodesAndLicenses(
        in text: String,
        fullRange: NSRange,
        into results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        var lineResults: [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byLines) { _, lineRange, _, _ in
            let lineNSRange = NSRange(lineRange, in: text)

            if let otpKeywordRegex, otpKeywordRegex.firstMatch(in: text, options: [], range: lineNSRange) != nil {
                appendMatches(
                    of: otpDigitsRegex,
                    in: text,
                    range: lineNSRange,
                    kind: .authCodesAndLicenses,
                    into: &lineResults
                )
            }

            let hasRecoveryKeyword: Bool
            if let recoveryKeywordRegex {
                hasRecoveryKeyword = recoveryKeywordRegex.firstMatch(in: text, options: [], range: lineNSRange) != nil
            } else {
                hasRecoveryKeyword = false
            }

            let hasRepeatedHexPair: Bool
            if !hasRecoveryKeyword, let repeatedRecoveryPairRegex {
                let pairMatches = repeatedRecoveryPairRegex.matches(in: text, options: [], range: lineNSRange)
                let digitBearingPairs = pairMatches.filter { result in
                    guard let range = Range(result.range, in: text) else { return false }
                    return text[range].contains { $0.isASCII && $0.isNumber }
                }
                hasRepeatedHexPair = digitBearingPairs.count >= 2
            } else {
                hasRepeatedHexPair = false
            }

            if hasRecoveryKeyword || hasRepeatedHexPair {
                appendMatches(
                    of: recoveryCodeRegex,
                    in: text,
                    range: lineNSRange,
                    kind: .authCodesAndLicenses,
                    filter: { candidate, _ in
                        hasLetterAndDigit(candidate) || candidate.contains { $0.isASCII && $0.isNumber }
                    },
                    into: &lineResults
                )
            }
        }
        results.append(contentsOf: lineResults)

        appendMatches(
            of: licenseKeyRegex,
            in: text,
            range: fullRange,
            kind: .authCodesAndLicenses,
            filter: { candidate, _ in
                hasLetterAndDigit(candidate)
            },
            into: &results
        )
    }

    private static func appendSignedAndShareLinks(
        in text: String,
        fullRange: NSRange,
        into results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        for pattern in signedCloudParamRegexes {
            appendMatches(of: pattern, in: text, range: fullRange, kind: .signedAndShareLinks, into: &results)
        }

        appendMatches(
            of: oauthSessionParamRegex,
            in: text,
            range: fullRange,
            kind: .signedAndShareLinks,
            into: &results
        )

        for pattern in unlistedShareLinkRegexes {
            appendMatches(of: pattern, in: text, range: fullRange, kind: .signedAndShareLinks, into: &results)
        }

        for pattern in videoMeetingURLRegexes {
            appendMatches(of: pattern, in: text, range: fullRange, kind: .signedAndShareLinks, into: &results)
        }

        appendMatches(
            of: meetingLabelValueRegex,
            in: text,
            range: fullRange,
            kind: .signedAndShareLinks,
            captureGroup: 1,
            trimTrailingWhitespace: true,
            filter: { candidate, _ in
                candidate.count >= 5 && candidate.contains { $0.isASCII && $0.isNumber }
            },
            into: &results
        )
    }

    private static func appendCloudAndDevSecrets(
        in text: String,
        fullRange: NSRange,
        into results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        appendMatches(of: awsArnRegex, in: text, range: fullRange, kind: .cloudAndDevSecrets, into: &results)
        appendMatches(of: awsStsKeyRegex, in: text, range: fullRange, kind: .cloudAndDevSecrets, into: &results)
        appendMatches(of: paasDevTokenRegex, in: text, range: fullRange, kind: .cloudAndDevSecrets, into: &results)

        for pattern in webhookAndDsnRegexes {
            appendMatches(of: pattern, in: text, range: fullRange, kind: .cloudAndDevSecrets, into: &results)
        }

        appendMatches(of: wireGuardKeyRegex, in: text, range: fullRange, kind: .cloudAndDevSecrets, into: &results)

        appendMatches(
            of: macAddressRegex,
            in: text,
            range: fullRange,
            kind: .cloudAndDevSecrets,
            filter: { candidate, _ in
                let normalized = candidate.replacingOccurrences(of: "-", with: ":").uppercased()
                return normalized != "00:00:00:00:00:00" && normalized != "FF:FF:FF:FF:FF:FF"
            },
            into: &results
        )

        appendMatches(
            of: envSecretAssignmentRegex,
            in: text,
            range: fullRange,
            kind: .cloudAndDevSecrets,
            filter: { _, checkingResult in
                guard checkingResult.numberOfRanges > 1,
                      let valueRange = Range(checkingResult.range(at: 1), in: text) else {
                    return false
                }
                return !isEnvPlaceholder(String(text[valueRange]))
            },
            into: &results
        )
    }

    private static func appendLocalPathsAndIntranet(
        in text: String,
        fullRange: NSRange,
        into results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        appendMatches(
            of: localUserPathRegex,
            in: text,
            range: fullRange,
            kind: .localPathsAndIntranet,
            filter: { _, checkingResult in
                guard checkingResult.numberOfRanges > 1,
                      let userRange = Range(checkingResult.range(at: 1), in: text) else {
                    return false
                }
                let username = text[userRange].lowercased()
                return !excludedSystemUsers.contains(username)
            },
            into: &results
        )

        let currentUser = NSUserName()
        if currentUser.count >= 4 && !excludedSystemUsers.contains(currentUser.lowercased()) {
            let escapedUser = NSRegularExpression.escapedPattern(for: currentUser)
            appendMatches(
                of: regex(#"(?i)\b\#(escapedUser)\b"#),
                in: text,
                range: fullRange,
                kind: .localPathsAndIntranet,
                into: &results
            )
        }

        let currentHost = ProcessInfo.processInfo.hostName
        if currentHost.count >= 4 && !genericHostNames.contains(currentHost.lowercased()) {
            let escapedHost = NSRegularExpression.escapedPattern(for: currentHost)
            appendMatches(
                of: regex(#"(?i)\b\#(escapedHost)\b"#),
                in: text,
                range: fullRange,
                kind: .localPathsAndIntranet,
                into: &results
            )
        }

        appendMatches(
            of: internalHostnameRegex,
            in: text,
            range: fullRange,
            kind: .localPathsAndIntranet,
            into: &results
        )
        appendMatches(
            of: fileShareRegex,
            in: text,
            range: fullRange,
            kind: .localPathsAndIntranet,
            into: &results
        )
        appendMatches(
            of: sshTargetRegex,
            in: text,
            range: fullRange,
            kind: .localPathsAndIntranet,
            into: &results
        )
        appendMatches(
            of: hardwareIdRegex,
            in: text,
            range: fullRange,
            kind: .localPathsAndIntranet,
            captureGroup: 1,
            into: &results
        )
    }

    // MARK: - Helpers

    private static func regex(
        _ pattern: String,
        options: NSRegularExpression.Options = []
    ) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    private static func appendMatches(
        of regex: NSRegularExpression?,
        in text: String,
        range: NSRange,
        kind: SensitiveEntityKind,
        captureGroup: Int = 0,
        trimTrailingWhitespace: Bool = false,
        filter: ((String, NSTextCheckingResult) -> Bool)? = nil,
        into results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        guard let regex else { return }

        let matches = regex.matches(in: text, options: [], range: range)
        for checkingResult in matches {
            guard captureGroup < checkingResult.numberOfRanges,
                  var matchRange = Range(checkingResult.range(at: captureGroup), in: text) else {
                continue
            }

            if trimTrailingWhitespace {
                while matchRange.lowerBound < matchRange.upperBound {
                    let prev = text.index(before: matchRange.upperBound)
                    if text[prev].isWhitespace {
                        matchRange = matchRange.lowerBound..<prev
                    } else {
                        break
                    }
                }
            }

            guard matchRange.lowerBound < matchRange.upperBound else { continue }
            let matchedString = String(text[matchRange])

            if let filter, !filter(matchedString, checkingResult) {
                continue
            }

            results.append((kind: kind, range: matchRange, match: matchedString))
        }
    }

    private static func hasLetterAndDigit(_ value: String) -> Bool {
        var hasLetter = false
        var hasDigit = false
        for char in value {
            if char.isASCII {
                if char.isLetter { hasLetter = true }
                if char.isNumber { hasDigit = true }
                if hasLetter && hasDigit { return true }
            }
        }
        return false
    }

    private static func isEnvPlaceholder(_ value: String) -> Bool {
        if value.hasPrefix("<") && value.hasSuffix(">") {
            return true
        }
        let lower = value.lowercased()
        if envPlaceholderExactValues.contains(lower) {
            return true
        }
        return envPlaceholderSubstrings.contains { lower.contains($0) }
    }
}
