#!/usr/bin/env bash
# Signs the DuckDB disk image with the Developer ID Application identity, notarizes it,
# staples the ticket to it and verifies what Gatekeeper will see when someone opens the
# downloaded file. The app inside is already signed, notarized and stapled; this covers the
# container, so the image opens without a warning, also offline.
#
#   sign-and-notarize-dmg.sh <DuckDB-X.Y.Z.dmg>
#
# Environment (as release/sign-and-notarize.sh):
#   CODESIGN_IDENTITY     required. "Developer ID Application: Name (TEAMID)". "-" (ad-hoc) only
#                         with SKIP_NOTARIZE=1, for a local look at the script.
#   NOTARY_KEY_PATH, NOTARY_KEY_ID, NOTARY_ISSUER_ID    required unless SKIP_NOTARIZE=1
#   SKIP_NOTARIZE=1       sign and verify the signature only; the image is not distributable.
#   NOTARY_LOG            optional file; one line "dmg <submission id> <status>" is appended.
set -euo pipefail
# Note for edits: never end a pipeline in `grep -q` here (see sign-app.sh).

DMG="${1:?usage: sign-and-notarize-dmg.sh <dmg>}"
: "${CODESIGN_IDENTITY:?set CODESIGN_IDENTITY to the Developer ID Application identity}"
SKIP_NOTARIZE="${SKIP_NOTARIZE:-0}"
fail() { echo "error: $*" >&2; exit 1; }
[ -f "$DMG" ] || fail "$DMG not found"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/duckdb-dmg-sign.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

if [ "$SKIP_NOTARIZE" != "1" ]; then
  : "${NOTARY_KEY_PATH:?set NOTARY_KEY_PATH to the App Store Connect API key (.p8)}"
  : "${NOTARY_KEY_ID:?set NOTARY_KEY_ID}"
  : "${NOTARY_ISSUER_ID:?set NOTARY_ISSUER_ID}"
  [ -f "$NOTARY_KEY_PATH" ] || fail "the notarization key file was not found"
  case "$CODESIGN_IDENTITY" in
    "Developer ID Application:"*) ;;
    *) fail "notarization needs a 'Developer ID Application: ...' identity" ;;
  esac
elif [ "$CODESIGN_IDENTITY" != "-" ]; then
  : # a real identity without notarization: allowed, for a local dry run
fi

# ---- 1. sign the image (a disk image has no hardened runtime; the timestamp is what counts)
if [ "$CODESIGN_IDENTITY" = "-" ]; then
  [ "$SKIP_NOTARIZE" = "1" ] || fail "ad-hoc signing is for local dry runs; set SKIP_NOTARIZE=1"
  codesign --force --sign - "$DMG"
else
  SIGN=(codesign --force --sign "$CODESIGN_IDENTITY" --timestamp --identifier org.duckdb.DuckDB.dmg)
  "${SIGN[@]}" "$DMG"
fi
codesign --verify --verbose=2 "$DMG"
hdiutil verify -quiet "$DMG" || fail "hdiutil verify failed after signing"
DETAILS="$(codesign -d --verbose=4 "$DMG" 2>&1)"
echo "$DETAILS" | grep -E '^(Identifier|Authority|TeamIdentifier|Timestamp)' || true

if [ "$SKIP_NOTARIZE" = "1" ]; then
  echo "SKIP_NOTARIZE=1: signed and verified, NOT notarized. Do not distribute this image."
  exit 0
fi
echo "$DETAILS" | grep '^Timestamp=' >/dev/null || fail "the image's signature has no secure timestamp"

# ---- 2. notarize
set +e
xcrun notarytool submit "$DMG" \
  --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" \
  --wait --timeout 30m --output-format json > "$WORK/notary.json"
SUBMIT_RC=$?
set -e
SUBMISSION_ID="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' "$WORK/notary.json" 2>/dev/null || true)"
STATUS="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' "$WORK/notary.json" 2>/dev/null || true)"
echo "notarization of the disk image: submission ${SUBMISSION_ID:-?}, status ${STATUS:-unknown}"
if [ -n "${NOTARY_LOG:-}" ]; then echo "dmg ${SUBMISSION_ID:-?} ${STATUS:-unknown}" >> "$NOTARY_LOG"; fi
if [ "$SUBMIT_RC" -ne 0 ] || [ "$STATUS" != "Accepted" ]; then
  echo "error: notarization of the image failed (exit $SUBMIT_RC, status '${STATUS:-unknown}')" >&2
  if [ -n "$SUBMISSION_ID" ]; then
    xcrun notarytool log "$SUBMISSION_ID" \
      --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" >&2 || true
  fi
  exit 1
fi

# ---- 3. staple, and verify as Gatekeeper will for a downloaded image
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl -a -t open --context context:primary-signature -vv "$DMG"
codesign --verify --verbose=2 "$DMG"
hdiutil verify -quiet "$DMG" || fail "hdiutil verify failed after stapling"
echo "signed, notarized and stapled $DMG ($(stat -f %z "$DMG") bytes, sha256 $(shasum -a 256 "$DMG" | awk '{print $1}'))"
