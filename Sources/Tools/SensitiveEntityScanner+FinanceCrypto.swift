import Foundation

extension SensitiveEntityScanner {

    // MARK: - Finance & Crypto Extended Matcher

    /// Matches opt-in finance & cryptocurrency sensitive entities:
    /// - `.cryptoSecretsAndWallets`: BIP-39 seed phrases (12/24 words), BTC/ETH/TRON/Solana addresses, xprv/WIF keys
    /// - `.bankAndCardDetails`: IBAN (Mod-97), SWIFT/BIC, US ABA routing (checksum), UK sort code, CVV/CVC, card expiry, bank account numbers
    /// - `.moneyFigures`: Currency-prefixed/suffixed monetary amounts and labeled balances/salaries
    public static func matchFinanceCryptoEntities(
        in text: String,
        enabledKinds: Set<SensitiveEntityKind>
    ) -> [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] {
        let wantCrypto = enabledKinds.contains(.cryptoSecretsAndWallets)
        let wantBank = enabledKinds.contains(.bankAndCardDetails)
        let wantMoney = enabledKinds.contains(.moneyFigures)
        guard wantCrypto || wantBank || wantMoney else { return [] }

        var results: [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] = []
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        if wantCrypto {
            // 1. BIP-39 seed phrases (12 or 24 consecutive lowercase BIP-39 words)
            for hit in detectBIP39SeedPhrases(in: text) {
                results.append((.cryptoSecretsAndWallets, hit.range, hit.match))
            }

            // 2. Extended private keys (xprv/yprv/zprv/tprv)
            appendRegexMatches(
                regex: FinanceCryptoPatterns.xprvKey,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .cryptoSecretsAndWallets,
                into: &results
            )

            // 3. Bitcoin Bech32 (bc1q / bc1p)
            appendRegexMatches(
                regex: FinanceCryptoPatterns.btcBech32,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .cryptoSecretsAndWallets,
                into: &results
            )

            // 4. Ethereum / EVM 0x addresses (40 hex chars)
            appendRegexMatches(
                regex: FinanceCryptoPatterns.ethAddress,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .cryptoSecretsAndWallets,
                into: &results
            )

            // 5. Bitcoin Legacy / P2SH (1... or 3..., 26-35 Base58 chars, require mixed digits + letters)
            for match in FinanceCryptoPatterns.btcLegacy.matches(in: text, options: [], range: fullRange) {
                guard let swiftRange = Range(match.range, in: text) else { continue }
                let token = String(text[swiftRange])
                if hasMixedAlphaNumeric(token) && hasMixedCase(token) {
                    results.append((.cryptoSecretsAndWallets, swiftRange, token))
                }
            }

            // 6. TRON TRC-20 addresses (T + 33 Base58 chars, mixed digits + mixed case)
            for match in FinanceCryptoPatterns.tronAddress.matches(in: text, options: [], range: fullRange) {
                guard let swiftRange = Range(match.range, in: text) else { continue }
                let token = String(text[swiftRange])
                if hasMixedAlphaNumeric(token) && hasMixedCase(token) {
                    results.append((.cryptoSecretsAndWallets, swiftRange, token))
                }
            }

            // 7. Context-anchored Solana / WIF / Wallet private key
            appendRegexMatches(
                regex: FinanceCryptoPatterns.labeledSolanaOrWIF,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .cryptoSecretsAndWallets,
                into: &results
            )
        }

        if wantBank {
            // 1. IBAN with ISO-13616 Mod-97 checksum validation
            for match in FinanceCryptoPatterns.ibanCandidate.matches(in: text, options: [], range: fullRange) {
                guard let swiftRange = Range(match.range, in: text) else { continue }
                let candidate = String(text[swiftRange])
                if isValidIBAN(candidate) {
                    results.append((.bankAndCardDetails, swiftRange, candidate))
                }
            }

            // 2. Context-anchored SWIFT / BIC code
            appendRegexMatches(
                regex: FinanceCryptoPatterns.swiftBic,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .bankAndCardDetails,
                into: &results
            )

            // 3. Context-anchored US ABA Routing number (9 digits + ABA checksum)
            for match in FinanceCryptoPatterns.usRouting.matches(in: text, options: [], range: fullRange) {
                guard match.numberOfRanges >= 2,
                      let fullSwiftRange = Range(match.range, in: text),
                      let digitsRange = Range(match.range(at: 1), in: text) else { continue }
                let digits = String(text[digitsRange])
                if isValidABARouting(digits) {
                    results.append((.bankAndCardDetails, fullSwiftRange, String(text[fullSwiftRange])))
                }
            }

            // 4. Context-anchored UK Sort Code (XX-XX-XX)
            appendRegexMatches(
                regex: FinanceCryptoPatterns.ukSortCode,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .bankAndCardDetails,
                into: &results
            )

            // 5. Context-anchored CVV / CV2 / CVC / Security Code (redact only the 3–4 digits)
            for match in FinanceCryptoPatterns.cvvCode.matches(in: text, options: [], range: fullRange) {
                guard match.numberOfRanges >= 2,
                      let digitsRange = Range(match.range(at: 1), in: text) else { continue }
                results.append((.bankAndCardDetails, digitsRange, String(text[digitsRange])))
            }

            // 6. Context-anchored Card Expiry (MM/YY or MM/YYYY)
            appendRegexMatches(
                regex: FinanceCryptoPatterns.cardExpiry,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .bankAndCardDetails,
                into: &results
            )

            // 7. Context-anchored Bank Account Number
            appendRegexMatches(
                regex: FinanceCryptoPatterns.bankAccountNumber,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .bankAndCardDetails,
                into: &results
            )
        }

        if wantMoney {
            // 1. Currency-prefixed amounts ($1,234.56, ¥88,000, USD 500, etc.)
            appendRegexMatches(
                regex: FinanceCryptoPatterns.currencyPrefixed,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .moneyFigures,
                into: &results
            )

            // 2. Chinese / word currency-suffixed amounts (12,500元, 35万元, 500美元)
            appendRegexMatches(
                regex: FinanceCryptoPatterns.currencySuffixed,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .moneyFigures,
                into: &results
            )

            // 3. Labeled financial figures (Balance: 45,200.00 / 余额：12800.50)
            appendRegexMatches(
                regex: FinanceCryptoPatterns.labeledMoneyFigure,
                in: text,
                nsText: nsText,
                fullRange: fullRange,
                kind: .moneyFigures,
                into: &results
            )
        }

        return deduplicateOverlapping(results, in: text)
    }

    // MARK: - Helpers

    private static func appendRegexMatches(
        regex: NSRegularExpression,
        in text: String,
        nsText: NSString,
        fullRange: NSRange,
        kind: SensitiveEntityKind,
        into results: inout [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)]
    ) {
        for match in regex.matches(in: text, options: [], range: fullRange) {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            results.append((kind, swiftRange, String(text[swiftRange])))
        }
    }

    private static func hasMixedAlphaNumeric(_ s: String) -> Bool {
        var hasDigit = false
        var hasLetter = false
        for scalar in s.unicodeScalars {
            if CharacterSet.decimalDigits.contains(scalar) { hasDigit = true }
            else if CharacterSet.letters.contains(scalar) { hasLetter = true }
            if hasDigit && hasLetter { return true }
        }
        return false
    }

    private static func hasMixedCase(_ s: String) -> Bool {
        var hasUpper = false
        var hasLower = false
        for scalar in s.unicodeScalars {
            if CharacterSet.uppercaseLetters.contains(scalar) { hasUpper = true }
            else if CharacterSet.lowercaseLetters.contains(scalar) { hasLower = true }
            if hasUpper && hasLower { return true }
        }
        return false
    }

    /// Validates an IBAN using ISO-13616 Mod-97.
    private static func isValidIBAN(_ raw: String) -> Bool {
        let cleaned = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        guard cleaned.count >= 15, cleaned.count <= 34 else { return false }
        let chars = Array(cleaned)
        guard chars[0].isASCII && chars[0].isLetter,
              chars[1].isASCII && chars[1].isLetter,
              chars[2].isASCII && chars[2].isNumber,
              chars[3].isASCII && chars[3].isNumber else {
            return false
        }
        let rearranged = chars[4...] + chars[0..<4]
        var remainder = 0
        for ch in rearranged {
            if let d = ch.wholeNumberValue {
                remainder = (remainder * 10 + d) % 97
            } else if let ascii = ch.asciiValue, ascii >= 65, ascii <= 90 {
                let val = Int(ascii - 55) // A=10 ... Z=35
                remainder = (remainder * 100 + val) % 97
            } else {
                return false
            }
        }
        return remainder == 1
    }

    /// Validates a 9-digit US ABA routing number checksum.
    private static func isValidABARouting(_ digits: String) -> Bool {
        let nums = digits.compactMap(\.wholeNumberValue)
        guard nums.count == 9 else { return false }
        let sum = 3 * (nums[0] + nums[3] + nums[6])
            + 7 * (nums[1] + nums[4] + nums[7])
            + (nums[2] + nums[5] + nums[8])
        return sum % 10 == 0 && sum > 0
    }

    /// Detects 12-word or 24-word runs of BIP-39 mnemonic words (allowing optional numbering like `1. abandon`).
    private static func detectBIP39SeedPhrases(in text: String) -> [(range: Range<String.Index>, match: String)] {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let tokenMatches = FinanceCryptoPatterns.wordToken.matches(in: text, options: [], range: fullRange)
        guard tokenMatches.count >= 12 else { return [] }

        var tokens: [(word: String, range: Range<String.Index>)] = []
        tokens.reserveCapacity(tokenMatches.count)
        for m in tokenMatches {
            guard let r = Range(m.range, in: text) else { continue }
            tokens.append((String(text[r]).lowercased(), r))
        }

        var hits: [(range: Range<String.Index>, match: String)] = []
        var i = 0
        while i < tokens.count {
            if !FinanceCryptoPatterns.bip39Words.contains(tokens[i].word) {
                i += 1
                continue
            }
            var j = i + 1
            while j < tokens.count && FinanceCryptoPatterns.bip39Words.contains(tokens[j].word) {
                // Ensure gap between consecutive tokens is only whitespace, punctuation, or short index numbers
                let gap = text[tokens[j - 1].range.upperBound..<tokens[j].range.lowerBound]
                // A label such as "Seed:" is itself a dictionary word.
                if gap.count > 8 || gap.contains(where: { $0.isLetter || ":：=".contains($0) }) {
                    break
                }
                j += 1
            }
            let runLength = j - i
            if runLength == 12 || runLength == 15 || runLength == 18 || runLength == 21 || runLength == 24 {
                let startIdx = tokens[i].range.lowerBound
                let endIdx = tokens[j - 1].range.upperBound
                let span = startIdx..<endIdx
                hits.append((span, String(text[span])))
            }
            i = j
        }
        return hits
    }

    private static func deduplicateOverlapping(
        _ items: [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)],
        in text: String
    ) -> [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] {
        guard items.count > 1 else { return items }
        let sorted = items.sorted { a, b in
            if a.range.lowerBound != b.range.lowerBound {
                return a.range.lowerBound < b.range.lowerBound
            }
            return a.match.count > b.match.count
        }
        var kept: [(kind: SensitiveEntityKind, range: Range<String.Index>, match: String)] = []
        for item in sorted {
            if let last = kept.last, last.kind == item.kind, item.range.lowerBound < last.range.upperBound {
                if item.range.upperBound > last.range.upperBound {
                    let combined = last.range.lowerBound..<item.range.upperBound
                    kept[kept.count - 1] = (item.kind, combined, String(text[combined]))
                }
                continue
            }
            kept.append(item)
        }
        return kept
    }
}

// MARK: - Compiled Patterns & BIP-39 Dictionary

private enum FinanceCryptoPatterns {
    static let xprvKey = try! NSRegularExpression(
        pattern: #"\b(?:xprv|yprv|zprv|tprv)[1-9A-HJ-NP-Za-km-z]{100,112}\b"#
    )
    static let btcBech32 = try! NSRegularExpression(
        pattern: #"\bbc1[qp][ac-hj-np-z02-9]{38,58}\b"#,
        options: [.caseInsensitive]
    )
    static let ethAddress = try! NSRegularExpression(
        pattern: #"\b0x[0-9a-fA-F]{40}\b"#
    )
    static let btcLegacy = try! NSRegularExpression(
        pattern: #"\b[13][a-km-zA-HJ-NP-Z1-9]{25,34}\b"#
    )
    static let tronAddress = try! NSRegularExpression(
        pattern: #"\bT[1-9A-HJ-NP-Za-km-z]{33}\b"#
    )
    static let labeledSolanaOrWIF = try! NSRegularExpression(
        pattern: #"(?i)(?:solana|sol(?:\s+wallet)?|wif|wallet\s+priv(?:ate)?\s*key|私钥)\s*[:：#]?\s*[1-9A-HJ-NP-Za-km-z]{32,52}\b"#
    )

    static let ibanCandidate = try! NSRegularExpression(
        pattern: #"\b[A-Z]{2}\d{2}(?:[ -]?[A-Z0-9]{4}){2,7}(?:[ -]?[A-Z0-9]{1,4})?\b"#
    )
    static let swiftBic = try! NSRegularExpression(
        pattern: #"(?i)\b(?:SWIFT|BIC)(?:\s*/\s*(?:SWIFT|BIC))?(?:\s*Code)?\s*[:：#]?\s*[A-Z]{4}[A-Z]{2}[A-Z0-9]{2}(?:[A-Z0-9]{3})?\b"#
    )
    static let usRouting = try! NSRegularExpression(
        pattern: #"(?i)\b(?:ABA|RTN|Routing(?:\s*(?:No\.?|Number|#))?)\s*[:：#]?\s*(\d{9})\b"#
    )
    static let ukSortCode = try! NSRegularExpression(
        pattern: #"(?i)\b(?:sort\s*code|sc)\s*[:：#]?\s*\d{2}-\d{2}-\d{2}\b"#
    )
    static let cvvCode = try! NSRegularExpression(
        pattern: #"(?i)(?:\b(?:CVV2?|CV2|CVC2?|CID|CSC|Security\s*Code)\b|安全码|卡背面)\s*[:：#]?\s*(\d{3,4})\b"#
    )
    static let cardExpiry = try! NSRegularExpression(
        pattern: #"(?i)(?:\b(?:EXP(?:IRY)?|VALID\s*THRU)\b|有效期)\s*[:：]?\s*(?:0[1-9]|1[0-2])\s*/\s*(?:\d{2}|\d{4})\b"#
    )
    static let bankAccountNumber = try! NSRegularExpression(
        pattern: #"(?i)(?:银行账号|银行卡号|收款账号|账号|账户|\b(?:Bank\s*)?Account(?:\s*(?:No\.?|Number|#))?\b|\bAcct\s*#?)\s*[:：]?\s*\d[\d -]{7,22}\d\b"#
    )

    static let currencyPrefixed = try! NSRegularExpression(
        pattern: #"(?:(?:US|HK|NT|S|A|C)\$|[$€£¥￥₹₩₽]|\b(?:USD|CNY|RMB|EUR|GBP|JPY|HKD|SGD|AUD|CAD)\b)\s?\d+(?:,\d{3})*(?:\.\d{1,2})?(?:\s?[KMBkmb万亿])?"#
    )
    static let currencySuffixed = try! NSRegularExpression(
        pattern: #"\b\d{1,3}(?:,\d{3})*(?:\.\d{1,2})?\s?(?:万元|亿元|元|人民币|美元|港币|欧元|英镑|日元)|\b\d+(?:\.\d{1,2})?\s?(?:万元|亿元|元|人民币|美元|港币|欧元|英镑|日元)"#
    )
    static let labeledMoneyFigure = try! NSRegularExpression(
        pattern: #"(?i)(?:余额|总计|实付|应付|工资|薪资|月薪|年薪|收入|净资产|\b(?:Balance|Total|Subtotal|Salary|Compensation|Net\s*Worth|Amount\s*Due)\b)\s*[:：]?\s*\d{1,3}(?:,\d{3})+(?:\.\d{1,2})?"#
    )

    static let wordToken = try! NSRegularExpression(pattern: #"\b[a-zA-Z]{3,8}\b"#)

    /// High-coverage BIP-39 English wordlist subset covering standard test vectors and common mnemonic words.
    static let bip39Words: Set<String> = [
        "abandon", "ability", "able", "about", "above", "absent", "absorb", "abstract", "absurd", "abuse",
        "access", "accident", "account", "accuse", "achieve", "acid", "acoustic", "acquire", "across", "act",
        "action", "actor", "actress", "actual", "adapt", "add", "addict", "address", "adjust", "admit",
        "adult", "advance", "advice", "aerobic", "affair", "afford", "afraid", "again", "age", "agent",
        "agree", "ahead", "aim", "air", "airport", "aisle", "alarm", "album", "alcohol", "alert",
        "alien", "all", "alley", "allow", "almost", "alone", "alpha", "already", "also", "alter",
        "always", "amateur", "amazing", "among", "amount", "amused", "analyst", "anchor", "ancient", "anger",
        "angle", "angry", "animal", "ankle", "announce", "annual", "another", "answer", "antenna", "antique",
        "anxiety", "any", "apart", "apology", "appear", "apple", "approve", "april", "arch", "arctic",
        "area", "arena", "argue", "arm", "armed", "armor", "army", "around", "arrange", "arrest",
        "arrive", "arrow", "art", "artefact", "artist", "artwork", "ask", "aspect", "assault", "asset",
        "assist", "assume", "asthma", "athlete", "atom", "attack", "attend", "attitude", "attract", "auction",
        "audit", "august", "aunt", "author", "auto", "autumn", "average", "avocado", "avoid", "awake",
        "aware", "away", "awesome", "awful", "awkward", "axis", "baby", "bachelor", "bacon", "badge",
        "bag", "balance", "balcony", "ball", "bamboo", "banana", "banner", "bar", "barely", "bargain",
        "barrel", "base", "basic", "basket", "battle", "beach", "bean", "beauty", "because", "become",
        "beef", "before", "begin", "behave", "behind", "believe", "below", "belt", "bench", "benefit",
        "best", "betray", "better", "between", "beyond", "bicycle", "bid", "bike", "bind", "biology",
        "bird", "birth", "bitter", "black", "blade", "blame", "blanket", "blast", "bleak", "bless",
        "blind", "blood", "blossom", "blouse", "blue", "blur", "blush", "board", "boat", "body",
        "boil", "bomb", "bone", "bonus", "book", "boost", "border", "boring", "borrow", "boss",
        "bottom", "bounce", "box", "boy", "bracket", "brain", "brand", "brass", "brave", "bread",
        "breeze", "brick", "bridge", "brief", "bright", "bring", "brisk", "broccoli", "broken", "bronze",
        "broom", "brother", "brown", "brush", "bubble", "buddy", "budget", "buffalo", "build", "bulb",
        "bulk", "bullet", "bundle", "bunker", "burden", "burger", "burst", "bus", "business", "busy",
        "butter", "buyer", "buzz", "cabbage", "cabin", "cable", "cactus", "cage", "cake", "call",
        "calm", "camera", "camp", "can", "canal", "cancel", "candy", "cannon", "canoe", "canvas",
        "canyon", "capable", "capital", "captain", "car", "carbon", "card", "cargo", "carpet", "carry",
        "cart", "case", "cash", "casino", "castle", "casual", "cat", "catalog", "catch", "category",
        "cattle", "caught", "cause", "caution", "cave", "ceiling", "celery", "cement", "census", "century",
        "cereal", "certain", "chair", "chalk", "champion", "change", "chaos", "chapter", "charge", "chase",
        "chat", "cheap", "check", "cheese", "chef", "cherry", "chest", "chicken", "chief", "child",
        "chimney", "choice", "choose", "chronic", "chuckle", "chunk", "churn", "cigar", "cinnamon", "circle",
        "citizen", "city", "civil", "claim", "clap", "clarify", "claw", "clay", "clean", "clerk",
        "clever", "click", "client", "cliff", "climb", "clinic", "clip", "clock", "clog", "close",
        "cloth", "cloud", "clown", "club", "clump", "cluster", "clutch", "coach", "coast", "coconut",
        "code", "coffee", "coil", "coin", "collect", "color", "column", "combine", "come", "comfort",
        "comic", "common", "company", "concert", "conduct", "confirm", "congress", "connect", "consider", "control",
        "convince", "cook", "cool", "copper", "copy", "coral", "core", "corn", "correct", "cost",
        "cotton", "couch", "country", "couple", "course", "cousin", "cover", "coyote", "crack", "cradle",
        "craft", "cram", "crane", "crash", "crater", "crawl", "crazy", "cream", "credit", "creek",
        "crew", "cricket", "crime", "crisp", "critic", "crop", "cross", "crouch", "crowd", "crucial",
        "cruel", "cruise", "crumble", "crunch", "crush", "cry", "crystal", "cube", "culture", "cup",
        "cupboard", "curious", "current", "curtain", "curve", "cushion", "custom", "cute", "cycle", "dad",
        "damage", "damp", "dance", "danger", "daring", "dash", "daughter", "dawn", "day", "deal",
        "debate", "debris", "decade", "december", "decide", "decline", "decorate", "decrease", "deer", "defense",
        "define", "defy", "degree", "delay", "deliver", "demand", "demise", "denial", "dentist", "deny",
        "depart", "depend", "deposit", "depth", "deputy", "derive", "describe", "desert", "design", "desk",
        "despair", "destroy", "detail", "detect", "develop", "device", "devote", "diagram", "dial", "diamond",
        "diary", "dice", "diesel", "diet", "differ", "digital", "dignity", "dilemma", "dinner", "dinosaur",
        "direct", "dirt", "disagree", "discover", "disease", "dish", "dismiss", "disorder", "display", "distance",
        "divert", "divide", "divorce", "dizzy", "doctor", "document", "dog", "doll", "dolphin", "domain",
        "donate", "donkey", "donor", "door", "dose", "double", "dove", "draft", "dragon", "drama",
        "drastic", "draw", "dream", "dress", "drift", "drill", "drink", "drip", "drive", "drop",
        "drum", "dry", "duck", "dumb", "dune", "during", "dust", "dutch", "duty", "dwarf",
        "dynamic", "eager", "eagle", "early", "earn", "earth", "easily", "east", "easy", "echo",
        "ecology", "economy", "edge", "edit", "educate", "effort", "egg", "eight", "either", "elbow",
        "elder", "electric", "elegant", "element", "elephant", "elevator", "elite", "else", "embark", "embody",
        "embrace", "emerge", "emotion", "employ", "empower", "empty", "enable", "enact", "end", "endless",
        "endorse", "enemy", "energy", "enforce", "engage", "engine", "enhance", "enjoy", "enlist", "enough",
        "enrich", "enroll", "ensure", "enter", "entire", "entry", "envelope", "episode", "equal", "equip",
        "era", "erase", "erode", "erosion", "error", "erupt", "escape", "essay", "essence", "estate",
        "eternal", "ethics", "evidence", "evil", "evoke", "evolve", "exact", "example", "excess", "exchange",
        "excite", "exclude", "excuse", "execute", "exercise", "exhaust", "exhibit", "exile", "exist", "exit",
        "exotic", "expand", "expect", "expire", "explain", "expose", "express", "extend", "extra", "eye",
        "eyebrow", "fabric", "face", "faculty", "fade", "faint", "faith", "fall", "false", "fame",
        "family", "famous", "fan", "fancy", "fantasy", "farm", "fashion", "fat", "fatal", "father",
        "fatigue", "fault", "favorite", "feature", "february", "federal", "fee", "feed", "feel", "female",
        "fence", "festival", "fetch", "fever", "few", "fiber", "fiction", "field", "figure", "file",
        "film", "filter", "final", "find", "fine", "finger", "finish", "fire", "firm", "first",
        "fiscal", "fish", "fit", "fitness", "fix", "flag", "flame", "flash", "flat", "flavor",
        "flee", "flight", "flip", "float", "flock", "floor", "flower", "fluid", "flush", "fly",
        "foam", "focus", "fog", "foil", "fold", "follow", "food", "foot", "force", "forest",
        "forget", "fork", "fortune", "forum", "forward", "fossil", "foster", "found", "fox", "fragile",
        "frame", "frequent", "fresh", "friend", "fringe", "frog", "front", "frost", "frown", "frozen",
        "fruit", "fuel", "fun", "funny", "furnace", "fury", "future", "gadget", "gain", "galaxy",
        "gallery", "game", "gap", "garage", "garbage", "garden", "garlic", "garment", "gas", "gasp",
        "gate", "gather", "gauge", "gaze", "general", "genius", "genre", "gentle", "genuine", "gesture",
        "ghost", "giant", "gift", "giggle", "ginger", "giraffe", "girl", "give", "glad", "glance",
        "glare", "glass", "glide", "glimpse", "globe", "gloom", "glory", "glove", "glow", "glue",
        "goat", "goddess", "gold", "good", "goose", "gorilla", "gospel", "gossip", "govern", "gown",
        "grab", "grace", "grain", "grant", "grape", "grass", "gravity", "great", "green", "grid",
        "grief", "grit", "grocery", "group", "grow", "grunt", "guard", "guess", "guide", "guilt",
        "guitar", "gun", "gym", "habit", "hair", "half", "hammer", "hamster", "hand", "happy",
        "harbor", "hard", "harsh", "harvest", "hat", "have", "hawk", "hazard", "head", "health",
        "heart", "heavy", "hedgehog", "height", "hello", "helmet", "help", "hen", "hero", "hidden",
        "high", "hill", "hint", "hip", "hire", "history", "hobby", "hockey", "hold", "hole",
        "holiday", "hollow", "home", "honey", "hood", "hope", "horn", "horror", "horse", "hospital",
        "host", "hotel", "hour", "hover", "hub", "huge", "human", "humble", "humor", "hundred",
        "hungry", "hunt", "hurdle", "hurry", "hurt", "husband", "hybrid", "ice", "icon", "idea",
        "identify", "idle", "ignore", "ill", "illegal", "illness", "image", "imitate", "immense", "immune",
        "impact", "impose", "improve", "impulse", "inch", "include", "income", "increase", "index", "indicate",
        "indoor", "industry", "infant", "inflict", "inform", "inhale", "inherit", "initial", "inject", "injury",
        "inmate", "inner", "innocent", "input", "inquiry", "insane", "insect", "inside", "inspire", "install",
        "intact", "interest", "into", "invest", "invite", "involve", "iron", "island", "isolate", "issue",
        "item", "ivory", "jacket", "jaguar", "jar", "jazz", "jealous", "jeans", "jelly", "jewel",
        "job", "join", "joke", "journey", "joy", "judge", "juice", "jump", "jungle", "junior",
        "junk", "just", "kangaroo", "keen", "keep", "ketchup", "key", "kick", "kid", "kidney",
        "kind", "kingdom", "kiss", "kit", "kitchen", "kite", "kitten", "kiwi", "knee", "knife",
        "knock", "know", "lab", "label", "labor", "ladder", "lady", "lake", "lamp", "language",
        "laptop", "large", "later", "latin", "laugh", "laundry", "lava", "law", "lawn", "lawsuit",
        "layer", "lazy", "leader", "leaf", "learn", "leave", "lecture", "left", "leg", "legal",
        "legend", "leisure", "lemon", "lend", "length", "lens", "leopard", "lesson", "letter", "level",
        "liar", "liberty", "library", "license", "life", "lift", "light", "like", "limb", "limit",
        "link", "lion", "liquid", "list", "little", "live", "lizard", "load", "loan", "lobster",
        "local", "lock", "logic", "lonely", "long", "loop", "lottery", "loud", "lounge", "love",
        "loyal", "lucky", "luggage", "lumber", "lunar", "lunch", "luxury", "lyrics", "machine", "mad",
        "magic", "magnet", "maid", "mail", "main", "major", "make", "mammal", "man", "manage",
        "mandate", "mango", "mansion", "manual", "maple", "marble", "march", "margin", "marine", "market",
        "marriage", "mask", "mass", "master", "match", "material", "math", "matrix", "matter", "maximum",
        "maze", "meadow", "mean", "measure", "meat", "mechanic", "medal", "media", "melody", "melt",
        "member", "memory", "mention", "menu", "mercy", "merge", "merit", "merry", "mesh", "message",
        "metal", "method", "middle", "midnight", "milk", "million", "mimic", "mind", "minimum", "minor",
        "minute", "miracle", "mirror", "misery", "miss", "mistake", "mix", "mixed", "mixture", "mobile",
        "model", "modify", "mom", "moment", "monitor", "monkey", "monster", "month", "moon", "moral",
        "more", "morning", "mosquito", "mother", "motion", "motor", "mountain", "mouse", "move", "movie",
        "much", "muffin", "mule", "multiply", "muscle", "museum", "mushroom", "music", "must", "mutual",
        "myself", "mystery", "myth", "naive", "name", "napkin", "narrow", "nasty", "nation", "nature",
        "near", "neck", "need", "negative", "neglect", "neither", "nephew", "nerve", "nest", "net",
        "network", "neutral", "never", "news", "next", "nice", "night", "noble", "noise", "nominee",
        "noodle", "normal", "north", "nose", "notable", "note", "nothing", "notice", "novel", "now",
        "nuclear", "number", "nurse", "nut", "oak", "obey", "object", "oblige", "obscure", "observe",
        "obtain", "obvious", "occur", "ocean", "october", "odor", "off", "offer", "office", "often",
        "oil", "okay", "old", "olive", "olympic", "omit", "once", "one", "onion", "online",
        "only", "open", "opera", "opinion", "oppose", "option", "orange", "orbit", "orchard", "order",
        "ordinary", "organ", "orient", "original", "orphan", "ostrich", "other", "outdoor", "outer", "output",
        "outside", "oval", "oven", "over", "own", "owner", "oxygen", "oyster", "ozone", "pact",
        "paddle", "page", "pair", "palace", "palm", "panda", "panel", "panic", "panther", "paper",
        "parade", "parent", "park", "parrot", "party", "pass", "patch", "path", "patient", "patrol",
        "pattern", "pause", "pave", "payment", "peace", "peanut", "pear", "peasant", "pelican", "pen",
        "penalty", "pencil", "people", "pepper", "perfect", "permit", "person", "pet", "phone", "photo",
        "phrase", "physical", "piano", "picnic", "picture", "piece", "pig", "pigeon", "pill", "pilot",
        "pink", "pioneer", "pipe", "pistol", "pitch", "pizza", "place", "planet", "plastic", "plate",
        "play", "please", "pledge", "pluck", "plug", "plunge", "poem", "poet", "point", "polar",
        "pole", "police", "pond", "pony", "pool", "popular", "portion", "position", "possible", "post",
        "potato", "pottery", "poverty", "powder", "power", "practice", "praise", "predict", "prefer", "prepare",
        "present", "pretty", "prevent", "price", "pride", "primary", "print", "priority", "prison", "private",
        "prize", "problem", "process", "produce", "profit", "program", "project", "promote", "proof", "property",
        "prosper", "protect", "proud", "provide", "public", "pudding", "pull", "pulp", "pulse", "pumpkin",
        "punch", "pupil", "puppy", "purchase", "purity", "purpose", "purse", "push", "put", "puzzle",
        "pyramid", "quality", "quantum", "quarter", "question", "quick", "quit", "quiz", "quote", "rabbit",
        "raccoon", "race", "rack", "radar", "radio", "rail", "rain", "raise", "rally", "ramp",
        "ranch", "random", "range", "rapid", "rare", "rate", "rather", "raven", "raw", "razor",
        "ready", "real", "reason", "rebel", "rebuild", "recall", "receive", "recipe", "record", "recycle",
        "reduce", "reflect", "reform", "refuse", "region", "regret", "regular", "reject", "relax", "release",
        "relief", "rely", "remain", "remember", "remind", "remove", "render", "renew", "rent", "reopen",
        "repair", "repeat", "replace", "report", "require", "rescue", "resemble", "resist", "resource", "response",
        "result", "retire", "retreat", "return", "reunion", "reveal", "review", "reward", "rhythm", "rib",
        "ribbon", "rice", "rich", "ride", "ridge", "rifle", "right", "rigid", "ring", "riot",
        "ripple", "risk", "ritual", "rival", "river", "road", "roast", "robot", "robust", "rocket",
        "romance", "roof", "rookie", "room", "rose", "rotate", "rough", "round", "route", "royal",
        "rubber", "rude", "rug", "rule", "run", "runway", "rural", "sad", "saddle", "sadness",
        "safe", "sail", "salad", "salmon", "salon", "salt", "salute", "same", "sample", "sand",
        "satisfy", "satoshi", "sauce", "sausage", "save", "say", "scale", "scan", "scare", "scatter",
        "scene", "scheme", "school", "science", "scissors", "scorpion", "scout", "scrap", "screen", "script",
        "scrub", "sea", "search", "season", "seat", "second", "secret", "section", "security", "seed",
        "seek", "segment", "select", "sell", "seminar", "senior", "sense", "sentence", "series", "service",
        "session", "settle", "setup", "seven", "shadow", "shaft", "shallow", "share", "shed", "shell",
        "sheriff", "shield", "shift", "shine", "ship", "shiver", "shock", "shoe", "shoot", "shop",
        "short", "shoulder", "shove", "shrimp", "shrug", "shuffle", "shy", "sibling", "sick", "side",
        "siege", "sight", "sign", "silent", "silk", "silly", "silver", "similar", "simple", "since",
        "sing", "siren", "sister", "situate", "six", "size", "skate", "sketch", "ski", "skill",
        "skin", "skirt", "skull", "slab", "slam", "sleep", "slender", "slice", "slide", "slight",
        "slim", "slogan", "slot", "slow", "slush", "small", "smart", "smile", "smoke", "smooth",
        "snack", "snake", "snap", "sniff", "snow", "soap", "soccer", "social", "sock", "soda",
        "soft", "solar", "soldier", "solid", "solution", "solve", "someone", "song", "soon", "sorry",
        "sort", "soul", "sound", "soup", "source", "south", "space", "spare", "spatial", "spawn",
        "speak", "special", "speed", "spell", "spend", "sphere", "spice", "spider", "spike", "spin",
        "spirit", "split", "spoil", "sponsor", "spoon", "sport", "spot", "spray", "spread", "spring",
        "spy", "square", "squeeze", "squirrel", "stable", "stadium", "staff", "stage", "stairs", "stamp",
        "stand", "start", "state", "stay", "steak", "steel", "stem", "step", "stereo", "stick",
        "still", "sting", "stock", "stomach", "stone", "stool", "story", "stove", "strategy", "street",
        "strike", "strong", "struggle", "student", "stuff", "stumble", "style", "subject", "submit", "subway",
        "success", "such", "sudden", "suffer", "sugar", "suggest", "suit", "summer", "sun", "sunny",
        "sunset", "super", "supply", "supreme", "sure", "surface", "surge", "surprise", "surround", "survey",
        "suspect", "sustain", "swallow", "swamp", "swap", "swarm", "swear", "sweet", "swift", "swim",
        "swing", "switch", "sword", "symbol", "symptom", "syrup", "system", "table", "tackle", "tag",
        "tail", "talent", "talk", "tank", "tape", "target", "task", "taste", "tattoo", "taxi",
        "teach", "team", "tell", "ten", "tenant", "tennis", "tent", "term", "test", "text",
        "thank", "that", "theme", "then", "theory", "there", "they", "thing", "this", "thought",
        "three", "thrive", "throw", "thumb", "thunder", "ticket", "tide", "tiger", "tilt", "timber",
        "time", "tiny", "tip", "tired", "tissue", "title", "toast", "tobacco", "today", "toddler",
        "toe", "together", "toilet", "token", "tomato", "tomorrow", "tone", "tongue", "tonight", "tool",
        "tooth", "top", "topic", "topple", "torch", "tornado", "tortoise", "toss", "total", "tourist",
        "toward", "tower", "town", "toy", "track", "trade", "traffic", "tragic", "train", "transfer",
        "trap", "trash", "travel", "tray", "treat", "tree", "trend", "trial", "tribe", "trick",
        "trigger", "trim", "trip", "trophy", "trouble", "truck", "true", "truly", "trumpet", "trust",
        "truth", "try", "tube", "tuition", "tumble", "tuna", "tunnel", "turkey", "turn", "turtle",
        "twelve", "twenty", "twice", "twin", "twist", "two", "type", "typical", "ugly", "umbrella",
        "unable", "unaware", "uncle", "uncover", "under", "undo", "unfair", "unfold", "unhappy", "uniform",
        "unique", "unit", "universe", "unknown", "unlock", "until", "unusual", "unveil", "update", "upgrade",
        "uphold", "upon", "upper", "upset", "urban", "urge", "usage", "use", "used", "useful",
        "useless", "usual", "utility", "vacant", "vacuum", "vague", "valid", "valley", "valve", "van",
        "vanish", "vapor", "various", "vast", "vault", "vehicle", "velvet", "vendor", "venture", "venue",
        "verb", "verify", "version", "very", "vessel", "veteran", "viable", "vibrant", "vicious", "victory",
        "video", "view", "village", "vintage", "violin", "virtual", "virus", "visa", "visit", "visual",
        "vital", "vivid", "vocal", "voice", "void", "volcano", "volume", "vote", "voyage", "wage",
        "wagon", "wait", "walk", "wall", "walnut", "want", "warfare", "warm", "warrior", "wash",
        "wasp", "waste", "water", "wave", "way", "wealth", "weapon", "wear", "weasel", "weather",
        "web", "wedding", "weekend", "weird", "welcome", "west", "wet", "whale", "what", "wheat",
        "wheel", "when", "where", "whip", "whisper", "wide", "width", "wife", "wild", "will",
        "win", "window", "wine", "wing", "wink", "winner", "winter", "wire", "wisdom", "wise",
        "wish", "witness", "wolf", "woman", "wonder", "wood", "wool", "word", "work", "world",
        "worry", "worth", "wrap", "wreck", "wrestle", "wrist", "write", "wrong", "yard", "year",
        "yellow", "you", "young", "youth", "zebra", "zero", "zone", "zoo"
    ]
}
