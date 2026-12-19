#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PRODUCT_NAME="${PRODUCT_NAME:-Swooshy}"
BUILD_CONFIGURATION="${BUILD_CONFIGURATION:-release}"
DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist}"
APP_NAME="${APP_NAME:-$PRODUCT_NAME.app}"
APP_DIR="$DIST_DIR/$APP_NAME"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
RESOURCE_BUNDLE_NAME=""
ZIP_NAME="${ZIP_NAME:-${PRODUCT_NAME}-macOS.zip}"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
APP_VERSION="${APP_VERSION:-0.1.0}"
APP_BUILD_VERSION="${APP_BUILD_VERSION:-${APP_VERSION%%[-+]*}}"
if [[ ! "$APP_BUILD_VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  echo "[package] ERROR: invalid APP_BUILD_VERSION '$APP_BUILD_VERSION' (expected numeric [0-9]+(.[0-9]+){0,2})" >&2
  exit 1
fi
BUNDLE_ID="${BUNDLE_ID:-com.xiamiyu123.swooshy}"
APP_ICON_SOURCE_PATH="${APP_ICON_SOURCE_PATH:-$ROOT_DIR/artwork/app-icon/source.png}"
APP_ICON_PATH_CUSTOM="${APP_ICON_PATH:+1}"
APP_ICON_PATH="${APP_ICON_PATH:-$ROOT_DIR/artwork/app-icon/AppIcon.icns}"
APP_ICON_BUILD_SCRIPT="${APP_ICON_BUILD_SCRIPT:-$ROOT_DIR/scripts/build-app-icon.sh}"
REQUIRE_APP_ICON="${REQUIRE_APP_ICON:-1}"

if [[ -z "$APP_NAME" || "$APP_NAME" == "." || "$APP_NAME" == ".." || "$APP_NAME" == *"/"* ]]; then
  echo "[package] ERROR: invalid APP_NAME '$APP_NAME'" >&2
  exit 1
fi

if [[ -z "$ZIP_NAME" || "$ZIP_NAME" == "." || "$ZIP_NAME" == ".." || "$ZIP_NAME" == *"/"* ]]; then
  echo "[package] ERROR: invalid ZIP_NAME '$ZIP_NAME'" >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "[package] ERROR: python3 is required to generate Info.plist" >&2
  exit 1
fi

SWIFT_BUILD_ARCHS="${SWIFT_BUILD_ARCHS:-}"
ARCH_ARGS=()
if [[ -n "$SWIFT_BUILD_ARCHS" ]]; then
  read -r -a REQUESTED_ARCHS <<< "$SWIFT_BUILD_ARCHS"
  for arch in ${REQUESTED_ARCHS[@]+"${REQUESTED_ARCHS[@]}"}; do
    ARCH_ARGS+=(--arch "$arch")
  done
fi

echo "[package] Building $PRODUCT_NAME ($BUILD_CONFIGURATION${SWIFT_BUILD_ARCHS:+, archs: $SWIFT_BUILD_ARCHS})"
swift build -c "$BUILD_CONFIGURATION" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --product "$PRODUCT_NAME"

BIN_DIR="$(swift build -c "$BUILD_CONFIGURATION" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)"
EXECUTABLE_PATH="$BIN_DIR/$PRODUCT_NAME"

if [[ ! -x "$EXECUTABLE_PATH" ]]; then
  echo "[package] ERROR: executable not found at $EXECUTABLE_PATH" >&2
  exit 1
fi

RESOURCE_BUNDLE_PATH="$BIN_DIR/${PRODUCT_NAME}_${PRODUCT_NAME}.bundle"
if [[ ! -d "$RESOURCE_BUNDLE_PATH" ]]; then
  echo "[package] ERROR: expected resource bundle not found at $RESOURCE_BUNDLE_PATH" >&2
  exit 1
fi
RESOURCE_BUNDLE_NAME="$(basename "$RESOURCE_BUNDLE_PATH")"

echo "[package] Creating app bundle at $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$EXECUTABLE_PATH" "$MACOS_DIR/$PRODUCT_NAME"
chmod +x "$MACOS_DIR/$PRODUCT_NAME"

cp -R "$RESOURCE_BUNDLE_PATH" "$RESOURCES_DIR/"

APP_ICON_FILE_NAME=""
if [[ -f "$APP_ICON_SOURCE_PATH" && -z "$APP_ICON_PATH_CUSTOM" ]]; then
  if [[ -x "$APP_ICON_BUILD_SCRIPT" ]]; then
    APP_ICON_FILE_NAME="AppIcon.icns"
    echo "[package] Building app icon directly into $RESOURCES_DIR/$APP_ICON_FILE_NAME"
    "$APP_ICON_BUILD_SCRIPT" "$APP_ICON_SOURCE_PATH" "$RESOURCES_DIR/$APP_ICON_FILE_NAME"
  elif [[ -f "$APP_ICON_PATH" ]]; then
    APP_ICON_FILE_NAME="$(basename "$APP_ICON_PATH")"
    cp "$APP_ICON_PATH" "$RESOURCES_DIR/$APP_ICON_FILE_NAME"
  elif [[ "$REQUIRE_APP_ICON" == "1" ]]; then
    echo "[package] ERROR: app icon build script is not executable at $APP_ICON_BUILD_SCRIPT" >&2
    exit 1
  else
    echo "[package] WARN: app icon build script is not executable at $APP_ICON_BUILD_SCRIPT" >&2
  fi
elif [[ -f "$APP_ICON_PATH" ]]; then
  APP_ICON_FILE_NAME="$(basename "$APP_ICON_PATH")"
  cp "$APP_ICON_PATH" "$RESOURCES_DIR/$APP_ICON_FILE_NAME"
elif [[ -f "$APP_ICON_SOURCE_PATH" && -x "$APP_ICON_BUILD_SCRIPT" ]]; then
  APP_ICON_FILE_NAME="$(basename "$APP_ICON_PATH")"
  echo "[package] Building app icon from $APP_ICON_SOURCE_PATH"
  "$APP_ICON_BUILD_SCRIPT" "$APP_ICON_SOURCE_PATH" "$APP_ICON_PATH"
  cp "$APP_ICON_PATH" "$RESOURCES_DIR/$APP_ICON_FILE_NAME"
elif [[ "$REQUIRE_APP_ICON" == "1" ]]; then
  echo "[package] ERROR: app icon missing. Expected $APP_ICON_PATH" >&2
  echo "[package] ERROR: provide APP_ICON_PATH or APP_ICON_SOURCE_PATH for icon generation" >&2
  exit 1
else
  echo "[package] WARN: app icon missing, packaging without CFBundleIconFile" >&2
fi

INFO_PLIST_PATH="$CONTENTS_DIR/Info.plist"
PLIST_PRODUCT_NAME="$PRODUCT_NAME" \
PLIST_BUNDLE_ID="$BUNDLE_ID" \
PLIST_APP_VERSION="$APP_VERSION" \
PLIST_APP_BUILD_VERSION="$APP_BUILD_VERSION" \
PLIST_ICON_FILE="${APP_ICON_FILE_NAME%.icns}" \
PLIST_OUTPUT_PATH="$INFO_PLIST_PATH" \
python3 - <<'PY'
import os, plistlib

info = {
    "CFBundleDevelopmentRegion": "en",
    "CFBundleExecutable": os.environ["PLIST_PRODUCT_NAME"],
    "CFBundleIdentifier": os.environ["PLIST_BUNDLE_ID"],
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleLocalizations": ["en", "zh-Hans"],
    "CFBundleName": os.environ["PLIST_PRODUCT_NAME"],
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": os.environ["PLIST_APP_VERSION"],
    "CFBundleVersion": os.environ["PLIST_APP_BUILD_VERSION"],
    "LSMinimumSystemVersion": "14.0",
    "LSUIElement": True,
    "NSHighResolutionCapable": True,
}
icon_file = os.environ.get("PLIST_ICON_FILE", "")
if icon_file:
    info["CFBundleIconFile"] = icon_file

with open(os.environ["PLIST_OUTPUT_PATH"], "wb") as f:
    plistlib.dump(info, f, sort_keys=True)
PY

if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$INFO_PLIST_PATH" >/dev/null
fi

if [[ "${SKIP_CODESIGN:-0}" != "1" ]] && command -v codesign >/dev/null 2>&1; then
  echo "[package] Applying ad-hoc code signature"
  codesign --force --deep --sign - "$APP_DIR"
fi

echo "[package] Creating zip artifact at $ZIP_PATH"
mkdir -p "$(dirname "$ZIP_PATH")"
rm -f "$ZIP_PATH"
(
  cd "$DIST_DIR"
  ditto -c -k --keepParent "$APP_NAME" "$ZIP_NAME"
)

echo "[package] Done"
echo "[package] App: $APP_DIR"
echo "[package] Resource bundle: $RESOURCES_DIR/$RESOURCE_BUNDLE_NAME"
echo "[package] Zip: $ZIP_PATH"
