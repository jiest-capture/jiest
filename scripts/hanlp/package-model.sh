#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA="$HERE/../../.build/hanlp"
RUNTIME="$DATA/runtime"
FILES=(model.onnx config.json vocab.txt jieba.txt sha256.json)

fail() {
  echo "error: $*" >&2
  exit 1
}

verify_model() (
  cd "$1"
  local pinned="$HERE/convert-$2.sha256"
  cmp -s "$pinned" SHA256SUMS || fail "HanLP $2 does not match the pinned manifest."
  shasum -a 256 -c "$pinned" || fail "HanLP $2 artifact checksum mismatch."
)

if [[ "${1:-}" == --verify-bundle ]]; then
  APP="${2:?Missing app bundle}"
  VARIANT="${3:?Missing HanLP variant}"
else
  [[ $# -eq 0 && "${WRAPPER_NAME:-}" == Jiest.app ]] || fail "Expected the Jiest Xcode target."
  APP="${TARGET_BUILD_DIR:?}/$WRAPPER_NAME"
  VARIANT="${JIEST_HANLP_VARIANT:-none}"
fi

MODEL_DIR="$APP/Contents/Resources/HanLP"
DYLIB="$APP/Contents/Frameworks/libonnxruntime.dylib"
WORKER="$APP/Contents/Helpers/jiest-ner"
if [[ "${1:-}" == --verify-bundle ]]; then
  if [[ "$VARIANT" == none ]]; then
    [[ ! -e "$MODEL_DIR" && ! -e "$DYLIB" && ! -e "$WORKER" ]] ||
      fail "App includes restricted HanLP resources. Explicitly choose JIEST_HANLP_VARIANT=int8 or fp32 for research builds."
  else
    [[ "$VARIANT" == int8 || "$VARIANT" == fp32 ]] || fail "Unknown model variant."
    [[ "$(cat "$MODEL_DIR/variant.txt")" == "$VARIANT" ]] || fail "Expected HanLP $VARIANT."
    verify_model "$MODEL_DIR" "$VARIANT"
    [[ -s "$MODEL_DIR/ONNXRuntime/LICENSE" && -s "$MODEL_DIR/ONNXRuntime/ThirdPartyNotices.txt" ]] ||
      fail "Missing ONNX Runtime notices."
    [[ -x "$WORKER" ]] || fail "Missing HanLP worker executable."
    codesign --verify --strict "$DYLIB"
    codesign --verify --strict "$WORKER"
  fi
  exit 0
fi

if [[ "$VARIANT" == auto ]]; then
  VARIANT=none
  if [[ -f "$DATA/models/int8/SHA256SUMS" && -f "$RUNTIME/libonnxruntime.dylib" ]]; then
    VARIANT=int8
  fi
fi

# A declared bundle output makes Xcode sign incremental variant changes.
if [[ -n "${SCRIPT_OUTPUT_FILE_0:-}" ]]; then
  printf '%s\n' "$VARIANT" > "$SCRIPT_OUTPUT_FILE_0"
fi

case "$VARIANT" in
  none)
    # Prevent an incremental rules-only build from retaining an older model.
    rm -rf "$MODEL_DIR"
    rm -f "$DYLIB" "$WORKER"
    exit 0
    ;;
  int8|fp32) ;;
  *) fail "Unknown JIEST_HANLP_VARIANT '$VARIANT'." ;;
esac
SOURCE="$DATA/models/$VARIANT"
[[ -f "$SOURCE/SHA256SUMS" ]] || fail "Missing HanLP $VARIANT. Run the conversion in scripts/hanlp first."
[[ -f "$RUNTIME/libonnxruntime.dylib" ]] || fail "Run scripts/hanlp/fetch-runtime.sh first."
"$HERE/fetch-runtime.sh" --verify-only
verify_model "$SOURCE" "$VARIANT"

echo "==> Embedding HanLP $VARIANT (research/teaching only) and ONNX Runtime"
rm -rf "$MODEL_DIR"
mkdir -p "$MODEL_DIR/ONNXRuntime" "$(dirname "$DYLIB")" "$(dirname "$WORKER")"
for filename in "${FILES[@]}" SHA256SUMS; do
  install -m 644 "$SOURCE/$filename" "$MODEL_DIR/"
done
printf '%s\n' "$VARIANT" > "$MODEL_DIR/variant.txt"
install -m 644 "$RUNTIME"/{LICENSE,ThirdPartyNotices.txt,Privacy.md} "$MODEL_DIR/ONNXRuntime/"

case "${ARCHS:?Missing target architecture}" in
  arm64|x86_64) lipo "$RUNTIME/libonnxruntime.dylib" -thin "$ARCHS" -output "$DYLIB" ;;
  "arm64 x86_64"|"x86_64 arm64") cp "$RUNTIME/libonnxruntime.dylib" "$DYLIB" ;;
  *) fail "Unsupported ARCHS '$ARCHS'." ;;
esac
install -m 755 "${DERIVED_FILE_DIR:?}/jiest-ner" "$WORKER"
codesign --remove-signature "$DYLIB"
install_name_tool -id @rpath/libonnxruntime.dylib "$DYLIB"
codesign --remove-signature "$WORKER"
for binary in "$DYLIB" "$WORKER"; do
  strip -x "$binary"
  codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$binary"
  codesign --verify --strict "$binary"
done
