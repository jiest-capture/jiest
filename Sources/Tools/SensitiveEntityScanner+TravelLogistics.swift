import Foundation

extension SensitiveEntityScanner {
    static func matchTravelLogisticsEntities(
        in text: String,
        enabledKinds: Set<SensitiveEntityKind>
    ) -> [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] {
        guard !text.isEmpty else { return [] }

        let wantsTravel = enabledKinds.contains(.travelAndOrders)
        let wantsLocation = enabledKinds.contains(.locationAndVehicles)
        guard wantsTravel || wantsLocation else { return [] }

        let fullRange = NSRange(text.startIndex..., in: text)
        var results: [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] = []
        var seen: Set<SeenKey> = []

        @inline(__always)
        func appendMatch(kind: SensitiveEntityKind, nsRange: NSRange) {
            guard nsRange.location != NSNotFound,
                  nsRange.length > 0,
                  let range = Range(nsRange, in: text)
            else { return }
            let key = SeenKey(kind: kind, location: nsRange.location, length: nsRange.length)
            guard seen.insert(key).inserted else { return }
            results.append((kind: kind, range: range, match: String(text[range])))
        }

        if wantsTravel {
            for match in airlinePNRRegex.matches(in: text, options: [], range: fullRange) {
                let valueRange = match.range(at: 1)
                guard let range = Range(valueRange, in: text) else { continue }
                let candidate = text[range]
                if candidate.contains(where: { $0.isLetter }) {
                    appendMatch(kind: .travelAndOrders, nsRange: valueRange)
                }
            }

            for match in airlineETicketRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .travelAndOrders, nsRange: match.range(at: 1))
            }

            for match in lodgingAccessCodeRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .travelAndOrders, nsRange: match.range(at: 1))
            }

            for match in courierDirectRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .travelAndOrders, nsRange: match.range)
            }

            for match in courierAnchoredRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .travelAndOrders, nsRange: match.range(at: 1))
            }

            for match in amazonOrderRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .travelAndOrders, nsRange: match.range)
            }
            for match in orderAnchoredRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .travelAndOrders, nsRange: match.range(at: 1))
            }

            for match in pickupCodeRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .travelAndOrders, nsRange: match.range(at: 1))
            }

            for match in invoiceAnchoredRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .travelAndOrders, nsRange: match.range(at: 1))
            }

            for match in chinaUSCCRegex.matches(in: text, options: [], range: fullRange) {
                if hasContext(in: text, around: match.range, regex: chinaUSCCContextRegex) {
                    appendMatch(kind: .travelAndOrders, nsRange: match.range)
                }
            }

            for match in usEINRegex.matches(in: text, options: [], range: fullRange) {
                if hasContext(in: text, around: match.range, regex: usEINContextRegex) {
                    appendMatch(kind: .travelAndOrders, nsRange: match.range)
                }
            }

            for match in euVATRegex.matches(in: text, options: [], range: fullRange) {
                if hasContext(in: text, around: match.range, regex: euVATContextRegex) {
                    appendMatch(kind: .travelAndOrders, nsRange: match.range)
                }
            }
        }

        if wantsLocation {
            for regex in gpsRegexes {
                for match in regex.matches(in: text, options: [], range: fullRange) {
                    appendMatch(kind: .locationAndVehicles, nsRange: match.range)
                }
            }

            for match in chinaPlateRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .locationAndVehicles, nsRange: match.range)
            }

            for match in singaporePlateRegex.matches(in: text, options: [], range: fullRange) {
                guard let range = Range(match.range, in: text) else { continue }
                let candidate = text[range]
                let hasKnownPrefix = singaporePlatePrefixes.contains { candidate.hasPrefix($0) }
                if hasKnownPrefix || hasContext(in: text, around: match.range, regex: singaporePlateContextRegex) {
                    appendMatch(kind: .locationAndVehicles, nsRange: match.range)
                }
            }

            for match in plateAnchoredRegex.matches(in: text, options: [], range: fullRange) {
                let rawRange = match.range(at: 1)
                guard let trimmed = trimmedNSRange(of: rawRange, in: text) else { continue }
                appendMatch(kind: .locationAndVehicles, nsRange: trimmed)
            }

            for match in vinCandidateRegex.matches(in: text, options: [], range: fullRange) {
                guard let range = Range(match.range, in: text) else { continue }
                if isValidVIN(String(text[range])) {
                    appendMatch(kind: .locationAndVehicles, nsRange: match.range)
                }
            }

            for match in vinAnchoredRegex.matches(in: text, options: [], range: fullRange) {
                appendMatch(kind: .locationAndVehicles, nsRange: match.range(at: 1))
            }
        }

        return results
    }

    // MARK: - ISO 3779 VIN Check Digit Validation

    static func isValidVIN(_ vin: String) -> Bool {
        let chars = Array(vin.uppercased())
        guard chars.count == 17 else { return false }

        var sum = 0
        for (index, ch) in chars.enumerated() {
            guard let value = vinTransliteration[ch] else { return false }
            sum += value * vinWeights[index]
        }

        let remainder = sum % 11
        let expectedCheckDigit: Character = remainder == 10 ? "X" : Character(String(remainder))
        return chars[8] == expectedCheckDigit
    }

    // MARK: - Helpers

    private struct SeenKey: Hashable, Sendable {
        let kind: SensitiveEntityKind
        let location: Int
        let length: Int
    }

    private static let contextWindowRadius = 48

    private static func hasContext(
        in text: String,
        around target: NSRange,
        regex: NSRegularExpression
    ) -> Bool {
        guard let targetRange = Range(target, in: text) else { return false }
        let start = text.index(
            targetRange.lowerBound,
            offsetBy: -contextWindowRadius,
            limitedBy: text.startIndex
        ) ?? text.startIndex
        let end = text.index(
            targetRange.upperBound,
            offsetBy: contextWindowRadius,
            limitedBy: text.endIndex
        ) ?? text.endIndex
        let windowRange = NSRange(start..<end, in: text)
        return regex.firstMatch(in: text, options: [], range: windowRange) != nil
    }

    private static func trimmedNSRange(of nsRange: NSRange, in text: String) -> NSRange? {
        guard let range = Range(nsRange, in: text) else { return nil }
        var lower = range.lowerBound
        var upper = range.upperBound

        while lower < upper && text[lower].isWhitespace {
            lower = text.index(after: lower)
        }
        while upper > lower && text[text.index(before: upper)].isWhitespace {
            upper = text.index(before: upper)
        }
        guard lower < upper else { return nil }
        return NSRange(lower..<upper, in: text)
    }

    private static func makeRegex(
        _ pattern: String,
        options: NSRegularExpression.Options = []
    ) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid regex pattern: \(pattern) — \(error)")
        }
    }

    // MARK: - Constants & Precompiled Regular Expressions

    private static let vinWeights: [Int] = [
        8, 7, 6, 5, 4, 3, 2, 10, 0, 9, 8, 7, 6, 5, 4, 3, 2
    ]

    private static let vinTransliteration: [Character: Int] = [
        "0": 0, "1": 1, "2": 2, "3": 3, "4": 4,
        "5": 5, "6": 6, "7": 7, "8": 8, "9": 9,
        "A": 1, "B": 2, "C": 3, "D": 4, "E": 5, "F": 6, "G": 7, "H": 8,
        "J": 1, "K": 2, "L": 3, "M": 4, "N": 5, "P": 7, "R": 9,
        "S": 2, "T": 3, "U": 4, "V": 5, "W": 6, "X": 7, "Y": 8, "Z": 9
    ]

    private static let singaporePlatePrefixes: [String] = [
        "SBA", "SC", "SD", "SE", "SF", "SG", "SH", "SJ", "SK", "SL", "SM", "SN"
    ]

    private static let airlinePNRRegex = makeRegex(
        #"(?i:PNR|Booking\s*Ref|Record\s*Locator|Confirmation(?:\s*Code)?|Itinerary|预订编号|订座记录)[：:\s#]+([A-Z0-9]{6})\b"#
    )
    private static let airlineETicketRegex = makeRegex(
        #"(?i:e-?ticket|ETKT|Ticket(?:\s*No\.?|\s*#)?|票号|客票号)[：:\s#]+(\d{3}[-\s]?\d{10})\b"#
    )
    private static let lodgingAccessCodeRegex = makeRegex(
        #"(?i:PIN|Access\s*Code|Door\s*Code|Keypad|Lockbox|Entry\s*Code|Check-in\s*Code|Gate\s*Code|门锁密码|入住密码|开锁密码)[：:\s#]+(\d{4,8}[#*]?)(?![A-Za-z0-9])"#
    )
    private static let courierDirectRegex = makeRegex(
        #"\b(?:1Z[A-Z0-9]{16}|SF\d{12,15}|SPX[A-Z]{2}\d{10,14}|(?:JD|YT|ZTO|STO|YD)\d{10,16})\b"#
    )
    private static let courierAnchoredRegex = makeRegex(
        #"(?i:Tracking(?:\s*#|\s*No\.?)?|Waybill|运单号|物流单号|快递单号)[：:\s]+([A-Za-z0-9-]{8,26})\b"#
    )
    private static let amazonOrderRegex = makeRegex(
        #"\b\d{3}-\d{7}-\d{7}\b"#
    )
    private static let orderAnchoredRegex = makeRegex(
        #"(?i:Order(?:\s*#|\s*ID|\s*No\.?|\s*SN)?|RMA|订单号|订单编号|售后单号)[：:\s]+([A-Za-z0-9-]{8,24})\b"#
    )
    private static let pickupCodeRegex = makeRegex(
        #"(?i:取件码|提货码|Pickup\s*Code|Locker\s*PIN|Collection\s*Code)[：:\s]+([A-Za-z0-9-]{4,12})\b"#
    )
    private static let invoiceAnchoredRegex = makeRegex(
        #"(?i:发票号码|发票代码|Invoice\s*#)[：:\s]*([A-Za-z0-9-]{6,24})\b"#
    )
    private static let chinaUSCCRegex = makeRegex(
        #"\b[0-9A-HJ-NPQRTUWXY]{2}\d{6}[0-9A-HJ-NPQRTUWXY]{10}\b"#
    )
    private static let chinaUSCCContextRegex = makeRegex(
        #"(?i:税号|纳税人识别号|信用代码|USCC|Tax\s*ID)"#
    )
    private static let usEINRegex = makeRegex(
        #"\b\d{2}-\d{7}\b"#
    )
    private static let usEINContextRegex = makeRegex(
        #"(?i:\bEIN\b|Tax\s*ID)"#
    )
    private static let euVATRegex = makeRegex(
        #"\b[A-Z]{2}[0-9A-Z]{8,12}\b"#
    )
    private static let euVATContextRegex = makeRegex(
        #"(?i:\bVAT\b)"#
    )

    private static let gpsDecimalRegex = makeRegex(
        #"(?<![A-Za-z0-9.])[-+]?(?:[1-8]?\d\.\d{4,}|90\.0+)\s*,\s*[-+]?(?:1[0-7]\d\.\d{4,}|\d{1,2}\.\d{4,}|180\.0+)(?!\d)"#
    )
    private static let gpsDMSRegex = makeRegex(
        #"\b\d{1,3}°\s?\d{1,2}['′]\s?\d{1,2}(?:\.\d+)?["″]?\s?[NS]\s*,?\s*\d{1,3}°\s?\d{1,2}['′]\s?\d{1,2}(?:\.\d+)?["″]?\s?[EW]\b"#
    )
    private static let gpsMapsURLRegex = makeRegex(
        #"@[-+]?\d{1,2}\.\d{4,},[-+]?\d{1,3}\.\d{4,}"#
    )
    private static let plusCodeRegex = makeRegex(
        #"\b[23456789CFGHJMPQRVWX]{4,8}\+[23456789CFGHJMPQRVWX]{2,3}\b"#
    )
    private static let gpsRegexes: [NSRegularExpression] = [
        gpsDecimalRegex,
        gpsDMSRegex,
        gpsMapsURLRegex,
        plusCodeRegex
    ]

    private static let chinaPlateRegex = makeRegex(
        #"[京津沪渝冀豫云辽黑湘皖鲁新苏浙赣鄂桂甘晋蒙陕吉闽贵粤青藏川宁琼][A-Z][·•\- ]?[A-Z0-9]{5,6}(?![A-Z0-9])"#
    )
    private static let singaporePlateRegex = makeRegex(
        #"\bS[A-Z]{1,2}\d{1,4}[A-Z]\b"#
    )
    private static let singaporePlateContextRegex = makeRegex(
        #"(?i:plate|vehicle|car|taxi|grab|gojek|tada|ryde|phv|ride|licen[cs]e|reg(?:istration)?|车牌|车辆)"#
    )
    private static let plateAnchoredRegex = makeRegex(
        #"(?i:Plate|License\s*Plate|Vehicle\s*Reg|车牌号?)[：:\s]+([A-Z0-9 -]{5,10})\b"#
    )

    private static let vinCandidateRegex = makeRegex(
        #"\b[A-HJ-NPR-Z0-9]{17}\b"#
    )
    private static let vinAnchoredRegex = makeRegex(
        #"(?i:VIN|Chassis|车架号)[：:\s#]+([A-HJ-NPR-Z0-9]{17})\b"#
    )
}
