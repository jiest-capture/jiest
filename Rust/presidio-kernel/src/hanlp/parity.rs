use super::Model;
use crate::chinese::Kind;
use serde::Deserialize;
use std::{fs, path::Path};

#[derive(Deserialize)]
struct Sample {
    id: String,
    text: String,
}

#[derive(Deserialize)]
struct Reference {
    id: String,
    entities: Vec<(String, usize, usize)>,
}

#[test]
#[ignore = "Requires scripts/hanlp/benchmark.py C and D results"]
fn compare_rust_to_python() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../.build/hanlp");
    let runtime = root.join("runtime/libonnxruntime.dylib");
    let corpus = fs::read_to_string(root.join("corpus.jsonl")).unwrap();
    for (variant, file) in [("fp32", "C"), ("int8", "D")] {
        let mut model = Model::load(&root.join("models").join(variant), &runtime).unwrap();
        let reference = fs::read_to_string(root.join(format!("metrics/{file}.jsonl"))).unwrap();
        let mut mismatches = Vec::new();
        let mut count = 0;
        assert_eq!(corpus.lines().count(), reference.lines().count());
        for (sample, row) in corpus.lines().zip(reference.lines()) {
            let Sample { id, text } = serde_json::from_str(sample).unwrap();
            let target: Reference = serde_json::from_str(row).unwrap();
            assert_eq!(id, target.id);
            let expected: Vec<_> = target
                .entities
                .into_iter()
                .filter_map(|(label, start, end)| {
                    let kind = match label.as_str() {
                        "PERSON" => Kind::Person,
                        "LOCATION" => Kind::Location,
                        "ORGANIZATION" => Kind::Organization,
                        _ => return None,
                    };
                    Some((kind, start, end))
                })
                .collect();
            let actual: Vec<_> = model
                .predict(&text)
                .unwrap()
                .into_iter()
                .map(|s| {
                    (
                        s.kind,
                        text[..s.start].chars().count(),
                        text[..s.end].chars().count(),
                    )
                })
                .collect();
            if expected != actual {
                mismatches.push(id);
            }
            count += expected.len();
        }
        println!(
            "{variant} {} rows, {count} entities, {} differing rows",
            corpus.lines().count(),
            mismatches.len()
        );
        assert!(
            mismatches.is_empty(),
            "{variant} differing sample IDs {mismatches:?}"
        );
    }
}
