#!/usr/bin/env bash
# Build a drag-to-Applications DMG from DroidMount.app. No sudo needed.
# Usage: tool/make_dmg.sh [app-path] [out.dmg] [volume-name]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/build/DroidMount.app}"
OUT="${2:-$ROOT/build/DroidMount.dmg}"
VOL="${3:-DroidMount}"
[ -d "$APP" ] || { echo "App not found: $APP (run app/build_app.sh)" >&2; exit 1; }
STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/$(basename "$APP")"
ln -s /Applications "$STAGE/Applications"
rm -f "$OUT"
hdiutil create -volname "$VOL" -srcfolder "$STAGE" -ov -format UDZO "$OUT" >/dev/null
echo "Built: $OUT"
