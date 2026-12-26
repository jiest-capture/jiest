#!/usr/bin/env bash
# Compare a separate reference checkout against this tree on a Mac with local model artifacts.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
H="$ROOT/.build/hanlp"
PY="${PYTHON:-$H/venv/bin/python}"
if [[ $# != 1 ]] || [[ ! -f "$1/scripts/hanlp/vision.py" ]]; then
    echo "Usage: $0 <reference tree with address test fixtures>" >&2
    exit 2
fi
OLD="$(cd "$1" && pwd)"
[[ "$ROOT" != "$OLD" ]]
OUT="$(mktemp -d "$H/address-compare.XXXXXX")"
echo "Results in $OUT"
cd "$ROOT"
"$PY" -B scripts/hanlp/address_holdout.py --output "$OUT/addresses.jsonl"
"$PY" -B scripts/hanlp/address_validation.py --output "$OUT/validation/addresses.jsonl"
for version in old new; do
    tree="$ROOT"
    if [[ "$version" = old ]]; then tree="$OLD"; fi
    lib="$OUT/$version/kernel"
    SCRIPT_OUTPUT_FILE_0="$lib/libpresidio_kernel.a" CARGO_TARGET_DIR="$lib/target" \
        JIEST_HANLP_VARIANT=int8 "$tree/scripts/build-rust-kernel.sh" --offline
    for group in "$OUT" "$OUT/validation"; do
        "$PY" -B scripts/hanlp/address_compare.py "$version" \
            --source "$tree" --root "$group" --artifacts "$lib"
        for mode in rules ai; do
            "$PY" -B "$tree/scripts/hanlp/vision.py" int8 --address-mode "$mode" \
                --corpus "$group/addresses.jsonl" --output "$group/$version/$mode" \
                --dd "$OUT/$version/DD"
        done
        if [[ "$version" = new ]]; then
            "$PY" -B scripts/hanlp/address_screens.py --root "$group"
        fi
    done
done
