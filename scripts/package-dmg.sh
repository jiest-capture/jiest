#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Jiest"
CONFIGURATION="${CONFIGURATION:-Release}"
DERIVED_DATA="${DERIVED_DATA:-$ROOT_DIR/.build/DerivedDataRelease}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/.build/dist}"
VOLUME_NAME="${VOLUME_NAME:-$APP_NAME}"
ARCH="${ARCH:-all}"
DMG_VERSION="${DMG_VERSION:-}"
JIEST_HANLP_VARIANT="${JIEST_HANLP_VARIANT:-none}"

APP_PATH=""
OUTPUT_DMG=""
SIGN_IDENTITY="${SIGN_IDENTITY:-auto}"
SKIP_BUILD=0
CLEAN_BUILD=1
STRIP_DEBUG=1
SKIP_SIGN=0
APPLY_LAYOUT=1
NOTARIZE_PROFILE="${NOTARIZE_PROFILE:-}"

usage() {
  cat <<USAGE
Usage: $(basename "$0") [options]

Default behavior:
  1. Prompt once for a release version, then clean build for Apple Silicon and Intel (Release)
  2. Strip debug symbols (no debugging info / no dSYM)
  3. Sign and package each architecture into a compressed UDZO .dmg:
       $OUT_DIR/${APP_NAME}-<version>-arm64.dmg
       $OUT_DIR/${APP_NAME}-<version>-x86_64.dmg

Research builds:
  JIEST_HANLP_VARIANT=none    Exclude HanLP weights and ONNX Runtime (default)
  JIEST_HANLP_VARIANT=int8    Embed the local INT8 model for research/teaching
  JIEST_HANLP_VARIANT=fp32    Embed the local FP32 model for research/teaching

Options:
  --version <x.y.z>           Set the app, helper and DMG version without prompting (env: DMG_VERSION)
  --arch <target>             Target architecture: all (default: arm64 + x86_64),
                              arm64, x86_64 (aliases: x64, intel), or universal
  --app <path>                Use existing .app bundle (implies --skip-build)
  --output <path>             Output .dmg file path (single-target only)
  --out-dir <dir>             Output directory when --output is omitted (default: $OUT_DIR)
  --config <Debug|Release>    Build configuration (default: $CONFIGURATION)
  --volume-name <name>        Mounted DMG volume name (default: $VOLUME_NAME)
  --identity <id>             Code-signing identity, SHA-1, or "-" for ad-hoc (default: auto)
  --adhoc                     Force ad-hoc ("-") signing
  --no-clean                  Incremental build instead of clean build from scratch
  --with-debug                Keep debug symbols during compilation
  --skip-build                Skip xcodebuild and reuse built .app in DerivedData
  --skip-sign                 Skip code signing
  --no-finder-layout          Skip Finder icon/window layout via AppleScript
  --notarize-profile <name>   Submit DMG to xcrun notarytool using keychain profile and staple
  -h, --help                  Show this help message
USAGE
}

normalize_arch() {
  local raw="$1"
  case "$raw" in
    all|both)
      printf 'all'
      ;;
    arm64|apple-silicon|apple_silicon|m1)
      printf 'arm64'
      ;;
    x86_64|x64|intel|amd64)
      printf 'x86_64'
      ;;
    universal|fat)
      printf 'universal'
      ;;
    *)
      echo "Error: Unsupported --arch '$raw'. Expected: all, arm64, x86_64 (or x64/intel), universal." >&2
      exit 2
      ;;
  esac
}

ensure_xcode_developer_dir() {
  if [ -z "${DEVELOPER_DIR:-}" ]; then
    if ! xcodebuild -version >/dev/null 2>&1 && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
      export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
      echo "==> Using DEVELOPER_DIR=$DEVELOPER_DIR"
    fi
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      [ -n "${2:-}" ] || { echo "Error: --version requires a version such as 1.2.3." >&2; exit 2; }
      DMG_VERSION="$2"
      shift 2
      ;;
    --arch)
      [ $# -ge 2 ] || { echo "Error: --arch requires a target (all|arm64|x86_64|universal)." >&2; exit 2; }
      ARCH="$2"
      shift 2
      ;;
    --app)
      [ $# -ge 2 ] || { echo "Error: --app requires a path." >&2; exit 2; }
      APP_PATH="$2"
      SKIP_BUILD=1
      shift 2
      ;;
    --output)
      [ $# -ge 2 ] || { echo "Error: --output requires a path." >&2; exit 2; }
      OUTPUT_DMG="$2"
      shift 2
      ;;
    --out-dir)
      [ $# -ge 2 ] || { echo "Error: --out-dir requires a directory." >&2; exit 2; }
      OUT_DIR="$2"
      shift 2
      ;;
    --config)
      [ $# -ge 2 ] || { echo "Error: --config requires an argument." >&2; exit 2; }
      CONFIGURATION="$2"
      shift 2
      ;;
    --volume-name)
      [ $# -ge 2 ] || { echo "Error: --volume-name requires a name." >&2; exit 2; }
      VOLUME_NAME="$2"
      shift 2
      ;;
    --identity)
      [ $# -ge 2 ] || { echo "Error: --identity requires an argument." >&2; exit 2; }
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    --adhoc)
      SIGN_IDENTITY="-"
      shift
      ;;
    --no-clean)
      CLEAN_BUILD=0
      shift
      ;;
    --with-debug)
      STRIP_DEBUG=0
      shift
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --skip-sign)
      SKIP_SIGN=1
      shift
      ;;
    --no-finder-layout)
      APPLY_LAYOUT=0
      shift
      ;;
    --notarize-profile)
      [ $# -ge 2 ] || { echo "Error: --notarize-profile requires a profile name." >&2; exit 2; }
      NOTARIZE_PROFILE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown argument '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

ARCH="$(normalize_arch "$ARCH")"

case "$JIEST_HANLP_VARIANT" in
  none) ;;
  int8|fp32)
    echo "HanLP $JIEST_HANLP_VARIANT 权重仅供研究或教学。商业分发前需另行取得授权。" >&2
    ;;
  *) echo "Error: JIEST_HANLP_VARIANT must be none, int8 or fp32." >&2; exit 2 ;;
esac

command -v hdiutil >/dev/null 2>&1 || { echo "Error: hdiutil not found (macOS required)." >&2; exit 1; }

TARGET_ARCHS=()
if [ -n "$APP_PATH" ]; then
  TARGET_ARCHS=("custom")
else
  case "$ARCH" in
    all)
      TARGET_ARCHS=("arm64" "x86_64")
      ;;
    arm64|x86_64|universal)
      TARGET_ARCHS=("$ARCH")
      ;;
  esac
fi

if [ "${#TARGET_ARCHS[@]}" -gt 1 ] && [ -n "$OUTPUT_DMG" ]; then
  echo "Error: --output cannot be used when packaging multiple architectures (--arch all)." >&2
  echo "Use --out-dir <dir> instead, or pass --arch arm64 / --arch x86_64 / --arch universal." >&2
  exit 2
fi

version_pattern='^[0-9]+\.[0-9]+\.[0-9]+$'
if [ -n "$DMG_VERSION" ] && ! [[ "$DMG_VERSION" =~ $version_pattern ]]; then
  echo "Error: Invalid version '$DMG_VERSION'. Expected x.y.z, e.g. 1.2.3." >&2
  exit 2
fi
while [ -z "$DMG_VERSION" ]; do
  printf '请输入本次打包版本号（例如 1.2.3）：' >&2
  if ! read -r DMG_VERSION && [ -z "$DMG_VERSION" ]; then
    echo "No version supplied. Use --version x.y.z or DMG_VERSION for unattended builds." >&2
    exit 2
  fi
  if ! [[ "$DMG_VERSION" =~ $version_pattern ]]; then
    echo "版本号格式错误，请输入三段数字，例如 1.2.3。" >&2
    DMG_VERSION=""
  fi
done
echo "==> Packaging $APP_NAME $DMG_VERSION"

CURRENT_WORK_DIR=""
CURRENT_MOUNT_DEV=""
CURRENT_MOUNT_POINT=""

cleanup_current_work() {
  if [ -n "$CURRENT_MOUNT_DEV" ]; then
    hdiutil detach "$CURRENT_MOUNT_DEV" -quiet 2>/dev/null || hdiutil detach "$CURRENT_MOUNT_DEV" -force -quiet 2>/dev/null || true
  elif [ -n "$CURRENT_MOUNT_POINT" ] && [ -d "$CURRENT_MOUNT_POINT" ]; then
    hdiutil detach "$CURRENT_MOUNT_POINT" -quiet 2>/dev/null || hdiutil detach "$CURRENT_MOUNT_POINT" -force -quiet 2>/dev/null || true
  fi
  if [ -n "$CURRENT_WORK_DIR" ] && [ -d "$CURRENT_WORK_DIR" ]; then
    rm -rf "$CURRENT_WORK_DIR"
  fi
  CURRENT_WORK_DIR=""
  CURRENT_MOUNT_DEV=""
  CURRENT_MOUNT_POINT=""
}
trap cleanup_current_work EXIT

detect_bundle_arch_label() {
  local app_bundle="$1"
  local bin_path="$app_bundle/Contents/MacOS/$APP_NAME"
  if [ ! -f "$bin_path" ] || ! command -v lipo >/dev/null 2>&1; then
    printf ''
    return
  fi
  local archs
  archs="$(lipo -archs "$bin_path" 2>/dev/null || true)"
  case "$archs" in
    "arm64")
      printf 'arm64'
      ;;
    "x86_64")
      printf 'x86_64'
      ;;
    *"arm64"*"x86_64"*|*"x86_64"*"arm64"*)
      printf 'universal'
      ;;
    *)
      printf ''
      ;;
  esac
}

verify_bundle_archs() {
  local app_bundle="$1"
  local target_arch="$2"
  local expected=""
  case "$target_arch" in
    arm64) expected="arm64" ;;
    x86_64) expected="x86_64" ;;
    universal) expected="universal" ;;
    *) return 0 ;;
  esac

  local binaries=("$app_bundle/Contents/MacOS/$APP_NAME")
  if [ "$JIEST_HANLP_VARIANT" != none ]; then
    binaries+=("$app_bundle/Contents/Frameworks/libonnxruntime.dylib")
    binaries+=("$app_bundle/Contents/Helpers/jiest-ner")
  fi
  local helper_bin="$app_bundle/Contents/Helpers/JiestHelper.app/Contents/MacOS/JiestHelper"
  if [ -f "$helper_bin" ]; then
    binaries+=("$helper_bin")
  fi

  local bin actual
  for bin in "${binaries[@]}"; do
    actual="$(lipo -archs "$bin" 2>/dev/null || true)"
    if [ "$expected" = "universal" ]; then
      if [[ "$actual" != *arm64* ]] || [[ "$actual" != *x86_64* ]]; then
        echo "Error: Expected universal (arm64 + x86_64) binary at '$bin', got '$actual'." >&2
        exit 1
      fi
    elif [ "$actual" != "$expected" ]; then
      echo "Error: Expected '$expected' binary at '$bin', got '$actual'." >&2
      exit 1
    fi
  done
}

build_for_arch() {
  local target_arch="$1"
  local arch_derived_data="$2"
  local xcode_archs=""

  case "$target_arch" in
    arm64) xcode_archs="arm64" ;;
    x86_64) xcode_archs="x86_64" ;;
    universal) xcode_archs="arm64 x86_64" ;;
    *)
      echo "Error: Cannot build unknown arch '$target_arch'." >&2
      exit 1
      ;;
  esac

  local build_args=(
    -project "$ROOT_DIR/Jiest.xcodeproj"
    -scheme "$APP_NAME"
    -configuration "$CONFIGURATION"
    -derivedDataPath "$arch_derived_data"
    "ARCHS=$xcode_archs"
    "MARKETING_VERSION=$DMG_VERSION"
    "JIEST_HANLP_VARIANT=$JIEST_HANLP_VARIANT"
    ONLY_ACTIVE_ARCH=NO
  )

  if [ "$STRIP_DEBUG" -eq 1 ]; then
    build_args+=(
      GCC_GENERATE_DEBUGGING_SYMBOLS=NO
      COPY_PHASE_STRIP=YES
      STRIP_INSTALLED_PRODUCT=YES
      DEPLOYMENT_POSTPROCESSING=YES
      ENABLE_TESTABILITY=NO
    )
  fi

  if [ "$CLEAN_BUILD" -eq 1 ]; then
    echo "==> Clean building ${APP_NAME} (${CONFIGURATION}, arch=${target_arch}, strip_debug=${STRIP_DEBUG})..."
    build_args+=(clean build)
  else
    echo "==> Building ${APP_NAME} (${CONFIGURATION}, arch=${target_arch}, strip_debug=${STRIP_DEBUG})..."
    build_args+=(build)
  fi

  xcodebuild "${build_args[@]}"
}

set_staged_version() {
  local bundle="$1" plist="$1/Contents/Info.plist"
  local actual
  actual="$(plutil -extract CFBundleShortVersionString raw "$plist")"
  if [ "$actual" != "$DMG_VERSION" ]; then
    if [ "$SKIP_BUILD" -eq 0 ]; then
      echo "Error: $bundle was built as $actual, expected $DMG_VERSION." >&2
      exit 1
    fi
    if [ "$SKIP_SIGN" -eq 1 ] && codesign -d "$bundle" 2>/dev/null; then
      echo "Error: Changing signed bundle $bundle from $actual to $DMG_VERSION requires re-signing. Remove --skip-sign." >&2
      exit 2
    fi
    plutil -replace CFBundleShortVersionString -string "$DMG_VERSION" "$plist"
  fi
}

SUMMARY_LINES=()

package_single_target() {
  local target_arch="$1"
  local arch_derived_data="${DERIVED_DATA}-${target_arch}"
  local current_app_path="$APP_PATH"
  local current_output_dmg="$OUTPUT_DMG"

  if [ "$SKIP_BUILD" -eq 0 ]; then
    build_for_arch "$target_arch" "$arch_derived_data"
  fi

  if [ -z "$current_app_path" ]; then
    current_app_path="$arch_derived_data/Build/Products/$CONFIGURATION/${APP_NAME}.app"
  fi

  if [ ! -d "$current_app_path" ]; then
    echo "Error: App bundle not found at '$current_app_path'." >&2
    exit 1
  fi

  "$ROOT_DIR/scripts/hanlp/package-model.sh" --verify-bundle "$current_app_path" "$JIEST_HANLP_VARIANT"
  local arch_suffix="$target_arch"
  if [ "$target_arch" = "custom" ]; then
    arch_suffix="$(detect_bundle_arch_label "$current_app_path")"
  fi
  verify_bundle_archs "$current_app_path" "$arch_suffix"

  if [ -z "$current_output_dmg" ]; then
    mkdir -p "$OUT_DIR"
    if [ -n "$arch_suffix" ]; then
      current_output_dmg="$OUT_DIR/${APP_NAME}-${DMG_VERSION}-${arch_suffix}.dmg"
    else
      current_output_dmg="$OUT_DIR/${APP_NAME}-${DMG_VERSION}.dmg"
    fi
  else
    mkdir -p "$(dirname "$current_output_dmg")"
  fi

  # Prepare staging directory
  CURRENT_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${APP_NAME}-dmg.XXXXXX")"
  local staging_dir="$CURRENT_WORK_DIR/staging"
  local rw_dmg="$CURRENT_WORK_DIR/${APP_NAME}-rw.dmg"

  mkdir -p "$staging_dir"
  local staged_app="$staging_dir/${APP_NAME}.app"
  echo "==> Staging ${APP_NAME}.app (${arch_suffix:-custom})..."
  ditto "$current_app_path" "$staged_app"
  # A reused app may already be installed. Only edit the staging copy before signing.
  set_staged_version "$staged_app"
  local staged_helper="$staged_app/Contents/Helpers/JiestHelper.app"
  if [ -d "$staged_helper" ]; then
    set_staged_version "$staged_helper"
  fi
  ln -s /Applications "$staging_dir/Applications"

  # Sign staged app using scripts/install.sh (keeps signing logic consistent)
  if [ "$SKIP_SIGN" -eq 0 ]; then
    echo "==> Signing staged ${APP_NAME}.app (identity: ${SIGN_IDENTITY})..."
    SIGN_IDENTITY="$SIGN_IDENTITY" "$ROOT_DIR/scripts/install.sh" --sign-only "$staged_app"
  fi

  # Create temporary read-write DMG
  local app_kb dmg_size_mb
  app_kb="$(du -sk "$staging_dir" | awk '{print $1}')"
  dmg_size_mb="$(( (app_kb / 1024) + 32 ))"
  echo "==> Creating temporary read-write DMG (${dmg_size_mb}MB)..."
  hdiutil create \
    -srcfolder "$staging_dir" \
    -volname "$VOLUME_NAME" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -size "${dmg_size_mb}m" \
    "$rw_dmg" >/dev/null

  # Mount and apply optional Finder layout
  if [ "$APPLY_LAYOUT" -eq 1 ] && command -v osascript >/dev/null 2>&1; then
    echo "==> Mounting DMG to configure Finder layout..."
    local attach_out
    attach_out="$(hdiutil attach -readwrite -noverify -noautoopen "$rw_dmg")"
    CURRENT_MOUNT_DEV="$(printf '%s\n' "$attach_out" | awk '/^\/dev\// {print $1; exit}')"
    CURRENT_MOUNT_POINT="$(printf '%s\n' "$attach_out" | awk -F'\t' 'NF >= 3 && $3 != "" {print $3; exit}')"

    if [ -n "$CURRENT_MOUNT_POINT" ]; then
      local vol_basename
      vol_basename="$(basename "$CURRENT_MOUNT_POINT")"
      osascript <<APPLESCRIPT >/dev/null 2>&1 || echo "Warning: Finder layout skipped (GUI session unavailable)."
tell application "Finder"
  tell disk "${vol_basename}"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 740, 460}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 96
    set position of item "${APP_NAME}.app" of container window to {150, 170}
    set position of item "Applications" of container window to {390, 170}
    close
    open
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT
      sync
      hdiutil detach "$CURRENT_MOUNT_DEV" -quiet || { sleep 2; hdiutil detach "$CURRENT_MOUNT_DEV" -force -quiet; }
      CURRENT_MOUNT_DEV=""
      CURRENT_MOUNT_POINT=""
    fi
  fi

  # Convert to compressed read-only UDZO DMG
  rm -f "$current_output_dmg"
  echo "==> Compressing final DMG to $current_output_dmg..."
  hdiutil convert "$rw_dmg" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -o "$current_output_dmg" >/dev/null

  cleanup_current_work

  # Sign final DMG if using a non-ad-hoc certificate
  if [ "$SKIP_SIGN" -eq 0 ] && [ "$SIGN_IDENTITY" != "-" ]; then
    local resolved_id="$SIGN_IDENTITY"
    if [ "$resolved_id" = "auto" ]; then
      resolved_id="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}')"
    fi
    if [ -n "$resolved_id" ] && [ "$resolved_id" != "-" ]; then
      echo "==> Signing DMG with '${resolved_id}'..."
      codesign --force --sign "$resolved_id" --timestamp "$current_output_dmg"
      codesign --verify --verbose=2 "$current_output_dmg"
    fi
  fi

  # Optional notarization + stapling
  if [ -n "$NOTARIZE_PROFILE" ]; then
    echo "==> Submitting DMG for notarization (profile: ${NOTARIZE_PROFILE})..."
    xcrun notarytool submit "$current_output_dmg" --keychain-profile "$NOTARIZE_PROFILE" --wait
    echo "==> Stapling notarization ticket..."
    xcrun stapler staple "$current_output_dmg"
  fi

  local dmg_size dmg_sha256
  dmg_size="$(du -h "$current_output_dmg" | awk '{print $1}')"
  dmg_sha256="$(shasum -a 256 "$current_output_dmg" | awk '{print $1}')"

  SUMMARY_LINES+=("    [${arch_suffix:-custom}] $current_output_dmg ($dmg_size)  SHA256: $dmg_sha256")
}

# 1. Generate Xcode project once up front when building
if [ "$SKIP_BUILD" -eq 0 ]; then
  ensure_xcode_developer_dir
  echo "==> Generating Xcode project via XcodeGen..."
  xcodegen generate --spec "$ROOT_DIR/project.yml"
fi

# 2. Build and package each target architecture
for target in "${TARGET_ARCHS[@]}"; do
  package_single_target "$target"
done

echo ""
echo "==> DMG ready:"
for line in "${SUMMARY_LINES[@]}"; do
  printf '%s\n' "$line"
done
