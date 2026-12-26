#!/usr/bin/env bash
# scripts/hanlp/perf.sh [fp32|int8] runs each model in its own process.
# Set JIEST_HANLP_PERF_SOURCE and JIEST_HANLP_PERF_OUT to compare two kernel trees
# with identical input, model, runtime and Swift harness.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
base="$PWD/.build/hanlp"
source_root="${JIEST_HANLP_PERF_SOURCE:-$PWD}"
out="${JIEST_HANLP_PERF_OUT:-$base/perf}"
runtime="$base/runtime/libonnxruntime.dylib"
mkdir -p "$out"
out="$(cd "$out" && pwd)"

if [[ $# -eq 0 ]]; then set -- fp32 int8; fi
for variant in "$@"; do
    case "$variant" in
        fp32|int8) ;;
        *) echo "Usage: $0 [fp32|int8]" >&2; exit 2 ;;
    esac
    for file in "$runtime" "$base/models/$variant/model.onnx"; do
        if [[ ! -s "$file" ]]; then echo "Missing $file" >&2; exit 1; fi
    done
done

JIEST_HANLP_VARIANT=auto SCRIPT_OUTPUT_FILE_0="$out/libpresidio_kernel.a" CARGO_TARGET_DIR="$out/target" \
    "$source_root/scripts/build-rust-kernel.sh"
xcrun swiftc -O -parse-as-library -swift-version 6 -I "$source_root/Rust/presidio-kernel/include" \
    -L "$out" -lpresidio_kernel scripts/hanlp/perf.swift -o "$out/measure"
files=("${out#"$PWD"/}"/{jiest-ner,libpresidio_kernel.a,measure} .build/hanlp/runtime/libonnxruntime.dylib scripts/hanlp/perf.swift)
for variant in "$@"; do files+=(".build/hanlp/models/$variant/model.onnx"); done
shasum -a 256 "${files[@]}" > "$out/SHA256SUMS"
for variant in "$@"; do
    echo "Measuring $variant, including 60 s idle..."
    caffeinate -i "$out/measure" "$base/models/$variant" "$runtime" "$out/jiest-ner" "$out/$variant.json"
done
