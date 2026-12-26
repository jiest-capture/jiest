#!/usr/bin/env python3
"""Evaluate production Swift and Rust address paths on the same offline INT8 corpus."""
from __future__ import annotations

import argparse
import json
import os
import subprocess
from collections import Counter
from pathlib import Path

from benchmark import ROOT, WORK, RATES, digest, read_corpus, score

BASE = WORK / "v107"
MODEL = WORK / "models" / "int8"
RUNTIME = WORK / "runtime" / "libonnxruntime.dylib"
HARNESS = Path(__file__).with_suffix(".swift")
MODES = ("combined_off", "combined_on", "strict_off", "strict_on", "swift", "rust_off", "rust_on")


def swift_source(source):
    tools = source / "Sources" / "Tools"
    scanner = (tools / "SensitiveEntityScanner.swift").read_text(encoding="utf-8")
    bridge = (tools / "PresidioKernelBridge.swift").read_text(encoding="utf-8")

    def section(text, start, stop):
        i = text.index(start)
        return text[i:text.index(stop, i)]

    engine = section(bridge, "public final class PresidioKernelEngine:", "\n}\n")
    parts = [
        bridge[:bridge.index("public struct PresidioOcrLineInput")],
        section(bridge, "private struct KernelEnvelope", "// MARK: - Jiest redaction categories"),
        engine[:engine.index("    public func analyzeOCRLines(")],
        engine[engine.index("    private func send<"):] + "\n}",
        "public enum SensitiveEntityScanner {",
        section(scanner, "    private static let addressKeywords:", "    private static let base64Alphabet:"),
        section(scanner, "    static func addressRanges(", "    /// PEM material:"),
        section(scanner, "    private static func acceptsAddressKeyword(", "    private static func matchesFirst("),
        "}",
    ]
    if "DetailedAddressRules" in scanner:
        parts.append(bridge[bridge.index("enum DetailedAddressRules {"):])
    parts.append(HARNESS.read_text(encoding="utf-8"))
    return "\n".join(parts)


def build(source, artifacts, out):
    if artifacts is None:
        artifacts = out / "artifacts"
        artifacts.mkdir(exist_ok=True)
        env = dict(os.environ, CARGO_TARGET_DIR=str(artifacts / "target"),
                   SCRIPT_OUTPUT_FILE_0=str(artifacts / "libpresidio_kernel.a"), JIEST_HANLP_VARIANT="int8")
        subprocess.run([source / "scripts/build-rust-kernel.sh", "--offline"], env=env, check=True)
    swift = out / "AddressComparison.swift"
    swift.write_text(swift_source(source), encoding="utf-8")
    executable = out / "address-compare"
    library = artifacts / "libpresidio_kernel.a"
    worker = artifacts / "jiest-ner"
    subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", "-swift-version", "6",
                    "-I", source / "Rust/presidio-kernel/include", swift, library, "-o", executable],
                   check=True)
    return {"executable": executable, "swift": swift, "library": library, "worker": worker}


def union(spans):
    merged = []
    for start, end in sorted(spans):
        if merged and start < merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return merged


def predict(rows, binaries):
    cmd = [binaries["executable"], MODEL, RUNTIME, binaries["worker"]]
    data = json.dumps([row["text"] for row in rows], ensure_ascii=False).encode("utf-8")
    result = json.loads(subprocess.check_output(cmd, input=data))
    info = {name: result.pop(name) for name in ("ai_address_hits", "worker_stable")}
    if not info["worker_stable"] or not info["ai_address_hits"]:
        raise RuntimeError("AI address path not exercised")
    if any(len(batch) != len(rows) for batch in result.values()):
        raise ValueError("incomplete predictions")
    for state in ("off", "on"):
        strict = [sorted(set(map(tuple, swift + rust)))
                  for swift, rust in zip(result["swift"], result[f"rust_{state}"])]
        result[f"strict_{state}"] = strict
        result[f"combined_{state}"] = [union(spans) for spans in strict]
    return result, info


def metrics(rows, predictions):
    spans = [[("LOCATION_ADDRESS", s, e) for s, e in sample] for sample in predictions]
    return score(rows, spans)["metrics"]["address"]


def evaluate(corpus, source, artifacts, out):
    out.mkdir(parents=True, exist_ok=True)
    binaries = build(source, artifacts, out)
    inputs = {**binaries, "corpus": corpus, "runtime": RUNTIME, "model": MODEL / "model.onnx",
              "driver": Path(__file__), "harness": HARNESS, "scorer": Path(__file__).with_name("benchmark.py")}
    hashes = {key: digest(path) for key, path in inputs.items()}
    rows = read_corpus(corpus)
    if any(k != "address" for row in rows for k, _, _ in row["gold"]):
        raise ValueError("expected an address-only benchmark")
    predictions, info = predict(rows, binaries)
    if any(digest(path) != hashes[key] for key, path in inputs.items()):
        raise RuntimeError("benchmark inputs changed during execution")
    subtypes = Counter(row["subtype"] for row in rows)
    report = {"sha256": hashes, "rows": len(rows), "subtypes": subtypes, **info, "runs": {}}
    for mode in MODES:
        answers = predictions[mode]
        by_subtype = {}
        for key in subtypes:
            indices = [i for i, row in enumerate(rows) if row["subtype"] == key]
            by_subtype[key] = metrics([rows[i] for i in indices], [answers[i] for i in indices])
        report["runs"][mode] = {"metrics": metrics(rows, answers), "by_subtype": by_subtype}
    with (out / "predictions.jsonl").open("w", encoding="utf-8") as f:
        for i, row in enumerate(rows):
            line = {"id": row["id"], **{mode: predictions[mode][i] for mode in MODES}}
            print(json.dumps(line), file=f)
    (out / "summary.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return report


def render(reports):
    lines = ["| 路径 | 版本 | TP/FP/FN | P | R | F1 | 负例误报率 | 漏检率 | 完整覆盖 | 字符覆盖 | 部分覆盖 | 未覆盖 |",
             "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for mode in MODES:
        for side, report in reports.items():
            m = report["runs"][mode]["metrics"]
            values = ["—" if m[k] is None else f"{m[k]:.2%}" for k in RATES]
            counts = f"{m['tp']}/{m['fp']}/{m['fn']}"
            cells = [mode, side, counts, *values, m["partial"], m["uncovered"]]
            lines.append("| " + " | ".join(map(str, cells)) + " |")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("side", choices=("old", "new", "report"))
    parser.add_argument("--root", type=Path, default=BASE)
    parser.add_argument("--corpus", type=Path)
    parser.add_argument("--source", type=Path)
    parser.add_argument("--artifacts", type=Path, help="directory with libpresidio_kernel.a and jiest-ner")
    args = parser.parse_args()
    base = args.root.resolve()
    if args.side != "report":
        out = base / args.side / "text"
        source = args.source or (base / "base" if args.side == "old" else ROOT)
        report = evaluate(args.corpus or base / "addresses.jsonl", source.resolve(), args.artifacts, out)
        table = render({args.side: report})
        (out / "table.md").write_text(table, encoding="utf-8")
        if args.side == "old":
            print(table)
            return
    reports = {k: json.loads((base / k / "text/summary.json").read_text(encoding="utf-8")) for k in ("old", "new")}
    for key in ("corpus", "driver", "harness", "scorer", "model", "runtime"):
        if reports["old"]["sha256"][key] != reports["new"]["sha256"][key]:
            raise ValueError(f"comparison inputs differ: {key}")
    table = render(reports)
    (base / "address-text.md").write_text(table, encoding="utf-8")
    print(table)


if __name__ == "__main__":
    main()
