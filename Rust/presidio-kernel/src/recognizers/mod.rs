mod address;
pub mod financial;
pub mod global_pii;
pub mod network;
pub mod secrets;

use std::sync::Arc;

use crate::pattern::EntityRecognizer;

/// Returns the complete default set of built-in recognizers ported from
/// `data-privacy-stack/presidio` and extended for macOS screen-capture redaction.
pub fn builtin_recognizers() -> Vec<Arc<dyn EntityRecognizer>> {
    let mut recs: Vec<Arc<dyn EntityRecognizer>> = Vec::with_capacity(32);
    recs.extend(financial::recognizers());
    recs.extend(network::recognizers());
    recs.extend(secrets::recognizers());
    recs.extend(global_pii::recognizers());
    recs
}
