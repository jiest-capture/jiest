#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE_DIR="$ROOT_DIR/Rust/presidio-kernel"
OUT_LIB="${SCRIPT_OUTPUT_FILE_0:-$CRATE_DIR/lib/libpresidio_kernel.a}"
TARGET_DIR="${CARGO_TARGET_DIR:-${PROJECT_TEMP_DIR:-$CRATE_DIR}/target}"
OUT_WORKER="$TARGET_DIR/jiest-ner"
if [[ -n "${SCRIPT_OUTPUT_FILE_0:-}" ]]; then
  OUT_WORKER="$(dirname "$OUT_LIB")/jiest-ner"
fi

export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

read -r -a architectures <<< "${ARCHS:-$(uname -m)}"
build_args=(--release --locked --target-dir "$TARGET_DIR" --lib)
if [[ "${JIEST_HANLP_VARIANT:-auto}" != none ]]; then
  build_args+=(--bin jiest-ner)
fi
for arg in "$@"; do
  case "$arg" in
    --universal) architectures=(arm64 x86_64) ;;
    --offline) build_args+=(--offline) ;;
    *)
      echo "Usage: $(basename "$0") [--universal] [--offline]" >&2
      exit 2
      ;;
  esac
done

if ! command -v cargo >/dev/null 2>&1; then
  echo "error: Building Jiest requires Cargo. Install Rust from https://rustup.rs/." >&2
  exit 1
fi

cd "$CRATE_DIR"
libraries=()
workers=()
for arch in "${architectures[@]}"; do
  case "$arch" in
    arm64) target=aarch64-apple-darwin ;;
    x86_64) target=x86_64-apple-darwin ;;
    *)
      echo "error: Unsupported macOS architecture '$arch'." >&2
      exit 2
      ;;
  esac
  cargo build "${build_args[@]}" --target "$target"
  libraries+=("$TARGET_DIR/$target/release/libpresidio_kernel.a")
  workers+=("$TARGET_DIR/$target/release/jiest-ner")
done

# Keep timestamps stable when Cargo reused its cached build.
publish_artifact() (
  local output="$1" mode="$2" staged
  shift 2
  mkdir -p "$(dirname "$output")"
  staged="$(mktemp "$output.XXXXXX")"
  trap 'rm -f "$staged"' EXIT
  if [[ $# -gt 1 ]]; then
    lipo -create "$@" -output "$staged"
  else
    cp "$1" "$staged"
  fi
  if ! cmp -s "$staged" "$output"; then
    chmod "$mode" "$staged"
    mv -f "$staged" "$output"
  fi
  echo "==> Built $output ($(lipo -archs "$output"))"
)

publish_artifact "$OUT_LIB" 644 "${libraries[@]}"
if [[ "${JIEST_HANLP_VARIANT:-auto}" != none ]]; then
  publish_artifact "$OUT_WORKER" 755 "${workers[@]}"
fi
