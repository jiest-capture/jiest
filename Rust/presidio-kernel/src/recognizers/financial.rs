use std::sync::Arc;

use crate::pattern::{EntityRecognizer, Pattern, PatternRecognizer};

pub fn validate_luhn(raw: &str) -> bool {
    let digits = raw
        .trim()
        .replace(|ch: char| ch == '-' || ch.is_whitespace(), "");
    if !(13..=19).contains(&digits.len())
        || !digits.bytes().all(|d| d.is_ascii_digit())
        || digits.bytes().all(|d| d == digits.as_bytes()[0])
    {
        return false;
    }
    let sum = digits
        .bytes()
        .rev()
        .enumerate()
        .fold(0u32, |total, (index, digit)| {
            let mut value = u32::from(digit - b'0');
            if index % 2 == 1 {
                value *= 2;
                if value > 9 {
                    value -= 9;
                }
            }
            total + value
        });
    sum.is_multiple_of(10)
}

// Group by country length so the next OCR field is never consumed as part of the IBAN.
// https://www.iban.com/structure
const IBAN_LENGTHS: &[(usize, &str)] = &[
    (15, "NO"),
    (16, "BE"),
    (18, "DK|FI|FK|FO|GL|NL|SD"),
    (19, "MK|SI"),
    (20, "AT|BA|EE|KZ|LT|LU|MN|XK"),
    (21, "CH|HR|LI|LV"),
    (22, "BG|BH|CR|DE|GB|GE|IE|ME|RS|VA"),
    (23, "AE|GI|IL|IQ|OM|SO|TL"),
    (24, "AD|CZ|ES|MD|PK|RO|SA|SE|SK|TN|VG"),
    (25, "LY|PT|ST"),
    (26, "IS|TR"),
    (27, "BI|DJ|FR|GR|IT|MC|MR|SM"),
    (28, "AL|AZ|BY|CY|DO|GT|HN|HU|LB|NI|PL|SV"),
    (29, "BR|EG|PS|QA|UA"),
    (30, "JO|KW|MU|YE"),
    (31, "MT|SC"),
    (32, "LC"),
    (33, "RU"),
];

fn iban_pattern() -> Pattern {
    let mut branches = Vec::with_capacity(IBAN_LENGTHS.len());
    for &(len, countries) in IBAN_LENGTHS {
        let mut branch = format!(r"(?:{countries})[0-9]{{2}}");
        for offset in (4..len).step_by(4) {
            let group = (len - offset).min(4);
            branch.push_str(&format!(r"[-\p{{Zs}}]?[A-Z0-9]{{{group}}}"));
        }
        branches.push(branch);
    }
    Pattern::must_compile(
        "iban",
        format!(r"(?i)(?-u:\b)(?:{})(?-u:\b)", branches.join("|")),
        0.5,
    )
}

pub fn validate_iban(raw: &str) -> bool {
    let cleaned = raw
        .trim()
        .replace(|ch: char| ch == '-' || ch.is_whitespace(), "")
        .to_ascii_uppercase();
    if !(15..=34).contains(&cleaned.len()) || !cleaned.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return false;
    }
    let country = &cleaned[..2];
    if !IBAN_LENGTHS.iter().any(|&(len, countries)| {
        len == cleaned.len() && countries.split('|').any(|code| code == country)
    }) || !matches!(cleaned[2..4].parse::<u8>(), Ok(2..=98))
    {
        return false;
    }

    // ISO 13616 MOD 97-10, evaluating the rearranged digits incrementally.
    let mut rem: u32 = 0;
    for ch in cleaned[4..].bytes().chain(cleaned[..4].bytes()) {
        rem = if ch.is_ascii_digit() {
            (rem * 10 + u32::from(ch - b'0')) % 97
        } else {
            (rem * 100 + u32::from(ch - b'A' + 10)) % 97
        };
    }
    rem == 1
}

/// Validates a US 9-digit ABA routing transit number using the 3-7-1 weighted checksum.
pub fn validate_aba_routing(raw: &str) -> bool {
    if !raw.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let digits: Vec<u32> = raw.chars().filter_map(|c| c.to_digit(10)).collect();
    if digits.len() != 9 || digits.iter().all(|&d| d == 0) {
        return false;
    }
    let first_two = digits[0] * 10 + digits[1];
    let valid_prefix = (0..=12).contains(&first_two)
        || (21..=32).contains(&first_two)
        || (61..=72).contains(&first_two)
        || first_two == 80;
    if !valid_prefix {
        return false;
    }
    let sum = 3 * (digits[0] + digits[3] + digits[6])
        + 7 * (digits[1] + digits[4] + digits[7])
        + (digits[2] + digits[5] + digits[8]);
    sum.is_multiple_of(10)
}

/// Validates a Bitcoin P2PKH/P2SH Base58Check address or Bech32 SegWit address,
/// or an Ethereum 0x-prefixed 40-hex-character address.
pub fn validate_crypto_address(raw: &str) -> bool {
    let s = raw.trim();
    if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        return hex.len() == 40 && hex.chars().all(|c| c.is_ascii_hexdigit());
    }
    let lower = s.to_ascii_lowercase();
    if lower.starts_with("bc1") || lower.starts_with("tb1") {
        let len = lower.len();
        if !(14..=74).contains(&len) {
            return false;
        }
        // Bech32 charset excludes 1, b, i, o after separator '1'
        let data = &lower[3..];
        return data
            .chars()
            .all(|c| "qpzry9x8gf2tvdw0s3jn54khce6mua7l".contains(c));
    }
    // Base58Check Bitcoin address (starts with 1 or 3, 26..=35 chars)
    if (s.starts_with('1') || s.starts_with('3')) && (26..=35).contains(&s.len()) {
        return validate_base58check(s);
    }
    false
}

fn validate_base58check(s: &str) -> bool {
    use sha2::{Digest, Sha256};

    const ALPHABET: &[u8] = b"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";
    let mut bytes = [0u8; 25];
    for ch in s.bytes() {
        let Some(pos) = ALPHABET.iter().position(|&c| c == ch) else {
            return false;
        };
        let mut carry = pos as u32;
        for b in bytes.iter_mut().rev() {
            carry += (*b as u32) * 58;
            *b = (carry & 0xff) as u8;
            carry >>= 8;
        }
        if carry != 0 {
            return false;
        }
    }
    let payload = &bytes[..21];
    let checksum = &bytes[21..25];
    let h1 = Sha256::digest(payload);
    let h2 = Sha256::digest(h1);
    &h2[..4] == checksum
}

pub fn is_valid_swift_bic(raw: &str) -> bool {
    let b = raw.as_bytes();
    matches!(b.len(), 8 | 11)
        && b[..6].iter().all(u8::is_ascii_alphabetic)
        && b[6..].iter().all(u8::is_ascii_alphanumeric)
}

pub fn recognizers() -> Vec<Arc<dyn EntityRecognizer>> {
    vec![
        Arc::new(
            PatternRecognizer::new(
                "CREDIT_CARD",
                "CreditCardRecognizer",
                vec![
                    // Prefixes and lengths follow Presidio's payment_card.py.
                    Pattern::must_compile(
                        "credit_card_grouped",
                        r"(?-u:\b)(?:4[0-9]{3}|5[1-5][0-9]{2}|222[1-9]|22[3-9][0-9]|2[3-6][0-9]{2}|27[01][0-9]|2720|6011|65[0-9]{2}|64[4-9][0-9]|62[0-9]{2}|35[0-9]{2})(?:[-\p{Zs}]?[0-9]{4}){3}(?-u:\b)",
                        0.3,
                    ),
                    Pattern::must_compile(
                        "credit_card_long",
                        r"(?-u:\b)(?:(?:4[0-9]{3}|6011|65[0-9]{2}|64[4-9][0-9])(?:[-\p{Zs}]?[0-9]{4}){3}[-\p{Zs}]?[0-9]{3}|(?:62|35)[0-9]{2}(?:[-\p{Zs}]?[0-9]{4}){3}[-\p{Zs}]?[0-9]{1,3})(?-u:\b)",
                        0.3,
                    ),
                    Pattern::must_compile(
                        "credit_card_amex_or_uatp",
                        r"(?-u:\b)(?:3[47]|1[0-9])[0-9]{2}(?:[-\p{Zs}]?[0-9]{6}[-\p{Zs}]?[0-9]{5}|(?:[-\p{Zs}]?[0-9]{4}){2}[-\p{Zs}]?[0-9]{3})(?-u:\b)",
                        0.3,
                    ),
                    Pattern::must_compile(
                        "credit_card_diners",
                        r"(?-u:\b)3(?:0[0-5]|[68][0-9])[0-9][-\p{Zs}]?[0-9]{6}[-\p{Zs}]?[0-9]{4}(?-u:\b)",
                        0.3,
                    ),
                    Pattern::must_compile(
                        "credit_card_visa_13",
                        r"(?-u:\b)4[0-9]{3}(?:[-\p{Zs}]?[0-9]{4}){2}[-\p{Zs}]?[0-9](?-u:\b)",
                        0.3,
                    ),
                ],
            )
            .with_context([
                "credit", "card", "visa", "mastercard", "amex", "discover", "unionpay", "debit",
                "cc", "card number", "卡号", "信用卡", "银行卡",
            ])
            .with_validator(|s| Some(validate_luhn(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "CARD_SECURITY_CODE",
                "CardSecurityCodeRecognizer",
                vec![
                    Pattern::must_compile(
                        "cvv_labeled",
                        concat!(
                            r"(?i)(?:(?-u:\b)(?:cvv|cvc)|(?-u:\b)(?:cvv2|cvc2|csc|security[ \t]+code)(?-u:\b)|安全[码碼])",
                            r"[ \t　]*[:：=#-]?[ \t　]*(?P<value>[0-9]{3})(?:$|[^a-z0-9_%/.-]|[.-](?:[^0-9]|$))",
                        ),
                        0.85,
                    ),
                    Pattern::must_compile(
                        "cid_labeled",
                        r"(?i)(?-u:\bcid\b)[ \t　]*[:：=#-]?[ \t　]*(?P<value>[0-9]{3,4})(?:$|[^a-z0-9_%/.-]|[.-](?:[^0-9]|$))",
                        0.85,
                    ),
                ],
            )
            .with_context(["cvv", "cvc", "cid", "csc", "security code", "card", "expiry", "安全码"]),
        ),
        Arc::new(
            PatternRecognizer::new("IBAN_CODE", "IbanRecognizer", vec![iban_pattern()])
            .with_context(["iban", "bank", "account", "transfer", "wire", "sepa", "银行账号"])
            .with_validator(|s| Some(validate_iban(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "ABA_ROUTING_NUMBER",
                "AbaRoutingRecognizer",
                vec![Pattern::must_compile(
                    "aba_routing_9",
                    r"(?-u)\b[0-9]{9}\b",
                    0.2,
                )],
            )
            .with_context(["aba", "routing", "transit", "ach", "rt#", "rtn", "路由号", "路由號"])
            .with_invalidator(|s| Some(!validate_aba_routing(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "SWIFT_BIC",
                "SwiftBicRecognizer",
                vec![Pattern::must_compile(
                    "swift_bic",
                    r"(?i)(?-u:\b)(?:swift|bic)(?-u:\b)(?:[ \t]*/[ \t]*(?:swift|bic))?(?:[ \t]+code|[ \t]*[码碼])?[ \t　]*[:：=#-]?[ \t　]*(?P<value>(?-iu:[A-Z]{6}[A-Z0-9]{2}(?:[A-Z0-9]{3})?\b))",
                    0.8,
                )],
            )
            .with_context(["swift", "bic"])
            .with_invalidator(|s| Some(!is_valid_swift_bic(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "CRYPTO",
                "CryptoRecognizer",
                vec![
                    Pattern::must_compile("btc_bech32", r"(?i-u)\b(?:bc1|tb1)[a-z0-9]{11,71}\b", 0.7),
                    Pattern::must_compile("btc_base58", r"(?-u)\b[13][a-km-zA-HJ-NP-Z1-9]{25,34}\b", 0.5),
                    Pattern::must_compile("eth_address", r"(?-u)\b0[xX][0-9a-fA-F]{40}\b", 0.6),
                ],
            )
            .with_context([
                "wallet", "btc", "bitcoin", "eth", "ethereum", "crypto", "usdt", "address",
                "deposit", "withdraw", "钱包",
            ])
            .with_validator(|s| Some(validate_crypto_address(s))),
        ),
    ]
}
