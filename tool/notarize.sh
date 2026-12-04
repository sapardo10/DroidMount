#!/usr/bin/env bash
# Submit a zip or DMG to Apple notarization and wait. Fails unless the status is
# "Accepted"; on failure prints the notary log (it names each rejected file).
#
# Usage: tool/notarize.sh <file.zip|file.dmg>
# Env:   NOTARY_KEY        path to the App Store Connect API key (.p8)
#        NOTARY_KEY_ID     the key id
#        NOTARY_ISSUER_ID  the issuer id
set -euo pipefail
F="${1:?usage: notarize.sh <file>}"
: "${NOTARY_KEY:?}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER_ID:?}"
AUTH=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")

OUT="$(xcrun notarytool submit "$F" "${AUTH[@]}" --wait --output-format json)" || true
echo "$OUT"
field() { printf '%s' "$OUT" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get(sys.argv[1], ""))
except Exception: print("")' "$1"; }
SUB_ID="$(field id)"
STATUS="$(field status)"
if [ "$STATUS" != "Accepted" ]; then
  echo "Notarization failed for $F (status: ${STATUS:-unknown})." >&2
  [ -n "$SUB_ID" ] && xcrun notarytool log "$SUB_ID" "${AUTH[@]}" >&2 || true
  exit 1
fi
echo "Notarized: $F"
