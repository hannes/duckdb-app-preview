#!/usr/bin/env bash
# Signs the update archive with the Sparkle EdDSA key and writes the release manifest, from
# which release/make-appcast.py writes the feed.
#
#   make-manifest.sh <DuckDB.app> <DuckDB-X.Y.Z-macos.zip> <manifest.json> [release-notes.txt]
#
# Environment:
#   SPARKLE_KEYCHAIN_ACCOUNT  the Keychain account of the private key (default: duckdb-app).
#   SPARKLE_ED_PRIVATE_KEY    instead of the Keychain: the private key as `generate_keys -x`
#                             exports it (base64, one line). For a machine without the Keychain item.
#   SPARKLE_BIN               directory holding sign_update
#                             (default: .build/arm64/artifacts/sparkle/Sparkle/bin, there after a build).
#   EXPECTED_PUBLIC_ED_KEY    optional. If set, must equal SUPublicEDKey in the app.
#
# The signature is verified against SUPublicEDKey from the app being released: the same check
# Sparkle makes on the user's Mac. A wrong key fails here, not in the field.
set -euo pipefail

APP="${1:?usage: make-manifest.sh <app> <zip> <manifest.json> [notes.txt]}"
ZIP="${2:?usage: make-manifest.sh <app> <zip> <manifest.json> [notes.txt]}"
OUT="${3:?usage: make-manifest.sh <app> <zip> <manifest.json> [notes.txt]}"
NOTES_FILE="${4:-}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPARKLE_BIN="${SPARKLE_BIN:-$HERE/../.build/arm64/artifacts/sparkle/Sparkle/bin}"
SIGN_UPDATE="$SPARKLE_BIN/sign_update"
PLIST="$APP/Contents/Info.plist"

[ -f "$ZIP" ] || { echo "error: $ZIP not found" >&2; exit 1; }
[ -f "$PLIST" ] || { echo "error: $PLIST not found" >&2; exit 1; }
[ -x "$SIGN_UPDATE" ] ||
  { echo "error: $SIGN_UPDATE not found; run scripts/build-app.sh or set SPARKLE_BIN" >&2; exit 1; }

plist_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true; }
VERSION="$(plist_get CFBundleShortVersionString)"
BUILD="$(plist_get CFBundleVersion)"
MIN_OS="$(plist_get LSMinimumSystemVersion)"
PUBLIC_KEY="$(plist_get SUPublicEDKey)"
[ -n "$VERSION" ] && [ -n "$BUILD" ] || { echo "error: no version in $PLIST" >&2; exit 1; }
[ -n "$MIN_OS" ] || { echo "error: LSMinimumSystemVersion missing in $PLIST" >&2; exit 1; }
[ -n "$PUBLIC_KEY" ] || { echo "error: SUPublicEDKey missing in $PLIST" >&2; exit 1; }
if [ -n "${EXPECTED_PUBLIC_ED_KEY:-}" ] && [ "$EXPECTED_PUBLIC_ED_KEY" != "$PUBLIC_KEY" ]; then
  echo "error: SUPublicEDKey in the app differs from EXPECTED_PUBLIC_ED_KEY" >&2
  exit 1
fi

if [ -n "${SPARKLE_ED_PRIVATE_KEY:-}" ]; then
  SIGNATURE="$(printf '%s\n' "$SPARKLE_ED_PRIVATE_KEY" | "$SIGN_UPDATE" --ed-key-file - -p "$ZIP")"
else
  SIGNATURE="$("$SIGN_UPDATE" --account "${SPARKLE_KEYCHAIN_ACCOUNT:-duckdb-app}" -p "$ZIP")" ||
    { echo "error: sign_update could not use the Keychain key (account ${SPARKLE_KEYCHAIN_ACCOUNT:-duckdb-app}). If macOS asked for permission, run this once in Terminal and choose Always Allow: '$SIGN_UPDATE' --account ${SPARKLE_KEYCHAIN_ACCOUNT:-duckdb-app} -p '$ZIP'" >&2; exit 1; }
fi
[[ "$SIGNATURE" =~ ^[A-Za-z0-9+/]{86}==$ ]] ||
  { echo "error: sign_update did not return an EdDSA signature" >&2; exit 1; }

swift "$HERE/verify-ed-signature.swift" "$ZIP" "$SIGNATURE" "$PUBLIC_KEY"

LENGTH="$(stat -f %z "$ZIP")"
SHA256="$(shasum -a 256 "$ZIP" | awk '{print $1}')"

/usr/bin/python3 -I - "$OUT" "$VERSION" "$BUILD" "$(basename "$ZIP")" "$LENGTH" "$SIGNATURE" \
  "$MIN_OS" "$SHA256" "$NOTES_FILE" "$APP/Contents/Resources/duckdb-source.json" <<'PY'
import json, os, sys, time
out, version, build, name, length, signature, min_os, sha256, notes_file, source = sys.argv[1:11]
notes = ""
if notes_file:
    with open(notes_file, encoding="utf-8", errors="replace") as f:
        notes = f.read().strip()[:20000]
manifest = {
    "version": version,
    "build": build,
    "file": name,
    "length": int(length),
    "edSignature": signature,
    "sha256": sha256,
    "minimumSystemVersion": min_os,
    "releaseNotes": notes,
    "publishedAt": int(time.time() * 1000),
}
# Which DuckDB is inside, and where it was downloaded from (scripts/fetch-duckdb.sh).
if os.path.isfile(source):
    with open(source, encoding="utf-8") as f:
        manifest["duckdb"] = json.load(f)
with open(out, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, ensure_ascii=False)
    f.write("\n")
print(json.dumps({k: v for k, v in manifest.items() if k not in ("releaseNotes", "duckdb")}))
PY
echo "wrote $OUT"
