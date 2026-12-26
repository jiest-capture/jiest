use std::collections::HashMap;

use presidio_kernel::anonymizer::anonymize;
use presidio_kernel::dedup::{remove_duplicates, resolve_cross_entity_overlaps};
use presidio_kernel::types::slice_chars;
use presidio_kernel::{AnonymizerOperator as Op, RecognitionMetadata, RecognizerResult};

fn hit(kind: &str, start: usize, end: usize, score: f64) -> RecognizerResult {
    RecognizerResult {
        entity_type: kind.into(),
        start,
        end,
        score,
        analysis_explanation: None,
        recognition_metadata: RecognitionMetadata {
            recognizer_name: kind.into(),
            recognizer_identifier: kind.into(),
            is_score_enhanced_by_context: false,
        },
    }
}

#[test]
fn analysis_keeps_higher_scoring_nested_matches_and_breaks_ties_consistently() {
    let mut input = vec![
        hit("B", 0, 8, 0.7),
        hit("A", 0, 8, 0.7),
        hit("A", 0, 8, 0.5),
        hit("A", 1, 3, 0.9),
        hit("A", 2, 5, 0.7),
        hit("A", 4, 9, 0.6),
        hit("A", 5, 8, 0.65),
        hit("A", 5, 9, 0.65),
        hit("A", 5, 9, 0.65),
    ];
    let expected = vec![
        hit("A", 1, 3, 0.9),
        hit("A", 0, 8, 0.7),
        hit("B", 0, 8, 0.7),
        hit("A", 5, 9, 0.65),
        hit("A", 4, 9, 0.6),
    ];
    assert_eq!(remove_duplicates(input.clone()), expected);
    input.reverse();
    assert_eq!(remove_duplicates(input), expected);
}

#[test]
fn merges_chains_before_containment_and_keeps_adjacent_spans_distinct() {
    let hits = vec![
        hit("A", 0, 4, 0.5),
        hit("B", 1, 8, 1.0),
        hit("A", 6, 9, 0.7),
        hit("A", 3, 7, 0.8),
        hit("A", 9, 12, 1.0),
    ];
    assert_eq!(
        resolve_cross_entity_overlaps(hits),
        [hit("A", 0, 9, 0.8), hit("A", 9, 12, 1.0)]
    );
}

#[test]
fn crossing_matches_keep_both_tails_and_original_operators() {
    let text = "🔒中文abcXYZ完";
    let ops = HashMap::from([(
        "A".into(),
        Op::Mask {
            masking_char: '•',
            chars_to_mask: 2,
            from_end: true,
        },
    )]);
    for (left, right, expected) in [
        (0.8, 0.7, "🔒中文a••<B>完"),
        (0.7, 0.8, "🔒中••<B>完"),
        (0.8, 0.8, "🔒中文a••<B>完"),
    ] {
        let hits = [hit("B", 4, 9, right), hit("A", 1, 6, left)];
        let result = anonymize(text, &hits, &Op::default(), &ops);
        assert_eq!(result.text, expected);
        assert_eq!(result.items.len(), 2);
        for item in result.items {
            assert_eq!(
                slice_chars(&result.text, item.start, item.end),
                Some(item.text.as_str())
            );
        }
    }
}

#[test]
fn nested_keep_never_exposes_a_protected_match_or_copies_it_into_metadata() {
    let hits = [
        hit("PUBLIC", 0, 13, 1.0),
        hit("SECRET", 7, 13, 0.6),
        hit("PUBLIC", 14, 18, 1.0),
    ];
    let ops = HashMap::from([("SECRET".into(), Op::Hash)]);
    let result = anonymize("prefix-secret-keep!", &hits, &Op::Keep, &ops);
    assert_eq!(result.items.len(), 2);
    assert_eq!(result.items[0].operator, "hash");
    assert_eq!(result.items[0].text.len(), 64);
    assert_eq!(result.items[1].text, "keep");
    assert_eq!(
        result.text,
        format!("prefix-{}-keep!", result.items[0].text)
    );
    assert!(!result.text.contains("secret"));
    assert!(result.items.iter().all(|i| !i.text.contains("secret")));
}

#[test]
fn invalid_ranges_do_not_hide_valid_matches_or_truncate_unicode_text() {
    let invalid = [
        hit("BAD", 0, usize::MAX, 1.0),
        hit("BAD", 8, 1, 1.0),
        hit("BAD", 1, 1, 1.0),
        hit("BAD", 0, 9, f64::NAN),
        hit("BAD", 0, 9, f64::INFINITY),
        hit("BAD", 0, 9, 0.0),
        hit("GOOD", 2, 8, 0.6),
        hit("OTHER", 5, 8, 0.99),
    ];
    let result = anonymize("🦊前abc123后", &invalid, &Op::Redact, &HashMap::new());
    assert_eq!(result.text, "🦊前后");
    assert_eq!(result.items.len(), 1);
    assert_eq!(result.items[0].entity_type, "GOOD");
    assert_eq!((result.items[0].start, result.items[0].end), (2, 2));
}

#[test]
fn every_triple_of_ranges_preserves_union_coverage_without_overlaps() {
    let ranges: Vec<_> = (0..5)
        .flat_map(|s| (s + 1..=5).map(move |e| (s, e)))
        .collect();
    for &(a, b) in &ranges {
        for &(c, d) in &ranges {
            for &(e, f) in &ranges {
                for kind in ["A", "C"] {
                    let mut hits = vec![
                        hit("A", a, b, 0.7),
                        hit("B", c, d, 0.5),
                        hit(kind, e, f, 1.0),
                    ];
                    let resolved = resolve_cross_entity_overlaps(hits.clone());
                    hits.reverse();
                    assert_eq!(resolved, resolve_cross_entity_overlaps(hits.clone()));
                    assert!(resolved.windows(2).all(|w| w[0].end <= w[1].start));
                    for pos in 0..5 {
                        let covers = |h: &RecognizerResult| (h.start..h.end).contains(&pos);
                        assert_eq!(hits.iter().any(covers), resolved.iter().any(covers));
                    }
                }
            }
        }
    }
}

#[test]
fn partial_mask_preserves_the_protection_of_nested_and_merged_matches() {
    let hits = [
        hit("A", 0, 8, 0.9),
        hit("B", 3, 5, 0.8),
        hit("A", 6, 9, 0.7),
    ];
    let ops = HashMap::from([(
        "A".into(),
        Op::Mask {
            masking_char: '*',
            chars_to_mask: 2,
            from_end: false,
        },
    )]);
    let result = anonymize("abcdefghi", &hits, &Op::Redact, &ops);
    assert_eq!(result.text, "**c**f**i");
    assert_eq!(result.items[0].text, result.text);
}

#[test]
fn merging_two_fully_masked_matches_does_not_expose_the_union_tail() {
    let hits = [hit("A", 0, 4, 0.8), hit("A", 3, 7, 0.8)];
    let op = Op::Mask {
        masking_char: '*',
        chars_to_mask: 4,
        from_end: false,
    };
    let result = anonymize("abcdefg", &hits, &op, &HashMap::new());
    assert_eq!(result.text, "*******");
    assert_eq!(result.items.len(), 1);
}
