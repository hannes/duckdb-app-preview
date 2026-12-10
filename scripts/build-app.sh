#!/usr/bin/env bash
# Builds build/DuckDB.app: the universal app, its Quick Look extension, Sparkle, DuckDB's
# library, and the official DuckDB CLI.
#
#   scripts/build-app.sh
#
# Environment (all optional):
#   DUCKDB_VERSION      the DuckDB to bundle (X.Y.Z). Default: the latest stable release, as
#                       DuckDB's installer resolves it (scripts/fetch-duckdb.sh).
#   APP_VERSION         the app's own version (X.Y.Z). Default: APP_VERSION in release/release.env.
#   APP_BUILD           the app's build number. Default: APP_BUILD in release/release.env.
#   CODESIGN_IDENTITY   default "-": ad-hoc, for this Mac only. release/release-local.sh signs
#                       again with the Developer ID identity.
#   DUCKDB_APP_OUT      where to put the bundle. Default: build/DuckDB.app.
#
# The app's version is its own and is in release/release.env: CFBundleShortVersionString is
# APP_VERSION, CFBundleVersion is APP_BUILD (release/set-version.sh). Which DuckDB is inside is
# independent of both (the one that was fetched; Contents/Resources/duckdb-source.json says).
# The update feed and the Sparkle public key come from release/release.env.
#
# Needs only the Command Line Tools (no Xcode). Each architecture is built on its own with
# SwiftPM and the two are joined with lipo.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
fail() { echo "error: $*" >&2; exit 1; }

# Settings: release.env, read as data. The environment wins for APP_VERSION, APP_BUILD and CODESIGN_IDENTITY.
ENV_APP_BUILD="${APP_BUILD:-}"
ENV_APP_VERSION="${APP_VERSION:-}"
ENV_IDENTITY="${CODESIGN_IDENTITY:--}"
# (Not "done < <(release/load-env.sh)": a refusal of release.env there goes unnoticed, and
# the build would carry on with whatever was read before the bad line, APP_BUILD=1 included.)
SETTINGS="$(release/load-env.sh)"
while IFS= read -r line; do
  if [ -n "$line" ]; then export "$line"; fi
done <<< "$SETTINGS"
APP_BUILD="${ENV_APP_BUILD:-${APP_BUILD:-1}}"
APP_VERSION="${ENV_APP_VERSION:-${APP_VERSION:-}}"
[ -n "$APP_VERSION" ] || fail "APP_VERSION is not set in release/release.env"
export CODESIGN_IDENTITY="$ENV_IDENTITY"
APP="${DUCKDB_APP_OUT:-$ROOT/build/DuckDB.app}"
[ "$(basename "$APP")" = "DuckDB.app" ] || fail "the bundle must be named DuckDB.app"

echo "==> the DuckDB CLI"
DUCKDB_DIR="$(scripts/fetch-duckdb.sh | tail -1)"
[ -x "$DUCKDB_DIR/duckdb" ] && [ -s "$DUCKDB_DIR/source.json" ] || fail "scripts/fetch-duckdb.sh left no CLI"
DUCKDB_INSIDE="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["duckdbVersion"])' "$DUCKDB_DIR/source.json")"
# DuckDB as one dynamic library (scripts/build-duckdb-dylib.sh, run by scripts/fetch-duckdb.sh):
# what the app links against, and what the bundle carries once, in Contents/Frameworks.
DUCKDB_DYLIB="$ROOT/build/engine/lib/libduckdb-app.dylib"
[ -f "$DUCKDB_DYLIB" ] || fail "scripts/fetch-duckdb.sh left no $DUCKDB_DYLIB"

echo "==> the app (arm64, x86_64)"
SLICES=()
QL_SLICES=()
for arch in arm64 x86_64; do
  swift build -c release --arch "$arch" --scratch-path ".build/$arch" 2>&1 | { grep -E 'error|warning: unre|Compiling|Build complete' || true; }
  BIN="$(swift build -c release --arch "$arch" --scratch-path ".build/$arch" --show-bin-path)"
  [ -x "$BIN/DuckDB" ] || fail "swift build ($arch) produced no executable"
  [ -x "$BIN/QuickLookPreview" ] || fail "swift build ($arch) produced no Quick Look extension"
  SLICES+=("$BIN/DuckDB")
  QL_SLICES+=("$BIN/QuickLookPreview")
done
SPARKLE_SRC="$(swift build -c release --arch arm64 --scratch-path .build/arm64 --show-bin-path)/Sparkle.framework"
[ -d "$SPARKLE_SRC" ] || fail "Sparkle.framework is not among the build products"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers/bin" "$APP/Contents/Resources/Licenses" "$APP/Contents/Frameworks"
lipo -create "${SLICES[@]}" -output "$APP/Contents/MacOS/DuckDB"
# DuckDB: the one library, in Contents/Frameworks, where the app's rpath
# (@executable_path/../Frameworks) finds it. What SwiftPM linked also carries an rpath to
# build/engine/lib, for development builds and tests; a bundle must not look outside itself.
cp "$DUCKDB_DYLIB" "$APP/Contents/Frameworks/libduckdb-app.dylib"
bundle_rpaths_only() {
  local binary="$1" rpath
  otool -l "$binary" | awk '$1 == "path" {print $2}' | sort -u | while IFS= read -r rpath; do
    case "$rpath" in
      @executable_path/*|@loader_path/*) ;;
      *) install_name_tool -delete_rpath "$rpath" "$binary" ;;
    esac
  done
  if otool -l "$binary" | awk '$1 == "path" {print $2}' | grep -v '^@' >/dev/null; then fail "$binary still has an rpath outside the bundle"; fi
  otool -L "$binary" | grep '@rpath/libduckdb-app.dylib' >/dev/null || fail "$binary does not load the DuckDB library"
}
bundle_rpaths_only "$APP/Contents/MacOS/DuckDB"
# The Quick Look previews of Parquet and SQL files: an app extension,
# Contents/PlugIns/QuickLook.appex. Its executable loads the same DuckDB library (rpath
# @executable_path/../../../../Frameworks) and nothing else of the bundle.
QUICKLOOK="$APP/Contents/PlugIns/QuickLook.appex"
mkdir -p "$QUICKLOOK/Contents/MacOS"
lipo -create "${QL_SLICES[@]}" -output "$QUICKLOOK/Contents/MacOS/QuickLook"
chmod 755 "$QUICKLOOK/Contents/MacOS/QuickLook"
bundle_rpaths_only "$QUICKLOOK/Contents/MacOS/QuickLook"
otool -l "$QUICKLOOK/Contents/MacOS/QuickLook" | grep -A2 LC_RPATH | grep '@executable_path/../../../../Frameworks' >/dev/null ||
  fail "the Quick Look extension has no rpath to Contents/Frameworks"
# An extension's entry point is NSExtensionMain, and it has no main of its own.
if nm -arch arm64 -gU "$QUICKLOOK/Contents/MacOS/QuickLook" | awk '{print $NF}' | grep -x '_main' >/dev/null; then fail "the Quick Look extension has a main()"; fi
cp Resources/QuickLook-Info.plist "$QUICKLOOK/Contents/Info.plist"
# The CLI goes to Contents/Helpers, a place for nested executables. Not Contents/MacOS: the
# volume is case-insensitive, and "duckdb" there would be the app's executable "DuckDB" itself.
cp "$DUCKDB_DIR/duckdb" "$APP/Contents/Helpers/duckdb"
# What goes on the shell PATH: a directory with one file, the small program that becomes the
# CLI (Sources/duckdb-path). Plain C, built here for both architectures.
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"
clang -O2 -Wall -Wextra -Werror -arch arm64 -arch x86_64 "-mmacosx-version-min=$MIN_OS" \
  -o "$APP/Contents/Helpers/bin/duckdb" Sources/duckdb-path/duckdb-path.c
chmod 755 "$APP/Contents/Helpers/duckdb" "$APP/Contents/MacOS/DuckDB" "$APP/Contents/Helpers/bin/duckdb"
# The helper that runs the local model, and what the model is told (scripts/build-llama.sh,
# Sources/AssistantLlama). Without the helper the app is built without asking: say so.
LLAMA="${LLAMA_SERVER:-$ROOT/build/llama/out/universal/llama-server}"
if [ -x "$LLAMA" ]; then
  cp "$LLAMA" "$APP/Contents/Helpers/llama-server"
  chmod 755 "$APP/Contents/Helpers/llama-server"
  mkdir -p "$APP/Contents/Resources/Assistant"
  cp Resources/Assistant/duckdb-cheatsheet.md "$APP/Contents/Resources/Assistant/duckdb-cheatsheet.md"
  cp ThirdParty/llama.cpp/LICENSE "$APP/Contents/Resources/Licenses/llama.cpp-LICENSE.txt"
  # The documentation the model looks things up in (scripts/build-docs-pack.sh), with its notice.
  DOCS="${DOCS_PACK:-$ROOT/build/knowledge/docs.duckdb}"
  if [ -s "$DOCS" ]; then
    cp "$DOCS" "$APP/Contents/Resources/Assistant/docs.duckdb"
    cp ThirdParty/duckdb-docs/NOTICE.md "$APP/Contents/Resources/Licenses/duckdb-docs-NOTICE.md"
  else
    echo "note: no documentation pack at $DOCS (scripts/build-docs-pack.sh): the model cannot look things up"
  fi
  [ -s "$(dirname "$LLAMA")/source.json" ] && cp "$(dirname "$LLAMA")/source.json" "$APP/Contents/Resources/llama-source.json"
  echo "    llama-server: $(lipo -archs "$LLAMA")"
else
  echo "note: no llama-server at $LLAMA (scripts/build-llama.sh): this app has no local model and no Ask surface"
fi
# ditto keeps the framework's Versions/Current symlinks, which codesign requires.
ditto "$SPARKLE_SRC" "$APP/Contents/Frameworks/Sparkle.framework"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# The built-in help (Help > DuckDB Help): one Markdown file per topic, read from the bundle.
mkdir -p "$APP/Contents/Resources/Help"
cp Resources/Help/*.md "$APP/Contents/Resources/Help/"
cp ThirdParty/duckdb/LICENSE.txt "$APP/Contents/Resources/Licenses/duckdb-LICENSE.txt"
cp ThirdParty/sparkle/LICENSE "$APP/Contents/Resources/Licenses/sparkle-LICENSE.txt"
# Charts: the renderer is ported from Vega, Vega-Lite and d3 (ThirdParty/vega/VERSIONS.txt); no JavaScript is in the app.
for notice in vega-LICENSE.txt vega-lite-LICENSE.txt d3-LICENSES.txt; do
  cp "ThirdParty/vega/$notice" "$APP/Contents/Resources/Licenses/$notice"
done
# SwiftTerm is compiled into the app's executable; its licence is the copy of the pinned
# version's LICENSE file (checked here against the checkout the build used).
SWIFTTERM_LICENSE=".build/arm64/checkouts/SwiftTerm/LICENSE"
[ -f "$SWIFTTERM_LICENSE" ] || fail "the SwiftTerm checkout has no LICENSE"
cmp -s "$SWIFTTERM_LICENSE" ThirdParty/swiftterm/LICENSE ||
  fail "ThirdParty/swiftterm/LICENSE is not the LICENSE of the SwiftTerm version that was built: copy it from $SWIFTTERM_LICENSE"
cp ThirdParty/swiftterm/LICENSE "$APP/Contents/Resources/Licenses/swiftterm-LICENSE.txt"
# Which DuckDB this is and where it came from (version, URL, SHA-256 of the download).
cp "$DUCKDB_DIR/source.json" "$APP/Contents/Resources/duckdb-source.json"
# The sample of the start page ("Try it with the Palmer penguins"), when scripts/build-demo-data.sh
# has made it: two Parquet files, read where they are. Without them the page has no such line.
DEMO="build/demo/penguins"
if [ -f "$DEMO/penguins.parquet" ] && [ -f "$DEMO/penguins_raw.parquet" ]; then
  mkdir -p "$APP/Contents/Resources/Demo/penguins"
  cp "$DEMO/penguins.parquet" "$DEMO/penguins_raw.parquet" "$DEMO/source.json" "$APP/Contents/Resources/Demo/penguins/"
  cp ThirdParty/palmerpenguins/NOTICE.md "$APP/Contents/Resources/Licenses/palmerpenguins-NOTICE.md"
else
  echo "note: no sample data in $DEMO (scripts/build-demo-data.sh): the start page of this app offers no sample"
fi
printf 'APPL????' > "$APP/Contents/PkgInfo"

PLIST="$APP/Contents/Info.plist"
plist_set() { /usr/libexec/PlistBuddy -c "Set :$1 $2" "$PLIST" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :$1 string $2" "$PLIST"; }
release/set-version.sh "$APP" "$APP_VERSION" "$APP_BUILD"
# The extension carries the app's versions and minimum system, its identifier starts with the
# app's, and every type it previews that has no declaration of the system's is declared by the app.
QL_PLIST="$QUICKLOOK/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion LSMinimumSystemVersion; do
  /usr/libexec/PlistBuddy -c "Set :$key $(/usr/libexec/PlistBuddy -c "Print :$key" "$PLIST")" "$QL_PLIST"
done
case "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$QL_PLIST")" in
  "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")".*) ;;
  *) fail "the Quick Look extension's identifier does not start with the app's" ;;
esac
plutil -lint "$QL_PLIST" >/dev/null || fail "the Quick Look extension's Info.plist is not a property list"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$QL_PLIST")" = "QuickLook" ] || fail "the Quick Look extension's CFBundleExecutable is not its executable"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundlePackageType' "$QL_PLIST")" = 'XPC!' ] || fail "the Quick Look extension's package type is not XPC!"
[ "$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPointIdentifier' "$QL_PLIST")" = "com.apple.quicklook.preview" ] ||
  fail "the Quick Look extension is not a preview extension"
nm -arch arm64 "$QUICKLOOK/Contents/MacOS/QuickLook" | grep "_OBJC_CLASS_\$_$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPrincipalClass' "$QL_PLIST")\$" >/dev/null ||
  fail "the Quick Look extension has no class of the name its Info.plist gives as principal"
for type in org.apache.parquet org.iso.sql org.sqlite.sqlite3 org.duckdb.database-file; do
  /usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionAttributes:QLSupportedContentTypes' "$QL_PLIST" | grep -x "[[:space:]]*$type" >/dev/null ||
    fail "the Quick Look extension does not preview $type"
  /usr/libexec/PlistBuddy -c 'Print :UTImportedTypeDeclarations' "$PLIST" | grep "UTTypeIdentifier = $type\$" >/dev/null ||
    fail "the app does not declare $type, which its Quick Look extension previews"
done
/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionAttributes:QLSupportedContentTypes' "$QL_PLIST" | grep -x "[[:space:]]*org.duckdb.database" >/dev/null ||
  fail "the Quick Look extension does not preview org.duckdb.database"
/usr/libexec/PlistBuddy -c 'Print :UTExportedTypeDeclarations' "$PLIST" | grep 'UTTypeIdentifier = org.duckdb.database$' >/dev/null ||
  fail "the app does not declare org.duckdb.database, which its Quick Look extension previews"
# SQLite is the system's (/usr/lib/libsqlite3.dylib), used by the extension for SQLite files
# and by nothing else: the app's own executable does not load it, and none is in the bundle.
otool -L "$QUICKLOOK/Contents/MacOS/QuickLook" | grep -F '/usr/lib/libsqlite3.dylib' >/dev/null || fail "the Quick Look extension does not load the system's SQLite"
if otool -L "$APP/Contents/MacOS/DuckDB" | grep -i sqlite >/dev/null; then fail "the app's executable loads SQLite, which only its Quick Look extension is to use"; fi
if find "$APP" -iname '*sqlite*' | grep . >/dev/null; then fail "there is a SQLite in the bundle"; fi
[ -n "${SPARKLE_PUBLIC_ED_KEY:-}" ] && plist_set SUPublicEDKey "$SPARKLE_PUBLIC_ED_KEY"
[ -n "${PUBLIC_FEED_URL:-}" ] && plist_set SUFeedURL "$PUBLIC_FEED_URL"

# The bundle must not claim to run on a macOS older than any of its parts needs.
min_of() { vtool -show-build "$1" | awk '$1 == "minos" {print $2}' | sort -t. -k1,1n -k2,2n | tail -1; }
older() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n | head -1)" = "$1" ] && [ "$1" != "$2" ]; }
BUNDLE_MIN="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")"
PARTS=("$APP/Contents/MacOS/DuckDB" "$APP/Contents/Helpers/duckdb" "$APP/Contents/Frameworks/libduckdb-app.dylib" "$QUICKLOOK/Contents/MacOS/QuickLook")
[ -f "$APP/Contents/Helpers/llama-server" ] && PARTS+=("$APP/Contents/Helpers/llama-server")
for part in "${PARTS[@]}"; do
  PART_MIN="$(min_of "$part")"
  if older "$BUNDLE_MIN" "$PART_MIN"; then
    fail "LSMinimumSystemVersion is $BUNDLE_MIN but $(basename "$part") needs macOS $PART_MIN: raise it in Resources/Info.plist and Package.swift"
  fi
done

# The engine the app loads (Contents/Frameworks/libduckdb-app.dylib) must be the DuckDB of the
# bundled CLI (both come from scripts/fetch-duckdb.sh, for one version). The executable says so
# itself, without a window; the host runs its own architecture's slice.
ENGINE_CHECK="$("$APP/Contents/MacOS/DuckDB" --engine-check 2>&1 || true)"
ENGINE_SAYS="$(printf '%s\n' "$ENGINE_CHECK" | sed -n 's/^engine: DuckDB //p')"
[ "$ENGINE_SAYS" = "$DUCKDB_INSIDE" ] || fail "the engine the app loads says it is DuckDB '${ENGINE_SAYS:-?}', the bundled CLI is $DUCKDB_INSIDE"
# https:// and s3:// are part of the app: httpfs must be among the extensions that are linked.
case " $(printf '%s\n' "$ENGINE_CHECK" | sed -n 's/^built in: //p') " in
  *" httpfs "*) ;;
  *) fail "httpfs is not built into the app's engine: $ENGINE_CHECK" ;;
esac
cp "$DUCKDB_DIR/engine/source.json" "$APP/Contents/Resources/duckdb-engine-source.json"
# httpfs and OpenSSL are compiled into the engine (scripts/build-httpfs.sh): what they were built
# from, and their licences.
cp "$DUCKDB_DIR/engine/httpfs-source.json" "$APP/Contents/Resources/duckdb-httpfs-source.json"
cp "$DUCKDB_DIR/engine/licenses/duckdb-httpfs-LICENSE.txt" "$APP/Contents/Resources/Licenses/duckdb-httpfs-LICENSE.txt"
cp "$DUCKDB_DIR/engine/licenses/openssl-LICENSE.txt" "$APP/Contents/Resources/Licenses/openssl-LICENSE.txt"
# Full-text search (fts) is compiled into the engine as well (scripts/build-fts.sh), with the
# Snowball stemmers it carries: it must be among the linked extensions and must have searched.
case " $(printf '%s\n' "$ENGINE_CHECK" | sed -n 's/^built in: //p') " in
  *" fts "*) ;;
  *) fail "fts is not built into the app's engine: $ENGINE_CHECK" ;;
esac
printf '%s\n' "$ENGINE_CHECK" | grep -q '^fts: document 1 ' || fail "full-text search does not work in the app's engine: $ENGINE_CHECK"
cp "$DUCKDB_DIR/engine/fts-source.json" "$APP/Contents/Resources/duckdb-fts-source.json"
for license in duckdb-fts-LICENSE.txt snowball-LICENSE.txt; do
  cp "$DUCKDB_DIR/engine/licenses/$license" "$APP/Contents/Resources/Licenses/$license"
done

# The Quick Look extension's reading, as a program (the same code and the same library, and
# like the extension's process it registers only what the previews need with DuckDB).
#   Parquet: the engine must be locked down, i.e. refuse every statement of a list (settings,
#   INSTALL, LOAD, other files, https, ATTACH, COPY, EXPORT), read the one file, and leave
#   nothing behind.
#   SQL: a file of statements that write, read, attach, install, load and change settings is
#   previewed, and nothing may have happened: no file made, the locked database unchanged;
#   and each of them, run on that database on purpose, must be refused.
#   Databases: a DuckDB and a SQLite file with views, a trigger, a virtual table and computed
#   columns are previewed; nothing in them may have run, no file may have changed or been
#   made, and everything of two lists, run on their connections on purpose, must be refused.
QL_SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/quicklook-check.XXXXXX")"
QL_CHECK="$(swift build -c release --arch "$(uname -m)" --scratch-path ".build/$(uname -m)" --show-bin-path)/quicklook-check"
[ -x "$QL_CHECK" ] || fail "swift build produced no quicklook-check"
if ! QL_SAYS="$(QUICKLOOK_CHECK_SCRATCH="$QL_SCRATCH" "$QL_CHECK" --lockdown Tests/QuickLookTests/Fixtures/sample.parquet 2>&1)"; then
  printf '%s\n' "$QL_SAYS" | grep -v '^refused' >&2
  fail "the Quick Look preview's Parquet engine is not locked down"
fi
echo "    Quick Look: $(printf '%s\n' "$QL_SAYS" | tail -1)"
if ! QL_SAYS="$(QUICKLOOK_CHECK_SCRATCH="$QL_SCRATCH" "$QL_CHECK" --sql-lockdown 2>&1)"; then
  printf '%s\n' "$QL_SAYS" | grep -v '^refused' >&2
  fail "the Quick Look preview of SQL files is not locked down"
fi
echo "    Quick Look: $(printf '%s\n' "$QL_SAYS" | tail -1)"
if ! QL_SAYS="$(QUICKLOOK_CHECK_SCRATCH="$QL_SCRATCH" "$QL_CHECK" --db-lockdown 2>&1)"; then
  printf '%s\n' "$QL_SAYS" | grep -v '^refused' >&2
  fail "the Quick Look preview of database files is not locked down"
fi
echo "    Quick Look: $(printf '%s\n' "$QL_SAYS" | tail -1)"
rmdir "$QL_SCRATCH" || fail "the Quick Look checks left something in $QL_SCRATCH"

echo "==> signing ($([ "$CODESIGN_IDENTITY" = "-" ] && echo "ad-hoc" || echo "$CODESIGN_IDENTITY"))"
release/sign-app.sh "$APP" | tail -2

echo "==> built $APP: DuckDB.app $APP_VERSION (build $APP_BUILD), DuckDB $DUCKDB_INSIDE inside, feed ${PUBLIC_FEED_URL:-none}"
