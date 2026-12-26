use serde::{Deserialize, Serialize};

/// Normalized view of a source string together with per-character offset mappings
/// back to the original string (in Unicode scalar `char` indices).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct NormalizedText {
    pub original_text: String,
    pub text: String,
    /// Inclusive original char start offset for each char in `text`.
    pub starts: Vec<usize>,
    /// Exclusive original char end offset for each char in `text`.
    pub ends: Vec<usize>,
    pub changed: bool,
}

impl NormalizedText {
    /// Constructs a no-op identity mapping for `text`.
    pub fn identity(text: &str) -> Self {
        let len = text.chars().count();
        Self {
            original_text: text.to_string(),
            text: text.to_string(),
            starts: (0..len).collect(),
            ends: (1..=len).collect(),
            changed: false,
        }
    }

    /// Maps a char span `[start, end)` in `self.text` back to `[orig_start, orig_end)`
    /// in `self.original_text`. Returns `None` if the span is empty or out of bounds.
    pub fn to_original(&self, start: usize, end: usize) -> Option<(usize, usize)> {
        let n = self.starts.len();
        if start >= end || end > n || self.ends.len() != n {
            return None;
        }
        if !self.changed {
            return Some((start, end));
        }
        Some((self.starts[start], self.ends[end - 1]))
    }

    /// Maps a char span `[orig_start, orig_end)` in `self.original_text` to
    /// `[norm_start, norm_end)` in `self.text`, matching Python's `bisect_right`
    /// (on `ends`) and `bisect_left` (on `starts`). Returns `None` when the span
    /// covers only removed characters.
    pub fn to_normalized(&self, orig_start: usize, orig_end: usize) -> Option<(usize, usize)> {
        if orig_start >= orig_end {
            return None;
        }
        if !self.changed {
            let n = self.starts.len();
            if orig_end > n {
                return None;
            }
            return Some((orig_start, orig_end));
        }
        if self.starts.is_empty() || self.starts.len() != self.ends.len() {
            return None;
        }
        let norm_start = self.ends.partition_point(|&e| e <= orig_start);
        let norm_end = self.starts.partition_point(|&s| s < orig_end);
        if norm_start >= norm_end {
            None
        } else {
            Some((norm_start, norm_end))
        }
    }
}

pub trait TextNormalizer: Send + Sync {
    fn normalize(&self, text: &str, language: &str) -> NormalizedText;
}

#[derive(Debug, Default, Clone, Copy)]
pub struct NoOpTextNormalizer;

impl TextNormalizer for NoOpTextNormalizer {
    fn normalize(&self, text: &str, _language: &str) -> NormalizedText {
        NormalizedText::identity(text)
    }
}

#[derive(Debug, Default, Clone, Copy)]
pub struct FullWidthAndInvisibleCharsNormalizer;

#[inline]
fn is_stripped_invisible(ch: char) -> bool {
    matches!(
        ch,
        '\u{00ad}' | '\u{200b}' | '\u{2060}'..='\u{2064}' | '\u{feff}'
    )
}

#[inline]
fn is_fullwidth_alnum(ch: char) -> bool {
    matches!(
        ch,
        '\u{ff10}'..='\u{ff19}' | '\u{ff21}'..='\u{ff3a}' | '\u{ff41}'..='\u{ff5a}'
    )
}

#[inline]
fn is_fullwidth_ascii_symbol(ch: char) -> bool {
    matches!(ch, '\u{ff01}'..='\u{ff5e}') && !is_fullwidth_alnum(ch)
}

#[inline]
fn is_ascii_or_fullwidth_alnum(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || is_fullwidth_alnum(ch)
}

#[inline]
fn fold_fullwidth(ch: char) -> char {
    debug_assert!(matches!(ch, '\u{ff01}'..='\u{ff5e}'));
    char::from_u32((ch as u32) - 0xfee0).unwrap_or(ch)
}

fn is_identifier_char(ch: char) -> bool {
    let ascii = if matches!(ch, '\u{ff01}'..='\u{ff5e}') {
        fold_fullwidth(ch)
    } else {
        ch
    };
    ascii.is_ascii_alphanumeric() || "._%+-@/:=&?#~".contains(ascii)
}

impl TextNormalizer for FullWidthAndInvisibleCharsNormalizer {
    fn normalize(&self, text: &str, _language: &str) -> NormalizedText {
        let needs_check = text.chars().any(|ch| {
            is_stripped_invisible(ch)
                || matches!(ch, '\u{200c}'..='\u{200f}' | '\u{ff01}'..='\u{ff5e}')
        });
        if !needs_check {
            return NormalizedText::identity(text);
        }

        let mut filtered: Vec<(char, usize)> = Vec::with_capacity(text.chars().count());
        let mut changed = false;
        let mut pending_marks = None;
        for (orig_idx, ch) in text.chars().enumerate() {
            if is_stripped_invisible(ch) {
                changed = true;
                continue;
            }
            // Preserve joiners and direction marks in emoji and natural-language text.
            if matches!(ch, '\u{200c}'..='\u{200f}') {
                if filtered
                    .last()
                    .is_some_and(|&(prev, _)| is_identifier_char(prev))
                {
                    pending_marks = Some(filtered.len());
                }
            } else if let Some(start) = pending_marks.take() {
                if is_identifier_char(ch) {
                    filtered.truncate(start);
                    changed = true;
                }
            }
            filtered.push((ch, orig_idx));
        }

        let n = filtered.len();
        let mut out_text = String::with_capacity(text.len());
        let mut starts = Vec::with_capacity(n);
        let mut ends = Vec::with_capacity(n);

        let mut i = 0;
        while i < n {
            let (ch, orig_idx) = filtered[i];
            if is_fullwidth_alnum(ch) {
                let folded = fold_fullwidth(ch);
                out_text.push(folded);
                starts.push(orig_idx);
                ends.push(orig_idx + 1);
                changed = true;
                i += 1;
            } else if is_fullwidth_ascii_symbol(ch) {
                let run_start = i;
                while i < n && is_fullwidth_ascii_symbol(filtered[i].0) {
                    i += 1;
                }
                let run_end = i;
                let left_is_alnum =
                    run_start > 0 && is_ascii_or_fullwidth_alnum(filtered[run_start - 1].0);
                let right_is_alnum =
                    run_end < n && is_ascii_or_fullwidth_alnum(filtered[run_end].0);
                let should_fold = left_is_alnum && right_is_alnum;

                for &(sym, sym_orig_idx) in &filtered[run_start..run_end] {
                    if should_fold {
                        out_text.push(fold_fullwidth(sym));
                        changed = true;
                    } else {
                        out_text.push(sym);
                    }
                    starts.push(sym_orig_idx);
                    ends.push(sym_orig_idx + 1);
                }
            } else {
                out_text.push(ch);
                starts.push(orig_idx);
                ends.push(orig_idx + 1);
                i += 1;
            }
        }

        NormalizedText {
            original_text: text.to_string(),
            text: out_text,
            starts,
            ends,
            changed,
        }
    }
}
