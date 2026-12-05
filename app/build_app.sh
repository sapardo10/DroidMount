#!/usr/bin/env bash
# Compile the DroidMount menu-bar app and assemble DroidMount.app, embedding the
# adbfs daemon (built by ../build.sh) as a bundle resource.
set -euo pipefail

APPDIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$APPDIR/.." && pwd)"
DAEMON="$ROOT/bin/adbfs"
BUILD="$ROOT/build"
APP="$BUILD/DroidMount.app"

[ -x "$DAEMON" ] || { echo "Daemon missing. Run ./build.sh first." >&2; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$APPDIR/Info.plist" "$APP/Contents/Info.plist"
# Stamp the version from the VERSION file so the bundle matches the release tag.
VERSION="$(cat "$ROOT/VERSION")"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
cp "$DAEMON" "$APP/Contents/Resources/adbfs"
cp "$APPDIR/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# Bundle adb (DM-11). CI sets DM_ADB_DIR to the unzipped Google platform-tools dir.
# Local builds copy the adb already on this Mac (no download). No adb: build still
# succeeds and the app relies on a system adb.
ADB_SRC=""
if [ -n "${DM_ADB_DIR:-}" ]; then
  [ -x "$DM_ADB_DIR/adb" ] || { echo "ERROR: DM_ADB_DIR=$DM_ADB_DIR has no executable adb." >&2; exit 1; }
  ADB_SRC="$DM_ADB_DIR/adb"
else
  for c in /opt/homebrew/bin/adb "$HOME/Library/Android/sdk/platform-tools/adb" /usr/local/bin/adb; do
    [ -x "$c" ] && { ADB_SRC="$c"; break; }
  done
fi
if [ -n "$ADB_SRC" ]; then
  ADB_REAL="$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$ADB_SRC")"
  ADB_DIRP="$(dirname "$ADB_REAL")"
  cp "$ADB_REAL" "$APP/Contents/Resources/adb"; chmod 755 "$APP/Contents/Resources/adb"
  NOTICE=""
  for n in "$ADB_DIRP/NOTICE.txt" "$HOME/Library/Android/sdk/platform-tools/NOTICE.txt"; do
    [ -f "$n" ] && { NOTICE="$n"; break; }
  done
  if [ -n "$NOTICE" ]; then cp "$NOTICE" "$APP/Contents/Resources/NOTICE-adb.txt"
  else echo "WARNING: no NOTICE.txt found for adb (Apache 2.0 notice missing)." >&2; fi
  echo "Bundled adb from $ADB_REAL"
else
  echo "WARNING: no adb found to bundle; the app will need a system adb." >&2
fi

# Sparkle 2 auto-update. DM_SPARKLE=auto (default): on only when a public EdDSA key is
# set (env SPARKLE_PUBLIC_ED_KEY, else app/sparkle-public-ed-key.txt). DM_SPARKLE=1: key
# required. DM_SPARKLE=0: off. Off means no framework, no SU* keys, and "Check for
# Updates…" opens the release page instead (UpdateChecker).
FEED_URL="https://github.com/sapardo10/DroidMount/releases/latest/download/appcast.xml"
ED_KEY="${SPARKLE_PUBLIC_ED_KEY:-$(tr -d '[:space:]' < "$APPDIR/sparkle-public-ed-key.txt" 2>/dev/null || true)}"
key_ok() { [ "$(printf '%s' "$ED_KEY" | base64 -D 2>/dev/null | wc -c | tr -d ' ')" = 32 ]; }
SPARKLE=0
case "${DM_SPARKLE:-auto}" in
  0) ;;
  auto) if key_ok; then SPARKLE=1; else echo "Sparkle: off (no public EdDSA key in app/sparkle-public-ed-key.txt)."; fi ;;
  1) key_ok || { echo "ERROR: DM_SPARKLE=1 needs a 32-byte base64 public EdDSA key." >&2; exit 1; }; SPARKLE=1 ;;
  *) echo "ERROR: DM_SPARKLE must be 0, 1 or auto." >&2; exit 1 ;;
esac
SPARKLE_FLAGS=()
if [ "$SPARKLE" = 1 ]; then
  SPDIR="$("$ROOT/tool/fetch_sparkle.sh")"
  FW="$APP/Contents/Frameworks/Sparkle.framework"
  mkdir -p "$APP/Contents/Frameworks"
  ditto "$SPDIR/Sparkle.framework" "$FW"
  # Not sandboxed: the XPC services are not needed (Sparkle docs, "Removing XPC Services").
  rm -rf "$FW/Versions/B/XPCServices" "$FW/XPCServices"
  [ -f "$SPDIR/LICENSE" ] && cp "$SPDIR/LICENSE" "$APP/Contents/Resources/NOTICE-Sparkle.txt"
  PB=/usr/libexec/PlistBuddy; PL="$APP/Contents/Info.plist"
  $PB -c "Add :SUFeedURL string $FEED_URL" "$PL"
  $PB -c "Add :SUPublicEDKey string $ED_KEY" "$PL"
  $PB -c "Add :SUEnableAutomaticChecks bool true" "$PL"
  SPARKLE_FLAGS=(-D DM_SPARKLE -F "$SPDIR" -framework Sparkle -Xlinker -rpath -Xlinker @loader_path/../Frameworks)
  echo "Sparkle: on (feed $FEED_URL)"
fi

echo "Compiling Swift sources…"
swiftc -O \
  -framework AppKit \
  ${SPARKLE_FLAGS[@]+"${SPARKLE_FLAGS[@]}"} \
  -o "$APP/Contents/MacOS/DroidMount" \
  "$APPDIR/Sources/"*.swift

# Ad-hoc sign so the bundle launches without "damaged" warnings on first run.
# A failed signature stops the build: an unsigned bundle is not a valid deliverable.
if ! codesign --force --deep --sign - "$APP"; then
  echo "ERROR: ad-hoc code signing failed for $APP (see codesign output above)." >&2
  echo "       Fix the signing problem and rerun app/build_app.sh." >&2
  exit 1
fi

echo "Built: $APP"
echo "Run with:  open \"$APP\"   (or for logs:  \"$APP/Contents/MacOS/DroidMount\")"
