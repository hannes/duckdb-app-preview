#!/usr/bin/env bash
# Checks a built, not yet release-signed DuckDB.app before any signing or notarization is spent
# on it. A release with a wrong feed or a wrong key can never be fixed by an update.
#
#   preflight.sh <DuckDB.app> <app version X.Y.Z> <app build N> <DuckDB version X.Y.Z>
#
# The app's version and build are its own (release/set-version.sh); the DuckDB version is the
# one that is expected inside. The feed and the public key are compared with
# release/release.env, and the build and the version with what the published feed holds
# (release/check-published.sh): a build that is not above the published one is refused. If the
# feed cannot be read that is said and the comparison is left out. PREFLIGHT_PUBLISHED=must
# makes an unreadable feed a failure; PREFLIGHT_PUBLISHED=no leaves the comparison out (a dry
# run of a build that is not meant to be released).
set -euo pipefail

USAGE="usage: preflight.sh <app> <app version> <app build> <duckdb version>"
APP="${1:?$USAGE}"
VERSION="${2:?$USAGE}"
BUILD="${3:?$USAGE}"
DUCKDB="${4:?$USAGE}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLIST="$APP/Contents/Info.plist"
fail() { echo "error: $*" >&2; exit 1; }
plist_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true; }
setting() { "$HERE/load-env.sh" | sed -n "s/^$1=//p"; }

[ -f "$PLIST" ] || fail "$PLIST not found"
[ "$(basename "$APP")" = "DuckDB.app" ] || fail "the bundle is not named DuckDB.app"
[ "$(plist_get CFBundleIdentifier)" = "org.duckdb.DuckDB" ] || fail "bundle id is not org.duckdb.DuckDB"
for key in CFBundleName CFBundleDisplayName CFBundleExecutable; do
  [ "$(plist_get "$key")" = "DuckDB" ] || fail "$key is not DuckDB"
done
[ "$(plist_get CFBundleShortVersionString)" = "$VERSION" ] || fail "CFBundleShortVersionString is not $VERSION"
# One plain number: what Sparkle compares. (Not <version>.<build>: 0.1.0.18 would be older than
# the 2.0.1.17 that is installed.)
[[ "$BUILD" =~ ^[1-9][0-9]{0,5}$ ]] || fail "the app build must be a number from 1, got '$BUILD'"
[ "$(plist_get CFBundleVersion)" = "$BUILD" ] || fail "CFBundleVersion is not $BUILD"
[ -n "$(plist_get LSMinimumSystemVersion)" ] || fail "LSMinimumSystemVersion missing"
# A regular app with a Dock icon and windows of its own.
[ -z "$(plist_get LSUIElement)" ] || fail "LSUIElement is set: the app has windows and belongs in the Dock"
EXE="$APP/Contents/MacOS/$(plist_get CFBundleExecutable)"
CLI="$APP/Contents/Helpers/duckdb"
[ -x "$EXE" ] || fail "main executable missing"
[ -x "$CLI" ] || fail "Contents/Helpers/duckdb missing"
# (And llama-server, the helper that runs the local model, when the app has one.)
case "$(ls -A "$APP/Contents/Helpers" | tr '\n' ' ')" in
  "bin duckdb "|"bin duckdb llama-server ") ;;
  *) fail "Contents/Helpers must hold duckdb, bin and at most llama-server, nothing else" ;;
esac
# Contents/Helpers/bin is what goes on the user's shell PATH: it must expose duckdb and nothing else.
PATH_ENTRY="$APP/Contents/Helpers/bin/duckdb"
[ "$(ls -A "$APP/Contents/Helpers/bin")" = "duckdb" ] || fail "Contents/Helpers/bin must hold duckdb and nothing else (it goes on the shell PATH)"
[ -x "$PATH_ENTRY" ] || fail "Contents/Helpers/bin/duckdb is not executable"
[ "$(env -u AI_AGENT -u CLAUDECODE HOME=/var/empty "$PATH_ENTRY" --version 2>/dev/null </dev/null)" = "$(env -u AI_AGENT -u CLAUDECODE HOME=/var/empty "$CLI" --version 2>/dev/null </dev/null)" ] ||
  fail "Contents/Helpers/bin/duckdb does not run the bundled CLI"
[ -s "$APP/Contents/Resources/AppIcon.icns" ] || fail "the icon is missing"
for notice in duckdb-LICENSE.txt sparkle-LICENSE.txt swiftterm-LICENSE.txt; do
  [ -s "$APP/Contents/Resources/Licenses/$notice" ] || fail "Contents/Resources/Licenses/$notice is missing"
done

# Universal, every piece of code.
UNIVERSAL=("$EXE" "$CLI" "$APP/Contents/Helpers/bin/duckdb" "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle")
[ -f "$APP/Contents/Helpers/llama-server" ] && UNIVERSAL+=("$APP/Contents/Helpers/llama-server")
# DuckDB, the one library the app and its Quick Look extension load: there, loaded by both,
# and nothing of either points out of the bundle (a development build finds the library in
# build/engine/lib).
DUCKDB_DYLIB="$APP/Contents/Frameworks/libduckdb-app.dylib"
QUICKLOOK="$APP/Contents/PlugIns/QuickLook.appex"
QUICKLOOK_EXE="$QUICKLOOK/Contents/MacOS/QuickLook"
[ -f "$DUCKDB_DYLIB" ] || fail "Contents/Frameworks/libduckdb-app.dylib missing"
[ -x "$QUICKLOOK_EXE" ] || fail "Contents/PlugIns/QuickLook.appex has no executable"
UNIVERSAL+=("$DUCKDB_DYLIB" "$QUICKLOOK_EXE")
LOADS_DUCKDB=("$EXE" "$QUICKLOOK_EXE")
otool -l "$QUICKLOOK_EXE" | grep -A2 LC_RPATH | grep '@executable_path/../../../../Frameworks' >/dev/null ||
  fail "the Quick Look extension has no rpath to Contents/Frameworks"
# The extension: the app's versions, an identifier under the app's, a preview extension for
# the two types, which the app declares; and no second DuckDB in it.
ql_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$QUICKLOOK/Contents/Info.plist" 2>/dev/null || true; }
[ "$(ql_get CFBundleIdentifier)" = "org.duckdb.DuckDB.QuickLook" ] || fail "the Quick Look extension's bundle id is not org.duckdb.DuckDB.QuickLook"
[ "$(ql_get CFBundleShortVersionString)" = "$VERSION" ] || fail "the Quick Look extension's version is not $VERSION"
[ "$(ql_get CFBundleVersion)" = "$BUILD" ] || fail "the Quick Look extension's build is not $BUILD"
[ "$(ql_get NSExtension:NSExtensionPointIdentifier)" = "com.apple.quicklook.preview" ] || fail "the Quick Look extension is not a preview extension"
for type in org.apache.parquet org.iso.sql org.duckdb.database org.sqlite.sqlite3 org.duckdb.database-file; do
  ql_get NSExtension:NSExtensionAttributes:QLSupportedContentTypes | grep -x "[[:space:]]*$type" >/dev/null || fail "the Quick Look extension does not preview $type"
  { plist_get UTImportedTypeDeclarations; plist_get UTExportedTypeDeclarations; } | grep "UTTypeIdentifier = $type\$" >/dev/null || fail "the app does not declare $type"
done
[ "$(ls -A "$APP/Contents/PlugIns" | tr '\n' ' ')" = "QuickLook.appex " ] || fail "Contents/PlugIns must hold QuickLook.appex and nothing else"
QL_SIZE="$(stat -f %z "$QUICKLOOK_EXE")"
[ "$QL_SIZE" -lt 60000000 ] || fail "the Quick Look extension is $QL_SIZE bytes: it must load DuckDB's library, not carry a DuckDB of its own"
for binary in "${LOADS_DUCKDB[@]}"; do
  otool -L "$binary" | grep '@rpath/libduckdb-app.dylib' >/dev/null || fail "$binary does not load the DuckDB library"
  if otool -l "$binary" | awk '$1 == "path" {print $2}' | grep -v '^@' >/dev/null; then fail "$binary has an rpath outside the bundle"; fi
done
[ "$(ls -A "$APP/Contents/Frameworks" | tr '\n' ' ')" = "Sparkle.framework libduckdb-app.dylib " ] ||
  fail "Contents/Frameworks must hold Sparkle.framework and libduckdb-app.dylib, nothing else"
for item in "${UNIVERSAL[@]}"; do
  [ -f "$item" ] || fail "$item is missing"
  ARCHS=" $(lipo -archs "$item") "
  case "$ARCHS" in *" arm64 "*) ;; *) fail "$item has no arm64 slice" ;; esac
  case "$ARCHS" in *" x86_64 "*) ;; *) fail "$item has no x86_64 slice" ;; esac
done

# The CLI is the DuckDB that is expected, and is the one recorded as fetched.
GOT="$(env -u AI_AGENT HOME=/var/empty "$CLI" --version 2>/dev/null | sed -n 's/^v\([0-9][0-9.]*\)[[:space:]].*$/\1/p' | head -1)"
[ "$GOT" = "$DUCKDB" ] || fail "the bundled CLI reports '$GOT', expected DuckDB $DUCKDB"
SOURCE="$APP/Contents/Resources/duckdb-source.json"
[ -s "$SOURCE" ] || fail "Contents/Resources/duckdb-source.json is missing"
[ "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["duckdbVersion"])' "$SOURCE")" = "$DUCKDB" ] ||
  fail "duckdb-source.json is for another DuckDB version"

# Sparkle: framework embedded where the rpath points; key and feed as in release.env.
otool -l "$EXE" | grep -A2 LC_RPATH | grep '@executable_path/../Frameworks' >/dev/null ||
  fail "main executable has no @executable_path/../Frameworks rpath"
KEY="$(plist_get SUPublicEDKey)"
[[ "$KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] || fail "SUPublicEDKey missing or not a 32 byte base64 key"
[ "$KEY" = "$(setting SPARKLE_PUBLIC_ED_KEY)" ] || fail "SUPublicEDKey is not the key in release/release.env"
FEED="$(plist_get SUFeedURL)"
case "$FEED" in
  https://*) ;;
  *) fail "SUFeedURL is not an https address: '$FEED'" ;;
esac
[ "$FEED" = "$(setting PUBLIC_FEED_URL)" ] || fail "SUFeedURL is not PUBLIC_FEED_URL of release/release.env"
[ "$(plist_get SUEnableAutomaticChecks)" = "true" ] || fail "SUEnableAutomaticChecks is not on"
[ "$(plist_get SUEnableSystemProfiling)" = "false" ] || fail "SUEnableSystemProfiling is not off"
# An update relaunches the app and ends what runs in its windows: never without being asked.
[ "$(plist_get SUAllowsAutomaticUpdates)" = "false" ] || fail "SUAllowsAutomaticUpdates is not off: an update must not install itself"
[ -z "$(plist_get SUAutomaticallyUpdate)" ] || fail "SUAutomaticallyUpdate is set; that belongs to the local update test only"
# The app's executable answers the login shell's question about the environment and nothing
# else when started with this argument (Sources/LauncherCore/LoginEnvironment.swift).
env -i PATH=/usr/bin:/bin PREFLIGHT_PROBE=yes "$EXE" --print-environment </dev/null 2>/dev/null | tr '\0' '\n' | grep -x 'PREFLIGHT_PROBE=yes' >/dev/null ||
  fail "the app's executable does not answer --print-environment"
# Only the local update test's bundle may talk plain http (release/test-update-local.sh).
if /usr/libexec/PlistBuddy -c 'Print :NSAppTransportSecurity' "$PLIST" >/dev/null 2>&1; then
  fail "the bundle has an App Transport Security exception; that belongs to the local update test only"
fi

# No stray secrets in what we are about to ship.
if find "$APP" \( -name '*.p8' -o -name '*.p12' -o -name '.env' -o -name 'notary.env' \) -print -quit | grep . >/dev/null; then
  fail "the bundle contains key material"
fi

# The build is an update for what is published, and the version has not been released before.
if [ "${PREFLIGHT_PUBLISHED:-}" = "no" ]; then
  echo "note: not compared with the published feed (PREFLIGHT_PUBLISHED=no)"
else
  STATUS=0
  "$HERE/check-published.sh" "$VERSION" "$BUILD" || STATUS=$?
  case "$STATUS" in
    0) ;;
    3) [ "${PREFLIGHT_PUBLISHED:-}" != "must" ] || fail "the published feed could not be read: it is not known whether build $BUILD is above what is published"
       echo "note: not compared with the published feed (see above)" ;;
    *) fail "version $VERSION (build $BUILD) must not be released after what is published" ;;
  esac
fi
echo "preflight ok: DuckDB.app $VERSION (build $BUILD), DuckDB $DUCKDB inside, feed $FEED"
