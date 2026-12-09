#!/usr/bin/env bash
# Builds the one DuckDB library that everything in the bundle loads:
# build/engine/lib/libduckdb-app.dylib, universal, from the static libraries of the engine
# (DuckDB's official archives and what scripts/build-httpfs.sh and scripts/build-fts.sh add;
# scripts/fetch-duckdb.sh puts them into build/engine). Nothing is compiled: the archives are
# linked into a dynamic library, whole.
#
#   scripts/build-duckdb-dylib.sh [--force]
#
# scripts/fetch-duckdb.sh runs this at its end, so that whoever has fetched the engine can
# build and test.
#
# What the library exports is DuckDB's public C API and nothing else: every symbol whose name
# starts with duckdb_ (duckdb.h, duckdb_v2.h, duckdb_register_static_extension and the
# duckdb_extension_<name>_describe entry points of the extensions linked in). No C++ symbol
# leaves it. Which extensions a process uses is decided by what it registers: the app registers
# all of them, the Quick Look extension only what its previews need.
#
# Install name @rpath/libduckdb-app.dylib. In the bundle it is in Contents/Frameworks
# (scripts/build-app.sh); Package.swift gives development builds and tests an rpath to
# build/engine/lib. Does nothing when the library is newer than the archives and this script.
# macOS only: on Linux the engine stays statically linked (scripts/build-linux.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
fail() { echo "error: $*" >&2; exit 1; }
[ "$(uname -s)" = "Darwin" ] || fail "the shared DuckDB library is for the Mac app only"
ENGINE="$ROOT/build/engine"
[ -d "$ENGINE/lib" ] || fail "no engine in build/engine: run scripts/fetch-duckdb.sh first"
NAME="libduckdb-app.dylib"
OUT="$ENGINE/lib/$NAME"
# Linked whole (every object, so that every extension's describe function is there) ...
WHOLE="duckdb_static core_functions_extension autocomplete_extension icu_extension json_extension parquet_extension duckdb_loadable_extensions duckdb_httplib httpfs_extension fts_extension"
# ... and what those use (OpenSSL for httpfs: only what is referenced).
USED="ssl crypto"
for lib in $WHOLE $USED; do [ -f "$ENGINE/lib/lib$lib.a" ] || fail "the engine has no lib$lib.a (scripts/fetch-duckdb.sh)"; done

if [ "${1:-}" != "--force" ] && [ -f "$OUT" ]; then
  stale=0
  for lib in $WHOLE $USED; do [ "$ENGINE/lib/lib$lib.a" -nt "$OUT" ] && stale=1; done
  [ "${BASH_SOURCE[0]}" -nt "$OUT" ] && stale=1
  if [ "$stale" = 0 ]; then echo "build-duckdb-dylib: $OUT is up to date"; exit 0; fi
fi

MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"
VERSION="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["duckdbVersion"])' "$ENGINE/source.json")"
# Work files beside the result, under names of their own; each is removed by name at the end.
WORK="$ROOT/build/duckdb-dylib-work"
mkdir -p "$WORK"
printf '_duckdb_*\n' > "$WORK/exports"

SLICES=()
for arch in arm64 x86_64; do
  ARGS=()
  for lib in $WHOLE; do ARGS+=("-Wl,-force_load,$ENGINE/lib/lib$lib.a"); done
  for lib in $USED; do ARGS+=("$ENGINE/lib/lib$lib.a"); done
  # (libcurl: httpfs makes its requests with the system's, as before. The grep takes out the
  # linker's notes about search paths the Command Line Tools do not have.)
  clang++ -arch "$arch" "-mmacosx-version-min=$MIN_OS" -dynamiclib -o "$WORK/$arch.dylib" \
    -install_name "@rpath/$NAME" -current_version "$VERSION" -compatibility_version "$VERSION" \
    "${ARGS[@]}" -lcurl -framework CoreFoundation -framework Security \
    -Wl,-exported_symbols_list,"$WORK/exports" -Wl,-dead_strip 2>&1 | { grep -v 'search path' || true; }
  [ -f "$WORK/$arch.dylib" ] || fail "the library did not link for $arch"
  SLICES+=("$WORK/$arch.dylib")
done
lipo -create "${SLICES[@]}" -output "$WORK/$NAME"
strip -x "$WORK/$NAME" 2>/dev/null

# ---- checks: both architectures, the minimum system, only the C API exported, every extension
# there, and a program linked against it says the version of the engine.
[ "$(lipo -archs "$WORK/$NAME" | tr ' ' '\n' | sort | tr '\n' ' ')" = "arm64 x86_64 " ] || fail "the library is not arm64 and x86_64"
for arch in arm64 x86_64; do
  min="$(vtool -arch "$arch" -show-build "$WORK/$NAME" | awk '$1 == "minos" {print $2}')"
  [ "$min" = "$MIN_OS" ] || fail "the $arch slice needs macOS $min, the app promises $MIN_OS"
  exported="$(nm -arch "$arch" -gU "$WORK/$NAME" | awk '{print $NF}')"
  other="$(printf '%s\n' "$exported" | grep -v '^_duckdb_' || true)"
  [ -z "$other" ] || fail "the library exports more than the C API ($arch): $(printf '%s' "$other" | head -3)"
  for symbol in duckdb_open_ext duckdb_register_static_extension duckdb_extension_core_functions_describe duckdb_extension_autocomplete_describe \
                duckdb_extension_icu_describe duckdb_extension_json_describe duckdb_extension_parquet_describe duckdb_extension_httpfs_describe \
                duckdb_extension_fts_describe duckdb_extension_loadable_extensions_describe duckdb_extension_httplib_describe; do
    printf '%s\n' "$exported" | grep -x "_$symbol" >/dev/null || fail "the library does not export $symbol ($arch)"
  done
done
printf '#include "duckdb.h"\n#include <stdio.h>\nint main(void) { puts(duckdb_library_version()); return 0; }\n' > "$WORK/probe.c"
cc -w -I "$ENGINE/include" "$WORK/probe.c" "$WORK/$NAME" -Wl,-rpath,"$WORK" -o "$WORK/probe" || fail "a program does not link against the library"
SAYS="$("$WORK/probe")"
[ "$SAYS" = "v$VERSION" ] || fail "the library says it is DuckDB '$SAYS', the engine is $VERSION"
mv "$WORK/$NAME" "$OUT"
rm -f "$WORK/exports" "$WORK/arm64.dylib" "$WORK/x86_64.dylib" "$WORK/probe.c" "$WORK/probe"
rmdir "$WORK" 2>/dev/null || true
echo "build-duckdb-dylib: $OUT (DuckDB $VERSION, arm64 and x86_64, $(du -h "$OUT" | cut -f1 | tr -d ' '), $(nm -arch arm64 -gU "$OUT" | wc -l | tr -d ' ') symbols exported)"
