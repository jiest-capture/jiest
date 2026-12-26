use serde::{Deserialize, Serialize};
use std::collections::HashMap;

fn default_lang() -> String {
    "en".to_string()
}

fn default_true() -> bool {
    true
}

fn default_conf() -> f32 {
    1.0
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct AnalysisExplanation {
    pub recognizer: String,
    pub original_score: f64,
    pub score: f64,
    pub pattern_name: Option<String>,
    pub pattern: Option<String>,
    pub validation_result: Option<bool>,
    pub supportive_context_word: Option<String>,
    pub textual_explanation: String,
}

impl AnalysisExplanation {
    pub fn append_textual_explanation_line(&mut self, line: &str) {
        if self.textual_explanation.is_empty() {
            self.textual_explanation.push_str(line);
        } else {
            self.textual_explanation.push('\n');
            self.textual_explanation.push_str(line);
        }
    }

    pub fn set_supportive_context_word(&mut self, word: String, improved_score: f64) {
        self.supportive_context_word = Some(word);
        self.score = improved_score;
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RecognitionMetadata {
    pub recognizer_name: String,
    pub recognizer_identifier: String,
    pub is_score_enhanced_by_context: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RecognizerResult {
    pub entity_type: String,
    /// Inclusive Unicode scalar (`char`) start offset.
    pub start: usize,
    /// Exclusive Unicode scalar (`char`) end offset.
    pub end: usize,
    pub score: f64,
    pub analysis_explanation: Option<AnalysisExplanation>,
    pub recognition_metadata: RecognitionMetadata,
}

impl RecognizerResult {
    /// Returns the number of overlapping Unicode scalar characters between `self` and `other`.
    pub fn intersects(&self, other: &Self) -> usize {
        if self.end < other.start || other.end < self.start {
            return 0;
        }
        self.end
            .min(other.end)
            .saturating_sub(self.start.max(other.start))
    }

    /// Returns `true` if `self` is completely contained within `other`.
    pub fn contained_in(&self, other: &Self) -> bool {
        self.start >= other.start && self.end <= other.end
    }

    /// Returns `true` if `self` completely contains `other`.
    pub fn contains(&self, other: &Self) -> bool {
        self.start <= other.start && self.end >= other.end
    }

    /// Returns `true` if `self` and `other` share the exact same character span.
    pub fn equal_indices(&self, other: &Self) -> bool {
        self.start == other.start && self.end == other.end
    }

    /// Returns `true` if `self` conflicts with `other` (Presidio `RecognizerResult.has_conflict`).
    pub fn has_conflict(&self, other: &Self) -> bool {
        if self.equal_indices(other) {
            return self.score <= other.score;
        }
        other.contains(self)
    }

    /// Length of the span in Unicode scalar characters.
    pub fn len(&self) -> usize {
        self.end.saturating_sub(self.start)
    }

    /// Returns `true` if the span has zero length.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct ScoreThresholds {
    #[serde(default)]
    pub default: Option<f64>,
    #[serde(default)]
    pub per_entity: HashMap<String, f64>,
}

impl ScoreThresholds {
    pub fn validate_score_threshold(v: f64) -> Result<f64, String> {
        if v.is_nan() || !(0.0..=1.0).contains(&v) {
            return Err(format!(
                "Invalid score threshold {v}: must be a finite number in [0.0, 1.0]"
            ));
        }
        Ok(v)
    }

    pub fn resolve(&self, entity_type: &str, engine_default: f64) -> f64 {
        self.per_entity
            .get(entity_type)
            .copied()
            .or(self.default)
            .unwrap_or(engine_default)
    }
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
pub enum AllowListMatch {
    #[default]
    #[serde(rename = "exact")]
    Exact,
    #[serde(rename = "regex")]
    Regex,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CustomPatternSpec {
    pub entity_type: String,
    pub name: String,
    pub regex: String,
    pub score: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct AnalyzeRequest {
    pub text: String,
    #[serde(default = "default_lang")]
    pub language: String,
    #[serde(default)]
    pub entities: Option<Vec<String>>,
    #[serde(default)]
    pub score_threshold: Option<f64>,
    #[serde(default)]
    pub return_decision_process: bool,
    #[serde(default)]
    pub context: Vec<String>,
    #[serde(default)]
    pub allow_list: Vec<String>,
    #[serde(default)]
    pub allow_list_match: AllowListMatch,
    #[serde(default)]
    pub custom_regex_patterns: Vec<CustomPatternSpec>,
    #[serde(default)]
    pub custom_keywords: Vec<String>,
    #[serde(default = "default_true")]
    pub normalize_text: bool,
    /// Bits 0..2 enable Chinese person, organization and detailed address recognition.
    #[serde(default)]
    pub chinese_ai_mask: u8,
}

impl AnalyzeRequest {
    pub fn new(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            language: default_lang(),
            entities: None,
            score_threshold: None,
            return_decision_process: false,
            context: Vec::new(),
            allow_list: Vec::new(),
            allow_list_match: AllowListMatch::Exact,
            custom_regex_patterns: Vec::new(),
            custom_keywords: Vec::new(),
            normalize_text: true,
            chinese_ai_mask: 0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct OcrLineInput {
    pub text: String,
    pub left: f64,
    pub top: f64,
    pub width: f64,
    pub height: f64,
    #[serde(default = "default_conf")]
    pub confidence: f32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ImageRecognizerResult {
    pub entity_type: String,
    pub start: usize,
    pub end: usize,
    pub utf16_start: usize,
    pub utf16_end: usize,
    pub line_index: usize,
    pub line_char_start: usize,
    pub line_char_end: usize,
    pub line_utf16_start: usize,
    pub line_utf16_end: usize,
    pub score: f64,
    pub left: f64,
    pub top: f64,
    pub width: f64,
    pub height: f64,
}

/// Converts a Unicode scalar (`char`) span `[start, end)` into a UTF-8 byte span.
/// Returns `None` if `start > end` or either offset exceeds the character length of `text`.
pub fn char_span_to_byte_span(text: &str, start: usize, end: usize) -> Option<(usize, usize)> {
    if start > end {
        return None;
    }
    let mut byte_start = None;
    let mut byte_end = None;
    let mut char_count = 0usize;

    for (byte_idx, _) in text.char_indices() {
        if char_count == start {
            byte_start = Some(byte_idx);
        }
        if char_count == end {
            byte_end = Some(byte_idx);
            break;
        }
        char_count += 1;
    }

    if char_count == start && byte_start.is_none() {
        byte_start = Some(text.len());
    }
    if char_count == end && byte_end.is_none() {
        byte_end = Some(text.len());
    }

    Some((byte_start?, byte_end?))
}

/// Converts a UTF-8 byte span `[byte_start, byte_end)` into a Unicode scalar (`char`) span.
pub fn byte_span_to_char_span(text: &str, byte_start: usize, byte_end: usize) -> (usize, usize) {
    let char_start = text
        .char_indices()
        .take_while(|(b, _)| *b < byte_start)
        .count();
    let char_end = text
        .char_indices()
        .take_while(|(b, _)| *b < byte_end)
        .count();
    (char_start, char_end)
}

/// Converts a Unicode scalar (`char`) span `[start, end)` into a UTF-16 code unit span.
pub fn char_span_to_utf16_span(text: &str, start: usize, end: usize) -> Option<(usize, usize)> {
    if start > end {
        return None;
    }
    let mut utf16_start = None;
    let mut utf16_end = None;
    let mut char_count = 0usize;
    let mut utf16_count = 0usize;

    for ch in text.chars() {
        if char_count == start {
            utf16_start = Some(utf16_count);
        }
        if char_count == end {
            utf16_end = Some(utf16_count);
            break;
        }
        char_count += 1;
        utf16_count += ch.len_utf16();
    }

    if char_count == start && utf16_start.is_none() {
        utf16_start = Some(utf16_count);
    }
    if char_count == end && utf16_end.is_none() {
        utf16_end = Some(utf16_count);
    }

    Some((utf16_start?, utf16_end?))
}

/// Slices `text` by Unicode scalar (`char`) offsets `[start, end)`.
pub fn slice_chars(text: &str, start: usize, end: usize) -> Option<&str> {
    let (byte_start, byte_end) = char_span_to_byte_span(text, start, end)?;
    Some(&text[byte_start..byte_end])
}
