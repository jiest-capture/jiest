#!/usr/bin/env python3
"""Run a local address through two form layouts. Read the value (including wraps)
from stdin. Only per-mode counts leave the test process. Requires macOS and INT8.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
MODES = ["swift", "rules", "ai", "ai_address_only", "all"]


def run(value, tree, dd):
    with tempfile.TemporaryDirectory(prefix="jiest-address-") as folder:
        pipe = Path(folder) / "input"
        os.mkfifo(pipe, mode=0o600)
        # A single bounded record can be read atomically by the test host.
        fd = os.open(pipe, os.O_RDWR | os.O_NONBLOCK)
        try:
            if not value.strip() or len(value) > os.fpathconf(fd, 'PC_PIPE_BUF'):
                raise ValueError("Expected a single address")
            if os.write(fd, value) != len(value):
                raise OSError("Incomplete pipe write")
            env = os.environ.copy()
            env.pop("JIEST_ADDRESS_REPLAY", None)
            env["TEST_RUNNER_JIEST_ADDRESS_REPLAY"] = folder
            subprocess.run([
                "xcodebuild", "-quiet", "-project", "Jiest.xcodeproj", "-scheme", "Jiest",
                "-configuration", "TestOptimized", "-destination", f"platform=macOS,arch={platform.machine()}",
                "-derivedDataPath", str(dd), "-parallel-testing-enabled", "NO",
                "-only-testing:JiestTests/HanLPVisionTests/testLocalAddressReplay", "JIEST_HANLP_VARIANT=int8",
                "ENABLE_TESTABILITY=YES", "ONLY_ACTIVE_ARCH=YES", "test",
            ], cwd=tree, check=True, env=env, stdout=sys.stderr)
        finally:
            os.close(fd)
        results = json.loads((Path(folder) / "counts.json").read_text())
    if len(results) != 2 * len(MODES):
        raise RuntimeError("Incomplete replay")
    for row in results:
        row["mode"] = MODES[row["mode"]]
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tree", type=Path, default=ROOT)
    parser.add_argument("--dd", type=Path, default=ROOT / ".build/hanlp/VisionDD")
    parser.add_argument("--require-full", action="store_true")
    args = parser.parse_args()
    results = run(sys.stdin.buffer.read(4097), args.tree.resolve(), args.dd.resolve())
    print(json.dumps(results, indent=2))
    if args.require_full and any(r["outside"] or r["masked"] != r["glyphs"] for r in results):
        sys.exit("Address contains uncovered glyphs")


if __name__ == "__main__":
    main()
