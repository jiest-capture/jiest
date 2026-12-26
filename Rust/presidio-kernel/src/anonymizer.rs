use std::collections::HashMap;
use std::ops::Range;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::dedup::{is_valid, resolve_cross_entity_overlaps};
use crate::types::RecognizerResult;

/// Anonymization operator ported from `presidio_anonymizer`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AnonymizerOperator {
    /// Replaces the entity with `new_value`, or `<ENTITY_TYPE>` when `new_value` is `None`.
    Replace {
        #[serde(default)]
        new_value: Option<String>,
    },
    /// Replaces `chars_to_mask` characters with `masking_char`, starting from the right when `from_end` is true.
    Mask {
        #[serde(default = "default_mask_char")]
        masking_char: char,
        #[serde(default = "default_chars_to_mask")]
        chars_to_mask: usize,
        #[serde(default)]
        from_end: bool,
    },
    /// Removes the entity text completely.
    Redact,
    /// Replaces the entity with its lowercase hex SHA-256 digest.
    Hash,
    /// Leaves the original text unchanged.
    Keep,
}

impl AnonymizerOperator {
    fn protected_range(&self, hit: &RecognizerResult) -> Range<usize> {
        match self {
            Self::Keep => hit.start..hit.start,
            Self::Mask {
                chars_to_mask,
                from_end,
                ..
            } => {
                let count = (*chars_to_mask).min(hit.len());
                if *from_end {
                    hit.end - count..hit.end
                } else {
                    hit.start..hit.start + count
                }
            }
            _ => hit.start..hit.end,
        }
    }
}

fn default_mask_char() -> char {
    '*'
}

fn default_chars_to_mask() -> usize {
    usize::MAX
}

impl Default for AnonymizerOperator {
    fn default() -> Self {
        Self::Replace { new_value: None }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct AnonymizedItem {
    pub entity_type: String,
    pub start: usize,
    pub end: usize,
    pub operator: String,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct AnonymizerResult {
    pub text: String,
    pub items: Vec<AnonymizedItem>,
}

/// Applies Presidio-style anonymization operators to `text` for the given `results`.
/// Cross-entity overlaps are resolved deterministically before replacement.
pub fn anonymize(
    text: &str,
    results: &[RecognizerResult],
    default_operator: &AnonymizerOperator,
    per_entity_operators: &HashMap<String, AnonymizerOperator>,
) -> AnonymizerResult {
    let operator = |r: &RecognizerResult| {
        per_entity_operators
            .get(&r.entity_type)
            .unwrap_or(default_operator)
    };
    let total_chars = text.chars().count();
    let (unchanged, protected): (Vec<_>, Vec<_>) = results
        .iter()
        .filter(|r| r.end <= total_chars && is_valid(r))
        .cloned()
        .partition(|r| operator(r).protected_range(r).is_empty());

    // A mask must cover every secret absorbed during overlap resolution.
    let mut required = Vec::new();
    if protected
        .iter()
        .any(|r| matches!(operator(r), AnonymizerOperator::Mask { .. }))
    {
        required.extend(protected.iter().map(|r| operator(r).protected_range(r)));
        required.sort_unstable_by_key(|range| range.start);
    }
    let mut required = required.as_slice();
    let mut resolved = resolve_cross_entity_overlaps(protected);
    if !unchanged.is_empty() {
        // Keep must not expose an overlapping secret, even in the item metadata.
        let mut unchanged = resolve_cross_entity_overlaps(unchanged);
        unchanged.retain(|r| {
            let i = resolved.partition_point(|other| other.end <= r.start);
            i == resolved.len() || resolved[i].start >= r.end
        });
        resolved.extend(unchanged);
        resolved.sort_by_key(|r| r.start);
    }

    let mut out = String::with_capacity(text.len());
    let mut items = Vec::with_capacity(resolved.len());
    let mut source = text.chars();
    let mut cursor_char = 0;
    let mut out_char_len = 0;

    for res in resolved {
        let prefix_len = res.start - cursor_char;
        out.push_str(take_chars(&mut source, prefix_len));
        out_char_len += prefix_len;

        let original_slice = take_chars(&mut source, res.len());
        let (replacement, op_name) =
            apply_operator(original_slice, &res, operator(&res), &mut required);
        let item_start = out_char_len;
        out.push_str(&replacement);
        out_char_len += replacement.chars().count();

        items.push(AnonymizedItem {
            entity_type: res.entity_type,
            start: item_start,
            end: out_char_len,
            operator: op_name.to_string(),
            text: replacement,
        });
        cursor_char = res.end;
    }

    out.push_str(source.as_str());
    AnonymizerResult { text: out, items }
}

// Convert sorted scalar offsets to UTF-8 slices without rescanning the prefix.
fn take_chars<'a>(source: &mut std::str::Chars<'a>, count: usize) -> &'a str {
    let remaining = source.as_str();
    if count != 0 {
        source.nth(count - 1);
    }
    &remaining[..remaining.len() - source.as_str().len()]
}

fn apply_operator(
    original: &str,
    hit: &RecognizerResult,
    op: &AnonymizerOperator,
    required: &mut &[Range<usize>],
) -> (String, &'static str) {
    match op {
        AnonymizerOperator::Replace { new_value } => (
            new_value
                .clone()
                .unwrap_or_else(|| format!("<{}>", hit.entity_type)),
            "replace",
        ),
        AnonymizerOperator::Mask { masking_char, .. } => {
            let range = op.protected_range(hit);
            let masked = original
                .chars()
                .enumerate()
                .map(|(index, ch)| {
                    let pos = hit.start + index;
                    while required.first().is_some_and(|r| r.end <= pos) {
                        *required = &required[1..];
                    }
                    if range.contains(&pos) || required.first().is_some_and(|r| r.start <= pos) {
                        *masking_char
                    } else {
                        ch
                    }
                })
                .collect();
            (masked, "mask")
        }
        AnonymizerOperator::Redact => (String::new(), "redact"),
        AnonymizerOperator::Hash => {
            let digest = Sha256::digest(original.as_bytes());
            let mut hex = String::with_capacity(64);
            for b in digest {
                hex.push_str(&format!("{:02x}", b));
            }
            (hex, "hash")
        }
        AnonymizerOperator::Keep => (original.to_string(), "keep"),
    }
}
