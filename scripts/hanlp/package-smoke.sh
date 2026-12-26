#!/usr/bin/env bash
# Exercise every packaged slice via the production Rust engine, without a developer PATH at runtime.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${1:-/Applications/Jiest.app}"
MODEL="$APP/Contents/Resources/HanLP"
LIB="$APP/Contents/Frameworks/libonnxruntime.dylib"
WORKER="$APP/Contents/Helpers/jiest-ner"
OUTPUT="$ROOT/.build/hanlp/smoke"

codesign --verify --deep --strict "$APP"
"$ROOT/scripts/hanlp/package-model.sh" --verify-bundle "$APP" "$(cat "$MODEL/variant.txt")"
read -r -a arches <<< "$(lipo -archs "$APP/Contents/MacOS/Jiest")"
for arch in "${arches[@]}"; do
  case "$arch" in
    arm64) target=aarch64-apple-darwin ;;
    x86_64) target=x86_64-apple-darwin ;;
    *) echo "Unsupported architecture $arch" >&2; exit 1 ;;
  esac
  lipo "$LIB" -verify_arch "$arch"
  lipo "$WORKER" -verify_arch "$arch"
  cargo build --manifest-path "$ROOT/Rust/presidio-kernel/Cargo.toml" --locked --release \
    --example benchmark --target "$target" --target-dir "$OUTPUT"
  result="$(env -i PATH=/usr/bin:/bin /usr/bin/arch "-$arch" \
    "$OUTPUT/$target/release/examples/benchmark" "$MODEL" "$LIB" "$WORKER" <<'INPUT'
"📦收件人：陈晓峰\n单位：杭州星橙信息技术有限公司\n配送地址：浙江省杭州市西湖区文三路218号\n星桥花园6栋2单元305室"
INPUT
  )"
  for label in CN_PERSON CN_ORGANIZATION CN_ADDRESS; do
    [[ "$result" == *"\"$label\""* ]] || { echo "Missing $label ($arch)" >&2; exit 1; }
  done
  echo "HanLP inference passed ($arch)"
done
