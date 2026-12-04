#!/usr/bin/env bash
# Sign DroidMount.app inside-out with hardened runtime and a secure timestamp.
# No --deep: each nested item gets its own signature and entitlements.
#
# Usage: tool/sign_app.sh <app> <identity> [keychain]
#   identity: a Developer ID Application identity (name or SHA-1 hash).
#             "-" signs ad-hoc without a timestamp (local check of this script only).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:?usage: sign_app.sh <app> <identity> [keychain]}"
ID="${2:?usage: sign_app.sh <app> <identity> [keychain]}"
KC="${3:-}"
[ -d "$APP" ] || { echo "App not found: $APP" >&2; exit 1; }

TS="--timestamp"; [ "$ID" = "-" ] && TS="--timestamp=none"
cs() {
  if [ -n "$KC" ]; then
    codesign --force "$TS" --options runtime --sign "$ID" --keychain "$KC" "$@"
  else
    codesign --force "$TS" --options runtime --sign "$ID" "$@"
  fi
}

# 1. Sparkle.framework, when the build embedded it (order from the Sparkle docs).
SP="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$SP" ]; then
  B="$SP/Versions/B"
  [ -d "$B/XPCServices/Installer.xpc" ] && cs "$B/XPCServices/Installer.xpc"
  [ -d "$B/XPCServices/Downloader.xpc" ] && cs --preserve-metadata=entitlements "$B/XPCServices/Downloader.xpc"
  cs "$B/Autoupdate"
  cs "$B/Updater.app"
  cs "$SP"
fi

# 2. The daemon. It loads the FUSE-T dylib (another team), so it needs
#    disable-library-validation.
cs --entitlements "$ROOT/tool/adbfs.entitlements" "$APP/Contents/Resources/adbfs"

# 3. Bundled adb (Google binary), re-signed with our identity. No entitlements.
[ -f "$APP/Contents/Resources/adb" ] && cs "$APP/Contents/Resources/adb"

# 4. The app bundle last.
cs --entitlements "$ROOT/tool/DroidMount.entitlements" "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
