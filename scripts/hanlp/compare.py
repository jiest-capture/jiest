#!/usr/bin/env python3
"""Compare two production Rust + HanLP INT8 builds without changing the scoring rules."""
from __future__ import annotations

import argparse
import json
import shutil
from pathlib import Path

from benchmark import KERNEL, KINDS, RATES, WORK, build_runners, digest, evaluate, read_corpus

RUNNERS = ("benchmark", "jiest-ner")
NAMES = {"person": "姓名", "organization": "机构", "address": "地址", "micro": "微平均"}


def check_disjoint(corpora):
    seen = set()
    for name, path in corpora.items():
        texts = {row["text"] for row in read_corpus(path)}
        if not seen.isdisjoint(texts):
            raise ValueError(f"{name} overlaps another corpus")
        seen.update(texts)


def freeze(folder, kernel=None):
    folder.mkdir(exist_ok=True, parents=True)
    paths = {name: (folder / name).resolve() for name in RUNNERS}
    if kernel:
        compiled = build_runners(kernel)
        for name, source in compiled.items():
            target = paths[name]
            staging = target.with_suffix(".tmp")
            shutil.copy2(source, staging)
            if digest(staging) != digest(source):
                raise RuntimeError("kernel changed while being copied")
            staging.replace(target)
    if any(not p.is_file() for p in paths.values()):
        raise FileNotFoundError("provide a frozen --bin-dir or build with --kernel")
    return paths


def compare(old, new):
    for key in ("corpus_sha256", "runtime_sha256", "scorer_sha256", "total_rows", "negative_rows"):
        if old[key] != new[key]:
            raise ValueError(f"cannot compare different {key}")
    a, b = old["runs"]["E8"], new["runs"]["E8"]
    if a["model_sha256"] != b["model_sha256"]:
        raise ValueError("INT8 model changed")
    result = {"corpus_sha256": old["corpus_sha256"], "total_rows": old["total_rows"],
              "negative_rows": old["negative_rows"], "metrics": {}}
    result["negative_false_positive_rows"] = [r["negative_false_positive_rows"] for r in (a, b)]
    for kind in (*KINDS, "micro"):
        x, y = (run["micro"] if kind == "micro" else run["metrics"][kind] for run in (a, b))
        delta = {k: y[k] - x[k] if None not in (x[k], y[k]) else None for k in x}
        result["metrics"][kind] = {"old": x, "new": y, "delta": delta}
    return result


def render(comparisons):
    lines = []
    for name, report in comparisons.items():
        a, b = report["negative_false_positive_rows"]
        lines.extend([
            f"### {name}（{report['total_rows']} 条）",
            "",
            f"纯负样本 {report['negative_rows']} 条，出现目标类别误报的样本从 {a} 条变为 {b} 条。",
            "",
            "| 类别 | 版本 | FP | FN | P | R | F1 | 误报率 | 漏检率 | 完整覆盖 | 字符覆盖 | 部分覆盖 | 未覆盖 |",
            "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
        ])
        for kind, metrics in report["metrics"].items():
            for side, label in (("old", "旧"), ("new", "新")):
                m = metrics[side]
                rates = ["—" if m[k] is None else f"{m[k]:.2%}" for k in RATES]
                cells = [NAMES[kind], label, m["fp"], m["fn"], *rates, m["partial"], m["uncovered"]]
                lines.append("| " + " | ".join(map(str, cells)) + " |")
        lines.append("")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("side", choices=("old", "new", "report"))
    parser.add_argument("--root", type=Path, default=WORK / "v106")
    parser.add_argument("--original", type=Path, default=WORK / "corpus.jsonl")
    parser.add_argument("--holdout", type=Path)
    optional_sets = ("final", "acceptance")
    for name in optional_sets:
        parser.add_argument(f"--{name}", nargs="?", const="", metavar="PATH",
                            help=f"also evaluate {name} (default: <root>/{name}.jsonl)")
    parser.add_argument("--runtime", type=Path, default=WORK / "runtime" / "libonnxruntime.dylib")
    build = parser.add_mutually_exclusive_group()
    build.add_argument("--kernel", type=Path, help="build and freeze the specified Rust crate")
    build.add_argument("--bin-dir", type=Path, help="reuse an existing benchmark and jiest-ner pair")
    args = parser.parse_args()
    corpora = {"original": args.original, "holdout": args.holdout or args.root / "holdout.jsonl"}
    for name in optional_sets:
        value = getattr(args, name)
        if value is not None:
            corpora[name] = Path(value) if value else args.root / f"{name}.jsonl"
    check_disjoint(corpora)
    if args.side != "report":
        folder = args.root / args.side
        default_kernel = KERNEL if args.side == "new" else args.root / "base" / "Rust" / "presidio-kernel"
        binaries = freeze(args.bin_dir) if args.bin_dir else freeze(folder / "text-bin", args.kernel or default_kernel)
        for name, corpus in corpora.items():
            evaluate(corpus, args.runtime, folder / name / "metrics", ["E8"], binaries)
        if args.side == "old":
            return
    results = {}
    pinned = {}
    for name, corpus in corpora.items():
        pair = []
        for side in ("old", "new"):
            path = args.root / side / name / "metrics" / "summary.json"
            report = json.loads(path.read_text(encoding="utf-8"))
            if report["corpus_sha256"] != digest(corpus):
                raise ValueError("stale corpus results")
            current = (report["runner_sha256"], report["runtime_sha256"],
                       report["scorer_sha256"], report["runs"]["E8"]["model_sha256"])
            if pinned.setdefault(side, current) != current:
                raise ValueError(f"{side} build or model changed between corpora")
            pair.append(report)
        results[name] = compare(*pair)
    (args.root / "text-comparison.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    table = render(results)
    (args.root / "text-comparison.md").write_text(table, encoding="utf-8")
    print(table)


if __name__ == "__main__":
    main()
