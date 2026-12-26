#!/usr/bin/env python3
"""Run real macOS Vision, bundled Jiest recognition and mosaic rendering on 120 synthetic screens."""
import argparse
import hashlib
import json
import math
import os
import platform
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / ".build" / "hanlp"
OUTPUT = WORK / "vision"
CORPUS = WORK / "corpus.jsonl"
DD = WORK / "VisionDD"


def run(variant, corpus=CORPUS, output=OUTPUT, derived_data=DD, address_mode="all"):
    if corpus == CORPUS and not corpus.exists():
        subprocess.run([sys.executable, str(ROOT / "scripts/hanlp/corpus.py")], cwd=ROOT, check=True)
    if not corpus.is_file():
        raise FileNotFoundError(corpus)
    if not (WORK / "models" / variant / "model.onnx").exists():
        raise FileNotFoundError("Run scripts/hanlp/convert.py first")
    if not (WORK / "runtime/libonnxruntime.dylib").exists():
        raise FileNotFoundError("Run scripts/hanlp/fetch-runtime.sh first")
    result = output / variant / "result.json"
    result.unlink(missing_ok=True)
    result.with_name("summary.json").unlink(missing_ok=True)
    env = os.environ.copy()
    for suffix, value in (("", variant), ("_CORPUS", corpus), ("_OUTPUT", output), ("_ADDRESS_MODE", address_mode)):
        key = "JIEST_HANLP_VISION" + suffix
        env.pop(key, None)
        env["TEST_RUNNER_" + key] = str(value)
    subprocess.run([
        "xcodebuild", "-quiet", "-project", "Jiest.xcodeproj", "-scheme", "Jiest",
        "-configuration", "TestOptimized", "-destination", f"platform=macOS,arch={platform.machine()}",
        "-derivedDataPath", str(derived_data), "-parallel-testing-enabled", "NO",
        "-only-testing:JiestTests/HanLPVisionTests", f"JIEST_HANLP_VARIANT={variant}",
        "ENABLE_TESTABILITY=YES", "ONLY_ACTIVE_ARCH=YES", "test",
    ], cwd=ROOT, check=True, env=env)
    if not result.is_file():
        raise RuntimeError("Vision tests did not produce a fresh result")


def summarize_entities(entities):
    count = len(entities)
    masked = sum(e["masked"] for e in entities)
    glyphs = sum(e["glyphs"] for e in entities)
    full = sum(e["masked"] == e["glyphs"] for e in entities)
    missed = sum(e["changed"] == 0 for e in entities)
    return {
        "entities": count, "full": full, "partial": count - full - missed, "untouched": missed,
        "full_rate": full / count, "residual_rate": 1 - full / count,
        "glyphs": glyphs, "masked": masked, "glyph_rate": masked / glyphs,
        "outside_pixels": sum(e["outside"] for e in entities),
        "total_ink_pixels": sum(e["ink"] for e in entities),
        "readable_before": sum(e["readableBefore"] for e in entities),
        "readable_after": sum(e["readableAfter"] for e in entities),
    }


def summarize(variant, corpus=CORPUS, output=OUTPUT, address_mode=None):
    rows = json.loads((output / variant / "result.json").read_text())
    if len(rows) != 120 or len({r["id"] for r in rows}) != 120:
        raise ValueError("Incomplete or duplicate screenshot results")
    for i in range(1, len(rows) + 1):
        for directory in ("source", variant):
            if not (output / directory / f"{i:03d}.png").is_file():
                raise ValueError(f"Missing screen {directory}/{i:03d}.png")
    entities = [e for row in rows for e in row["entities"]]
    negatives = [r for r in rows if not r["entities"]]
    mode = rows[0].get("addressMode", "all")
    if (address_mode and mode != address_mode) or any(r.get("addressMode", "all") != mode for r in rows):
        raise ValueError("Unexpected screenshot mode")
    extra_fields = {}
    if mode != "all":
        if len(negatives) != 32 or {e["kind"] for e in entities} != {"address"}:
            raise ValueError("Expected 88 address screens and 32 negatives")
        source = hashlib.sha256()
        for index in range(1, len(rows) + 1):
            source.update((output / "source" / f"{index:03d}.png").read_bytes())
        extra_fields = {
            "address_mode": mode,
            "source_sha256": source.hexdigest(),
            "positive_subtypes": sorted({r["subtype"] for r in rows if r["entities"] and r.get("subtype")}),
        }
    residual = [r for r in rows if any(e["masked"] < e["glyphs"] for e in r["entities"])]
    extra = sum(r["publicMasked"] for r in rows)
    all_entities = summarize_entities(entities)
    covered = all_entities["masked"]
    total = all_entities["glyphs"]
    times = sorted(r["milliseconds"] for r in rows[1:])
    return {
        "variant": variant,
        "model_sha256": hashlib.sha256((WORK / "models" / variant / "model.onnx").read_bytes()).hexdigest(),
        "corpus_sha256": hashlib.sha256(corpus.read_bytes()).hexdigest(),
        "screens": len(rows), "negative_screens": len(negatives),
        "negative_screens_with_masks": sum(r["regions"] > 0 for r in negatives),
        "positive_screens_with_residual": len(residual),
        "outside_target_body_glyphs": sum(r["publicGlyphs"] for r in rows),
        "masked_outside_target_body_glyphs": extra,
        "body_glyph_precision": covered / (covered + extra) if covered + extra else None,
        "body_glyph_recall": covered / total,
        "body_glyph_f1": 2 * covered / (total + covered + extra),
        "first_ms": rows[0]["milliseconds"],
        "warm_ms": {f"p{p}": times[math.ceil(len(times) * p / 100) - 1] for p in (50, 95, 99)},
        "all": all_entities,
        **extra_fields,
        **{kind: summarize_entities([e for e in entities if e["kind"] == kind])
           for kind in ("person", "organization", "address") if any(e["kind"] == kind for e in entities)},
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("variants", metavar="variant", nargs="*", help="fp32, int8 (default: both)")
    parser.add_argument("--summary-only", action="store_true", help="Summarize existing result.json files")
    parser.add_argument("--address-mode", choices=("all", "rules", "ai"),
                        default=os.getenv("JIEST_HANLP_VISION_ADDRESS_MODE"),
                        help="all: original test. rules/ai: address-only corpus with Chinese address AI off/on")
    parser.add_argument("--corpus", type=Path, default=os.getenv("JIEST_HANLP_VISION_CORPUS", CORPUS),
                        help="Synthetic JSONL only. Per-screen results include its Vision text and geometry")
    parser.add_argument("--output", type=Path, default=os.getenv("JIEST_HANLP_VISION_OUTPUT", OUTPUT),
                        help="Separate destination for each corpus/build pair")
    parser.add_argument("--derived-data", "--dd", type=Path, default=os.getenv("JIEST_HANLP_VISION_DD", DD),
                        help="Xcode DerivedData directory")
    args = parser.parse_args()
    corpus, output, derived_data = (p.expanduser().resolve() for p in (args.corpus, args.output, args.derived_data))
    for variant in args.variants or ["fp32", "int8"]:
        if variant not in ("fp32", "int8"):
            parser.error("Expected fp32 or int8")
        if not args.summary_only:
            run(variant, corpus, output, derived_data, args.address_mode or "all")
        report = json.dumps(summarize(variant, corpus, output, args.address_mode), indent=2) + "\n"
        (output / variant / "summary.json").write_text(report)
        print(report)


if __name__ == "__main__":
    main()
