#!/usr/bin/env bash
# Fetch Sparkle 2 (MIT licence) from its official GitHub release: pinned version,
# SHA-256 checked, cached. Prints the extracted directory (holds Sparkle.framework
# and bin/sign_update). Used by app/build_app.sh and the release workflow.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SPARKLE_VERSION="2.10.1"
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
URL="https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz"
CACHE="${DM_CACHE_DIR:-$ROOT/build/cache}/sparkle-$SPARKLE_VERSION"

if [ ! -d "$CACHE/Sparkle.framework" ]; then
  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  echo "Downloading Sparkle $SPARKLE_VERSION from $URL" >&2
  curl -fsSL -o "$TMP/sparkle.tar.xz" "$URL"
  echo "$SPARKLE_SHA256  $TMP/sparkle.tar.xz" | shasum -a 256 -c - >&2
  mkdir "$TMP/x"
  tar -xJf "$TMP/sparkle.tar.xz" -C "$TMP/x"
  [ -d "$TMP/x/Sparkle.framework" ] || { echo "ERROR: no Sparkle.framework in $URL" >&2; exit 1; }
  rm -rf "$CACHE"; mkdir -p "$(dirname "$CACHE")"
  mv "$TMP/x" "$CACHE"
fi
echo "$CACHE"
