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

echo "Compiling Swift sources…"
swiftc -O \
  -framework AppKit \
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
