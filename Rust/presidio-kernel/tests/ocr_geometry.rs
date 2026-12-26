use presidio_kernel::types::slice_chars;
use presidio_kernel::{AnalyzeRequest, AnalyzerEngine, OcrLineInput};
use std::sync::LazyLock;

static ENGINE: LazyLock<AnalyzerEngine> = LazyLock::new(AnalyzerEngine::new);

fn line(text: &str, left: f64, top: f64, width: f64) -> OcrLineInput {
    OcrLineInput {
        text: text.into(),
        left,
        top,
        width,
        height: 24.0,
        confidence: 0.98,
    }
}

#[test]
fn adjacent_fields_share_context_without_redacting_the_label() {
    let mut req = AnalyzeRequest::new("");
    req.entities = Some(vec!["API_KEY".into()]);
    for (left, top, joined) in [
        (96., 41., true),
        (96., 68., false),
        (400., 40., false),
        (0., 40., false),
    ] {
        let lines = [
            line("🔒 Token:", 20., 40., 60.),
            line("GardenWindow", left, top, 160.),
        ];
        let hits = ENGINE.analyze_ocr_lines(&lines, &req).unwrap();
        assert_eq!(hits.len(), usize::from(joined));
        if let Some(hit) = hits.first() {
            assert_eq!(hit.line_index, 1);
            assert_eq!((hit.line_utf16_start, hit.line_utf16_end), (0, 12));
            assert_eq!(hit.utf16_start, "🔒 Token: ".encode_utf16().count());
            assert_eq!((hit.left, hit.top, hit.width), (left, top, 160.));
        }
    }
}

#[test]
fn projects_each_payload_line_but_no_pem_delimiters_or_neighboring_text() {
    let lines = [
        line("🔒", 0., 0., 80.),
        line("-----BEGIN RSA PRIVATE KEY-----", 0., 30., 460.),
        line("MIIESyntheticPayload0123456789", 0., 60., 380.),
        line("QUJDRA==", 0., 90., 112.),
        line("-----END RSA PRIVATE KEY-----", 0., 120., 428.),
        line("Settings", 0., 150., 80.),
    ];
    let mut request = AnalyzeRequest::new("");
    request.entities = Some(vec!["PRIVATE_KEY".into()]);
    let hits = ENGINE.analyze_ocr_lines(&lines, &request).unwrap();
    assert_eq!(
        hits.iter().map(|hit| hit.line_index).collect::<Vec<_>>(),
        [2, 3]
    );
    for hit in hits {
        assert_eq!(hit.line_char_start, 0);
        assert_eq!(hit.line_char_end, lines[hit.line_index].text.len());
        assert_eq!(hit.utf16_start, hit.start + 1);
        assert_eq!(hit.utf16_end, hit.end + 1);
    }
}

#[test]
fn mixed_script_offsets_recover_original_text_after_normalization() {
    let email = "ｕｓｅ\u{200b}ｒ＠ｅｘａｍｐｌｅ．ｔｅｓｔ";
    let prefix = "👩‍💻 Cafe\u{301} 邮件：";
    let lines = [
        line("🍵", 0., 0., 40.),
        line("", 0., 30., 0.),
        line(&format!("{prefix}{email}，结束"), 50., 60., 560.),
    ];
    let mut request = AnalyzeRequest::new("");
    request.entities = Some(vec!["EMAIL_ADDRESS".into()]);
    let hits = ENGINE.analyze_ocr_lines(&lines, &request).unwrap();
    assert_eq!(hits.len(), 1);
    let hit = &hits[0];
    assert_eq!(hit.line_index, 2);
    assert_eq!(hit.line_utf16_start, prefix.encode_utf16().count());
    assert_eq!(
        hit.line_utf16_end,
        (prefix.to_owned() + email).encode_utf16().count()
    );
    assert_eq!(hit.utf16_start, hit.line_utf16_start + 4);
    assert_eq!(
        slice_chars(&lines[2].text, hit.line_char_start, hit.line_char_end),
        Some(email)
    );
    assert!(hit.left > 50.0 && hit.left + hit.width < 610.);
}
