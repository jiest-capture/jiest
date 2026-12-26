#!/usr/bin/env python3
"""Validate 4 paired address runs and compare per-image coverage."""
from __future__ import annotations

import argparse
import json
from pathlib import Path

from compare_vision import screen_pairs
from vision import WORK, summarize


def compare(root: Path):
    data = {}
    sources = set()
    for mode in ("rules", "ai"):
        runs = {}
        for version in ("old", "new"):
            directory = root / version / mode
            saved = json.loads((directory / "int8/summary.json").read_text())
            if saved != summarize("int8", root / "addresses.jsonl", directory, mode):
                raise ValueError(f"Stale score in {directory}")
            sources.add(saved["source_sha256"])
            runs[version] = saved
        screens = screen_pairs(root / "old" / mode, root / "new" / mode, "int8")
        data[mode] = {
            **runs,
            "screens": screens,
            "ocr_equal": sum(row["ocr_equal"] for row in screens),
            "recovered": [row["file"] for row in screens if row["recovered_entities"]],
            "regressed": [row["file"] for row in screens if row["regressed_entities"]],
            "remaining": [row["file"] for row in screens if row["new"]["residual"]],
        }
    if len(sources) != 1:
        raise ValueError("Input PNGs differ across modes")
    screen_pairs(root / "new/rules", root / "new/ai", "int8")
    return data


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=WORK / "v107")
    args = parser.parse_args()
    comparison = compare(args.root)
    (args.root / "vision-comparison.json").write_text(json.dumps(comparison, indent=2) + "\n")
    for name, result in comparison.items():
        print(name, len(result["recovered"]), "recovered,", result["regressed"], "regressed,",
              result["remaining"], "residual,", result["ocr_equal"], "identical OCR")
