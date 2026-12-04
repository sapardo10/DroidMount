#!/usr/bin/env bash
# Write a one-item Sparkle appcast for a release zip. It is uploaded as a release asset,
# so the feed URL https://github.com/sapardo10/DroidMount/releases/latest/download/appcast.xml
# always names the newest release.
#
# Usage: tool/make_appcast.sh <version> <sign_update-output> <out.xml>
#   <sign_update-output> is the line `sign_update` prints for the zip:
#   sparkle:edSignature="..." length="..."
set -euo pipefail
V="${1:?usage: make_appcast.sh <version> <signature-attrs> <out.xml>}"
SIG="${2:?usage: make_appcast.sh <version> <signature-attrs> <out.xml>}"
OUT="${3:?usage: make_appcast.sh <version> <signature-attrs> <out.xml>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="https://github.com/sapardo10/DroidMount"

[[ "$V" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "Bad version: $V" >&2; exit 1; }
[[ "$SIG" =~ ^sparkle:edSignature=\"[A-Za-z0-9+/=]+\"\ length=\"[0-9]+\"$ ]] \
  || { echo "Unexpected sign_update output (expected: sparkle:edSignature=\"…\" length=\"…\")" >&2; exit 1; }
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$ROOT/app/Info.plist")"
DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

cat > "$OUT" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>DroidMount</title>
    <link>$REPO</link>
    <item>
      <title>Version $V</title>
      <pubDate>$DATE</pubDate>
      <sparkle:version>$V</sparkle:version>
      <sparkle:shortVersionString>$V</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>$REPO/releases/tag/v$V</sparkle:releaseNotesLink>
      <enclosure url="$REPO/releases/download/v$V/DroidMount-v$V.zip" type="application/octet-stream" $SIG/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "$OUT"
echo "Wrote $OUT"
