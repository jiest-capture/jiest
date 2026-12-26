//! Local HanLP MSRA ELECTRA inference. Only the tokenizer and decoder run outside the ONNX graph.

mod decode;
#[cfg(test)]
mod parity;
mod segmenter;
mod tokenizer;

use crate::chinese::Span;
use decode::Prediction;
use ort::{ep, logging::LogLevel, session::Session, value::TensorRef};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{collections::HashMap, fs, io, path::Path, sync::Arc};
use tokenizer::{Input, Tokenizer};

#[derive(Deserialize)]
struct Config {
    labels: Vec<String>,
    normalize: HashMap<char, char>,
}

pub(crate) struct Model {
    session: Session,
    tokenizer: Tokenizer,
    labels: Vec<String>,
}

fn verify(dir: &Path) -> Result<(), String> {
    let raw = fs::read(dir.join("sha256.json")).map_err(|_| "missing model manifest")?;
    let trusted = [
        include_str!("../../../scripts/hanlp/convert-fp32.sha256"),
        include_str!("../../../scripts/hanlp/convert-int8.sha256"),
    ];
    let checksum = format!("{:x}  sha256.json", Sha256::digest(&raw));
    if !trusted
        .iter()
        .any(|pins| pins.lines().any(|line| line == checksum))
    {
        return Err("untrusted model manifest".into());
    }
    let hashes: HashMap<String, String> =
        serde_json::from_slice(&raw).map_err(|_| "invalid model manifest")?;
    for name in ["model.onnx", "config.json", "vocab.txt", "jieba.txt"] {
        let expected = hashes.get(name).ok_or("incomplete model manifest")?;
        let mut file = fs::File::open(dir.join(name)).map_err(|_| "missing model asset")?;
        let mut hash = Sha256::new();
        io::copy(&mut file, &mut hash).map_err(|_| "cannot read model asset")?;
        if *expected != format!("{:x}", hash.finalize()) {
            return Err("model asset checksum mismatch".into());
        }
    }
    Ok(())
}

fn session(model: &Path, runtime: &Path) -> ort::Result<Session> {
    ort::init_from(runtime)?
        .with_telemetry(false)
        .with_logger(Arc::new(|_, _, _, _, _| {}))
        .commit();
    Session::builder()?
        .with_execution_providers([ep::CPU::default().with_arena_allocator(false).build()])?
        .with_log_level(LogLevel::Fatal)?
        .with_memory_pattern(false)?
        .with_intra_threads(2)?
        .with_inter_threads(1)?
        .with_intra_op_spinning(false)?
        .commit_from_file(model)
}

impl Model {
    pub(crate) fn load(dir: &Path, runtime: &Path) -> Result<Self, String> {
        verify(dir)?;
        let config = fs::read(dir.join("config.json")).map_err(|_| "missing model config")?;
        let Config { labels, normalize } =
            serde_json::from_slice(&config).map_err(|_| "invalid model config")?;
        if labels.len() != 33 || labels.first().map(String::as_str) != Some("O") {
            return Err("unexpected MSRA labels".into());
        }
        let runtime = runtime.canonicalize().map_err(|_| "missing ONNX runtime")?;
        let session =
            session(&dir.join("model.onnx"), &runtime).map_err(|_| "ONNX session unavailable")?;
        let tokenizer = Tokenizer::load(dir, normalize)?;
        Ok(Self {
            session,
            tokenizer,
            labels,
        })
    }

    pub(crate) fn predict(&mut self, text: &str) -> Result<Vec<Span>, String> {
        let words = self.tokenizer.words(text);
        let mut predictions = Vec::with_capacity(words.len());
        let mut start = 0;
        while start < words.len() {
            let input = Input::window(&words[start..]);
            if input.count == 0 {
                return Err("invalid input window".into());
            }
            let output = self.run(&input).map_err(|_| "ONNX inference failed")?;
            // Retain each word's prediction from the more central half of the overlap.
            let split = (predictions.len() - start) / 2;
            predictions.truncate(start + split);
            predictions.extend_from_slice(&output[split..]);
            if predictions.len() == words.len() {
                break;
            }
            start = predictions.len() - (input.count / 2).min(32);
        }
        Ok(decode::entities(&words, &self.labels, &predictions))
    }

    fn run(&mut self, input: &Input) -> ort::Result<Vec<Prediction>> {
        let ids = TensorRef::from_array_view(([1, input.ids.len()], input.ids.as_slice()))?;
        let spans =
            TensorRef::from_array_view(([1, input.count, input.width], input.spans.as_slice()))?;
        let outputs = self
            .session
            .run(ort::inputs!["input_ids" => ids, "token_span" => spans])?;
        let (shape, logits) = outputs
            .get("logits")
            .ok_or_else(|| ort::Error::new("no logits"))?
            .try_extract_tensor::<f32>()?;
        if **shape != [1, input.count as i64, self.labels.len() as i64] {
            return Err(ort::Error::new("incompatible logits shape"));
        }
        logits
            .chunks_exact(self.labels.len())
            .map(|row| Prediction::from_logits(row).map_err(ort::Error::new))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::chinese::Kind;

    #[test]
    fn checksum_mismatch_stops_loading_before_runtime() {
        let dir = std::env::temp_dir().join(format!("jiest-checksum-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        fs::write(dir.join("sha256.json"), br#"{"model.onnx":"invalid"}"#).unwrap();
        fs::write(dir.join("model.onnx"), b"broken").unwrap();
        assert_eq!(verify(&dir), Err("untrusted model manifest".into()));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    #[ignore = "Requires both local exports and ONNX Runtime in .build/hanlp"]
    fn real_model_parity_and_window_seams() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../.build/hanlp");
        let runtime = root.join("runtime/libonnxruntime.dylib");
        for variant in ["fp32", "int8"] {
            let mut model = Model::load(&root.join("models").join(variant), &runtime).unwrap();
            let text = "😀联系人： 王小明\r\n浙江省杭州市西湖区文三路19号";
            let words = model.tokenizer.words(text);
            let input = Input::window(&words);
            assert_eq!(
                input.ids,
                [
                    101, 100, 5468, 5143, 782, 131, 100, 4374, 2207, 3209, 100, 3851, 3736, 4689,
                    3343, 2336, 2356, 6205, 3959, 1277, 3152, 676, 6662, 8131, 1384, 102
                ]
            );
            let found = model.predict(text).unwrap();
            assert_eq!(
                found
                    .iter()
                    .map(|s| (&text[s.start..s.end], s.kind))
                    .collect::<Vec<_>>(),
                [
                    ("王小明", Kind::Person),
                    ("浙江省", Kind::Location),
                    ("杭州市", Kind::Location),
                    ("西湖区", Kind::Location),
                    ("文三路19号", Kind::Location)
                ]
            );
            assert!(found.iter().all(|s| (0.0..=1.0).contains(&s.score)));
            let company = "同事李雷就职于中国银行上海市分行。";
            let entities = model.predict(company).unwrap();
            assert!(entities.iter().any(|s| s.kind == Kind::Organization
                && &company[s.start..s.end] == "中国银行上海市分行"));
            let long = format!(
                "{}{}{}{}",
                "。".repeat(500),
                company,
                "。".repeat(510),
                text
            );
            let found = model.predict(&long).unwrap();
            assert_eq!(
                found
                    .iter()
                    .filter(|s| &long[s.start..s.end] == "中国银行上海市分行")
                    .count(),
                1
            );
            assert!(found
                .iter()
                .any(|s| s.start > 3000 && &long[s.start..s.end] == "王小明"));
            assert!(model.predict("").unwrap().is_empty());
        }
    }
}
