use presidio_kernel::types::slice_chars;
use presidio_kernel::{AnalyzeRequest, AnalyzerEngine, OcrLineInput};
use std::path::Path;
use std::sync::LazyLock;

static RULES: LazyLock<AnalyzerEngine> = LazyLock::new(AnalyzerEngine::new);

fn line(text: &str, left: f64, top: f64) -> OcrLineInput {
    OcrLineInput {
        text: text.into(),
        left,
        top,
        width: text.chars().count() as f64 * 20.,
        height: 24.,
        confidence: 0.98,
    }
}

fn request(entities: &[&str], mask: u8) -> AnalyzeRequest {
    let mut req = AnalyzeRequest::new("");
    req.entities = Some(entities.iter().map(|e| e.to_string()).collect());
    req.chinese_ai_mask = mask;
    req
}

fn columns() -> [OcrLineInput; 5] {
    [
        line("📍收货地址：上海市静安区松泉路27号", 40., 20.),
        line("订单状态：待付款", 620., 20.),
        line("B座", 42., 56.),
        line("2026年", 620., 56.),
        line("８０１室", 42., 92.),
    ]
}

fn check_columns(engine: &AnalyzerEngine, req: &AnalyzeRequest, kind: &str) {
    let lines = columns();
    let hits = engine.analyze_ocr_lines(&lines, req).unwrap();
    let mut parts: Vec<_> = hits
        .iter()
        .map(|h| {
            assert_eq!(h.entity_type, kind);
            let text = &lines[h.line_index].text;
            let value = slice_chars(text, h.line_char_start, h.line_char_end).unwrap();
            let units: Vec<_> = text.encode_utf16().collect();
            assert_eq!(
                String::from_utf16(&units[h.line_utf16_start..h.line_utf16_end]).unwrap(),
                value
            );
            assert_eq!(h.top, lines[h.line_index].top);
            (h.line_index, value)
        })
        .collect();
    parts.sort_unstable();
    assert_eq!(
        parts,
        [(0, "上海市静安区松泉路27号"), (2, "B座"), (4, "８０１室")]
    );
}

#[test]
fn address_switch_works_without_ai_and_respects_filters() {
    let mut req = request(&["LOCATION_ADDRESS"], 0);
    check_columns(&RULES, &req, "LOCATION_ADDRESS");
    assert!(!RULES.hanlp_loaded());
    req.score_threshold = Some(1.0);
    assert!(RULES
        .analyze_ocr_lines(&columns(), &req)
        .unwrap()
        .iter()
        .all(|h| h.line_index == 0));
    req.score_threshold = None;
    req.allow_list.push("上海市静安区松泉路27号".into());
    assert!(RULES
        .analyze_ocr_lines(&columns(), &req)
        .unwrap()
        .is_empty());
    for req in [
        request(&["CN_ADDRESS"], 0),
        request(&["CN_ADDRESS"], 4),
        request(&["EMAIL_ADDRESS"], 4),
    ] {
        assert!(RULES
            .analyze_ocr_lines(&columns(), &req)
            .unwrap()
            .is_empty());
    }
}

#[test]
fn only_the_nearest_aligned_address_continuation_is_used() {
    let req = request(&["LOCATION_ADDRESS"], 0);
    for second in [
        line("503室", 640., 20.),
        line("503室", 620., 56.),
        line("503室", 40., 260.),
        line("运费：18元", 40., 56.),
    ] {
        let lines = [columns()[0].clone(), second];
        let hits = RULES.analyze_ocr_lines(&lines, &req).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].line_index, 0);
    }
    let lines = [
        columns()[0].clone(),
        line("订单状态：确认中", 40., 48.),
        line("503室", 40., 76.),
    ];
    let hits = RULES.analyze_ocr_lines(&lines, &req).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].line_index, 0);
}

#[test]
#[ignore = "Requires the INT8 export and local ONNX Runtime"]
fn ai_address_only_and_combined_address_do_not_duplicate() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../.build/hanlp");
    let engine = AnalyzerEngine::new();
    engine.configure_hanlp(
        &root.join("models/int8"),
        &root.join("runtime/libonnxruntime.dylib"),
    );
    engine.set_hanlp_worker(Path::new(env!("CARGO_BIN_EXE_jiest-ner")));
    std::thread::scope(|scope| {
        for entities in [&["CN_ADDRESS"][..], &["CN_ADDRESS", "LOCATION_ADDRESS"]] {
            let engine = &engine;
            scope.spawn(move || check_columns(engine, &request(entities, 4), "CN_ADDRESS"));
        }
    });
    assert!(engine.hanlp_loaded());
    check_columns(
        &engine,
        &request(&["LOCATION_ADDRESS"], 4),
        "LOCATION_ADDRESS",
    );
    assert!(engine
        .analyze_ocr_lines(&columns(), &request(&["CN_ADDRESS"], 3))
        .unwrap()
        .is_empty());
    engine.release_hanlp();
}

#[test]
fn out_of_order_observations_use_the_indented_address_value() {
    let req = request(&["LOCATION_ADDRESS"], 0);
    let lines = [
        line("３单元７０２室", 140., 88.),
        line("送货地址：浙江省杭州市兰川区", 40., 20.),
        line("总计：３９元", 680., 54.),
        line("西园路７号院", 140., 54.),
    ];
    let hits = RULES.analyze_ocr_lines(&lines, &req).unwrap();
    let mut parts: Vec<_> = hits
        .iter()
        .map(|h| {
            (
                h.line_index,
                slice_chars(
                    &lines[h.line_index].text,
                    h.line_char_start,
                    h.line_char_end,
                )
                .unwrap(),
            )
        })
        .collect();
    parts.sort_unstable();
    assert_eq!(
        parts,
        [
            (0, "３单元７０２室"),
            (1, "浙江省杭州市兰川区"),
            (3, "西园路７号院")
        ]
    );
}

#[test]
fn do_not_compose_a_road_name_from_intervening_buttons() {
    let req = request(&["LOCATION_ADDRESS"], 0);
    for interleaved in [false, true] {
        let mut lines = vec![
            line("地址：上海市静安区", 20., 20.),
            line("保存", 20., 52.),
            line("南桥路８号", 20., 84.),
        ];
        if interleaved {
            lines.insert(1, line("寄递时间：明天", 500., 20.));
        }
        let hits = RULES.analyze_ocr_lines(&lines, &req).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].top, 84.);
    }
}

#[test]
fn vision_can_emit_a_horizontal_fragment_after_the_next_row() {
    let req = request(&["LOCATION_ADDRESS"], 0);
    let head = line("办公地址：广东省清远市清城区银杏路９号云间", 70., 20.);
    let right = line("小区５栋７单元８０４室", head.left + head.width + 12., 19.);
    let lines = [
        head,
        line("（暂住）", 80., 56.),
        right,
        line("８９０室", 950., 21.),
    ];
    let hits = RULES.analyze_ocr_lines(&lines, &req).unwrap();
    let mut parts: Vec<_> = hits
        .iter()
        .map(|h| {
            (
                h.line_index,
                slice_chars(
                    &lines[h.line_index].text,
                    h.line_char_start,
                    h.line_char_end,
                )
                .unwrap(),
            )
        })
        .collect();
    parts.sort_unstable();
    assert_eq!(
        parts,
        [
            (0, "广东省清远市清城区银杏路９号云间"),
            (2, "小区５栋７单元８０４室")
        ]
    );
}

#[test]
fn wrapped_suffix_uses_the_first_block_as_the_next_rows_alignment() {
    let req = request(&["LOCATION_ADDRESS"], 0);
    let head = line("地址：江苏省南通市崇川区青菱街２号星岸花园３幢５", 70., 20.);
    let right = line("单元９０５", head.left + head.width + 12., 21.);
    let lines = [head, right, line("室", 70., 56.)];
    let hits = RULES.analyze_ocr_lines(&lines, &req).unwrap();
    let mut parts: Vec<_> = hits
        .iter()
        .map(|h| {
            (
                h.line_index,
                slice_chars(
                    &lines[h.line_index].text,
                    h.line_char_start,
                    h.line_char_end,
                )
                .unwrap(),
            )
        })
        .collect();
    parts.sort_unstable();
    assert_eq!(
        parts,
        [
            (0, "江苏省南通市崇川区青菱街２号星岸花园３幢５"),
            (1, "单元９０５"),
            (2, "室")
        ]
    );
}
