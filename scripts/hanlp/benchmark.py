#!/usr/bin/env python3
"""Evaluate local HanLP, ONNX and the production Rust kernel on corpus.py's held-out JSONL."""
from __future__ import annotations

import argparse
import hashlib
import json
import subprocess
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / ".build" / "hanlp"
KERNEL = ROOT / "Rust" / "presidio-kernel"
KINDS = ("person", "organization", "address")
NATIVE = {"B": "original", "C": "fp32", "D": "int8"}
RUST = {"A": None, "E32": "fp32", "E8": "int8"}
# LOCATION is only a geographic-name proxy. No address expansion in B, C or D.
LABELS = {
    "PERSON": "person", "ORGANIZATION": "organization", "LOCATION": "address",
    "CN_PERSON": "person", "CN_ORGANIZATION": "organization", "CN_ADDRESS": "address",
    "LOCATION_ADDRESS": "address", "INTERNATIONAL_ADDRESS": "address",
}
RATES = ("precision", "recall", "f1", "false_positive_rate", "miss_rate",
         "full_coverage", "character_coverage")


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def validate(text, spans):
    for label, start, end in spans:
        if not isinstance(label, str) or not label or not (
            type(start) is int and type(end) is int and 0 <= start < end <= len(text)
        ):
            raise ValueError("invalid Unicode scalar span")


def read_corpus(path):
    rows = [json.loads(line) for line in path.read_text(encoding="utf-8").split("\n") if line]
    if (not rows or len({r["id"] for r in rows}) != len(rows)
            or len({r["text"] for r in rows}) != len(rows)):
        raise ValueError("empty corpus or duplicate id/text")
    for row in rows:
        gold = [(e["kind"], e["start"], e["end"]) for e in row["entities"]]
        validate(row["text"], gold)
        if len(gold) != len(set(gold)) or any(
                k not in KINDS or not row["text"][s:e].strip() for k, s, e in gold):
            raise ValueError(f"invalid annotation: {row['id']}")
        row["gold"] = set(gold)
    return rows


def build_runners(kernel=KERNEL):
    cmd = ["cargo", "build", "--release", "--locked", "--message-format=json-render-diagnostics",
           "--manifest-path", str(kernel / "Cargo.toml"), "--example", "benchmark",
           "--bin", "jiest-ner"]
    output = subprocess.check_output(cmd, encoding="utf-8")
    binaries = {}
    for line in output.splitlines():
        msg = json.loads(line)
        if msg.get("executable") and msg["target"]["name"] in ("benchmark", "jiest-ner"):
            binaries[msg["target"]["name"]] = Path(msg["executable"])
    if len(binaries) != 2:
        raise RuntimeError("cargo did not build the benchmark and NER worker")
    return binaries


def run_rust(mode, texts, runtime, binaries):
    cmd = [str(binaries["benchmark"])]
    if RUST[mode]:
        cmd.extend([str(WORK / "models" / RUST[mode]), str(runtime.resolve()),
                    str(binaries["jiest-ner"])])
    data = "".join(json.dumps(text, ensure_ascii=False) + "\n" for text in texts)
    proc = subprocess.run(cmd, input=data, stdout=subprocess.PIPE, encoding="utf-8", check=True)
    return [json.loads(line) for line in proc.stdout.splitlines()]


def run_native(mode, texts):
    from convert import load_predictor
    predict = load_predictor(NATIVE[mode])
    # Dynamic INT8 scales may depend on the other examples in a padded batch.
    return [predict([text])[0] for text in texts]


def ratio(num, denom):
    return num / denom if denom else None


def rates(counts):
    tp, fp, fn = (counts[k] for k in ("tp", "fp", "fn"))
    return {
        **counts,
        "precision": ratio(tp, tp + fp),
        "recall": ratio(tp, tp + fn),
        "f1": ratio(2 * tp, 2 * tp + fp + fn),
        "false_positive_rate": ratio(counts["false_positive_rows"], counts["negative_rows"]),
        "miss_rate": ratio(fn, tp + fn),
        "full_coverage": ratio(counts["fully_covered"], tp + fn),
        "character_coverage": ratio(counts["covered_chars"], counts["sensitive_chars"]),
    }


def score(rows, outputs):
    if len(outputs) != len(rows):
        raise ValueError("model output count differs from input count")
    totals = {kind: Counter(fully_covered=0, partial=0, uncovered=0) for kind in KINDS}
    cases = {}
    negative_fp = 0
    for row, spans in zip(rows, outputs):
        text = row["text"]
        validate(text, spans)
        if not row["gold"] and any(label in LABELS for label, _, _ in spans):
            negative_fp += 1
            cases.setdefault("negative.false_positive", row["id"])
        for kind in KINDS:
            gold = {(s, e) for k, s, e in row["gold"] if k == kind}
            pred = {(s, e) for k, s, e in spans if LABELS.get(k) == kind}
            n = totals[kind]
            n["tp"] += len(gold & pred)
            n["fp"] += len(pred - gold)
            n["fn"] += len(gold - pred)
            n["negative_rows"] += int(not gold)
            n["false_positive_rows"] += int(not gold and bool(pred))
            if pred - gold:
                cases.setdefault(f"{kind}.false_positive", row["id"])
            union = {p for s, e in pred for p in range(s, e)}
            sensitive = set()
            for start, end in sorted(gold):
                chars = {p for p in range(start, end) if not text[p].isspace()}
                sensitive.update(chars)
                if chars <= union:
                    n["fully_covered"] += 1
                elif chars & union:
                    n["partial"] += 1
                    cases.setdefault(f"{kind}.partial", row["id"])
                else:
                    n["uncovered"] += 1
                    cases.setdefault(f"{kind}.miss", row["id"])
            n["covered_chars"] += len(sensitive & union)
            n["sensitive_chars"] += len(sensitive)
    pooled = Counter()
    for counts in totals.values():
        pooled.update(counts)
    return {"metrics": {kind: rates(counts) for kind, counts in totals.items()},
            "micro": rates(pooled), "negative_false_positive_rows": negative_fp, "case_ids": cases}


def agreement(rows, original, converted, targets_only=False):
    def signature(spans):
        return {tuple(p) for p in spans if not targets_only or p[0] in LABELS}

    if not len(original) == len(converted) == len(rows):
        raise ValueError("incomplete comparison")
    changed = []
    matched = reference = candidate = 0
    for row, one, two in zip(rows, original, converted):
        a, b = signature(one), signature(two)
        if a != b:
            changed.append(row["id"])
        reference += len(a)
        candidate += len(b)
        matched += len(a & b)
    return {"identical_rows": len(rows) - len(changed), "total_rows": len(rows),
            "first_differences": changed[:10], "original_entities": reference,
            "converted_entities": candidate, "identical_entities": matched,
            "agreement_f1": ratio(2 * matched, reference + candidate)}


def markdown(report):
    names = {"person": "姓名", "organization": "机构", "address": "地址"}
    lines = [
        "| 组别 | 类别 | TP/FP/FN | P | R | F1 | 误报率 | 漏检率 | 完整覆盖 | 字符覆盖 |",
        "|---|---|---|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for mode, result in report["runs"].items():
        for kind, m in result["metrics"].items():
            values = ["—" if m[key] is None else f"{m[key]:.2%}" for key in RATES]
            counts = f"{m['tp']}/{m['fp']}/{m['fn']}"
            label = "地名作地址代理" if mode in NATIVE and kind == "address" else names[kind]
            lines.append(f"| {mode} | {label} | {counts} | " + " | ".join(values) + " |")
    return "\n".join(lines) + "\n"


def evaluate(corpus, runtime, output, modes, binaries):
    rows = read_corpus(corpus)
    output.mkdir(parents=True, exist_ok=True)
    texts = [row["text"] for row in rows]
    report = {"corpus_sha256": digest(corpus), "total_rows": len(rows),
              "negative_rows": sum(not row["gold"] for row in rows),
              "scenarios": Counter(r["scenario"] for r in rows), "runs": {}, "agreement": {}}
    report["runner_sha256"] = {name: digest(path) for name, path in binaries.items()}
    if any(RUST.get(mode) for mode in modes):
        report["runtime_sha256"] = digest(runtime)
    report["scorer_sha256"] = digest(Path(__file__))
    predictions = {}
    for mode in modes:
        print(f"Running {mode} ({len(rows)} samples)", file=sys.stderr, flush=True)
        spans = (run_native(mode, texts) if mode in NATIVE
                 else run_rust(mode, texts, runtime, binaries))
        result = score(rows, spans)
        result["by_scenario"] = {}
        for scenario in report["scenarios"]:
            indices = [i for i, row in enumerate(rows) if row["scenario"] == scenario]
            result["by_scenario"][scenario] = score(
                [rows[i] for i in indices], [spans[i] for i in indices]
            )["metrics"]
        variant = NATIVE.get(mode) or RUST.get(mode)
        if variant in ("fp32", "int8"):
            result["model_sha256"] = digest(WORK / "models" / variant / "model.onnx")
        report["runs"][mode] = result
        if mode in NATIVE:
            predictions[mode] = spans
        with (output / f"{mode}.jsonl").open("w", encoding="utf-8") as out:
            for row, entities in zip(rows, spans):
                print(json.dumps({"id": row["id"], "entities": entities}), file=out)
    for mode in ("C", "D"):
        if "B" in predictions and mode in predictions:
            report["agreement"][mode] = agreement(rows, predictions["B"], predictions[mode])
            report["agreement"][mode]["target_labels"] = agreement(
                rows, predictions["B"], predictions[mode], targets_only=True)
    if digest(corpus) != report["corpus_sha256"] or any(
            digest(path) != report["runner_sha256"][name] for name, path in binaries.items()):
        raise RuntimeError("corpus or kernel binary changed during evaluation")
    if "runtime_sha256" in report and digest(runtime) != report["runtime_sha256"]:
        raise RuntimeError("runtime changed during evaluation")
    (output / "summary.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    table = markdown(report)
    (output / "table.md").write_text(table, encoding="utf-8")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--corpus", type=Path, default=WORK / "corpus.jsonl")
    parser.add_argument("--runtime", type=Path, default=WORK / "runtime" / "libonnxruntime.dylib")
    parser.add_argument("--output", type=Path, default=WORK / "metrics")
    parser.add_argument("--modes", nargs="+", choices=(*NATIVE, *RUST),
                        default=["A", "B", "C", "D", "E32", "E8"])
    args = parser.parse_args()
    binaries = build_runners() if any(mode in RUST for mode in args.modes) else {}
    report = evaluate(args.corpus, args.runtime, args.output, args.modes, binaries)
    table = markdown(report)
    print(table, end="")


if __name__ == "__main__":
    main()
