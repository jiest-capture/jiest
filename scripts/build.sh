#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ACTION="${1:-build}"
CONFIGURATION="${CONFIGURATION:-Debug}"
DERIVED_DATA="${DERIVED_DATA:-$ROOT_DIR/.build/DerivedData}"

echo "==> Generating Xcode project via XcodeGen..."
xcodegen generate --spec "$ROOT_DIR/project.yml"

case "$ACTION" in
  generate)
    echo "==> Project generated at $ROOT_DIR/Jiest.xcodeproj"
    ;;
  build)
    echo "==> Building Jiest ($CONFIGURATION)..."
    xcodebuild \
      -project "$ROOT_DIR/Jiest.xcodeproj" \
      -scheme Jiest \
      -configuration "$CONFIGURATION" \
      -derivedDataPath "$DERIVED_DATA" \
      build
    ;;
  test)
    echo "==> Testing Jiest ($CONFIGURATION)..."
    xcodebuild \
      -project "$ROOT_DIR/Jiest.xcodeproj" \
      -scheme Jiest \
      -configuration "$CONFIGURATION" \
      -derivedDataPath "$DERIVED_DATA" \
      test
    ;;
  all)
    echo "==> Building and testing Jiest ($CONFIGURATION)..."
    xcodebuild \
      -project "$ROOT_DIR/Jiest.xcodeproj" \
      -scheme Jiest \
      -configuration "$CONFIGURATION" \
      -derivedDataPath "$DERIVED_DATA" \
      build test
    ;;
  clean)
    echo "==> Cleaning build artifacts..."
    rm -rf "$DERIVED_DATA"
    xcodebuild \
      -project "$ROOT_DIR/Jiest.xcodeproj" \
      -scheme Jiest \
      -configuration "$CONFIGURATION" \
      clean
    ;;
  *)
    echo "Usage: $0 [generate|build|test|all|clean]" >&2
    exit 2
    ;;
esac
