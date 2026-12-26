use std::sync::OnceLock;

use presidio_kernel::types::slice_chars;
use presidio_kernel::{AnalyzeRequest, AnalyzerEngine};

fn matches<'a>(text: &'a str, entity: &str) -> Vec<&'a str> {
    static ENGINE: OnceLock<AnalyzerEngine> = OnceLock::new();
    let mut request = AnalyzeRequest::new(text);
    request.entities = Some(vec![entity.to_owned()]);
    let mut hits = ENGINE
        .get_or_init(AnalyzerEngine::new)
        .analyze(&request)
        .unwrap();
    hits.sort_by_key(|hit| hit.start);
    hits.into_iter()
        .map(|hit| {
            assert_eq!(hit.entity_type, entity);
            slice_chars(text, hit.start, hit.end).unwrap()
        })
        .collect()
}

#[test]
fn accepts_valid_ipv6_only() {
    let text = "IPv6:2001:db8::1，[::1]:443 ::ffff:192.0.2.1 fe80::42%en0 2001:db8:: \
                12:30:00 2001::db8::42 aa:bb:cc:dd:ee:ff std::string :: 2001:db8::abcXYZ";
    assert_eq!(
        matches(text, "IPV6_ADDRESS"),
        [
            "2001:db8::1",
            "::1",
            "::ffff:192.0.2.1",
            "fe80::42",
            "2001:db8::"
        ]
    );
    assert_eq!(
        matches("服务器１９２．０．２．１地址，256.1.2.3", "IP_ADDRESS"),
        ["１９２．０．２．１"]
    );
    assert_eq!(
        matches(
            "00:00:00:00:00:00 FF-FF-FF-FF-FF-FF 02:00:00:00:00:01",
            "MAC_ADDRESS"
        ),
        ["02:00:00:00:00:01"]
    );
}

#[test]
fn phone_categories_are_disjoint() {
    let text = "手机１３８００１３８０００号码，电话+86 138 8888 8888\n\
                Phone +1 (415) 555-0192, +44 20 7946 0123, +65 9123 4567\n\
                +14155550192\n订单号 1234567890123456 日期 2026-12-30";
    assert_eq!(
        matches(text, "PHONE_NUMBER"),
        ["１３８００１３８０００", "+86 138 8888 8888"]
    );
    assert_eq!(
        matches(text, "INTERNATIONAL_PHONE_NUMBER"),
        [
            "+1 (415) 555-0192",
            "+44 20 7946 0123",
            "+65 9123 4567",
            "+14155550192"
        ]
    );
    assert!(matches(
        "电话 138 8888 8888 手机 +8613888888888",
        "INTERNATIONAL_PHONE_NUMBER"
    )
    .is_empty());
}

#[test]
fn openssh_algorithms_are_not_credentials_or_emails() {
    let text = "sk-ssh-ed25519@openssh.com sk-ecdsa-sha2-nistp256@openssh.com \
                ssh-ed25519-cert-v01@openssh.com sk-ecdsa-sha2-nistp256-cert-v01@openssh.com \
                发送至ｔｅｓｔ\u{200b}＠ｅｘａｍｐｌｅ．ｃｏｍ邮箱 admin@openssh.com";
    assert_eq!(
        matches(text, "EMAIL_ADDRESS"),
        [
            "ｔｅｓｔ\u{200b}＠ｅｘａｍｐｌｅ．ｃｏｍ",
            "admin@openssh.com"
        ]
    );
    assert!(matches(text, "API_KEY").is_empty());
}

#[test]
fn captures_full_secret_values_and_chinese_codes() {
    let long = format!("a.{}-_+/==", "demo1234".repeat(40));
    let text = format!(
        "API_KEY={long}\n登录密码：‘A phrase, and spaces’\n\
        {{\"password\": \"value@#42\"}}\n令牌＝ａｂｃｄ１２３４\n\
        我的验证码为６５４３２１请勿告诉他人，驗證碼：１２３ ４５６。"
    );
    assert_eq!(
        matches(&text, "API_KEY"),
        [
            long.as_str(),
            "A phrase, and spaces",
            "value@#42",
            "ａｂｃｄ１２３４"
        ]
    );
    assert_eq!(
        matches(&text, "AUTH_CODE_LICENSE"),
        ["６５４３２１", "１２３ ４５６"]
    );
    let token = "sk-proj-SyntheticDemoKey123456789-";
    assert_eq!(matches(&format!("密钥{token}结束"), "API_KEY"), [token]);
    let jwt = "eyJ12345678.eyJ01234567.AbcD0Ef-";
    assert_eq!(matches(&format!("凭证{jwt}结束"), "JWT_TOKEN"), [jwt]);
}

#[test]
fn labels_do_not_match_unrelated_ocr_lines() {
    let text = "password:\nSettings\n密码：******\nToken: [REDACTED_TOKEN]\n\
                验证码：\n2026\nAPI_KEY=\nConfiguration data\n\
                Authorization:\nBearer SyntheticDemoValue\nDB_PASSWORD:\nProduction\n\
                Cookie: name=Example; token=Demo123;\nHome page";
    for entity in ["API_KEY", "AUTH_CODE_LICENSE", "CLOUD_SECRET"] {
        assert!(matches(text, entity).is_empty(), "unexpected {entity}");
    }
    assert_eq!(
        matches(text, "HTTP_AUTH_HEADER"),
        ["name=Example; token=Demo123;"]
    );
}

#[test]
fn pem_stops_before_unrelated_screen_content() {
    let header = "-----BEGIN PRIVATE KEY-----";
    let footer = "-----END PRIVATE KEY-----";
    let block = format!("{header}\nMIIEsampleSyntheticPayload0123456789\nQUJDRA==\n{footer}");
    assert_eq!(
        matches(&block, "PRIVATE_KEY"),
        ["MIIEsampleSyntheticPayload0123456789\nQUJDRA=="]
    );
    assert!(matches(header, "PRIVATE_KEY").is_empty());
    let cut = format!("{header}\nMIIEsampleSyntheticPayload0123456789");
    let split = format!("{cut}\nOther window heading\nControl panel settings\n{footer}");
    assert_eq!(
        matches(&split, "PRIVATE_KEY"),
        ["MIIEsampleSyntheticPayload0123456789"]
    );
}

#[test]
fn quoted_secrets_keep_punctuation_and_clipped_tails() {
    let text = r#"{"password":"demo's \"quoted\" value"}
db_password='more "punctuation" here'
密碼：“unfinished in screenshot"#;
    assert_eq!(
        matches(text, "API_KEY"),
        [r#"demo's \"quoted\" value"#, "unfinished in screenshot"]
    );
    assert_eq!(
        matches(text, "CLOUD_SECRET"),
        [r#"more "punctuation" here"#]
    );
}

#[test]
fn ordinary_links_and_masked_placeholders_are_ignored() {
    let text = "https://example.test/info?se=search\n密码：••••••\n\
                API_KEY=***\nLicense: 4111-1111-1111-1111\n\
                Signed: https://example.test/doc?token=synthetic-demo-value";
    assert_eq!(
        matches(text, "SIGNED_URL"),
        ["https://example.test/doc?token=synthetic-demo-value"]
    );
    assert!(matches(text, "AUTH_CODE_LICENSE").is_empty());
    assert!(matches(
        "密码：••••••\nAPI_KEY=****************\npassword=required",
        "API_KEY"
    )
    .is_empty());
}

#[test]
fn cloud_tokens_do_not_override_disabled_categories() {
    let token = "ｎｐｍ＿Ａｂｃｄｅｆｇｈ１２３４５６７８Ａｂｃｄｅｆｇｈ１２３４５６７８";
    let webhook = "https://hooks.slack.com/services/DEMO/TEST/Synthetic";
    let text = format!("{token}\n{webhook}");
    assert!(matches(&text, "API_KEY").is_empty());
    assert!(matches(&text, "SIGNED_URL").is_empty());
    assert_eq!(matches(&text, "CLOUD_SECRET"), [token, webhook]);
    assert!(matches(
        "https://example.test/document?token=SyntheticExample",
        "API_KEY"
    )
    .is_empty());
}
