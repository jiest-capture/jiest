use presidio_kernel::types::slice_chars;
use presidio_kernel::{AnalyzeRequest, AnalyzerEngine, OcrLineInput};
use std::path::Path;

fn configured() -> AnalyzerEngine {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../.build/hanlp");
    let engine = AnalyzerEngine::new();
    engine.configure_hanlp(
        &root.join("models/int8"),
        &root.join("runtime/libonnxruntime.dylib"),
    );
    engine.set_hanlp_worker(Path::new(env!("CARGO_BIN_EXE_jiest-ner")));
    engine
}

#[test]
fn missing_bundle_preserves_rule_results_and_legacy_requests() {
    let engine = AnalyzerEngine::new();
    let mut req: AnalyzeRequest =
        serde_json::from_str(r#"{"text":"姓名：李林\nexample@demo.test"}"#).unwrap();
    let baseline = engine.analyze(&req).unwrap();
    assert!(baseline.iter().any(|s| s.entity_type == "EMAIL_ADDRESS"));
    assert_eq!(req.chinese_ai_mask, 0);
    engine.configure_hanlp(Path::new("/missing"), Path::new("/missing/lib.dylib"));
    engine.set_hanlp_worker(Path::new("/missing/jiest-ner"));
    req.chinese_ai_mask = 7;
    assert_eq!(engine.analyze(&req).unwrap(), baseline);
    assert!(!engine.hanlp_loaded());
}

#[test]
#[ignore = "Requires the INT8 export and local ONNX Runtime"]
fn worker_reuse_and_multiline_offsets() {
    let engine = configured();
    let mut request = AnalyzeRequest::new("📦 收件人：欧阳菲菲");
    assert!(!engine.hanlp_loaded());
    engine.analyze(&request).unwrap();
    request.chinese_ai_mask = 7;
    request.entities = Some(vec!["EMAIL_ADDRESS".into()]);
    engine.analyze(&request).unwrap();
    assert!(!engine.hanlp_loaded());
    request.entities = Some(vec!["CN_PERSON".into()]);
    let hits = engine.analyze(&request).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(
        slice_chars(&request.text, hits[0].start, hits[0].end),
        Some("欧阳菲菲")
    );
    let pid = engine.hanlp_pid();
    assert!(pid > 0);
    request.allow_list.push("欧阳菲菲".into());
    assert!(engine.analyze(&request).unwrap().is_empty());
    request.entities = Some(vec!["CN_ADDRESS".into(), "LOCATION_ADDRESS".into()]);
    let lines = [
        "📍地址：北京市海淀区中关村大街２７号院",
        "５号楼 ３ 单元 ５０１室",
    ]
    .map(|line| OcrLineInput {
        text: line.into(),
        left: 0.,
        top: 0.,
        width: 420.,
        height: 30.,
        confidence: 1.,
    });
    std::thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(|| {
                let hits = engine.analyze_ocr_lines(&lines, &request).unwrap();
                assert_eq!(hits.len(), 2);
                assert_eq!(hits[0].entity_type, "CN_ADDRESS");
                assert_eq!(hits[0].line_utf16_start, "📍地址：".encode_utf16().count());
                assert_eq!(hits[1].line_index, 1);
                assert_eq!(hits[1].line_utf16_end, lines[1].text.encode_utf16().count());
            });
        }
    });
    assert_eq!(pid, engine.hanlp_pid());
    engine.release_hanlp();
    assert_eq!(engine.hanlp_pid(), 0);
}

#[test]
#[ignore = "Requires the INT8 export and local ONNX Runtime"]
fn unexpected_worker_exit_keeps_rules_usable() {
    let engine = configured();
    assert!(engine.preload_hanlp());
    let pid = engine.hanlp_pid();
    assert!(pid > 0);
    assert!(std::process::Command::new("/bin/kill")
        .args(["-KILL", &pid.to_string()])
        .status()
        .unwrap()
        .success());
    std::thread::sleep(std::time::Duration::from_millis(100));
    let mut request = AnalyzeRequest::new("联系人：王小明\nmail@example.org");
    request.chinese_ai_mask = 7;
    let hits = engine.analyze(&request).unwrap();
    assert!(hits.iter().any(|s| s.entity_type == "EMAIL_ADDRESS"));
    assert!(!engine.hanlp_loaded());
}

#[test]
#[ignore = "Requires the INT8 export and local ONNX Runtime"]
fn joint_addresses_keep_the_province_and_skip_delivery_instructions() {
    let engine = configured();
    let address = "江苏省南京市鼓楼区朝晖路65号";
    let mut request = AnalyzeRequest::new(format!("📦请寄至{address}"));
    request.entities = Some(vec!["CN_ADDRESS".into(), "LOCATION_ADDRESS".into()]);
    let rules = engine.analyze(&request).unwrap();
    assert!(rules.iter().any(|r| r.entity_type == "LOCATION_ADDRESS"));
    request.chinese_ai_mask = 4;
    let result = engine.analyze(&request).unwrap();
    assert_eq!(result.len(), 1);
    assert_eq!(
        slice_chars(&request.text, result[0].start, result[0].end),
        Some(address)
    );
    request.chinese_ai_mask = 0;
    assert_eq!(engine.analyze(&request).unwrap(), rules);
}
