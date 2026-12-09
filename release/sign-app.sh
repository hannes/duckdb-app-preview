#!/usr/bin/env bash
# Signs DuckDB.app inside-out and checks the result. Used by scripts/build-app.sh (ad-hoc, for
# a development build) and by release/sign-and-notarize.sh (Developer ID).
#
#   sign-app.sh <DuckDB.app>
#
# Environment:
#   CODESIGN_IDENTITY   required. "Developer ID Application: Name (TEAMID)": hardened runtime and
#                       a secure timestamp on every piece. "-": ad-hoc, for local use only.
#
# Order (never --deep: each piece is signed on its own, innermost first):
#   0. Contents/Frameworks/libduckdb-app.dylib, DuckDB itself: the one library the app (and its
#      Quick Look extension) load. Signed with the app's identity, so that library validation
#      lets them; no entitlements (a library has none).
#   0b. Contents/PlugIns/QuickLook.appex, the Quick Look previews of Parquet and SQL files. It
#      reads files somebody else made, so it gets as little as there is: the App Sandbox with
#      read access to the file it is shown (release/QuickLook.entitlements, exactly those two
#      keys: no network, no other file; an app extension without the sandbox is not loaded at
#      all), the hardened runtime without any exception, library validation on (it loads the
#      DuckDB library above, same Team ID).
#   1. Sparkle's XPC services, Autoupdate, Updater.app, then Sparkle.framework. The Downloader
#      service keeps its own entitlements.
#   2. Contents/Helpers/duckdb, the DuckDB CLI. It arrives signed by DuckDB's team and is signed
#      again here, as part of this bundle, KEEPING ITS ENTITLEMENTS: the CLI is built with
#      com.apple.security.cs.disable-library-validation, without which the hardened runtime
#      would refuse to load DuckDB extensions (they are not signed by this team).
#   3. Contents/Helpers/bin/duckdb, the small program that is on the shell PATH. No entitlements.
#   4. The app, with the one entitlement of release/DuckDB.entitlements,
#      com.apple.security.cs.disable-library-validation, for the same reason as the CLI's: the
#      app's own windows run DuckDB inside the app's process (Sources/DuckDBEngine), and LOAD
#      of an extension is a dlopen of a file that DuckDB's build signed ad-hoc, with no Team ID.
#      Without the entitlement the hardened runtime refuses it ("code signature ... not valid
#      for use in process"). It is the only entitlement; anything else on the app is an error.
#
# Library validation. Under the hardened runtime a process only loads code signed by Apple or by
# its own Team ID. Sparkle.framework ships ad-hoc signed, so it must be re-signed with the app's
# identity. An ad-hoc signature has no Team ID at all, so an ad-hoc build is signed WITHOUT the
# hardened runtime; otherwise it would die in dyld at launch.
set -euo pipefail
# Note for edits: never end a pipeline in `grep -q` here. It exits at the first match, the writer
# gets SIGPIPE, and pipefail turns the match into a failure. Use `grep ... >/dev/null`.

APP="${1:?usage: sign-app.sh <app>}"
: "${CODESIGN_IDENTITY:?set CODESIGN_IDENTITY to the Developer ID Application identity, or - for ad-hoc}"
fail() { echo "error: $*" >&2; exit 1; }
[ -d "$APP" ] || fail "$APP is not an app bundle"
APP="$(cd "$APP" && pwd)"
PLIST="$APP/Contents/Info.plist"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
CLI="$APP/Contents/Helpers/duckdb"
V="$SPARKLE/Versions/B"
[ -d "$V" ] || fail "expected Sparkle 2 at $V"
[ -f "$CLI" ] || fail "$CLI is missing"

ADHOC=0
if [ "$CODESIGN_IDENTITY" = "-" ]; then
  ADHOC=1
  SIGN=(codesign --force --sign -)
else
  SIGN=(codesign --force --sign "$CODESIGN_IDENTITY" --options runtime --timestamp)
fi

# Extended attributes (quarantine, Finder info) break signatures or notarization.
xattr -cr "$APP"

# What the CLI is entitled to before it is signed again.
entitlements_of() { codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -convert json -o - - 2>/dev/null || echo '{}'; }
CLI_ENTITLEMENTS_BEFORE="$(entitlements_of "$CLI")"

# ---- 0. DuckDB
DUCKDB_DYLIB="$APP/Contents/Frameworks/libduckdb-app.dylib"
[ -f "$DUCKDB_DYLIB" ] || fail "$DUCKDB_DYLIB is missing"
"${SIGN[@]}" --identifier org.duckdb.DuckDB.libduckdb "$DUCKDB_DYLIB"

# ---- 0b. the Quick Look extension
QUICKLOOK="$APP/Contents/PlugIns/QuickLook.appex"
QL_ENTITLEMENTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/QuickLook.entitlements"
[ -d "$QUICKLOOK" ] || fail "$QUICKLOOK is missing"
[ -f "$QL_ENTITLEMENTS" ] || fail "$QL_ENTITLEMENTS is missing"
"${SIGN[@]}" --entitlements "$QL_ENTITLEMENTS" "$QUICKLOOK"
QL_SIGNED="$(entitlements_of "$QUICKLOOK")"
[ "$QL_SIGNED" = "$(plutil -convert json -o - "$QL_ENTITLEMENTS")" ] ||
  fail "the Quick Look extension's entitlements are $QL_SIGNED, expected exactly those of $QL_ENTITLEMENTS"
[ "$(ls -A "$APP/Contents/PlugIns" | tr '\n' ' ')" = "QuickLook.appex " ] || fail "Contents/PlugIns must hold QuickLook.appex and nothing else"

# ---- 1. Sparkle
[ -d "$V/XPCServices/Installer.xpc" ] && "${SIGN[@]}" "$V/XPCServices/Installer.xpc"
[ -d "$V/XPCServices/Downloader.xpc" ] && "${SIGN[@]}" --preserve-metadata=entitlements "$V/XPCServices/Downloader.xpc"
"${SIGN[@]}" "$V/Autoupdate"
"${SIGN[@]}" "$V/Updater.app"
"${SIGN[@]}" "$SPARKLE"

# ---- 2. the DuckDB CLI
"${SIGN[@]}" --identifier duckdb --preserve-metadata=entitlements "$CLI"
[ "$(entitlements_of "$CLI")" = "$CLI_ENTITLEMENTS_BEFORE" ] ||
  fail "the CLI's entitlements changed in signing (before: $CLI_ENTITLEMENTS_BEFORE, after: $(entitlements_of "$CLI"))"

# ---- 3. the program on the shell PATH
PATH_ENTRY="$APP/Contents/Helpers/bin/duckdb"
[ -f "$PATH_ENTRY" ] || fail "$PATH_ENTRY is missing"
"${SIGN[@]}" --identifier org.duckdb.DuckDB.path-entry "$PATH_ENTRY"
if codesign -d --entitlements - --xml "$PATH_ENTRY" 2>/dev/null | grep '<key>' >/dev/null; then
  fail "$PATH_ENTRY must not have entitlements"
fi

# ---- 3b. the helper that runs the local model (when the app has one). No entitlements: under
# the hardened runtime it loads the model, compiles its Metal kernels and generates without
# any (tried with an ad-hoc hardened-runtime signature: no JIT, no unsigned memory, no
# library validation exception; it links only system frameworks).
LLAMA="$APP/Contents/Helpers/llama-server"
if [ -f "$LLAMA" ]; then
  "${SIGN[@]}" --identifier org.duckdb.DuckDB.llama-server "$LLAMA"
  if codesign -d --entitlements - --xml "$LLAMA" 2>/dev/null | grep '<key>' >/dev/null; then
    fail "$LLAMA must not have entitlements"
  fi
fi

# ---- 4. the app
ENTITLEMENTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/DuckDB.entitlements"
[ -f "$ENTITLEMENTS" ] || fail "$ENTITLEMENTS is missing"
"${SIGN[@]}" --entitlements "$ENTITLEMENTS" "$APP"

# ---- 5. verify
NESTED=("$DUCKDB_DYLIB" "$QUICKLOOK" "$CLI" "$PATH_ENTRY" "$SPARKLE" "$V/Autoupdate" "$V/Updater.app")
[ -f "$LLAMA" ] && NESTED+=("$LLAMA")
for xpc in "$V"/XPCServices/*.xpc; do
  [ -d "$xpc" ] && NESTED+=("$xpc")
done
codesign --verify --deep --strict --verbose=2 "$APP"
for item in "${NESTED[@]}"; do
  codesign --verify --strict "$item" || fail "$item does not verify"
done
DETAILS="$(codesign -d --verbose=4 "$APP" 2>&1)"
echo "$DETAILS" | grep -E '^(Identifier|Authority|TeamIdentifier|Timestamp|CodeDirectory)' || true
if codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep 'get-task-allow' >/dev/null; then
  fail "get-task-allow entitlement present; notarization would reject it"
fi
# Exactly the entitlements of release/DuckDB.entitlements, no more and no fewer.
# (Signing the app must not have touched the extension's: still exactly its own.)
[ "$(entitlements_of "$QUICKLOOK")" = "$QL_SIGNED" ] || fail "the Quick Look extension's entitlements changed when the app was signed"
APP_ENTITLEMENTS="$(entitlements_of "$APP")"
WANTED_ENTITLEMENTS="$(plutil -convert json -o - "$ENTITLEMENTS")"
[ "$APP_ENTITLEMENTS" = "$WANTED_ENTITLEMENTS" ] ||
  fail "the app's entitlements are $APP_ENTITLEMENTS, expected $WANTED_ENTITLEMENTS"
if [ "$ADHOC" = "1" ]; then
  echo "signed ad-hoc: for this Mac only, not for distribution"
  exit 0
fi

# Every piece: the app's Team ID (else the app is notarized fine and then dies in dyld on the
# user's Mac), the hardened runtime, a secure timestamp.
team_of() { codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }
TEAM="$(team_of "$APP")"
case "$TEAM" in
  ""|"not set") fail "the app signature has no Team ID" ;;
esac
for item in "$APP" "${NESTED[@]}"; do
  INFO="$(codesign -dvv "$item" 2>&1)"
  [ "$(team_of "$item")" = "$TEAM" ] || fail "$item has Team ID '$(team_of "$item")', the app has '$TEAM'"
  echo "$INFO" | grep -E 'flags=.*runtime' >/dev/null || fail "$item is not signed with the hardened runtime"
  echo "$INFO" | grep '^Timestamp=' >/dev/null || fail "$item has no secure timestamp"
done
echo "Team ID $TEAM, hardened runtime and secure timestamp on the app and ${#NESTED[@]} nested code items"
echo "CLI entitlements kept: $CLI_ENTITLEMENTS_BEFORE"
echo "app entitlements: $APP_ENTITLEMENTS"
echo "Quick Look extension entitlements: $QL_SIGNED"
