#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Jiest"
CONFIGURATION="${CONFIGURATION:-Release}"
DERIVED_DATA="${DERIVED_DATA:-$ROOT_DIR/.build/DerivedDataRelease}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/.build/dist}"
VOLUME_NAME="${VOLUME_NAME:-$APP_NAME}"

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
  1. Clean build from scratch (xcodegen + xcodebuild clean build, Release)
  2. Strip debug symbols (no debugging info / no dSYM)
  3. Sign and package into compressed UDZO .dmg

Options:
  --app <path>                Use existing .app bundle (implies --skip-build)
  --output <path>             Output .dmg file path (default: $OUT_DIR/${APP_NAME}-<version>.dmg)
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

while [ $# -gt 0 ]; do
  case "$1" in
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

command -v hdiutil >/dev/null 2>&1 || { echo "Error: hdiutil not found (macOS required)." >&2; exit 1; }

# 1. Clean build from scratch without debug symbols (unless skipped)
if [ "$SKIP_BUILD" -eq 0 ]; then
  echo "==> Generating Xcode project via XcodeGen..."
  xcodegen generate --spec "$ROOT_DIR/project.yml"

  BUILD_ARGS=(
    -project "$ROOT_DIR/Jiest.xcodeproj"
    -scheme "$APP_NAME"
    -configuration "$CONFIGURATION"
    -derivedDataPath "$DERIVED_DATA"
  )

  if [ "$STRIP_DEBUG" -eq 1 ]; then
    BUILD_ARGS+=(
      GCC_GENERATE_DEBUGGING_SYMBOLS=NO
      COPY_PHASE_STRIP=YES
      STRIP_INSTALLED_PRODUCT=YES
      DEPLOYMENT_POSTPROCESSING=YES
      ENABLE_TESTABILITY=NO
    )
  fi

  if [ "$CLEAN_BUILD" -eq 1 ]; then
    echo "==> Clean building ${APP_NAME} (${CONFIGURATION}, strip_debug=${STRIP_DEBUG})..."
    BUILD_ARGS+=(clean build)
  else
    echo "==> Building ${APP_NAME} (${CONFIGURATION}, strip_debug=${STRIP_DEBUG})..."
    BUILD_ARGS+=(build)
  fi

  xcodebuild "${BUILD_ARGS[@]}"
fi

if [ -z "$APP_PATH" ]; then
  APP_PATH="$DERIVED_DATA/Build/Products/$CONFIGURATION/${APP_NAME}.app"
fi

if [ ! -d "$APP_PATH" ]; then
  echo "Error: App bundle not found at '$APP_PATH'." >&2
  exit 1
fi

# 2. Read version from Info.plist
INFO_PLIST="$APP_PATH/Contents/Info.plist"
VERSION=""
if [ -f "$INFO_PLIST" ]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST" 2>/dev/null || true)"
fi
VERSION="${VERSION:-0.0.0}"

if [ -z "$OUTPUT_DMG" ]; then
  mkdir -p "$OUT_DIR"
  OUTPUT_DMG="$OUT_DIR/${APP_NAME}-${VERSION}.dmg"
else
  mkdir -p "$(dirname "$OUTPUT_DMG")"
fi

# 3. Prepare staging directory with cleanup trap
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${APP_NAME}-dmg.XXXXXX")"
STAGING_DIR="$WORK_DIR/staging"
RW_DMG="$WORK_DIR/${APP_NAME}-rw.dmg"
MOUNT_POINT=""
MOUNT_DEV=""

cleanup() {
  if [ -n "$MOUNT_DEV" ]; then
    hdiutil detach "$MOUNT_DEV" -quiet 2>/dev/null || hdiutil detach "$MOUNT_DEV" -force -quiet 2>/dev/null || true
  elif [ -n "$MOUNT_POINT" ] && [ -d "$MOUNT_POINT" ]; then
    hdiutil detach "$MOUNT_POINT" -quiet 2>/dev/null || hdiutil detach "$MOUNT_POINT" -force -quiet 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$STAGING_DIR"
STAGED_APP="$STAGING_DIR/${APP_NAME}.app"
echo "==> Staging ${APP_NAME}.app..."
ditto "$APP_PATH" "$STAGED_APP"
ln -s /Applications "$STAGING_DIR/Applications"

# 4. Sign staged app using scripts/install.sh (keeps signing logic consistent)
if [ "$SKIP_SIGN" -eq 0 ]; then
  echo "==> Signing staged ${APP_NAME}.app (identity: ${SIGN_IDENTITY})..."
  SIGN_IDENTITY="$SIGN_IDENTITY" "$ROOT_DIR/scripts/install.sh" --sign-only "$STAGED_APP"
fi

# 5. Create temporary read-write DMG
APP_KB="$(du -sk "$STAGING_DIR" | awk '{print $1}')"
DMG_SIZE_MB="$(( (APP_KB / 1024) + 32 ))"
echo "==> Creating temporary read-write DMG (${DMG_SIZE_MB}MB)..."
hdiutil create \
  -srcfolder "$STAGING_DIR" \
  -volname "$VOLUME_NAME" \
  -fs HFS+ \
  -fsargs "-c c=64,a=16,e=16" \
  -format UDRW \
  -size "${DMG_SIZE_MB}m" \
  "$RW_DMG" >/dev/null

# 6. Mount and apply optional Finder layout
if [ "$APPLY_LAYOUT" -eq 1 ] && command -v osascript >/dev/null 2>&1; then
  echo "==> Mounting DMG to configure Finder layout..."
  ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG")"
  MOUNT_DEV="$(printf '%s\n' "$ATTACH_OUT" | awk '/^\/dev\// {print $1; exit}')"
  MOUNT_POINT="$(printf '%s\n' "$ATTACH_OUT" | awk -F'\t' 'NF >= 3 && $3 != "" {print $3; exit}')"

  if [ -n "$MOUNT_POINT" ]; then
    VOL_BASENAME="$(basename "$MOUNT_POINT")"
    osascript <<APPLESCRIPT >/dev/null 2>&1 || echo "Warning: Finder layout skipped (GUI session unavailable)."
tell application "Finder"
  tell disk "${VOL_BASENAME}"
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
    hdiutil detach "$MOUNT_DEV" -quiet || { sleep 2; hdiutil detach "$MOUNT_DEV" -force -quiet; }
    MOUNT_DEV=""
    MOUNT_POINT=""
  fi
fi

# 7. Convert to compressed read-only UDZO DMG
rm -f "$OUTPUT_DMG"
echo "==> Compressing final DMG to $OUTPUT_DMG..."
hdiutil convert "$RW_DMG" \
  -format UDZO \
  -imagekey zlib-level=9 \
  -o "$OUTPUT_DMG" >/dev/null

# 8. Sign final DMG if using a non-ad-hoc certificate
if [ "$SKIP_SIGN" -eq 0 ] && [ "$SIGN_IDENTITY" != "-" ]; then
  RESOLVED_ID="$SIGN_IDENTITY"
  if [ "$RESOLVED_ID" = "auto" ]; then
    RESOLVED_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}')"
  fi
  if [ -n "$RESOLVED_ID" ] && [ "$RESOLVED_ID" != "-" ]; then
    echo "==> Signing DMG with '${RESOLVED_ID}'..."
    codesign --force --sign "$RESOLVED_ID" --timestamp "$OUTPUT_DMG"
    codesign --verify --verbose=2 "$OUTPUT_DMG"
  fi
fi

# 9. Optional notarization + stapling
if [ -n "$NOTARIZE_PROFILE" ]; then
  echo "==> Submitting DMG for notarization (profile: ${NOTARIZE_PROFILE})..."
  xcrun notarytool submit "$OUTPUT_DMG" --keychain-profile "$NOTARIZE_PROFILE" --wait
  echo "==> Stapling notarization ticket..."
  xcrun stapler staple "$OUTPUT_DMG"
fi

DMG_SIZE="$(du -h "$OUTPUT_DMG" | awk '{print $1}')"
DMG_SHA256="$(shasum -a 256 "$OUTPUT_DMG" | awk '{print $1}')"

echo ""
echo "==> DMG ready:"
echo "    Path:   $OUTPUT_DMG"
echo "    Size:   $DMG_SIZE"
echo "    SHA256: $DMG_SHA256"
