use std::sync::Arc;

use regex::Regex;

use crate::types::{AnalysisExplanation, RecognitionMetadata, RecognizerResult, ScoreThresholds};

/// Minimum allowed confidence score.
pub const MIN_SCORE: f64 = 0.0;

/// Maximum allowed confidence score.
pub const MAX_SCORE: f64 = 1.0;

/// A compiled regular expression pattern with an associated base confidence score.
#[derive(Debug, Clone)]
pub struct Pattern {
    pub name: String,
    pub raw_regex: String,
    pub regex: Regex,
    pub score: f64,
}

impl Pattern {
    /// Compile a new [`Pattern`] from a name, raw regex string, and base score.
    pub fn new(
        name: impl Into<String>,
        raw_regex: impl Into<String>,
        score: f64,
    ) -> Result<Self, regex::Error> {
        let raw_regex = raw_regex.into();
        let regex = Regex::new(&raw_regex)?;
        Ok(Self {
            name: name.into(),
            raw_regex,
            regex,
            score: score.clamp(MIN_SCORE, MAX_SCORE),
        })
    }

    /// Compile a built-in static pattern, panicking only on programmer regex bugs.
    pub fn must_compile(name: impl Into<String>, raw_regex: impl Into<String>, score: f64) -> Self {
        Self::new(name, raw_regex, score).expect("built-in regex pattern must compile")
    }
}

/// Core trait implemented by all entity recognizers in the Presidio kernel.
pub trait EntityRecognizer: Send + Sync {
    fn id(&self) -> &str;
    fn name(&self) -> &str;
    fn supported_entities(&self) -> &[String];
    fn supported_language(&self) -> &str;

    fn country_code(&self) -> Option<&str> {
        None
    }

    fn context(&self) -> &[String] {
        &[]
    }

    fn score_thresholds(&self) -> &ScoreThresholds;

    fn is_pattern_recognizer(&self) -> bool {
        false
    }

    fn analyze(&self, text: &str, entities: &[String]) -> Vec<RecognizerResult>;

    fn analyze_with_options(
        &self,
        text: &str,
        entities: &[String],
        _explain: bool,
    ) -> Vec<RecognizerResult> {
        self.analyze(text, entities)
    }
}

/// Validation or invalidation callback invoked on each candidate match text.
///
/// - For `validator`: `Some(true)` boosts score to [`MAX_SCORE`], `Some(false)` drops score to [`MIN_SCORE`].
/// - For `invalidator`: `Some(true)` drops score to [`MIN_SCORE`].
/// - `None` leaves the score unchanged.
pub type ValidationFn = Arc<dyn Fn(&str) -> Option<bool> + Send + Sync>;

/// Regex- and deny-list-based entity recognizer supporting validation, invalidation,
/// and exact target extraction via named capture group `(?P<value>...)`.
pub struct PatternRecognizer {
    pub id: String,
    pub name: String,
    pub supported_entities: Vec<String>,
    pub supported_language: String,
    pub country_code: Option<String>,
    pub patterns: Vec<Pattern>,
    pub context: Vec<String>,
    pub score_thresholds: ScoreThresholds,
    pub validator: Option<ValidationFn>,
    pub invalidator: Option<ValidationFn>,
}

impl PatternRecognizer {
    /// Create a new [`PatternRecognizer`] for a single entity type with English defaults.
    pub fn new(
        entity_type: impl Into<String>,
        name: impl Into<String>,
        patterns: Vec<Pattern>,
    ) -> Self {
        let entity_type = entity_type.into();
        let name = name.into();
        let id = format!("{}_{}", name, entity_type);
        Self {
            id,
            name,
            supported_entities: vec![entity_type],
            supported_language: "en".to_string(),
            country_code: None,
            patterns,
            context: Vec::new(),
            score_thresholds: ScoreThresholds::default(),
            validator: None,
            invalidator: None,
        }
    }

    pub fn with_id(mut self, id: impl Into<String>) -> Self {
        self.id = id.into();
        self
    }

    pub fn with_language(mut self, language: impl Into<String>) -> Self {
        self.supported_language = language.into();
        self
    }

    pub fn with_country_code(mut self, country_code: impl Into<String>) -> Self {
        self.country_code = Some(country_code.into());
        self
    }

    pub fn with_context<I, S>(mut self, context: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.context = context.into_iter().map(Into::into).collect();
        self
    }

    /// Jiest keywords are literal, case-insensitive substrings, including within Han text.
    pub fn with_deny_list<S: AsRef<str>>(mut self, deny_list: &[S], score: f64) -> Self {
        let _ = self.add_keywords(deny_list, score);
        self
    }

    pub(crate) fn add_keywords<S: AsRef<str>>(
        &mut self,
        words: &[S],
        score: f64,
    ) -> Result<(), regex::Error> {
        let mut terms: Vec<&str> = words
            .iter()
            .map(|word| word.as_ref().trim())
            .filter(|term| !term.is_empty())
            .collect();
        if !terms.is_empty() {
            terms.sort_unstable_by_key(|term| std::cmp::Reverse(term.len()));
            let literals: Vec<_> = terms.into_iter().map(regex::escape).collect();
            let regex = format!("(?i)(?:{})", literals.join("|"));
            self.patterns.push(Pattern::new(
                format!("{}_deny_list", self.name),
                regex,
                score,
            )?);
        }
        Ok(())
    }

    /// Attach a validator function (`Some(true)` -> `1.0`, `Some(false)` -> `0.0`).
    pub fn with_validator<F>(mut self, validator: F) -> Self
    where
        F: Fn(&str) -> Option<bool> + Send + Sync + 'static,
    {
        self.validator = Some(Arc::new(validator));
        self
    }

    /// Attach an invalidator function (`Some(true)` -> `0.0`, leaving valid matches at base score).
    pub fn with_invalidator<F>(mut self, invalidator: F) -> Self
    where
        F: Fn(&str) -> Option<bool> + Send + Sync + 'static,
    {
        self.invalidator = Some(Arc::new(invalidator));
        self
    }

    pub fn with_score_thresholds(mut self, thresholds: ScoreThresholds) -> Self {
        self.score_thresholds = thresholds;
        self
    }

    fn analyze_pattern(
        &self,
        text: &str,
        entity_type: &str,
        pattern: &Pattern,
        explain: bool,
        results: &mut Vec<RecognizerResult>,
    ) {
        let mut offset = 0;
        let (mut last_byte, mut last_char) = (0, 0);
        while let Some(caps) = pattern.regex.captures_at(text, offset) {
            let whole = caps
                .get(0)
                .expect("a successful capture contains the whole match");
            let target = caps.name("value").unwrap_or(whole);
            if target.is_empty() {
                // An empty expression at EOF must terminate.
                let Some(ch) = text[whole.end()..].chars().next() else {
                    break;
                };
                offset = whole.end() + ch.len_utf8();
                continue;
            }
            // Leave a trailing delimiter available to the next match.
            offset = target.end();
            let value = target.as_str();
            let validation = self.validator.as_ref().and_then(|check| check(value));
            let score = match validation {
                Some(true) => MAX_SCORE,
                Some(false) => continue,
                None => pattern.score,
            };
            if score <= MIN_SCORE
                || !score.is_finite()
                || self
                    .invalidator
                    .as_ref()
                    .is_some_and(|check| check(value) == Some(true))
            {
                continue;
            }

            // Captures advance monotonically. Never rescan the whole preceding document.
            let start = last_char + text[last_byte..target.start()].chars().count();
            let end = start + value.chars().count();
            (last_byte, last_char) = (target.end(), end);
            let analysis_explanation = explain.then(|| AnalysisExplanation {
                recognizer: self.name.clone(),
                original_score: pattern.score,
                score,
                pattern_name: Some(pattern.name.clone()),
                pattern: Some(pattern.raw_regex.clone()),
                validation_result: validation,
                supportive_context_word: None,
                textual_explanation: format!(
                    "Detected by `{}` using pattern `{}`{}",
                    self.name,
                    pattern.name,
                    if validation == Some(true) {
                        " (validated)"
                    } else {
                        ""
                    }
                ),
            });
            results.push(RecognizerResult {
                entity_type: entity_type.to_string(),
                start,
                end,
                score,
                analysis_explanation,
                recognition_metadata: RecognitionMetadata {
                    recognizer_name: self.name.clone(),
                    recognizer_identifier: self.id.clone(),
                    is_score_enhanced_by_context: false,
                },
            });
        }
    }
}

impl EntityRecognizer for PatternRecognizer {
    fn id(&self) -> &str {
        &self.id
    }

    fn name(&self) -> &str {
        &self.name
    }

    fn supported_entities(&self) -> &[String] {
        &self.supported_entities
    }

    fn supported_language(&self) -> &str {
        &self.supported_language
    }

    fn country_code(&self) -> Option<&str> {
        self.country_code.as_deref()
    }

    fn context(&self) -> &[String] {
        &self.context
    }

    fn score_thresholds(&self) -> &ScoreThresholds {
        &self.score_thresholds
    }

    fn is_pattern_recognizer(&self) -> bool {
        true
    }

    fn analyze(&self, text: &str, entities: &[String]) -> Vec<RecognizerResult> {
        self.analyze_with_options(text, entities, true)
    }

    fn analyze_with_options(
        &self,
        text: &str,
        entities: &[String],
        explain: bool,
    ) -> Vec<RecognizerResult> {
        let mut results = Vec::new();
        for entity_type in &self.supported_entities {
            if !entities.is_empty() && !entities.iter().any(|e| e == entity_type) {
                continue;
            }
            for pattern in &self.patterns {
                self.analyze_pattern(text, entity_type, pattern, explain, &mut results);
            }
        }
        results
    }
}
