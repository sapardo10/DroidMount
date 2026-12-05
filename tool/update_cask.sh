#!/usr/bin/env bash
# Write the Homebrew cask for a release: version and sha256 of the release zip.
# Output is a file only; nothing is pushed to the tap.
#
# Usage: tool/update_cask.sh <version> <DroidMount-vX.Y.Z.zip> [out.rb] [--no-auto-updates]
#   --no-auto-updates: the release has no Sparkle, so Homebrew must do the upgrades.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
V="${1:?usage: update_cask.sh <version> <zip> [out.rb] [--no-auto-updates]}"
ZIP="${2:?usage: update_cask.sh <version> <zip> [out.rb] [--no-auto-updates]}"
OUT="${3:-$ROOT/packaging/homebrew/droidmount.rb}"
AUTO="${4:-}"
[[ "$V" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "Bad version: $V" >&2; exit 1; }
[ -f "$ZIP" ] || { echo "Zip not found: $ZIP" >&2; exit 1; }
SHA="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
TMP="$(mktemp)"
sed -E -e "s/^  version \".*\"$/  version \"$V\"/" \
       -e "s/^  sha256 \"[0-9a-f]*\"$/  sha256 \"$SHA\"/" \
       "$ROOT/packaging/homebrew/droidmount.rb" > "$TMP"
[ "$AUTO" = "--no-auto-updates" ] && sed -i '' -e '/^  auto_updates true$/d' "$TMP"
if ! grep -q "^  version \"$V\"$" "$TMP" || ! grep -q "^  sha256 \"$SHA\"$" "$TMP"; then
  rm -f "$TMP"; echo "Could not set version/sha256 in the cask template" >&2; exit 1
fi
ruby -c "$TMP" >/dev/null
mv "$TMP" "$OUT"
echo "Wrote $OUT (version $V, sha256 $SHA)"
