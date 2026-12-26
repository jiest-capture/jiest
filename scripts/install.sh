#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED_DATA="${DERIVED_DATA:-$ROOT_DIR/.build/DerivedData}"
CONFIGURATION="${CONFIGURATION:-}"
APP_SRC="${APP_SRC:-}"
APP_DST="${APP_DST:-/Applications/Jiest.app}"
ENTITLEMENTS_FILE="${ENTITLEMENTS_FILE:-$ROOT_DIR/Config/Jiest.entitlements}"
DEFAULT_BUNDLE_ID="com.jiest.app"

# SIGN_IDENTITY modes:
#   "auto" (default) -> prefer valid Keychain codesigning identity if present, otherwise ad-hoc ("-")
#   "-"              -> force ad-hoc signing
#   "<Name or SHA1>" -> sign with explicit certificate identity
SIGN_IDENTITY="${SIGN_IDENTITY:-auto}"
SIGN_ONLY=0
SIGN_ONLY_TARGET=""
LAUNCH_AFTER_INSTALL=1
BUILD_FIRST=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --build               Run scripts/build.sh build before installing (defaults to Release unless --config/CONFIGURATION is set)
  --config <Debug|Release>
                        Select build configuration under \$DERIVED_DATA/Build/Products/<config>/Jiest.app
  --identity <id>       Code-signing identity name, SHA-1 fingerprint, or "-" for ad-hoc (default: auto)
  --adhoc               Force ad-hoc ("-") code signing
  --src <app_path>      Source .app bundle path (default: newest built Jiest.app in DerivedData)
  --dest <app_path>     Destination .app bundle path (default: $APP_DST)
  --entitlements <path> Entitlements plist path (default: $ENTITLEMENTS_FILE)
  --sign-only [path]    Sign and verify an existing .app bundle in place without installing or launching
  --no-launch           Do not launch the installed app after signing
  -h, --help            Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --build)
      BUILD_FIRST=1
      shift
      ;;
    --config)
      if [ $# -lt 2 ]; then
        echo "Error: --config requires an argument (Debug or Release)." >&2
        exit 2
      fi
      CONFIGURATION="$2"
      shift 2
      ;;
    --identity)
      if [ $# -lt 2 ]; then
        echo "Error: --identity requires an argument." >&2
        exit 2
      fi
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    --adhoc)
      SIGN_IDENTITY="-"
      shift
      ;;
    --src)
      if [ $# -lt 2 ]; then
        echo "Error: --src requires a path argument." >&2
        exit 2
      fi
      APP_SRC="$2"
      shift 2
      ;;
    --dest)
      if [ $# -lt 2 ]; then
        echo "Error: --dest requires a path argument." >&2
        exit 2
      fi
      APP_DST="$2"
      shift 2
      ;;
    --entitlements)
      if [ $# -lt 2 ]; then
        echo "Error: --entitlements requires a path argument." >&2
        exit 2
      fi
      ENTITLEMENTS_FILE="$2"
      shift 2
      ;;
    --sign-only)
      SIGN_ONLY=1
      if [ $# -ge 2 ] && [[ "$2" != --* ]]; then
        SIGN_ONLY_TARGET="$2"
        shift 2
      else
        shift
      fi
      ;;
    --no-launch)
      LAUNCH_AFTER_INSTALL=0
      shift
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

app_binary_mtime() {
  local app_path="$1"
  local probe=""
  if [ -f "$app_path/Contents/MacOS/Jiest.debug.dylib" ]; then
    probe="$app_path/Contents/MacOS/Jiest.debug.dylib"
  elif [ -f "$app_path/Contents/MacOS/Jiest" ]; then
    probe="$app_path/Contents/MacOS/Jiest"
  else
    printf '0'
    return
  fi
  stat -f "%m" "$probe" 2>/dev/null || printf '0'
}

app_binary_timestamp() {
  local app_path="$1"
  local probe=""
  if [ -f "$app_path/Contents/MacOS/Jiest.debug.dylib" ]; then
    probe="$app_path/Contents/MacOS/Jiest.debug.dylib"
  elif [ -f "$app_path/Contents/MacOS/Jiest" ]; then
    probe="$app_path/Contents/MacOS/Jiest"
  else
    printf 'unknown'
    return
  fi
  stat -f "%Sm" -t "%Y-%m-%d %H:%M:%S" "$probe" 2>/dev/null || printf 'unknown'
}

resolve_app_src() {
  if [ -n "$APP_SRC" ]; then
    printf '%s' "$APP_SRC"
    return
  fi

  if [ -n "$CONFIGURATION" ]; then
    printf '%s' "$DERIVED_DATA/Build/Products/$CONFIGURATION/Jiest.app"
    return
  fi

  local candidates=(
    "$DERIVED_DATA/Build/Products/Release/Jiest.app"
    "$DERIVED_DATA/Build/Products/Debug/Jiest.app"
    "$ROOT_DIR/.build/DerivedDataRelease/Build/Products/Release/Jiest.app"
  )

  local best_path=""
  local best_mtime=0
  local candidate mtime
  for candidate in "${candidates[@]}"; do
    if [ -d "$candidate" ]; then
      mtime="$(app_binary_mtime "$candidate")"
      if [ "$mtime" -gt "$best_mtime" ]; then
        best_mtime="$mtime"
        best_path="$candidate"
      fi
    fi
  done

  if [ -n "$best_path" ]; then
    printf '%s' "$best_path"
  else
    printf '%s' "$DERIVED_DATA/Build/Products/Release/Jiest.app"
  fi
}

resolve_sign_identity() {
  if [ "$SIGN_IDENTITY" != "auto" ]; then
    printf '%s' "$SIGN_IDENTITY"
    return
  fi

  if command -v security >/dev/null 2>&1; then
    local identities
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

    # Prefer dedicated local Jiest cert, then Developer ID Application, then Apple Development, then first valid identity.
    local matched=""
    for pattern in "Jiest" "Developer ID Application:" "Apple Development:"; do
      matched="$(printf '%s\n' "$identities" | awk -F'"' -v pat="$pattern" '$2 ~ pat { print $2; exit }')"
      if [ -n "$matched" ]; then
        printf '%s' "$matched"
        return
      fi
    done

    matched="$(printf '%s\n' "$identities" | awk -F'"' '/^[[:space:]]*[0-9]+\)/ && NF >= 2 { print $2; exit }')"
    if [ -n "$matched" ]; then
      printf '%s' "$matched"
      return
    fi
  fi

  printf '%s' "-"
}

read_bundle_identifier() {
  local app_path="$1"
  local info_plist="$app_path/Contents/Info.plist"
  local bundle_id=""

  if [ -f "$info_plist" ] && [ -x /usr/libexec/PlistBuddy ]; then
    bundle_id="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$info_plist" 2>/dev/null || true)"
  fi

  if [ -z "$bundle_id" ] || [[ "$bundle_id" == *'$('* ]]; then
    bundle_id="$DEFAULT_BUNDLE_ID"
  fi
  printf '%s' "$bundle_id"
}

sign_nested_code_if_present() {
  local app_path="$1"
  local identity="$2"
  local helper_entitlements="$ROOT_DIR/Config/JiestHelper.entitlements"
  local nested_dir

  for sub in MacOS Frameworks PlugIns XPCServices Helpers Library/LoginItems; do
    nested_dir="$app_path/Contents/$sub"
    if [ -d "$nested_dir" ]; then
      while IFS= read -r -d '' item; do
        if [[ "$item" == *.app ]]; then
          local nested_id
          nested_id="$(read_bundle_identifier "$item")"
          local nested_args=(
            --force
            --deep
            --sign "$identity"
            --identifier "$nested_id"
            --timestamp=none
          )
          if [[ "$(basename "$item")" == "JiestHelper.app" ]] && [ -f "$helper_entitlements" ]; then
            nested_args+=(--entitlements "$helper_entitlements")
          fi
          codesign "${nested_args[@]}" "$item"
        else
          codesign --force --sign "$identity" --timestamp=none "$item"
        fi
      done < <(find "$nested_dir" \( -name "*.dylib" -o -name "*.framework" -o -name "*.xpc" -o -name "*.app" -o -name "*.bundle" -o -name "jiest-ner" \) -print0 | sort -rz)
    fi
  done
}

sign_and_verify_app() {
  local target_app="$1"
  if [ ! -d "$target_app" ]; then
    echo "Error: Target app bundle not found at $target_app" >&2
    exit 1
  fi

  local resolved_identity
  resolved_identity="$(resolve_sign_identity)"
  local bundle_id
  bundle_id="$(read_bundle_identifier "$target_app")"

  echo "==> Clearing quarantine & extended attributes on $target_app..."
  xattr -cr "$target_app" 2>/dev/null || true

  if [ "$resolved_identity" = "-" ]; then
    echo "==> Signing $target_app (mode: ad-hoc '-', identifier: $bundle_id)..."
  else
    echo "==> Signing $target_app (identity: '$resolved_identity', identifier: $bundle_id)..."
  fi

  sign_nested_code_if_present "$target_app" "$resolved_identity"

  local sign_args=(
    --force
    --sign "$resolved_identity"
    --identifier "$bundle_id"
    --timestamp=none
  )

  if [ -f "$ENTITLEMENTS_FILE" ]; then
    echo "==> Applying entitlements from $ENTITLEMENTS_FILE..."
    sign_args+=(--entitlements "$ENTITLEMENTS_FILE")
  fi

  codesign "${sign_args[@]}" "$target_app"

  echo "==> Verifying signature at $target_app..."
  codesign --verify --deep --strict --verbose=2 "$target_app"

  local sig_summary
  sig_summary="$(codesign -dvv "$target_app" 2>&1 | grep -E '^(Identifier|Format|Signature|Authority|TeamIdentifier)=' || true)"
  if [ -n "$sig_summary" ]; then
    printf '%s\n' "$sig_summary" | sed 's/^/    /'
  fi
}

if [ "$BUILD_FIRST" -eq 1 ]; then
  BUILD_CONFIG="${CONFIGURATION:-Release}"
  echo "==> Building Jiest ($BUILD_CONFIG) before install..."
  CONFIGURATION="$BUILD_CONFIG" DERIVED_DATA="$DERIVED_DATA" "$ROOT_DIR/scripts/build.sh" build
  CONFIGURATION="$BUILD_CONFIG"
fi

APP_SRC="$(resolve_app_src)"

if [ "$SIGN_ONLY" -eq 1 ]; then
  TARGET="${SIGN_ONLY_TARGET:-$APP_SRC}"
  sign_and_verify_app "$TARGET"
  echo "==> Done! Signed and verified $TARGET."
  exit 0
fi

if [ ! -d "$APP_SRC" ]; then
  echo "Error: Built app bundle not found at $APP_SRC." >&2
  echo "Run 'CONFIGURATION=Release ./scripts/build.sh build' (or './scripts/install.sh --build') first." >&2
  exit 1
fi

echo "==> Source bundle: $APP_SRC (built $(app_binary_timestamp "$APP_SRC"))"

echo "==> Stopping running Jiest / JiestHelper instances (if any)..."
launchctl bootout "gui/$(id -u)/com.jiest.helper" 2>/dev/null || true
pkill -x "Jiest" 2>/dev/null || true
pkill -x "JiestHelper" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if ! pgrep -x "Jiest" >/dev/null 2>&1 && ! pgrep -x "JiestHelper" >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done

echo "==> Installing Jiest.app to $APP_DST..."
rm -rf "$APP_DST"
ditto "$APP_SRC" "$APP_DST"

sign_and_verify_app "$APP_DST"

if [ "$LAUNCH_AFTER_INSTALL" -eq 1 ]; then
  echo "==> Launching $APP_DST..."
  open "$APP_DST"
fi

echo "==> Done! Jiest is installed and signed at $APP_DST."
