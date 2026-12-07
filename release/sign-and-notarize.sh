#!/usr/bin/env bash
# Signs DuckDB.app with a Developer ID Application identity (release/sign-app.sh: inside-out,
# hardened runtime, secure timestamp), notarizes it, staples the ticket, verifies, and writes
# the archive Sparkle downloads.
#
#   sign-and-notarize.sh <DuckDB.app> <output.zip>
#
# Environment:
#   CODESIGN_IDENTITY     required. "Developer ID Application: Name (TEAMID)" for a release.
#                         "-" (ad-hoc) only together with SKIP_NOTARIZE=1.
#   NOTARY_KEY_PATH       App Store Connect API key (.p8 file)        \
#   NOTARY_KEY_ID         its key ID                                   > required unless SKIP_NOTARIZE=1
#   NOTARY_ISSUER_ID      issuer ID (UUID) of the App Store Connect team /
#   SKIP_NOTARIZE=1       sign and verify the signature only (dry run; output not shippable).
#   NOTARY_LOG            optional file; one line "app <submission id> <status>" is appended.
set -euo pipefail

APP="${1:?usage: sign-and-notarize.sh <app> <output.zip>}"
OUT_ZIP="${2:?usage: sign-and-notarize.sh <app> <output.zip>}"
: "${CODESIGN_IDENTITY:?set CODESIGN_IDENTITY to the Developer ID Application identity}"
SKIP_NOTARIZE="${SKIP_NOTARIZE:-0}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "error: $*" >&2; exit 1; }

[ -d "$APP" ] || fail "$APP is not an app bundle"
APP="$(cd "$APP" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/duckdb-sign.XXXXXX")"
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
fi

"$HERE/sign-app.sh" "$APP"
mkdir -p "$(dirname "$OUT_ZIP")"

if [ "$SKIP_NOTARIZE" = "1" ]; then
  echo "SKIP_NOTARIZE=1: signed and verified, NOT notarized. Do not distribute this build."
  rm -f "$OUT_ZIP"
  ditto -c -k --keepParent "$APP" "$OUT_ZIP"
  exit 0
fi

# ---- notarize (the upload zip is not the one we ship: the ticket is stapled afterwards)
ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
set +e
xcrun notarytool submit "$WORK/notarize.zip" \
  --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" \
  --wait --timeout 30m --output-format json > "$WORK/notary.json"
SUBMIT_RC=$?
set -e
SUBMISSION_ID="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' "$WORK/notary.json" 2>/dev/null || true)"
STATUS="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' "$WORK/notary.json" 2>/dev/null || true)"
echo "notarization of the app: submission ${SUBMISSION_ID:-?}, status ${STATUS:-unknown}"
if [ -n "${NOTARY_LOG:-}" ]; then echo "app ${SUBMISSION_ID:-?} ${STATUS:-unknown}" >> "$NOTARY_LOG"; fi
if [ "$SUBMIT_RC" -ne 0 ] || [ "$STATUS" != "Accepted" ]; then
  echo "error: notarization failed (exit $SUBMIT_RC, status '${STATUS:-unknown}')" >&2
  if [ -n "$SUBMISSION_ID" ]; then
    xcrun notarytool log "$SUBMISSION_ID" \
      --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" >&2 || true
  fi
  exit 1
fi

# ---- staple and verify what Gatekeeper will see
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl -a -t exec -vv "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# ---- the distributable archive (after stapling, so the ticket is inside)
rm -f "$OUT_ZIP"
ditto -c -k --keepParent "$APP" "$OUT_ZIP"
echo "wrote $OUT_ZIP"
