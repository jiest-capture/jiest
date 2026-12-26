import Foundation
import NaturalLanguage

extension SensitiveEntityScanner {
    static func matchGlobalPIIEntities(
        in text: String,
        enabledKinds: Set<SensitiveEntityKind>
    ) -> [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] {
        guard !text.isEmpty else { return [] }

        let relevantKinds: Set<SensitiveEntityKind> = [
            .globalPhoneAndAddress,
            .passportAndGlobalIDs,
            .socialAndAccountIDs,
            .medicalAndHRRecords
        ]
        guard !enabledKinds.isDisjoint(with: relevantKinds) else { return [] }

        var results: [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] = []
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        if enabledKinds.contains(.globalPhoneAndAddress) {
            appendGlobalPhonesAndAddresses(in: text, nsText: nsText, fullRange: fullRange, to: &results)
        }

        if enabledKinds.contains(.passportAndGlobalIDs) {
            appendPassportsAndGlobalIDs(in: text, nsText: nsText, fullRange: fullRange, to: &results)
        }

        if enabledKinds.contains(.socialAndAccountIDs) {
            appendSocialAndAccountIDs(in: text, nsText: nsText, fullRange: fullRange, to: &results)
        }

        if enabledKinds.contains(.medicalAndHRRecords) {
            appendMedicalAndHRRecords(in: text, nsText: nsText, fullRange: fullRange, to: &results)
        }

        return deduplicateAndSortGlobalPII(results)
    }

    // MARK: - .globalPhoneAndAddress

    private static func appendGlobalPhonesAndAddresses(
        in text: String,
        nsText: NSString,
        fullRange: NSRange,
        to results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        let cnMobileRegex = try? NSRegularExpression(pattern: #"^1[3-9]\d{9}$"#)

        if let phoneDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue) {
            phoneDetector.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match, let range = Range(match.range, in: text) else { return }
                let raw = String(text[range])
                let digitsOnly = raw.filter(\.isNumber)
                let digitsRange = NSRange(location: 0, length: (digitsOnly as NSString).length)
                if digitsOnly.count == 11,
                   cnMobileRegex?.firstMatch(in: digitsOnly, options: [], range: digitsRange) != nil {
                    return
                }
                results.append((.globalPhoneAndAddress, range, raw))
            }
        }

        let phonePatterns: [String] = [
            #"(?<!\w)(?:\+1[\s.-]?\(?\d{3}\)?[\s.-]?\d{3}[\s.-]?\d{4}|\+44[\s.-]?(?:\d[\s.-]?){9,10}\d|\+65[\s.-]?\d{4}[\s.-]?\d{4}|\+852[\s.-]?\d{4}[\s.-]?\d{4}|\+81[\s.-]?(?:\d[\s.-]?){8,10}\d)\b"#,
            #"(?<!\w)\(\d{3}\)\s?\d{3}-\d{4}\b"#,
            #"(?<!\d)0\d{2,3}-\d{7,8}\b"#,
            #"(?<!\d)[48]00-\d{3}-\d{4}\b"#
        ]
        for pattern in phonePatterns {
            appendRegexMatches(
                pattern: pattern,
                in: text,
                fullRange: fullRange,
                kind: .globalPhoneAndAddress,
                captureGroup: 0,
                to: &results
            )
        }

        if let addressDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.address.rawValue) {
            addressDetector.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match, let range = Range(match.range, in: text) else { return }
                results.append((.globalPhoneAndAddress, range, String(text[range])))
            }
        }

        let addressPatterns: [(pattern: String, options: NSRegularExpression.Options)] = [
            (#"\b(?:Blk\.?\s*\d+[A-Z]?[^\n,;]{0,40}#\d{2}-\d{2,4}|Singapore\s+\d{6}\b|S\(\d{6}\))"#, []),
            (#"〒\s?\d{3}-\d{4}[^\n]{0,30}"#, []),
            (#"\b[A-Z]{1,2}\d[A-Z\d]?\s?\d[A-Z]{2}\b"#, []),
            (#"\b\d{1,5}\s+[A-Z][a-zA-Z0-9.\s]{2,30}\s+(?:St|Street|Ave|Avenue|Rd|Road|Blvd|Dr|Drive|Ln|Lane|Way|Ct|Pl|Pkwy)\.?(?:,?\s*(?:Apt|Suite|Ste|Unit|#)\s*[A-Za-z0-9-]+)?\b"#, [])
        ]
        for (pattern, options) in addressPatterns {
            appendRegexMatches(
                pattern: pattern,
                options: options,
                in: text,
                fullRange: fullRange,
                kind: .globalPhoneAndAddress,
                captureGroup: 0,
                to: &results
            )
        }
    }

    // MARK: - .passportAndGlobalIDs

    private static func appendPassportsAndGlobalIDs(
        in text: String,
        nsText: NSString,
        fullRange: NSRange,
        to results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        let mrzPattern = #"(?:P<[A-Z]{3}[A-Z<]{10,}|V<[A-Z]{3}[A-Z<]{10,}|[A-Z0-9<]{28,44})"#
        if let regex = try? NSRegularExpression(pattern: mrzPattern) {
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match, let range = Range(match.range, in: text) else { return }
                let value = String(text[range])
                let chevronCount = value.filter { $0 == "<" }.count
                let isValidMRZCharset = value.allSatisfy { ch in
                    ("A"..."Z").contains(ch) || ("0"..."9").contains(ch) || ch == "<"
                }
                if chevronCount >= 3 && isValidMRZCharset {
                    results.append((.passportAndGlobalIDs, range, value))
                }
            }
        }

        let nricPattern = #"\b[STFGM]\d{7}[A-Z]\b"#
        if let regex = try? NSRegularExpression(pattern: nricPattern) {
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match, let range = Range(match.range, in: text) else { return }
                let value = String(text[range])
                if isValidSingaporeNRIC(value) {
                    results.append((.passportAndGlobalIDs, range, value))
                }
            }
        }

        let hkidPattern = #"\b[A-Z]{1,2}\d{6}\(?[0-9A]\)?\b"#
        if let regex = try? NSRegularExpression(pattern: hkidPattern) {
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match, let range = Range(match.range, in: text) else { return }
                let value = String(text[range])
                if isValidHongKongID(value) {
                    results.append((.passportAndGlobalIDs, range, value))
                }
            }
        }

        let twIDPattern = #"\b[A-Z][1289]\d{8}\b"#
        if let regex = try? NSRegularExpression(pattern: twIDPattern) {
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match, let range = Range(match.range, in: text) else { return }
                let value = String(text[range])
                if isValidTaiwanNationalID(value) {
                    results.append((.passportAndGlobalIDs, range, value))
                }
            }
        }

        let ninoPattern = #"\b(?!BG|GB|NK|KN|TN|NT|ZZ)[A-CEGHJ-PR-TW-Z][A-CEGHJ-NPR-TW-Z]\s?\d{2}\s?\d{2}\s?\d{2}\s?[A-D]\b"#
        appendRegexMatches(
            pattern: ninoPattern,
            in: text,
            fullRange: fullRange,
            kind: .passportAndGlobalIDs,
            captureGroup: 0,
            to: &results
        )

        let labeledDocPattern = #"(?:Passport\s*(?:No\.?|#)|护照号|Driver'?s?\s*Licen[cs]e\s*(?:No\.?|#)?|驾照号?)\s*[:：]?\s*([A-Z0-9-]{6,15})\b"#
        appendRegexMatches(
            pattern: labeledDocPattern,
            options: [.caseInsensitive],
            in: text,
            fullRange: fullRange,
            kind: .passportAndGlobalIDs,
            captureGroup: 1,
            to: &results
        )
    }

    // MARK: - .socialAndAccountIDs

    private static func appendSocialAndAccountIDs(
        in text: String,
        nsText: NSString,
        fullRange: NSRange,
        to results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        let handlePattern = #"@[A-Za-z0-9_][A-Za-z0-9_.-]{2,29}\b"#
        if let regex = try? NSRegularExpression(pattern: handlePattern) {
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match, let range = Range(match.range, in: text) else { return }
                if range.lowerBound > text.startIndex {
                    let prevChar = text[text.index(before: range.lowerBound)]
                    if prevChar.isLetter || prevChar.isNumber || "._%+-".contains(prevChar) {
                        return
                    }
                }
                results.append((.socialAndAccountIDs, range, String(text[range])))
            }
        }

        let directPatterns: [String] = [
            #"\bu/[A-Za-z0-9_-]{3,20}\b"#,
            #"\bwxid_[A-Za-z0-9_-]{6,32}\b"#,
            #"\b7656119\d{10}\b"#
        ]
        for pattern in directPatterns {
            appendRegexMatches(
                pattern: pattern,
                in: text,
                fullRange: fullRange,
                kind: .socialAndAccountIDs,
                captureGroup: 0,
                to: &results
            )
        }

        let labeledAccountPatterns: [String] = [
            #"(?:微信号|微信號|WeChat(?: ID)?)[：: \t]+([A-Za-z][A-Za-z0-9_-]{5,19})(?![A-Za-z0-9_-])"#,
            #"(?:QQ|QQ号)[：:\s]+([1-9]\d{4,10})\b"#,
            #"(?:UID|B站UID|User ID)[：:\s]+(\d{5,14})\b"#
        ]
        for pattern in labeledAccountPatterns {
            appendRegexMatches(
                pattern: pattern,
                options: [.caseInsensitive],
                in: text,
                fullRange: fullRange,
                kind: .socialAndAccountIDs,
                captureGroup: 1,
                to: &results
            )
        }

        let empStudentPattern = #"(?:EMP-\d{3,10}|(?:工号|员工编号|Staff ID|Employee ID|学号|Student ID)[：:\s]+([A-Za-z0-9-]{4,16}))"#
        if let regex = try? NSRegularExpression(pattern: empStudentPattern, options: [.caseInsensitive]) {
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match else { return }
                let targetRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range
                guard let range = Range(targetRange, in: text) else { return }
                results.append((.socialAndAccountIDs, range, String(text[range])))
            }
        }

        let ticketPattern = #"\b([A-Z]{2,8})-\d{1,6}\b"#
        let excludedTicketPrefixes: Set<String> = [
            "ISO", "UTF", "SHA", "TLS", "AES", "USB", "COVID", "HTTP", "RFC", "ICD"
        ]
        let commonTicketPrefixes: Set<String> = [
            "JIRA", "SEC", "PAY", "INFRA", "ENG", "PROJ", "DEV", "OPS", "BUG"
        ]
        let ticketKeywords = [
            "jira", "linear", "ticket", "issue", "bug", "pr", "pull request", "sprint",
            "epic", "story", "task", "closes", "fixes", "refs", "工单", "缺陷", "迭代"
        ]
        if let regex = try? NSRegularExpression(pattern: ticketPattern) {
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match,
                      let fullMatchRange = Range(match.range, in: text),
                      let prefixRange = Range(match.range(at: 1), in: text) else { return }
                let prefix = String(text[prefixRange])
                guard !excludedTicketPrefixes.contains(prefix) else { return }

                let isAllowed = commonTicketPrefixes.contains(prefix) ||
                    hasNearbyKeyword(in: nsText, around: match.range, radius: 60, keywords: ticketKeywords)
                if isAllowed {
                    results.append((.socialAndAccountIDs, fullMatchRange, String(text[fullMatchRange])))
                }
            }
        }

        let namePattern = #"(?:Name|Full Name|Recipient|Attendee|姓名|收件人|联系人|备注)[：:\s]+([^\n,;，；]{2,24})"#
        if let regex = try? NSRegularExpression(pattern: namePattern, options: [.caseInsensitive]) {
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match, let range = Range(match.range(at: 1), in: text) else { return }
                let raw = String(text[range])
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                if let trimmedRange = text.range(of: trimmed, range: range) {
                    results.append((.socialAndAccountIDs, trimmedRange, trimmed))
                }
            }
        }

        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        let options: NLTagger.Options = [.omitPunctuation, .omitWhitespace, .joinNames]
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex,
            unit: .word,
            scheme: .nameType,
            options: options
        ) { tag, tokenRange in
            if tag == .personalName {
                let candidate = String(text[tokenRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.count >= 2 {
                    results.append((.socialAndAccountIDs, tokenRange, candidate))
                }
            }
            return true
        }
    }

    // MARK: - .medicalAndHRRecords

    private static func appendMedicalAndHRRecords(
        in text: String,
        nsText: NSString,
        fullRange: NSRange,
        to results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        let medicalIDPattern = #"(?:MRN|Patient ID|Chart #|Rx\s*#|住院号|病历号|就诊卡号|处方号)[：:\s]+([A-Za-z0-9-]{4,16})"#
        appendRegexMatches(
            pattern: medicalIDPattern,
            options: [.caseInsensitive],
            in: text,
            fullRange: fullRange,
            kind: .medicalAndHRRecords,
            captureGroup: 1,
            to: &results
        )

        let icdPattern = #"(?:(ICD-?10[：:\s]+))?\b([A-TV-Z]\d{2}\.\d{1,4})\b"#
        let medicalKeywords = [
            "icd", "diagnosis", "diagnosed", "patient", "mrn", "chart", "clinical",
            "medical", "hospital", "symptom", "clinic", "rx", "lab", "doctor",
            "诊断", "病历", "住院", "门诊", "就诊", "处方", "患者"
        ]
        if let regex = try? NSRegularExpression(pattern: icdPattern, options: [.caseInsensitive]) {
            regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
                guard let match, let codeRange = Range(match.range(at: 2), in: text) else { return }
                let hasExplicitLabel = match.range(at: 1).location != NSNotFound
                let hasContext = hasExplicitLabel ||
                    hasNearbyKeyword(in: nsText, around: match.range(at: 2), radius: 80, keywords: medicalKeywords)
                if hasContext {
                    results.append((.medicalAndHRRecords, codeRange, String(text[codeRange])))
                }
            }
        }

        let labMarkerPattern = #"(?:HbA1c|TSH|LDL|HDL|HIV|HCV|Creatinine|Glucose)[：:\s]+[^\n,;]{2,20}"#
        appendRegexMatches(
            pattern: labMarkerPattern,
            options: [.caseInsensitive],
            in: text,
            fullRange: fullRange,
            kind: .medicalAndHRRecords,
            captureGroup: 0,
            to: &results
        )

        let academicHRPattern = #"(?:GPA|CGPA|绩点|SAT|IELTS|TOEFL|Performance Rating|绩效)[：:\s]+([A-Za-z0-9.+/-]{1,16})"#
        appendRegexMatches(
            pattern: academicHRPattern,
            options: [.caseInsensitive],
            in: text,
            fullRange: fullRange,
            kind: .medicalAndHRRecords,
            captureGroup: 1,
            to: &results
        )

        let dobLabel = #"(?:DOB|Date of Birth|Birth Date|Birthday|Born|出生日期|生日|生年月日)"#
        let dobValue = #"(?:(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\s+\d{1,2},?\s+(?:19|20)\d{2}|\d{1,2}/\d{1,2}/(?:19|20)\d{2}|(?:明治|大正|昭和|平成|令和)\s?\d{1,2}年\d{1,2}月\d{1,2}日)"#
        let dobPattern = "\(dobLabel)\\s*[:：]?\\s*(\(dobValue))"
        appendRegexMatches(
            pattern: dobPattern,
            options: [.caseInsensitive],
            in: text,
            fullRange: fullRange,
            kind: .medicalAndHRRecords,
            captureGroup: 1,
            to: &results
        )
    }

    // MARK: - Checksum Validators

    private static func isValidSingaporeNRIC(_ raw: String) -> Bool {
        let chars = Array(raw.uppercased())
        guard chars.count == 9, let prefix = chars.first, let checkChar = chars.last else {
            return false
        }

        let weights = [2, 7, 6, 5, 4, 3, 2]
        var sum = 0
        for i in 0..<7 {
            guard let digit = chars[i + 1].wholeNumberValue else { return false }
            sum += digit * weights[i]
        }

        switch prefix {
        case "T", "G":
            sum += 4
        case "M":
            sum += 3
        case "S", "F":
            break
        default:
            return false
        }

        let remainder = sum % 11
        let table: [Character]
        switch prefix {
        case "S", "T":
            table = Array("JZIHGFEDCBA")
        case "F", "G":
            table = Array("XWUTRQPNMLK")
        case "M":
            table = Array("XWUTRQPNJLK")
        default:
            return false
        }

        return table[remainder] == checkChar
    }

    private static func isValidHongKongID(_ raw: String) -> Bool {
        let cleaned = raw.uppercased().filter { $0 != "(" && $0 != ")" }
        let chars = Array(cleaned)
        guard chars.count == 8 || chars.count == 9 else { return false }

        func letterValue(_ ch: Character) -> Int? {
            guard let ascii = ch.asciiValue, ascii >= 65 && ascii <= 90 else { return nil }
            return Int(ascii - 65) + 10
        }

        var sum = 0
        let digitStart: Int
        if chars.count == 8 {
            guard let v1 = letterValue(chars[0]) else { return false }
            sum += 36 * 9 + v1 * 8
            digitStart = 1
        } else {
            guard let v1 = letterValue(chars[0]), let v2 = letterValue(chars[1]) else { return false }
            sum += v1 * 9 + v2 * 8
            digitStart = 2
        }

        let weights = [7, 6, 5, 4, 3, 2]
        for i in 0..<6 {
            guard let digit = chars[digitStart + i].wholeNumberValue else { return false }
            sum += digit * weights[i]
        }

        let checkChar = chars[digitStart + 6]
        let checkValue: Int
        if checkChar == "A" {
            checkValue = 10
        } else if let digit = checkChar.wholeNumberValue {
            checkValue = digit
        } else {
            return false
        }

        return (sum + checkValue) % 11 == 0
    }

    private static func isValidTaiwanNationalID(_ raw: String) -> Bool {
        let chars = Array(raw.uppercased())
        guard chars.count == 10 else { return false }

        let letterCodes: [Character: Int] = [
            "A": 10, "B": 11, "C": 12, "D": 13, "E": 14, "F": 15, "G": 16, "H": 17, "I": 34,
            "J": 18, "K": 19, "L": 20, "M": 21, "N": 22, "O": 35, "P": 23, "Q": 24, "R": 25,
            "S": 26, "T": 27, "U": 28, "V": 29, "W": 32, "X": 30, "Y": 31, "Z": 33
        ]

        guard let code = letterCodes[chars[0]] else { return false }
        var sum = (code / 10) * 1 + (code % 10) * 9

        let weights = [8, 7, 6, 5, 4, 3, 2, 1, 1]
        for i in 0..<9 {
            guard let digit = chars[i + 1].wholeNumberValue else { return false }
            sum += digit * weights[i]
        }

        return sum % 10 == 0
    }

    // MARK: - Helpers

    private static func appendRegexMatches(
        pattern: String,
        options: NSRegularExpression.Options = [],
        in text: String,
        fullRange: NSRange,
        kind: SensitiveEntityKind,
        captureGroup: Int,
        to results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return }
        regex.enumerateMatches(in: text, options: [], range: fullRange) { match, _, _ in
            guard let match, captureGroup < match.numberOfRanges else { return }
            let targetRange = match.range(at: captureGroup)
            guard targetRange.location != NSNotFound,
                  let range = Range(targetRange, in: text) else { return }
            results.append((kind, range, String(text[range])))
        }
    }

    private static func hasNearbyKeyword(
        in nsText: NSString,
        around targetRange: NSRange,
        radius: Int,
        keywords: [String]
    ) -> Bool {
        let start = max(0, targetRange.location - radius)
        let end = min(nsText.length, targetRange.location + targetRange.length + radius)
        guard end > start else { return false }
        let context = nsText.substring(with: NSRange(location: start, length: end - start)).lowercased()
        return keywords.contains { context.contains($0) }
    }

    private static func deduplicateAndSortGlobalPII(
        _ items: [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) -> [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] {
        struct Key: Hashable {
            let kind: SensitiveEntityKind
            let lower: String.Index
            let upper: String.Index
        }

        var seen = Set<Key>()
        var unique: [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] = []
        unique.reserveCapacity(items.count)

        for item in items {
            let key = Key(kind: item.kind, lower: item.range.lowerBound, upper: item.range.upperBound)
            if seen.insert(key).inserted {
                unique.append(item)
            }
        }

        unique.sort { lhs, rhs in
            if lhs.range.lowerBound != rhs.range.lowerBound {
                return lhs.range.lowerBound < rhs.range.lowerBound
            }
            return lhs.range.upperBound < rhs.range.upperBound
        }

        return unique
    }
}
