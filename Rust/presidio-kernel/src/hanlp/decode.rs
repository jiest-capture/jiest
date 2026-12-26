use super::tokenizer::Word;
use crate::chinese::{Kind, Span};

#[derive(Debug, Clone, Copy)]
pub(super) struct Prediction {
    label: usize,
    confidence: f32,
}

impl Prediction {
    pub fn from_logits(row: &[f32]) -> Result<Self, String> {
        let mut label = 0;
        let mut best = f32::NEG_INFINITY;
        for (i, &value) in row.iter().enumerate() {
            if !value.is_finite() {
                return Err("non-finite logits".into());
            }
            if value > best {
                best = value;
                label = i;
            }
        }
        let confidence = 1. / row.iter().map(|v| (v - best).exp()).sum::<f32>();
        Ok(Self { label, confidence })
    }
}

pub(super) fn entities(words: &[Word], labels: &[String], predictions: &[Prediction]) -> Vec<Span> {
    let mut spans = Vec::new();
    let mut begin = 0;
    let mut prev = ("O", "");
    // Match HanLP get_entities on malformed transitions too, including a lone E.
    for i in 0..=predictions.len() {
        let cur = predictions
            .get(i)
            .and_then(|p| labels[p.label].split_once('-'))
            .unwrap_or(("O", ""));
        let changed = prev.1 != cur.1;
        let closes = matches!(prev.0, "E" | "S")
            || matches!(prev.0, "B" | "I") && matches!(cur.0, "O" | "B" | "S")
            || changed && prev.0 != "O";
        if closes && begin < i {
            let kind = match prev.1 {
                "PERSON" => Some(Kind::Person),
                "ORGANIZATION" => Some(Kind::Organization),
                "LOCATION" => Some(Kind::Location),
                _ => None,
            };
            if let Some(kind) = kind {
                let sum: f32 = predictions[begin..i].iter().map(|p| p.confidence).sum();
                spans.push(Span {
                    start: words[begin].start,
                    end: words[i - 1].end,
                    kind,
                    score: sum / (i - begin) as f32,
                });
            }
        }
        if matches!(cur.0, "B" | "S")
            || matches!(cur.0, "E" | "I") && matches!(prev.0, "O" | "E" | "S")
            || changed && cur.0 != "O"
        {
            begin = i;
        }
        prev = cur;
    }
    spans
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn argmax_stable_and_rejects_invalid_logits() {
        let p = Prediction::from_logits(&[1000., 1001., 1001.]).unwrap();
        assert_eq!(p.label, 1);
        assert!((p.confidence - 0.422319).abs() < 1e-5);
        assert!(Prediction::from_logits(&[f32::NAN]).is_err());
    }
}
