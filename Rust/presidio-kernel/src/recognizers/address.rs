//! Preserve legacy province matches when no detailed address can be parsed.
use crate::chinese::detailed_addresses;
use crate::pattern::{EntityRecognizer, Pattern, PatternRecognizer};
use crate::types::{AnalysisExplanation, RecognitionMetadata, RecognizerResult, ScoreThresholds};

pub(super) struct ChineseAddressRecognizer(PatternRecognizer);

impl ChineseAddressRecognizer {
    pub(super) fn new() -> Self {
        Self(PatternRecognizer::new(
            "LOCATION_ADDRESS",
            "ChineseAddressRecognizer",
            vec![Pattern::must_compile(
                "cn_address",
                r"[\p{Han}]{2,6}(?:省|市|自治区|自治區)[\p{Han}0-9]{2,10}[区區县縣市][\p{Han}0-9A-Za-z\-]{2,28}(?:路|街|道|巷|弄|号|號|栋|棟|单元|單元|室|楼|樓)",
                0.75,
            )],
        )
        .with_context(["地址", "收货", "收貨"]))
    }
}

impl EntityRecognizer for ChineseAddressRecognizer {
    fn id(&self) -> &str {
        self.0.id()
    }
    fn name(&self) -> &str {
        self.0.name()
    }
    fn supported_entities(&self) -> &[String] {
        self.0.supported_entities()
    }
    fn supported_language(&self) -> &str {
        "zh"
    }
    fn context(&self) -> &[String] {
        self.0.context()
    }
    fn score_thresholds(&self) -> &ScoreThresholds {
        self.0.score_thresholds()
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
        if !entities.is_empty() && !entities.contains(&self.supported_entities()[0]) {
            return Vec::new();
        }
        let mut legacy = self.0.analyze_with_options(text, entities, explain);
        let mut hits = Vec::new();
        let (mut byte, mut scalar) = (0, 0);
        for span in detailed_addresses(text) {
            let start = scalar + text[byte..span.start].chars().count();
            let end = start + text[span.start..span.end].chars().count();
            (byte, scalar) = (span.end, end);
            let score = f64::from(span.score);
            hits.push(RecognizerResult {
                entity_type: self.supported_entities()[0].clone(),
                start,
                end,
                score,
                analysis_explanation: explain.then(|| AnalysisExplanation {
                    recognizer: self.name().into(),
                    original_score: score,
                    score,
                    pattern_name: Some("cn_detailed_address".into()),
                    pattern: None,
                    validation_result: None,
                    supportive_context_word: None,
                    textual_explanation: "Matched Chinese address components".into(),
                }),
                recognition_metadata: RecognitionMetadata {
                    recognizer_name: self.name().into(),
                    recognizer_identifier: self.id().into(),
                    is_score_enhanced_by_context: false,
                },
            });
        }
        // Drop shorter fallback hits before context scoring or allow-list filtering.
        legacy.retain(|old| {
            let i = hits.partition_point(|hit| hit.end <= old.start);
            !hits.get(i).is_some_and(|hit| hit.contains(old))
        });
        hits.extend(legacy);
        hits
    }
}
