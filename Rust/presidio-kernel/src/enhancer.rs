use std::{collections::HashMap, sync::Arc};

use serde::{Deserialize, Serialize};

use crate::pattern::{EntityRecognizer, MAX_SCORE};
use crate::types::RecognizerResult;

/// Controls how context words and phrases are matched against surrounding tokens.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ContextMatchingMode {
    Substring,
    WholeWord,
}

/// Configuration for [`LightweightContextEnhancer`].
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContextAwareEnhancerConfig {
    pub context_similarity_factor: f64,
    pub min_score_with_context_similarity: f64,
    pub context_prefix_count: usize,
    pub context_suffix_count: usize,
    pub matching_mode: ContextMatchingMode,
}

impl Default for ContextAwareEnhancerConfig {
    fn default() -> Self {
        Self {
            context_similarity_factor: 0.35,
            min_score_with_context_similarity: 0.4,
            context_prefix_count: 5,
            context_suffix_count: 2,
            matching_mode: ContextMatchingMode::Substring,
        }
    }
}

/// A lightweight tokenized segment with character offsets in the source text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Token {
    pub text: String,
    pub lemma: String,
    pub char_start: usize,
    pub char_end: usize,
}

/// Zero-dependency Rust port of Presidio's `LemmaContextAwareEnhancer` and
/// `PhraseContextAwareEnhancer` with English suffix lemmatization and CJK support.
#[derive(Debug, Clone, Default)]
pub struct LightweightContextEnhancer {
    pub config: ContextAwareEnhancerConfig,
}

impl LightweightContextEnhancer {
    pub fn new(config: ContextAwareEnhancerConfig) -> Self {
        Self { config }
    }

    pub fn enhance_using_context(
        &self,
        text: &str,
        results: &mut [RecognizerResult],
        recognizers: &[Arc<dyn EntityRecognizer>],
        external_context: &[String],
    ) {
        if results.is_empty() || recognizers.iter().all(|rec| rec.context().is_empty()) {
            return;
        }

        let tokens = tokenize(text);
        let breaks: Vec<usize> = text
            .chars()
            .enumerate()
            .filter_map(|(i, ch)| matches!(ch, '\n' | '\r' | '\u{2028}' | '\u{2029}').then_some(i))
            .collect();
        let external: Vec<_> = external_context.iter().map(|s| tokenize(s)).collect();
        let mut phrases = HashMap::new();

        for result in results {
            if result.recognition_metadata.is_score_enhanced_by_context {
                continue;
            }
            let Some(recognizer) = find_recognizer(result, recognizers) else {
                continue;
            };
            if recognizer.context().is_empty() {
                continue;
            }
            let entries = phrases.entry(recognizer.id()).or_insert_with(|| {
                recognizer
                    .context()
                    .iter()
                    .filter_map(|entry| {
                        let words = tokenize(entry);
                        (!words.is_empty()).then_some((entry.as_str(), words))
                    })
                    .collect::<Vec<_>>()
            });
            let (prefix, suffix) = extract_window_tokens(
                &tokens,
                &breaks,
                result.start,
                result.end,
                self.config.context_prefix_count,
                self.config.context_suffix_count,
            );
            let matched = entries.iter().find(|(_, phrase)| {
                let matches =
                    |window: &[Token]| matches_context(window, phrase, self.config.matching_mode);
                matches(prefix) || matches(suffix) || external.iter().any(|words| matches(words))
            });

            if let Some((word, _)) = matched {
                result.score = (result.score + self.config.context_similarity_factor)
                    .max(self.config.min_score_with_context_similarity)
                    .min(MAX_SCORE);
                result.recognition_metadata.is_score_enhanced_by_context = true;
                if let Some(explanation) = &mut result.analysis_explanation {
                    explanation.set_supportive_context_word((*word).to_owned(), result.score);
                    explanation.append_textual_explanation_line(&format!(
                        "Score enhanced by context word '{word}'"
                    ));
                }
            }
        }
    }
}

fn find_recognizer<'a>(
    result: &RecognizerResult,
    recognizers: &'a [Arc<dyn EntityRecognizer>],
) -> Option<&'a Arc<dyn EntityRecognizer>> {
    recognizers
        .iter()
        .find(|r| r.id() == result.recognition_metadata.recognizer_identifier)
        .or_else(|| {
            recognizers
                .iter()
                .find(|r| r.name() == result.recognition_metadata.recognizer_name)
        })
        .or_else(|| {
            recognizers
                .iter()
                .find(|r| r.supported_entities().contains(&result.entity_type))
        })
}

fn is_cjk(ch: char) -> bool {
    matches!(
        ch,
        '\u{3040}'..='\u{30FF}'
            | '\u{3400}'..='\u{4DBF}'
            | '\u{4E00}'..='\u{9FFF}'
            | '\u{F900}'..='\u{FAFF}'
            | '\u{AC00}'..='\u{D7AF}'
    )
}

/// Tokenize text into lowercase Unicode alphanumeric words and contiguous CJK segments.
pub fn tokenize(text: &str) -> Vec<Token> {
    let mut tokens = Vec::new();
    let mut iter = text.chars().enumerate().peekable();

    while let Some((idx, ch)) = iter.next() {
        if is_cjk(ch) {
            let start = idx;
            let mut buf = String::new();
            buf.push(ch);
            let mut end = idx + 1;
            while let Some(&(next_idx, next_ch)) = iter.peek() {
                if is_cjk(next_ch) {
                    buf.push(next_ch);
                    end = next_idx + 1;
                    iter.next();
                } else {
                    break;
                }
            }
            let lemma = buf.clone();
            tokens.push(Token {
                text: buf,
                lemma,
                char_start: start,
                char_end: end,
            });
        } else if ch.is_alphanumeric() || ch == '_' {
            let start = idx;
            let mut buf = String::new();
            for lc in ch.to_lowercase() {
                buf.push(lc);
            }
            let mut end = idx + 1;
            while let Some(&(next_idx, next_ch)) = iter.peek() {
                if !is_cjk(next_ch) && (next_ch.is_alphanumeric() || next_ch == '_') {
                    for lc in next_ch.to_lowercase() {
                        buf.push(lc);
                    }
                    end = next_idx + 1;
                    iter.next();
                } else {
                    break;
                }
            }
            let lemma = lemmatize_word(&buf);
            tokens.push(Token {
                text: buf,
                lemma,
                char_start: start,
                char_end: end,
            });
        }
    }

    tokens
}

/// Lightweight suffix lemmatizer tuned for English PII context words.
pub fn lemmatize_word(word: &str) -> String {
    if !word.is_ascii() || word.len() <= 3 {
        return word.to_string();
    }

    match word {
        "cards" => return "card".to_string(),
        "numbers" => return "number".to_string(),
        "passwords" => return "password".to_string(),
        "keys" => return "key".to_string(),
        "banking" | "banks" => return "bank".to_string(),
        "billing" | "bills" => return "bill".to_string(),
        "addresses" => return "address".to_string(),
        "indices" => return "index".to_string(),
        "identities" => return "identity".to_string(),
        "securities" => return "security".to_string(),
        _ => {}
    }

    if let Some(stem) = word.strip_suffix("ies") {
        if stem.len() >= 2 {
            return format!("{}y", stem);
        }
    }
    if let Some(stem) = word.strip_suffix("ied") {
        if stem.len() >= 2 {
            return format!("{}y", stem);
        }
    }
    if let Some(stem) = word.strip_suffix("ing") {
        if stem.len() >= 3 {
            let bytes = stem.as_bytes();
            let last = bytes[bytes.len() - 1];
            let prev = bytes[bytes.len() - 2];
            if last == prev && !matches!(last, b'l' | b's' | b'z') {
                return stem[..stem.len() - 1].to_string();
            }
            return stem.to_string();
        }
    }
    if let Some(stem) = word.strip_suffix("ed") {
        if stem.len() >= 3 {
            return stem.to_string();
        }
    }
    if let Some(stem) = word.strip_suffix("es") {
        if stem.ends_with("sh")
            || stem.ends_with("ch")
            || stem.ends_with('x')
            || stem.ends_with('z')
            || stem.ends_with("ss")
            || stem.ends_with('o')
        {
            return stem.to_string();
        }
    }
    if let Some(stem) = word.strip_suffix('s') {
        if !word.ends_with("ss") && !word.ends_with("us") && !word.ends_with("is") {
            return stem.to_string();
        }
    }

    word.to_string()
}

fn extract_window_tokens<'a>(
    tokens: &'a [Token],
    breaks: &[usize],
    start: usize,
    end: usize,
    prefix_count: usize,
    suffix_count: usize,
) -> (&'a [Token], &'a [Token]) {
    // Neighboring OCR observations may belong to unrelated columns or windows.
    let before = breaks.partition_point(|&n| n < start);
    let line_start = if before == 0 {
        0
    } else {
        breaks[before - 1] + 1
    };
    let line_end = breaks
        .get(breaks.partition_point(|&n| n < end))
        .copied()
        .unwrap_or(usize::MAX);

    let prefix_end = tokens.partition_point(|t| t.char_end <= start);
    let prefix = &tokens[prefix_end.saturating_sub(prefix_count)..prefix_end];
    let suffix_start = tokens.partition_point(|t| t.char_start < end);
    let suffix = &tokens[suffix_start..suffix_start.saturating_add(suffix_count).min(tokens.len())];
    (
        &prefix[prefix.partition_point(|t| t.char_start < line_start)..],
        &suffix[..suffix.partition_point(|t| t.char_end <= line_end)],
    )
}

fn matches_context(window: &[Token], phrase: &[Token], mode: ContextMatchingMode) -> bool {
    let [needle] = phrase else {
        return window.windows(phrase.len()).any(|tokens| {
            tokens
                .iter()
                .zip(phrase)
                .all(|(a, b)| a.text == b.text || a.lemma == b.lemma)
        });
    };
    let cjk = needle.text.chars().any(is_cjk);
    window.iter().any(|token| {
        token.text == needle.text
            || token.lemma == needle.lemma
            || (cjk && token.text.contains(&needle.text))
            || (mode == ContextMatchingMode::Substring
                && needle.text.len() >= 3
                && (token.text.contains(&needle.text) || token.lemma.contains(&needle.lemma)))
    })
}
