#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BASE="$ROOT/.build/hanlp"
VERSION=1.23.2
PACKAGE="onnxruntime-osx-universal2-$VERSION"
ARCHIVE_SHA=49ae8e3a66ccb18d98ad3fe7f5906b6d7887df8a5edd40f49eb2b14e20885809

verify_runtime() (
  cd "$1"
  shasum -a 256 -c - <<'HASHES'
285c8cd1e53856507b9b2e38ee9affc69aa6e90ac30f8670dc8195710ca14b77  libonnxruntime.dylib
2f07c72751aed99790b8a4869cf2311df85a860b22ded05fa22803587a48922c  LICENSE
e9e90971a8e75a9a8ac0c6412e29c1202d079998389915aa485f46c816c3b4cc  ThirdPartyNotices.txt
9a15f9fd9d4c7b6dfc35f237f461863f84f8f73cf6189e330818a674d3828871  Privacy.md
HASHES
)

case "${1:-}" in
  --verify-only) verify_runtime "$BASE/runtime"; exit 0 ;;
  "") ;;
  *) echo "Usage: $0 [--verify-only]" >&2; exit 2 ;;
esac

mkdir -p "$BASE/runtime"
cd "$BASE"
WORK="$(mktemp -d "$BASE/fetch-ort.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
if [[ ! -f "$PACKAGE.tgz" ]]; then
  curl --fail --location --retry 3 --proto '=https' --proto-redir '=https' \
    -o "$WORK/$PACKAGE.tgz" "https://github.com/microsoft/onnxruntime/releases/download/v$VERSION/$PACKAGE.tgz"
  (cd "$WORK" && echo "$ARCHIVE_SHA  $PACKAGE.tgz" | shasum -a 256 -c -)
  mv "$WORK/$PACKAGE.tgz" "$PACKAGE.tgz"
else
  echo "$ARCHIVE_SHA  $PACKAGE.tgz" | shasum -a 256 -c -
fi
tar -xzf "$PACKAGE.tgz" -C "$WORK" "./$PACKAGE"/{LICENSE,ThirdPartyNotices.txt,Privacy.md,lib/libonnxruntime.dylib}
mv "$WORK/$PACKAGE/lib/libonnxruntime.dylib" "$WORK/$PACKAGE/"
verify_runtime "$WORK/$PACKAGE"
for file in libonnxruntime.dylib LICENSE ThirdPartyNotices.txt Privacy.md; do
  mv "$WORK/$PACKAGE/$file" "$BASE/runtime/$file"
done
