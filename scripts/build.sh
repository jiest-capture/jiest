#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ACTION="${1:-build}"
if [[ "$ACTION" == test || "$ACTION" == all || "$ACTION" == benchmark ]]; then
  CONFIGURATION="${CONFIGURATION:-TestOptimized}"
else
  CONFIGURATION="${CONFIGURATION:-Debug}"
fi
DERIVED_DATA="${DERIVED_DATA:-$ROOT_DIR/.build/DerivedData}"
APP_PRODUCT="$DERIVED_DATA/Build/Products/$CONFIGURATION/Jiest.app"

ensure_xcode_developer_dir() {
  if [ -z "${DEVELOPER_DIR:-}" ]; then
    if ! xcodebuild -version >/dev/null 2>&1 && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
      export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
      echo "==> Using DEVELOPER_DIR=$DEVELOPER_DIR"
    fi
  fi
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [generate|build|test|benchmark|all|clean]

Environment variables:
  CONFIGURATION   Debug, TestOptimized or Release. Tests default to TestOptimized, builds to Debug.
  DERIVED_DATA    DerivedData directory (default: $ROOT_DIR/.build/DerivedData)

Output bundle:
  \$DERIVED_DATA/Build/Products/\$CONFIGURATION/Jiest.app
EOF
}

case "$ACTION" in
  -h|--help)
    usage
    exit 0
    ;;
  generate|build|test|benchmark|all|clean)
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac

echo "==> Generating Xcode project via XcodeGen..."
xcodegen generate --spec "$ROOT_DIR/project.yml"

case "$ACTION" in
  generate)
    echo "==> Project generated at $ROOT_DIR/Jiest.xcodeproj"
    ;;
  build)
    ensure_xcode_developer_dir
    echo "==> Building Jiest ($CONFIGURATION)..."
    xcodebuild \
      -project "$ROOT_DIR/Jiest.xcodeproj" \
      -scheme Jiest \
      -configuration "$CONFIGURATION" \
      -derivedDataPath "$DERIVED_DATA" \
      build
    echo "==> Built app bundle: $APP_PRODUCT"
    ;;
  test)
    ensure_xcode_developer_dir
    echo "==> Testing Jiest ($CONFIGURATION)..."
    xcodebuild \
      -project "$ROOT_DIR/Jiest.xcodeproj" \
      -scheme Jiest \
      -configuration "$CONFIGURATION" \
      -derivedDataPath "$DERIVED_DATA" \
      test
    ;;
  benchmark)
    ensure_xcode_developer_dir
    echo "==> Measuring scrolling capture ($CONFIGURATION)..."
    TEST_RUNNER_JIEST_SCROLL_PERF=1 xcodebuild \
      -project "$ROOT_DIR/Jiest.xcodeproj" \
      -scheme Jiest \
      -configuration "$CONFIGURATION" \
      -destination "platform=macOS,arch=$(uname -m)" \
      -derivedDataPath "$DERIVED_DATA/Benchmark-$CONFIGURATION" \
      -parallel-testing-enabled NO \
      -only-testing:JiestTests/ScrollingCaptureResponsivenessTests \
      -only-testing:JiestTests/ScrollingImageStitcherTests \
      ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES test
    ;;
  all)
    ensure_xcode_developer_dir
    echo "==> Building and testing Jiest ($CONFIGURATION)..."
    xcodebuild \
      -project "$ROOT_DIR/Jiest.xcodeproj" \
      -scheme Jiest \
      -configuration "$CONFIGURATION" \
      -derivedDataPath "$DERIVED_DATA" \
      build test
    echo "==> Built app bundle: $APP_PRODUCT"
    ;;
  clean)
    ensure_xcode_developer_dir
    echo "==> Cleaning build artifacts..."
    rm -rf "$DERIVED_DATA"
    xcodebuild \
      -project "$ROOT_DIR/Jiest.xcodeproj" \
      -scheme Jiest \
      -configuration "$CONFIGURATION" \
      -derivedDataPath "$DERIVED_DATA" \
      clean
    ;;
esac
