use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::time::Instant;

use presidio_kernel::anonymizer::anonymize;
use presidio_kernel::ffi::{
    presidio_analyze_json, presidio_analyze_ocr_lines_json, presidio_anonymize_json,
    presidio_engine_free, presidio_engine_new, presidio_free_string,
    presidio_supported_entities_json, presidio_version,
};
use presidio_kernel::normalizer::{FullWidthAndInvisibleCharsNormalizer, TextNormalizer};
use presidio_kernel::types::{
    slice_chars, AllowListMatch, AnalyzeRequest, CustomPatternSpec, OcrLineInput,
};
use presidio_kernel::{AnalyzerEngine, AnonymizerOperator};

#[test]
fn test_normalizer_fullwidth_and_zero_width_roundtrip() {
    let norm = FullWidthAndInvisibleCharsNormalizer;
    // Full-width email with zero-width space injected inside
    let raw = "联系：ａｌｉｃｅ\u{200b}＠ｅｘａｍｐｌｅ．ｃｏｍ！";
    let res = norm.normalize(raw, "zh");
    assert!(res.changed);
    assert!(res.text.contains("alice@example.com"));
    // Trailing full-width exclamation outside alnum should NOT be folded
    assert!(res.text.ends_with('！'));

    let start = res.text.chars().position(|c| c == 'a').unwrap();
    let end = start + "alice@example.com".chars().count();
    let (orig_start, orig_end) = res.to_original(start, end).unwrap();
    let orig_slice = slice_chars(raw, orig_start, orig_end).unwrap();
    assert_eq!(orig_slice, "ａｌｉｃｅ\u{200b}＠ｅｘａｍｐｌｅ．ｃｏｍ");
}

#[test]
fn test_financial_validators_and_context_gating() {
    let engine = AnalyzerEngine::new();

    // Valid Luhn Visa card vs invalid Luhn card
    let req = AnalyzeRequest::new("Card: 4111-1111-1111-1111 and invalid 4111-1111-1111-1112");
    let results = engine.analyze(&req).unwrap();
    let cc: Vec<_> = results
        .iter()
        .filter(|r| r.entity_type == "CREDIT_CARD")
        .collect();
    assert_eq!(cc.len(), 1);
    assert_eq!(
        slice_chars(&req.text, cc[0].start, cc[0].end).unwrap(),
        "4111-1111-1111-1111"
    );
    assert_eq!(cc[0].score, 1.0);

    // Valid German IBAN vs invalid checksum IBAN
    let iban_req =
        AnalyzeRequest::new("IBAN DE89 3704 0044 0532 0130 00 vs DE00 3704 0044 0532 0130 00");
    let iban_res = engine.analyze(&iban_req).unwrap();
    let ibans: Vec<_> = iban_res
        .iter()
        .filter(|r| r.entity_type == "IBAN_CODE")
        .collect();
    assert_eq!(ibans.len(), 1);
    assert!(slice_chars(&iban_req.text, ibans[0].start, ibans[0].end)
        .unwrap()
        .starts_with("DE89"));

    // Valid Ethereum & Bitcoin Bech32 addresses
    let crypto_req = AnalyzeRequest::new(
        "ETH 0x742d35Cc6634C0532925a3b844Bc454e4438f44e and BTC bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4",
    );
    let crypto_res = engine.analyze(&crypto_req).unwrap();
    let cryptos: Vec<_> = crypto_res
        .iter()
        .filter(|r| r.entity_type == "CRYPTO")
        .collect();
    assert_eq!(cryptos.len(), 2);

    // CVV labeled
    let cvv_req = AnalyzeRequest::new("Expiry 12/28 CVV: 842");
    let cvv_res = engine.analyze(&cvv_req).unwrap();
    assert!(cvv_res.iter().any(|r| r.entity_type == "CARD_SECURITY_CODE"
        && slice_chars(&cvv_req.text, r.start, r.end) == Some("842")));
}

#[test]
fn test_secrets_and_developer_credentials() {
    let engine = AnalyzerEngine::new();
    let signed_url = format!(
        "{}://{}/doc.pdf?X-Amz-Signature=deadbeef12345678",
        "https", "files.example.test"
    );
    let sample = format!(
        concat!(
            "OPENAI_API_KEY=sk-proj-abc1234567890XYZdefghijklmnop\n",
            "AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE\n",
            "GITHUB_TOKEN=ghp_1234567890abcdefghijklmnopqrstuvwxyz\n",
            "DATABASE_URL=postgres://admin:SuperSecret123@db.prod.internal:5432/app\n",
            "Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4ifQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c\n",
            "Local path: /Users/alice/Documents/secret.env\n",
            "Signed: {}\n"
        ),
        signed_url
    );

    let req = AnalyzeRequest::new(sample);
    let results = engine.analyze(&req).unwrap();
    let kinds: Vec<&str> = results.iter().map(|r| r.entity_type.as_str()).collect();

    assert!(kinds.contains(&"API_KEY"), "missing API_KEY in {:?}", kinds);
    assert!(
        kinds.contains(&"CLOUD_SECRET"),
        "missing CLOUD_SECRET in {:?}",
        kinds
    );
    assert!(
        kinds.contains(&"JWT_TOKEN"),
        "missing JWT_TOKEN in {:?}",
        kinds
    );
    assert!(
        kinds.contains(&"HTTP_AUTH_HEADER"),
        "missing HTTP_AUTH_HEADER in {:?}",
        kinds
    );
    assert!(
        kinds.contains(&"LOCAL_PATH_INTRANET"),
        "missing LOCAL_PATH_INTRANET in {:?}",
        kinds
    );
    assert!(
        kinds.contains(&"SIGNED_URL"),
        "missing SIGNED_URL in {:?}",
        kinds
    );
}

#[test]
fn test_global_pii_and_context_boost() {
    let engine = AnalyzerEngine::new();

    // US SSN: dashed detected directly; invalid area 666 and placeholder 123-45-6789 rejected
    let ssn_req = AnalyzeRequest::new("SSN: 123-45-6780 and invalid 666-12-3456 and 123-45-6789");
    let ssn_res = engine.analyze(&ssn_req).unwrap();
    let ssns: Vec<_> = ssn_res
        .iter()
        .filter(|r| r.entity_type == "US_SSN")
        .collect();
    assert_eq!(ssns.len(), 1);
    assert_eq!(
        slice_chars(&ssn_req.text, ssns[0].start, ssns[0].end),
        Some("123-45-6780")
    );

    // Unformatted 9-digit SSN only passes threshold if context word boosts it
    let bare_req = AnalyzeRequest::new("Order number 123456780");
    let bare_res = engine.analyze(&bare_req).unwrap();
    assert!(!bare_res.iter().any(|r| r.entity_type == "US_SSN"));

    // Chinese 18-digit Resident ID (valid GB 11643-1999 checksum: 11010519491231002X)
    let cn_req = AnalyzeRequest::new("身份证号：11010519491231002X 和错误号 110105194912310021");
    let cn_res = engine.analyze(&cn_req).unwrap();
    let cn_ids: Vec<_> = cn_res
        .iter()
        .filter(|r| r.entity_type == "CN_RESIDENT_ID")
        .collect();
    assert_eq!(cn_ids.len(), 1);
    assert_eq!(
        slice_chars(&cn_req.text, cn_ids[0].start, cn_ids[0].end),
        Some("11010519491231002X")
    );

    // Singapore NRIC/FIN (valid ICA Mod-11: S1234567D)
    let sg_req = AnalyzeRequest::new("NRIC: S1234567D vs invalid S1234567A");
    let sg_res = engine.analyze(&sg_req).unwrap();
    let sg_ids: Vec<_> = sg_res
        .iter()
        .filter(|r| r.entity_type == "SG_NRIC_FIN")
        .collect();
    assert_eq!(sg_ids.len(), 1);
    assert_eq!(
        slice_chars(&sg_req.text, sg_ids[0].start, sg_ids[0].end),
        Some("S1234567D")
    );

    // UK NHS number context-gated (943 476 5919 is a valid official NHS test number)
    let nhs_no_ctx = AnalyzeRequest::new("Reference 943 476 5919");
    assert!(!engine
        .analyze(&nhs_no_ctx)
        .unwrap()
        .iter()
        .any(|r| r.entity_type == "UK_NHS"));

    let mut nhs_with_ctx = AnalyzeRequest::new("Patient NHS number: 943 476 5919");
    nhs_with_ctx.return_decision_process = true;
    let nhs_res = engine.analyze(&nhs_with_ctx).unwrap();
    let nhs_hit = nhs_res.iter().find(|r| r.entity_type == "UK_NHS").unwrap();
    assert!(nhs_hit.recognition_metadata.is_score_enhanced_by_context);
    assert!(nhs_hit.analysis_explanation.is_some());
}

#[test]
fn test_allow_list_and_custom_rules() {
    let engine = AnalyzerEngine::new();
    let mut req = AnalyzeRequest::new(
        "Emails: public@example.com, private@corp.io, ticket PROJ-9921, codeword Phoenix",
    );
    req.allow_list = vec!["public@example.com".to_string()];
    req.allow_list_match = AllowListMatch::Exact;
    req.custom_regex_patterns = vec![CustomPatternSpec {
        entity_type: "INTERNAL_TICKET".to_string(),
        name: "jira_ticket".to_string(),
        regex: r"\bPROJ-[0-9]{4}\b".to_string(),
        score: 0.9,
    }];
    req.custom_keywords = vec!["Phoenix".to_string()];

    let results = engine.analyze(&req).unwrap();
    let matched_slices: Vec<&str> = results
        .iter()
        .filter_map(|r| slice_chars(&req.text, r.start, r.end))
        .collect();

    assert!(!matched_slices.contains(&"public@example.com"));
    assert!(matched_slices.contains(&"private@corp.io"));
    assert!(matched_slices.contains(&"PROJ-9921"));
    assert!(matched_slices.contains(&"Phoenix"));
}

#[test]
fn test_anonymizer_operators() {
    let engine = AnalyzerEngine::new();
    let req = AnalyzeRequest::new("Contact alice@example.com or IP 192.168.1.42");
    let results = engine.analyze(&req).unwrap();

    let mut overrides = HashMap::new();
    overrides.insert(
        "EMAIL_ADDRESS".to_string(),
        AnonymizerOperator::Mask {
            masking_char: '*',
            chars_to_mask: 5,
            from_end: false,
        },
    );
    overrides.insert(
        "IP_ADDRESS".to_string(),
        AnonymizerOperator::Replace {
            new_value: Some("[REDACTED_IP]".to_string()),
        },
    );

    let anon = anonymize(
        &req.text,
        &results,
        &AnonymizerOperator::Replace { new_value: None },
        &overrides,
    );
    assert_eq!(anon.text, "Contact *****@example.com or IP [REDACTED_IP]");
    assert_eq!(anon.items.len(), 2);
}

#[test]
fn test_ocr_line_projection_multiline_and_utf16() {
    let engine = AnalyzerEngine::new();
    let lines = vec![
        OcrLineInput {
            text: "🔒 Email: alice@example.com".to_string(),
            left: 100.0,
            top: 50.0,
            width: 400.0,
            height: 24.0,
            confidence: 0.99,
        },
        OcrLineInput {
            text: "-----BEGIN RSA PRIVATE KEY-----".to_string(),
            left: 100.0,
            top: 90.0,
            width: 500.0,
            height: 24.0,
            confidence: 0.98,
        },
        OcrLineInput {
            text: "MIIEpAIBAAKCAQEAtestbody12345".to_string(),
            left: 100.0,
            top: 120.0,
            width: 500.0,
            height: 24.0,
            confidence: 0.98,
        },
        OcrLineInput {
            text: "-----END RSA PRIVATE KEY-----".to_string(),
            left: 100.0,
            top: 150.0,
            width: 500.0,
            height: 24.0,
            confidence: 0.98,
        },
    ];

    let req = AnalyzeRequest::new("");
    let hits = engine.analyze_ocr_lines(&lines, &req).unwrap();

    let email_hit = hits
        .iter()
        .find(|h| h.entity_type == "EMAIL_ADDRESS")
        .expect("email hit expected");
    assert_eq!(email_hit.line_index, 0);
    assert_eq!(
        slice_chars(
            &lines[email_hit.line_index].text,
            email_hit.line_char_start,
            email_hit.line_char_end
        ),
        Some("alice@example.com")
    );
    // Leading emoji 🔒 is 1 char (Unicode scalar) but 2 UTF-16 code units!
    assert_eq!(email_hit.line_char_start, 9);
    assert_eq!(email_hit.line_utf16_start, 10);
    assert!(email_hit.left > 100.0);
    assert!(email_hit.width > 0.0 && email_hit.width < 400.0);

    // PEM delimiters are public, only project the key body.
    let pem_lines: Vec<usize> = hits
        .iter()
        .filter(|h| h.entity_type == "PRIVATE_KEY")
        .map(|h| h.line_index)
        .collect();
    assert_eq!(pem_lines, [2]);
}

#[test]
fn test_c_ffi_roundtrip_and_safety() {
    unsafe {
        let ver = CStr::from_ptr(presidio_version()).to_str().unwrap();
        assert!(ver.contains("presidio"));

        let handle = presidio_engine_new();
        assert!(!handle.is_null());

        // Supported entities
        let ent_ptr = presidio_supported_entities_json(handle);
        let ent_str = CStr::from_ptr(ent_ptr).to_str().unwrap().to_string();
        presidio_free_string(ent_ptr);
        assert!(ent_str.contains(r#""ok":true"#));
        assert!(ent_str.contains("EMAIL_ADDRESS"));

        // Analyze JSON
        let req_json = CString::new(
            r#"{"text":"Email bob@example.com and key sk-proj-1234567890abcdefghijkl"}"#,
        )
        .unwrap();
        let resp_ptr = presidio_analyze_json(handle, req_json.as_ptr());
        let resp_str = CStr::from_ptr(resp_ptr).to_str().unwrap().to_string();
        presidio_free_string(resp_ptr);
        assert!(resp_str.contains(r#""ok":true"#));
        assert!(resp_str.contains("EMAIL_ADDRESS"));
        assert!(resp_str.contains("API_KEY"));

        // OCR lines JSON
        let ocr_json = CString::new(
            r#"{"lines":[{"text":"Email: bob@example.com","left":10,"top":20,"width":200,"height":18}],"request":{"text":""}}"#,
        )
        .unwrap();
        let ocr_ptr = presidio_analyze_ocr_lines_json(handle, ocr_json.as_ptr());
        let ocr_str = CStr::from_ptr(ocr_ptr).to_str().unwrap().to_string();
        presidio_free_string(ocr_ptr);
        assert!(ocr_str.contains(r#""ok":true"#));
        assert!(ocr_str.contains("EMAIL_ADDRESS"));
        assert!(!ocr_str.contains("bob@example.com"));
        assert!(!ocr_str.contains("matched_preview"));

        // Anonymize JSON
        let anon_json = CString::new(
            r#"{"request":{"text":"Email bob@example.com"},"default_operator":{"type":"replace"}}"#,
        )
        .unwrap();
        let anon_ptr = presidio_anonymize_json(handle, anon_json.as_ptr());
        let anon_str = CStr::from_ptr(anon_ptr).to_str().unwrap().to_string();
        presidio_free_string(anon_ptr);
        assert!(anon_str.contains("<EMAIL_ADDRESS>"));

        // Null pointer safety
        let err_ptr = presidio_analyze_json(std::ptr::null(), req_json.as_ptr());
        let err_str = CStr::from_ptr(err_ptr).to_str().unwrap().to_string();
        presidio_free_string(err_ptr);
        assert!(err_str.contains(r#""ok":false"#));

        presidio_engine_free(handle);
        presidio_engine_free(std::ptr::null_mut());
    }
}

#[test]
fn test_screen_capture_throughput_smoke() {
    let engine = AnalyzerEngine::new();
    let ocr_text = "\
        User: alice@example.com | Phone: +1-415-555-0192 | IP: 10.0.42.18\n\
        OPENAI_API_KEY=sk-proj-abc1234567890XYZdefghijklmnop\n\
        Card: 4111-1111-1111-1111 CVV: 842 | IBAN: DE89 3704 0044 0532 0130 00\n\
        NRIC: S1234567D | CN ID: 11010519491231002X | SSN: 123-45-6789\n\
        Path: /Users/alice/.ssh/id_ed25519 | Host: git.corp.internal\n";
    let req = AnalyzeRequest::new(ocr_text);

    let start = Instant::now();
    for _ in 0..50 {
        let res = engine.analyze(&req).unwrap();
        assert!(res.len() >= 10);
    }
    let elapsed = start.elapsed();
    eprintln!("50 full-screen OCR analyses took {:?}", elapsed);
}
