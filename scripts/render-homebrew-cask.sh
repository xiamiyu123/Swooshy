#!/usr/bin/env bash

set -euo pipefail

if [[ $# -ne 4 ]]; then
  echo "usage: $0 <version> <url> <sha256> <output-path>" >&2
  exit 1
fi

VERSION="$1"
URL="$2"
SHA256="$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')"
OUTPUT_PATH="$4"
CASK_ARCH="${CASK_ARCH:-arm64}"

if [[ -z "$VERSION" || -z "$URL" ]]; then
  echo "[cask] ERROR: version and url must be non-empty" >&2
  exit 1
fi

case "$CASK_ARCH" in
  arm64|intel|x86_64|universal) ;;
  *)
    echo "[cask] ERROR: invalid CASK_ARCH '$CASK_ARCH' (expected arm64, intel, x86_64, or universal)" >&2
    exit 1
    ;;
esac

if [[ ! "$SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  echo "[cask] ERROR: invalid SHA256 '$SHA256' (expected 64 hex characters)" >&2
  exit 1
fi

for field in "$VERSION" "$URL" "$SHA256" "$CASK_ARCH"; do
  if [[ "$field" == *'"'* || "$field" == *'\'* || "$field" == *'#{'* || "$field" == *'#$'* || "$field" == *'#@'* || "$field" =~ [[:cntrl:]] ]]; then
    echo "[cask] ERROR: refusing unsafe characters in cask field" >&2
    exit 1
  fi
done

ARCH_STANZA=""
if [[ "$CASK_ARCH" != "universal" ]]; then
  ARCH_STANZA=$'\n'"  depends_on arch: :${CASK_ARCH}"
fi

mkdir -p "$(dirname "$OUTPUT_PATH")"

cat > "$OUTPUT_PATH" <<EOF
cask "swooshy" do
  version "$VERSION"
  sha256 "$SHA256"

  url "$URL",
      verified: "github.com/xiamiyu123/Swooshy/"
  name "Swooshy"
  desc "Open-source macOS touchpad-first window utility"
  homepage "https://github.com/xiamiyu123/Swooshy"

  depends_on macos: ">= :sonoma"${ARCH_STANZA}

  app "Swooshy.app"

  uninstall quit:       "com.xiamiyu123.swooshy",
            on_upgrade: :quit

  zap trash: [
    "~/Library/Application Support/Swooshy",
    "~/Library/Logs/Swooshy",
    "~/Library/Preferences/com.xiamiyu123.swooshy.plist",
  ]

  caveats <<~EOS
    Homebrew will ask Swooshy to quit during uninstall and upgrade so the app can be replaced safely.
    Reopen Swooshy after the command finishes if you want to keep using it.
  EOS
end
EOF
