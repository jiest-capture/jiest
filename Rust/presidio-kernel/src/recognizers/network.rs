use std::net::{Ipv4Addr, Ipv6Addr};
use std::str::FromStr;
use std::sync::Arc;

use crate::pattern::{EntityRecognizer, Pattern, PatternRecognizer};

fn is_valid_email(raw: &str) -> bool {
    let Some((name, domain)) = raw.split_once('@') else {
        return false;
    };
    // OpenSSH algorithm identifiers resemble mail addresses in terminal output.
    if domain.eq_ignore_ascii_case("openssh.com") {
        let name = name.to_ascii_lowercase();
        if name.starts_with("sk-ssh-")
            || name.starts_with("sk-ecdsa-")
            || name.ends_with("-cert-v01")
        {
            return false;
        }
    }
    !name.ends_with('.')
        && !raw.contains("..")
        && domain
            .split('.')
            .all(|label| !label.starts_with('-') && !label.ends_with('-'))
}

fn is_valid_phone(raw: &str) -> bool {
    let digits: Vec<u8> = raw.bytes().filter(u8::is_ascii_digit).collect();
    if !(7..=15).contains(&digits.len()) || digits.iter().all(|&d| d == digits[0]) {
        return false;
    }
    // Mainland mobile numbers have their own category, also with the +86 prefix.
    !(digits.len() == 13 && digits.starts_with(b"861") && matches!(digits[3], b'3'..=b'9'))
}

pub fn recognizers() -> Vec<Arc<dyn EntityRecognizer>> {
    vec![
        Arc::new(
            PatternRecognizer::new(
                "EMAIL_ADDRESS",
                "EmailRecognizer",
                vec![Pattern::must_compile(
                    "email_rfc",
                    r"(?-u:\b)[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,24}(?-u:\b)",
                    0.85,
                )],
            )
            .with_context(["email", "mail", "e-mail", "contact", "to", "from", "cc", "邮箱"])
            .with_invalidator(|s| Some(!is_valid_email(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "IP_ADDRESS",
                "IpRecognizer",
                vec![Pattern::must_compile(
                    "ipv4",
                    r"(?-u:\b)(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?-u:\b)",
                    0.6,
                )],
            )
            .with_context(["ip", "ipv4", "host", "server", "client", "remote", "addr", "endpoint"])
            .with_invalidator(|s| Some(Ipv4Addr::from_str(s).is_err())),
        ),
        Arc::new(
            PatternRecognizer::new(
                "IPV6_ADDRESS",
                "Ipv6Recognizer",
                vec![Pattern::must_compile(
                    "ipv6",
                    r"(?i)(?:^|[^a-z0-9_:]|(?:ip|ipv6|addr|host):)(?P<value>(?:[0-9a-f]{0,4}:){2,8}[0-9a-f]{0,4}(?:\.[0-9]{1,3}){0,3})(?:[^a-z0-9_:]|$)",
                    0.75,
                )],
            )
            .with_context(["ip", "ipv6", "host", "server", "addr"])
            .with_invalidator(|s| Some(s == "::" || Ipv6Addr::from_str(s).is_err())),
        ),
        Arc::new(
            PatternRecognizer::new(
                "SIGNED_URL",
                "SignedUrlRecognizer",
                vec![
                    Pattern::must_compile(
                        "signed_query_url",
                        r#"(?i)(?-u:\b)https?://[^\s<>\"']+(?:\?|&)(?:X-Amz-Signature|X-Amz-Credential|X-Goog-Signature|sig|signature|token|access_token|api_key|apikey|key|auth|secret|sas)=[^\s<>\"']+"#,
                        0.9,
                    ),
                    Pattern::must_compile(
                        "share_url",
                        r#"(?i)(?-u:\b)https?://docs\.google\.com/[^\s<>\"']*[?&]usp=sharing[^\s<>\"']*"#,
                        0.9,
                    ),
                ],
            )
            .with_context(["webhook", "presigned", "share", "signed", "token", "link"]),
        ),
        Arc::new(
            PatternRecognizer::new(
                "URL",
                "UrlRecognizer",
                vec![Pattern::must_compile(
                    "http_url",
                    r"(?i)(?-u:\b)https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+",
                    0.5,
                )],
            )
            .with_context(["url", "http", "https", "website", "link", "site"]),
        ),
        Arc::new(
            PatternRecognizer::new(
                "PHONE_NUMBER",
                "MainlandMobileRecognizer",
                vec![Pattern::must_compile(
                    "phone_cn_mobile",
                    r"(?:^|[^A-Za-z0-9_+＋])(?P<value>(?:(?:[+＋]86|0086)[- .\u{3000}]?)?1[3-9][0-9][- .\u{3000}]?[0-9]{4}[- .\u{3000}]?[0-9]{4})(?-u:\b)",
                    0.75,
                )],
            )
            .with_context(["phone", "mobile", "电话", "手机", "号码"]),
        ),
        Arc::new(
            PatternRecognizer::new(
                "INTERNATIONAL_PHONE_NUMBER",
                "InternationalPhoneRecognizer",
                vec![
                    Pattern::must_compile(
                        "phone_international_e164",
                        r"(?:^|[^A-Za-z0-9_+＋])(?P<value>[+＋][1-9][0-9]{0,2}[- .\u{3000}]?(?:\([0-9]{1,4}\)|[0-9]{1,4})(?:[- .\u{3000}]?[0-9]{2,5}){2,3})(?-u:\b)",
                        0.75,
                    ),
                    Pattern::must_compile(
                        "phone_us_formatted",
                        r"(?:^|[^A-Za-z0-9_])(?P<value>(?:\([2-9][0-9]{2}\)[- .]?|[2-9][0-9]{2}[- .])[0-9]{3}[- .][0-9]{4})(?-u:\b)",
                        0.7,
                    ),
                    Pattern::must_compile(
                        "phone_sg_local",
                        r"(?i)(?:(?-u:\b)(?:tel|phone|mobile|singapore)|新加坡)[ \t\u{3000}]*[:：]?[ \t\u{3000}]*(?P<value>[689][0-9]{3}[- ]?[0-9]{4})(?-u:\b)",
                        0.7,
                    ),
                ],
            )
            .with_context([
                "phone", "tel", "mobile", "call", "fax", "whatsapp", "电话", "手机", "号码",
            ])
            .with_invalidator(|s| Some(!is_valid_phone(s))),
        ),
        Arc::new(
            PatternRecognizer::new(
                "MAC_ADDRESS",
                "MacAddressRecognizer",
                vec![Pattern::must_compile(
                    "mac_colon_or_dash",
                    r"(?-u:\b)(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}(?-u:\b)",
                    0.7,
                )],
            )
            .with_context(["mac", "ethernet", "hwaddr", "nic", "wifi", "bssid"])
            .with_invalidator(|s| {
                let mut digits = s.bytes().filter(u8::is_ascii_hexdigit);
                Some(digits.clone().all(|b| b == b'0') || digits.all(|b| b.eq_ignore_ascii_case(&b'F')))
            }),
        ),
        Arc::new(
            PatternRecognizer::new(
                "HTTP_AUTH_HEADER",
                "HttpAuthHeaderRecognizer",
                vec![
                    Pattern::must_compile(
                        "auth_header",
                        r"(?i)(?-u:\b)(?:Authorization|Proxy-Authorization)[ \t]*[:：][ \t]*(?P<value>(?:Bearer|Basic|Token|ApiKey)[ \t]+[A-Za-z0-9._~\-+/=]{8,}|Digest[ \t]+[^\r\n]{8,})",
                        0.95,
                    ),
                    Pattern::must_compile(
                        "cookie_header",
                        r"(?i)(?-u:\b)(?:Set-Cookie|Cookie)[ \t]*[:：][ \t]*(?P<value>[^\s;=]+=[^\r\n]+)",
                        0.85,
                    ),
                    Pattern::must_compile(
                        "x_api_key_header",
                        r"(?i)(?-u:\b)(?:X-API-Key|X-Auth-Token|X-Access-Token|X-CSRF-Token)[ \t]*[:：][ \t]*(?P<value>[A-Za-z0-9._~\-+/=]{8,})",
                        0.9,
                    ),
                ],
            )
            .with_context(["header", "curl", "http", "authorization", "cookie", "bearer"]),
        ),
    ]
}
