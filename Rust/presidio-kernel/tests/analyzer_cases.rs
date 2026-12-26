use std::sync::Arc;

use presidio_kernel::enhancer::{lemmatize_word, tokenize};
use presidio_kernel::normalizer::{FullWidthAndInvisibleCharsNormalizer, TextNormalizer};
use presidio_kernel::pattern::{Pattern, PatternRecognizer};
use presidio_kernel::types::slice_chars;
use presidio_kernel::{
    AllowListMatch, AnalyzeRequest, AnalyzerEngine, CustomPatternSpec, ScoreThresholds,
};

fn recognizer(name: &str, score: f64) -> PatternRecognizer {
    PatternRecognizer::new(
        "REF",
        name,
        vec![Pattern::must_compile("ref", "[0-9]{4}", score)],
    )
}

#[test]
fn request_overrides_entity_recognizer_and_engine_thresholds_before_deduplication() {
    let stricter = recognizer("strict", 0.8).with_score_thresholds(ScoreThresholds {
        default: Some(0.9),
        ..Default::default()
    });
    let relaxed = recognizer("relaxed", 0.6).with_score_thresholds(ScoreThresholds {
        default: Some(0.75),
        per_entity: [("REF".to_string(), 0.6)].into(),
    });
    let engine = AnalyzerEngine::with_recognizers(
        vec![
            Arc::new(stricter),
            Arc::new(relaxed),
            Arc::new(recognizer("base", 0.9)),
        ],
        0.95,
    );
    let mut request = AnalyzeRequest::new("reference: 1234");
    let hits = engine.analyze(&request).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].recognition_metadata.recognizer_name, "relaxed");
    request.score_threshold = Some(0.7);
    let hits = engine.analyze(&request).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].recognition_metadata.recognizer_name, "base");
    request.score_threshold = Some(1.0);
    assert!(engine.analyze(&request).unwrap().is_empty());
    for invalid in [-0.1, 1.1, f64::INFINITY, f64::NAN] {
        request.score_threshold = Some(invalid);
        assert!(engine.analyze(&request).is_err());
    }
}

#[test]
fn allow_list_compares_normalized_text_and_preserves_case() {
    let engine = AnalyzerEngine::with_recognizers(vec![], 0.5);
    let mut request = AnalyzeRequest::new("Ａｌｉ\u{200b}ｃｅ Bob bob");
    request.custom_keywords = vec!["alice".into(), "bob".into()];
    request.allow_list = vec!["Alice".into(), "Ｂｏｂ".into()];
    let hits = engine.analyze(&request).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(
        slice_chars(&request.text, hits[0].start, hits[0].end),
        Some("bob")
    );
    request.allow_list_match = AllowListMatch::Regex;
    request.allow_list = vec!["".into(), "  ".into(), "^".into(), "^Alice$".into()];
    assert_eq!(engine.analyze(&request).unwrap().len(), 2);
    request.allow_list = vec!["[private-value".into()];
    assert!(!engine
        .analyze(&request)
        .unwrap_err()
        .contains("private-value"));
}

#[test]
fn literal_keywords_match_inside_han_text_and_keep_original_offsets() {
    let engine = AnalyzerEngine::with_recognizers(vec![], 0.5);
    let mut request = AnalyzeRequest::new("🔐项目中机\u{2060}密文件机密信息和ａ＋Ｂ及AAB");
    request.custom_keywords = vec!["机密".into(), "Ａ+b".into(), "".into(), "\u{200b}".into()];
    let hits = engine.analyze(&request).unwrap();
    let matches: Vec<_> = hits
        .iter()
        .map(|hit| {
            assert!(hit.analysis_explanation.is_none());
            slice_chars(&request.text, hit.start, hit.end).unwrap()
        })
        .collect();
    assert_eq!(matches, ["机\u{2060}密", "机密", "ａ＋Ｂ"]);
    request.entities = Some(vec!["PHONE_NUMBER".into()]);
    assert!(engine.analyze(&request).unwrap().is_empty());
}

#[test]
fn explicit_fullwidth_pattern_still_matches_original_text_once() {
    let engine = AnalyzerEngine::with_recognizers(vec![], 0.5);
    let mut request = AnalyzeRequest::new("🔐編號１２３４");
    request.custom_regex_patterns = vec![CustomPatternSpec {
        name: "wide".into(),
        entity_type: "CODE".into(),
        regex: "[０-９]{4}".into(),
        score: 0.9,
    }];
    let hits = engine.analyze(&request).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!((hits[0].start, hits[0].end), (3, 7));
    request.custom_regex_patterns[0].regex = r"\d{4}".into();
    assert_eq!(engine.analyze(&request).unwrap().len(), 1);
    request.custom_regex_patterns[0].regex = r"^|$".into();
    assert!(engine.analyze(&request).unwrap().is_empty());
}

#[test]
fn context_is_local_to_a_line_unless_explicit() {
    let rec = recognizer("weak", 0.2).with_context(["账户", "personal number"]);
    let engine = AnalyzerEngine::with_recognizers(vec![Arc::new(rec)], 0.5);
    let mut request =
        AnalyzeRequest::new("账户\n1234\r\n账户\n我的账户5678余额\nPersonal numbers: 9012");
    request.return_decision_process = true;
    let hits = engine.analyze(&request).unwrap();
    let words: Vec<_> = hits
        .iter()
        .map(|hit| {
            let explanation = hit.analysis_explanation.as_ref().unwrap();
            assert!(hit.recognition_metadata.is_score_enhanced_by_context);
            (
                slice_chars(&request.text, hit.start, hit.end).unwrap(),
                explanation.supportive_context_word.as_deref().unwrap(),
            )
        })
        .collect();
    assert_eq!(words, [("5678", "账户"), ("9012", "personal number")]);
    request.context = vec!["账户".into()];
    assert_eq!(engine.analyze(&request).unwrap().len(), 3);
    request.context = vec!["personal".into(), "number".into()];
    assert_eq!(engine.analyze(&request).unwrap().len(), 2);
}

#[test]
fn only_ascii_words_use_english_stemming() {
    assert_eq!(lemmatize_word("\u{1000}ing"), "\u{1000}ing");
    assert_eq!(lemmatize_word("caféing"), "caféing");
    assert_eq!(lemmatize_word("shipping"), "ship");
    let tokens = tokenize("🔒ref账户1234余额");
    let words: Vec<_> = tokens
        .iter()
        .map(|t| (t.text.as_str(), t.char_start, t.char_end))
        .collect();
    assert_eq!(
        words,
        [
            ("ref", 1, 4),
            ("账户", 4, 6),
            ("1234", 6, 10),
            ("余额", 10, 12)
        ]
    );
}

#[test]
fn invisible_gaps_map_back_without_removing_joiners() {
    let input = "🔒密钥：\u{200b}ａ\u{ad}－\u{feff}Ｂ！\u{200c}\u{200d}";
    let result = FullWidthAndInvisibleCharsNormalizer.normalize(input, "zh");
    assert_eq!(result.text, "🔒密钥：a-B！\u{200c}\u{200d}");
    assert_eq!(result.to_normalized(4, 5), None);
    assert_eq!(result.to_original(4, 7), Some((5, 10)));
    assert_eq!(result.to_normalized(5, 10), Some((4, 7)));
    assert_eq!(result.to_original(0, usize::MAX), None);
}

#[test]
fn repeated_unicode_rows_preserve_each_capture_and_adjacent_delimiters() {
    let row = "🔒 编号:1234,5678;\n";
    let pattern = Pattern::must_compile("values", r"[^0-9](?P<value>[0-9]{4})[^0-9]", 0.7);
    let rec = PatternRecognizer::new("REF", "column", vec![pattern]).with_context(["编号"]);
    let engine = AnalyzerEngine::with_recognizers(vec![Arc::new(rec)], 0.5);
    let req = AnalyzeRequest::new(row.repeat(1024));
    let hits = engine.analyze(&req).unwrap();
    assert_eq!(hits.len(), 2048);
    for (index, hit) in hits.iter().enumerate() {
        let start = (index / 2) * row.chars().count() + 5 + (index % 2) * 5;
        assert_eq!((hit.start, hit.end), (start, start + 4));
        assert_eq!(hit.score, 1.0);
    }
}

#[test]
fn remove_direction_marks_only_inside_identifiers_and_preserve_source_ranges() {
    let normalizer = FullWidthAndInvisibleCharsNormalizer;
    let untouched = "👩\u{200d}💻 می\u{200c}خواهم 中文\u{200e}abc abc\u{200f}中文";
    let original = normalizer.normalize(untouched, "zh");
    assert_eq!(original.text, untouched);
    assert!(!original.changed);
    let engine = AnalyzerEngine::new();
    for mark in [
        "\u{200c}",
        "\u{200d}",
        "\u{200e}",
        "\u{200f}",
        "\u{200f}\u{200b}\u{200d}",
    ] {
        let mail = format!("ｕｓ{mark}ｅｒ{mark}＠{mark}ｅｘａｍｐｌｅ{mark}．ｔｅｓｔ");
        let text = format!("{untouched} {mail}。");
        let mut request = AnalyzeRequest::new(&text);
        request.entities = Some(vec!["EMAIL_ADDRESS".into()]);
        let hits = engine.analyze(&request).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(
            slice_chars(&text, hits[0].start, hits[0].end),
            Some(mail.as_str())
        );
        request.normalize_text = false;
        assert!(engine.analyze(&request).unwrap().is_empty());
    }
}
