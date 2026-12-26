//! `presidio_kernel` — Rust port of the `data-privacy-stack/presidio`
//! analysis and anonymization kernel with a panic-safe C FFI layer
//! tailored for macOS screen-capture redaction in Jiest.

pub mod anonymizer;
pub mod bbox;
mod chinese;
pub mod dedup;
pub mod engine;
pub mod enhancer;
pub mod ffi;
mod hanlp;
mod model_cache;
pub mod ner_worker;
pub mod normalizer;
pub mod pattern;
pub mod recognizers;
pub mod types;

pub use crate::anonymizer::{AnonymizedItem, AnonymizerOperator, AnonymizerResult};
pub use crate::engine::AnalyzerEngine;
pub use crate::types::{
    AllowListMatch, AnalysisExplanation, AnalyzeRequest, CustomPatternSpec, ImageRecognizerResult,
    OcrLineInput, RecognitionMetadata, RecognizerResult, ScoreThresholds,
};
