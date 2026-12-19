#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CALLER_PWD="$(pwd)"

resolve_path() {
  local path="$1"
  if [[ "$path" == /* ]]; then
    printf '%s\n' "$path"
  else
    printf '%s/%s\n' "$CALLER_PWD" "$path"
  fi
}

SOURCE_PATH="$(resolve_path "${1:-$ROOT_DIR/artwork/status-item/source.png}")"
OUTPUT_PNG_PATH="$(resolve_path "${2:-$ROOT_DIR/Sources/Swooshy/Resources/StatusItem/SwooshyStatusTemplate.png}")"
OUTPUT_PDF_PATH="$(resolve_path "${3:-$ROOT_DIR/Sources/Swooshy/Resources/StatusItem/SwooshyStatusTemplate.pdf}")"

if [[ ! -f "$SOURCE_PATH" ]]; then
  echo "[status-item] ERROR: source icon not found at $SOURCE_PATH" >&2
  exit 1
fi

if ! command -v uv >/dev/null 2>&1; then
  echo "[status-item] ERROR: uv is required but not available" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUTPUT_PNG_PATH")"

uv run --no-project --with pillow python3 "$ROOT_DIR/scripts/build-status-item-icon.py" "$SOURCE_PATH" "$OUTPUT_PNG_PATH"

if command -v sips >/dev/null 2>&1; then
  mkdir -p "$(dirname "$OUTPUT_PDF_PATH")"
  sips -s format pdf "$OUTPUT_PNG_PATH" --out "$OUTPUT_PDF_PATH" >/dev/null
  echo "[status-item] PDF: $OUTPUT_PDF_PATH"
else
  echo "[status-item] WARN: sips unavailable, skipped PDF output" >&2
fi
