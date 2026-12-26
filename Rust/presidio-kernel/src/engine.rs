use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::{Arc, LazyLock};

use regex::Regex;

use crate::bbox::analyze_ocr_lines_with_engine;
use crate::chinese::{self, Kind};
use crate::dedup::remove_duplicates;
use crate::enhancer::LightweightContextEnhancer;
use crate::model_cache::ModelCache;
use crate::normalizer::{FullWidthAndInvisibleCharsNormalizer, NoOpTextNormalizer, TextNormalizer};
use crate::pattern::{EntityRecognizer, Pattern, PatternRecognizer};
use crate::recognizers::builtin_recognizers;
use crate::types::{
    AllowListMatch, AnalyzeRequest, ImageRecognizerResult, OcrLineInput, RecognitionMetadata,
    RecognizerResult, ScoreThresholds,
};

/// Jiest uses a higher default threshold than upstream Presidio to limit OCR false positives.
pub const DEFAULT_SCORE_THRESHOLD: f64 = 0.5;
const CHINESE_TYPES: [&str; 3] = ["CN_PERSON", "CN_ORGANIZATION", "CN_ADDRESS"];

/// Thread-safe Rust port of `presidio_analyzer.AnalyzerEngine`.
pub struct AnalyzerEngine {
    hanlp: ModelCache,
    recognizers: Vec<Arc<dyn EntityRecognizer>>,
    normalizer: Arc<dyn TextNormalizer>,
    context_enhancer: LightweightContextEnhancer,
    default_score_threshold: f64,
}

impl Default for AnalyzerEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl AnalyzerEngine {
    /// Creates an engine pre-loaded with all built-in recognizers, full-width /
    /// invisible-character text normalization, and the lightweight context enhancer.
    pub fn new() -> Self {
        Self {
            hanlp: ModelCache::default(),
            recognizers: builtin_recognizers(),
            normalizer: Arc::new(FullWidthAndInvisibleCharsNormalizer),
            context_enhancer: LightweightContextEnhancer::default(),
            default_score_threshold: DEFAULT_SCORE_THRESHOLD,
        }
    }

    /// Creates an engine with custom recognizers and default threshold.
    pub fn with_recognizers(
        recognizers: Vec<Arc<dyn EntityRecognizer>>,
        default_score_threshold: f64,
    ) -> Self {
        Self {
            hanlp: ModelCache::default(),
            recognizers,
            normalizer: Arc::new(FullWidthAndInvisibleCharsNormalizer),
            context_enhancer: LightweightContextEnhancer::default(),
            default_score_threshold,
        }
    }

    /// Returns a sorted, deduplicated list of all supported entity types.
    pub fn supported_entities(&self) -> Vec<String> {
        let mut set: HashSet<String> = HashSet::new();
        set.extend(CHINESE_TYPES.map(String::from));
        for rec in &self.recognizers {
            for ent in rec.supported_entities() {
                set.insert(ent.clone());
            }
        }
        let mut list: Vec<String> = set.into_iter().collect();
        list.sort();
        list
    }

    pub(crate) fn has_address_rules(&self) -> bool {
        self.recognizers
            .iter()
            .any(|rec| rec.name() == "ChineseAddressRecognizer")
    }

    /// Paths are provided by the host, never by OCR JSON.
    pub fn configure_hanlp(&self, model_dir: &Path, runtime_path: &Path) {
        self.hanlp.configure(model_dir, runtime_path);
    }

    pub fn set_hanlp_worker(&self, executable: &Path) {
        self.hanlp.set_worker(executable);
    }

    pub fn hanlp_pid(&self) -> i32 {
        self.hanlp.pid()
    }

    pub fn release_hanlp(&self) {
        self.hanlp.release();
    }

    pub fn hanlp_loaded(&self) -> bool {
        self.hanlp.loaded()
    }

    pub fn preload_hanlp(&self) -> bool {
        self.hanlp.run(|_| Ok(())).is_some()
    }

    fn analyze_chinese(&self, text: &str, mask: u8) -> Vec<RecognizerResult> {
        if mask == 0
            || !text.chars().any(|c| {
                matches!(c,
            '\u{3400}'..='\u{9fff}' | '\u{f900}'..='\u{faff}' | '\u{20000}'..='\u{323af}')
            })
        {
            return Vec::new();
        }
        let Some(spans) = self.hanlp.run(|model| model.predict(text)) else {
            return Vec::new();
        };
        let offsets: Vec<_> = text
            .char_indices()
            .map(|(i, _)| i)
            .chain([text.len()])
            .collect();
        chinese::recognize(text, spans, mask)
            .into_iter()
            .filter_map(|span| {
                let index = match span.kind {
                    Kind::Person => 0,
                    Kind::Organization => 1,
                    Kind::Address => 2,
                    Kind::Location => return None,
                };
                if mask & (1 << index) == 0
                    || span.start >= span.end
                    || !(0.0..=1.0).contains(&span.score)
                {
                    return None;
                }
                Some(RecognizerResult {
                    entity_type: CHINESE_TYPES[index].into(),
                    start: offsets.binary_search(&span.start).ok()?,
                    end: offsets.binary_search(&span.end).ok()?,
                    score: span.score.into(),
                    analysis_explanation: None,
                    recognition_metadata: RecognitionMetadata {
                        recognizer_name: "HanLPChineseRecognizer".into(),
                        recognizer_identifier: "HanLPChineseRecognizer".into(),
                        is_score_enhanced_by_context: false,
                    },
                })
            })
            .collect()
    }

    /// Normalize and score before deduplication, then return original scalar offsets.
    pub fn analyze(&self, request: &AnalyzeRequest) -> Result<Vec<RecognizerResult>, String> {
        if let Some(score) = request.score_threshold {
            ScoreThresholds::validate_score_threshold(score)?;
        }
        if request.text.is_empty() {
            return Ok(Vec::new());
        }

        let normalizer: &dyn TextNormalizer = if request.normalize_text {
            self.normalizer.as_ref()
        } else {
            &NoOpTextNormalizer
        };
        let normalized = normalizer.normalize(&request.text, &request.language);
        let entities = request.entities.as_deref().unwrap_or_default();
        let enabled = |name: &str| entities.is_empty() || entities.iter().any(|e| e == name);
        let mut active: Vec<_> = self
            .recognizers
            .iter()
            .filter(|rec| rec.supported_entities().iter().any(|e| enabled(e)))
            .cloned()
            .collect();

        if !request.custom_keywords.is_empty() && enabled("CUSTOM_KEYWORD") {
            let mut keywords =
                PatternRecognizer::new("CUSTOM_KEYWORD", "CustomKeywordRecognizer", vec![]);
            let terms: Vec<_> = request
                .custom_keywords
                .iter()
                .map(|word| normalizer.normalize(word, &request.language).text)
                .collect();
            keywords
                .add_keywords(&terms, 0.9)
                .map_err(|_| "invalid keyword list")?;
            active.push(Arc::new(keywords));
        }

        let custom_start = active.len();
        for spec in request
            .custom_regex_patterns
            .iter()
            .filter(|s| enabled(&s.entity_type))
        {
            ScoreThresholds::validate_score_threshold(spec.score)?;
            let pattern = Pattern::new(&spec.name, &spec.regex, spec.score)
                .map_err(|_| "invalid custom regular expression")?;
            active.push(Arc::new(PatternRecognizer::new(
                &spec.entity_type,
                format!("CustomPattern_{}", spec.name),
                vec![pattern],
            )));
        }

        let mut results = Vec::new();
        for (index, rec) in active.iter().enumerate() {
            let analyze = |text: &str| {
                rec.analyze_with_options(text, entities, request.return_decision_process)
            };
            results.extend(analyze(&normalized.text));
            if normalized.changed && index >= custom_start {
                // A custom pattern may intentionally target full-width characters.
                for mut hit in analyze(&request.text) {
                    if let Some((start, end)) = normalized.to_normalized(hit.start, hit.end) {
                        hit.start = start;
                        hit.end = end;
                        results.push(hit);
                    }
                }
            }
        }

        self.context_enhancer.enhance_using_context(
            &normalized.text,
            &mut results,
            &active,
            &request.context,
        );

        if request.chinese_ai_mask != 0 {
            let mask = CHINESE_TYPES
                .iter()
                .enumerate()
                .filter(|(_, name)| enabled(name))
                .fold(0, |bits, (i, _)| bits | (1 << i));
            results.extend(self.analyze_chinese(&normalized.text, request.chinese_ai_mask & mask));
        }

        // Identical spans from different recognizers may have different thresholds.
        let thresholds: HashMap<_, _> = active
            .iter()
            .map(|rec| (rec.id(), rec.score_thresholds()))
            .collect();
        results.retain(|hit| {
            let threshold = request.score_threshold.unwrap_or_else(|| {
                thresholds
                    .get(hit.recognition_metadata.recognizer_identifier.as_str())
                    .map_or(self.default_score_threshold, |scores| {
                        scores.resolve(&hit.entity_type, self.default_score_threshold)
                    })
            });
            hit.score >= threshold
        });
        let mut results = remove_duplicates(results);
        if !request.allow_list.is_empty() {
            remove_allowed(&mut results, &normalized.text, request, normalizer)?;
        }
        if results.iter().any(|r| r.entity_type == "CN_ADDRESS") {
            merge_chinese_addresses(&mut results, &normalized.text);
        }
        for hit in &mut results {
            (hit.start, hit.end) = normalized
                .to_original(hit.start, hit.end)
                .ok_or("invalid recognizer span")?;
            if !request.return_decision_process {
                hit.analysis_explanation = None;
            }
        }
        Ok(results)
    }

    /// Analyzes Vision OCR lines together as a multi-line document and projects
    /// detected spans back onto per-line sub-bounding boxes.
    pub fn analyze_ocr_lines(
        &self,
        lines: &[OcrLineInput],
        request: &AnalyzeRequest,
    ) -> Result<Vec<ImageRecognizerResult>, String> {
        analyze_ocr_lines_with_engine(self, lines, request)
    }
}

// A greedy legacy match can include a shipping instruction before the province.
// Keep the wider start unless the entire excess is a label or directive.
static ADDRESS_LEAD: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"^(?:(?:请|麻烦|帮我|请帮我|已|我|现|现在)?(?:改|送|寄|发|派送|寄送|配送|送货|搬|搬迁|转寄|导航|居住|住|位)(?:到|至|往|在|于|为)|",
        r"(?:收件|收货|发货|配送|居住|联系|办公|家庭|详细)?(?:地址|住址|地点)(?:是|为)?)$"
    )).unwrap()
});

fn merge_chinese_addresses(results: &mut Vec<RecognizerResult>, text: &str) {
    let mut indices: Vec<_> = results
        .iter()
        .enumerate()
        .filter_map(|(i, r)| {
            matches!(
                r.entity_type.as_str(),
                "CN_ADDRESS" | "LOCATION_ADDRESS" | "INTERNATIONAL_ADDRESS"
            )
            .then_some(i)
        })
        .collect();
    indices.sort_by_key(|&i| results[i].start);
    let mut rest = indices.as_slice();
    while let Some((&first, following)) = rest.split_first() {
        let mut end = results[first].end;
        let mut count = 1;
        for &i in following {
            if results[i].start >= end {
                break;
            }
            end = end.max(results[i].end);
            count += 1;
        }
        let overlap = &rest[..count];
        if count > 1 {
            if let Some(&ai) = overlap
                .iter()
                .find(|&&i| results[i].entity_type == "CN_ADDRESS")
            {
                let start = results[first].start;
                let label = results[first].entity_type == "LOCATION_ADDRESS"
                    && start < results[ai].start
                    && results[ai].start - start <= 8
                    && crate::types::slice_chars(text, start, results[ai].start)
                        .is_some_and(|s| ADDRESS_LEAD.is_match(s));
                if !label {
                    results[ai].start = start;
                }
                results[ai].end = end;
                for &i in overlap {
                    if i != ai {
                        results[i].end = results[i].start;
                    }
                }
            }
        }
        rest = &rest[count..];
    }
    results.retain(|hit| !hit.is_empty());
}

fn remove_allowed(
    results: &mut Vec<RecognizerResult>,
    text: &str,
    request: &AnalyzeRequest,
    normalizer: &dyn TextNormalizer,
) -> Result<(), String> {
    let mut exact = HashSet::new();
    let mut regexes = Vec::new();
    for term in &request.allow_list {
        if term.trim().is_empty() {
            continue;
        }
        match request.allow_list_match {
            AllowListMatch::Exact => {
                exact.insert(normalizer.normalize(term, &request.language).text);
            }
            AllowListMatch::Regex => {
                regexes
                    .push(Regex::new(term).map_err(|_| "invalid allow-list regular expression")?);
            }
        }
    }
    let offsets: Vec<_> = text
        .char_indices()
        .map(|(i, _)| i)
        .chain([text.len()])
        .collect();
    results.retain(|hit| {
        if hit.end >= offsets.len() {
            return true; // Invalid offsets are reported when mapping to original text.
        }
        let value = &text[offsets[hit.start]..offsets[hit.end]];
        !exact.contains(value)
            && !regexes
                .iter()
                .any(|re| re.find_iter(value).any(|m| !m.is_empty()))
    });
    Ok(())
}
