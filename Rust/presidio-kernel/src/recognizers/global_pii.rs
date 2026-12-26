use std::sync::Arc;

use crate::pattern::{EntityRecognizer, Pattern, PatternRecognizer};

pub fn is_valid_us_ssn(raw: &str) -> bool {
    let text = raw.trim();
    let bytes = text.as_bytes();
    if bytes.len() == 11 && (bytes[3] != bytes[6] || !matches!(bytes[3], b'-' | b' ' | b'.')) {
        return false;
    }
    let digits = text.replace(['-', ' ', '.'], "");
    if !matches!(bytes.len(), 9 | 11)
        || digits.len() != 9
        || !digits.bytes().all(|b| b.is_ascii_digit())
    {
        return false;
    }
    !matches!(&digits[..3], "000" | "666")
        && !digits.starts_with('9')
        && &digits[3..5] != "00"
        && &digits[5..] != "0000"
        && !digits.bytes().all(|d| d == digits.as_bytes()[0])
        && !matches!(
            digits.as_str(),
            "078051120" | "219099999" | "457555462" | "123456789"
        )
}

fn valid_date(year: u32, month: u32, day: u32) -> bool {
    let max_day = match month {
        2 if year.is_multiple_of(4) && (!year.is_multiple_of(100) || year.is_multiple_of(400)) => {
            29
        }
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        _ => return false,
    };
    (1900..=2099).contains(&year) && (1..=max_day).contains(&day)
}

fn valid_birthday(raw: &str) -> bool {
    if let Some(delimiter) = raw.chars().find(|c| matches!(c, '-' | '/' | '.')) {
        if raw.matches(delimiter).count() != 2 {
            return false;
        }
    }
    let mut parts = raw
        .trim_end_matches(['日', '号', '號'])
        .split(['年', '月', '-', '/', '.']);
    let mut next_number = || parts.next().and_then(|p| p.parse::<u32>().ok());
    let (Some(a), Some(b), Some(c)) = (next_number(), next_number(), next_number()) else {
        return false;
    };
    valid_date(a, b, c) || valid_date(c, a, b) || valid_date(c, b, a)
}

/// GB 11643-1999, with optional OCR separators between the region, date and serial.
pub fn validate_cn_resident_id(raw: &str) -> bool {
    let s = raw
        .trim()
        .replace(|ch: char| ch == '-' || ch.is_whitespace(), "");
    let bytes = s.as_bytes();
    if bytes.len() != 18 || bytes[0] == b'0' || !bytes[..17].iter().all(u8::is_ascii_digit) {
        return false;
    }
    let year = s[6..10].parse().unwrap_or(0);
    let month = s[10..12].parse().unwrap_or(0);
    let day = s[12..14].parse().unwrap_or(0);
    if !valid_date(year, month, day) {
        return false;
    }

    const WEIGHTS: [u32; 17] = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2];
    let sum: u32 = bytes[..17]
        .iter()
        .zip(WEIGHTS)
        .map(|(&b, w)| u32::from(b - b'0') * w)
        .sum();
    bytes[17].to_ascii_uppercase() == b"10X98765432"[(sum % 11) as usize]
}

pub fn validate_sg_nric_fin(raw: &str) -> bool {
    let s = raw.trim().to_ascii_uppercase();
    let b = s.as_bytes();
    if b.len() != 9 || !b[1..8].iter().all(u8::is_ascii_digit) {
        return false;
    }
    let (offset, check_chars) = match b[0] {
        b'S' => (0, b"JZIHGFEDCBA"),
        b'T' => (4, b"JZIHGFEDCBA"),
        b'F' => (0, b"XWUTRQPNMLK"),
        b'G' => (4, b"XWUTRQPNMLK"),
        b'M' => (3, b"XWUTRQPNJLK"),
        _ => return false,
    };
    let sum = b[1..8]
        .iter()
        .zip([2, 7, 6, 5, 4, 3, 2])
        .fold(offset, |acc, (&d, w)| acc + usize::from(d - b'0') * w);
    b[8] == check_chars[sum % 11]
}

pub fn validate_uk_nhs(raw: &str) -> bool {
    if !raw
        .bytes()
        .all(|b| b.is_ascii_digit() || matches!(b, b' ' | b'-'))
    {
        return false;
    }
    let digits: Vec<u32> = raw.chars().filter_map(|c| c.to_digit(10)).collect();
    if digits.len() != 10 || digits.iter().all(|&d| d == digits[0]) {
        return false;
    }
    let sum: u32 = digits[..9]
        .iter()
        .enumerate()
        .map(|(i, &d)| d * (10 - i as u32))
        .sum();
    digits[9] == (11 - sum % 11) % 11
}

pub fn is_valid_geo_coords(raw: &str) -> bool {
    let Some((lat, lon)) = raw.split_once([',', '，']) else {
        return false;
    };
    let (Ok(lat), Ok(lon)) = (lat.trim().parse::<f64>(), lon.trim().parse::<f64>()) else {
        return false;
    };
    (-90.0..=90.0).contains(&lat) && (-180.0..=180.0).contains(&lon)
}

pub fn recognizers() -> Vec<Arc<dyn EntityRecognizer>> {
    // ASCII boundaries keep the identifier separate from adjacent Chinese labels.
    vec![
        Arc::new(
            PatternRecognizer::new(
                "US_SSN",
                "UsSsnRecognizer",
                vec![
                    Pattern::must_compile(
                        "us_ssn_dashed",
                        r"(?-u)\b[0-9]{3}-[0-9]{2}-[0-9]{4}\b",
                        0.85,
                    ),
                    Pattern::must_compile(
                        "us_ssn_context",
                        r"(?-u)\b[0-9]{3}[ .]?[0-9]{2}[ .]?[0-9]{4}\b",
                        0.2,
                    ),
                ],
            )
            .with_country_code("US")
            .with_context(["ssn", "social security", "taxpayer", "社保号", "社保號"])
            .with_invalidator(|s| Some(!is_valid_us_ssn(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "CN_RESIDENT_ID",
                "CnResidentIdRecognizer",
                vec![Pattern::must_compile(
                    "cn_id_18",
                    r"(?-u:\b)[1-9][0-9]{5}[-\p{Zs}]?(?:19|20)[0-9]{6}[-\p{Zs}]?[0-9]{3}[0-9Xx](?-u:\b)",
                    0.7,
                )],
            )
            .with_country_code("CN")
            .with_context(["身份证", "身分證", "证件号", "id card", "identity"])
            .with_validator(|s| Some(validate_cn_resident_id(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "SG_NRIC_FIN",
                "SgNricFinRecognizer",
                vec![Pattern::must_compile(
                    "sg_nric_fin",
                    r"(?i-u)\b[STFGM][0-9]{7}[A-Z]\b",
                    0.75,
                )],
            )
            .with_country_code("SG")
            .with_context(["nric", "fin", "singapore", "ic", "identity", "pass"])
            .with_validator(|s| Some(validate_sg_nric_fin(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "UK_NHS",
                "UkNhsRecognizer",
                vec![Pattern::must_compile(
                    "uk_nhs_10",
                    r"(?-u)\b[0-9]{3}[- ]?[0-9]{3}[- ]?[0-9]{4}\b",
                    0.35,
                )],
            )
            .with_country_code("GB")
            .with_context(["nhs", "national health", "medical", "patient", "health number"])
            .with_invalidator(|s| Some(!validate_uk_nhs(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "PASSPORT_NUMBER",
                "PassportRecognizer",
                vec![
                    Pattern::must_compile(
                        "passport_labeled",
                        r"(?i)(?:(?-u:\b)passport(?:[ \t]+no\.?|[ \t]+number)?|[护護]照(?:[号號][码碼]?)?)[ \t　]*[:：=#-]?[ \t　]*(?P<value>(?i-u:[A-Z]{1,2}[0-9]{6,9}|[0-9]{9}))(?-u:\b)",
                        0.85,
                    ),
                    Pattern::must_compile(
                        "passport_generic",
                        r"(?-u)\b[A-Z]{1,2}[0-9]{7,8}\b",
                        0.3,
                    ),
                ],
            )
            .with_context(["passport", "护照", "護照"]),
        ),
        Arc::new(
            PatternRecognizer::new(
                "DATE_OF_BIRTH",
                "DateOfBirthRecognizer",
                vec![
                    Pattern::must_compile(
                        "dob_labeled",
                        concat!(
                            r"(?i)(?:(?-u:\b)(?:dob|date[ \t]+of[ \t]+birth|birth[ \t]*date|birthday)|出生(?:日期|年月日)|生日|生[于於])",
                            r"[ \t　]*[:：=#-]?[ \t　]*(?P<value>",
                            r"(?:19|20)[0-9]{2}年[0-9]{1,2}月[0-9]{1,2}(?-u:\b)[日号號]?|",
                            r"(?:(?:19|20)[0-9]{2}[-/.][0-9]{1,2}[-/.][0-9]{1,2}|[0-9]{1,2}[-/.][0-9]{1,2}[-/.](?:19|20)[0-9]{2})(?-u:\b))",
                        ),
                        0.85,
                    ),
                    Pattern::must_compile(
                        "dob_iso_weak",
                        r"(?-u)\b(?:19|20)[0-9]{2}-[0-9]{2}-[0-9]{2}\b",
                        0.2,
                    ),
                ],
            )
            .with_context(["dob", "birth", "birthday", "born", "出生", "生日"])
            .with_invalidator(|s| Some(!valid_birthday(s))),
        ),
        Arc::new(super::address::ChineseAddressRecognizer::new()),
        Arc::new(
            PatternRecognizer::new(
                "INTERNATIONAL_ADDRESS",
                "InternationalAddressRecognizer",
                vec![Pattern::must_compile(
                    "en_street_address",
                    r"(?i-u)\b[0-9]{1,6}[A-Z]?(?:[ \t]+[A-Z0-9.'\-]+){1,4}[ \t]+(?:Street|St|Avenue|Ave|Road|Rd|Boulevard|Blvd|Drive|Dr|Lane|Ln|Way|Court|Ct|Plaza|Plz)\b\.?",
                    0.65,
                )],
            )
            .with_context(["address", "street", "shipping", "billing", "home"]),
        ),
        Arc::new(
            PatternRecognizer::new(
                "GEO_COORDINATES",
                "GeoCoordinatesRecognizer",
                vec![Pattern::must_compile(
                    "lat_lon_decimal",
                    r"(?:^|[^0-9.\-])(?P<value>-?[0-9]{1,2}\.[0-9]{4,8}[ \t]*[,，][ \t]*-?[0-9]{1,3}\.[0-9]{4,8})(?:[^0-9]|$)",
                    0.35,
                )],
            )
            .with_context(["lat", "lon", "lng", "gps", "coord", "location", "map", "坐标", "座標", "经纬度", "經緯度"])
            .with_invalidator(|s| Some(!is_valid_geo_coords(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "UUID",
                "UuidRecognizer",
                vec![Pattern::must_compile(
                    "uuid",
                    r"(?i-u)\b[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\b",
                    0.35,
                )],
            )
            .with_context([
                "uuid", "guid", "user_id", "account_id", "session_id", "tenant_id",
                "customer_id", "device_id",
            ]),
        ),
    ]
}
