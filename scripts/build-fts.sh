#!/usr/bin/env bash
# Builds DuckDB's full-text search extension (fts: PRAGMA create_fts_index, match_bm25, stem)
# as a static library for the engine inside the app, for one DuckDB version, arm64 and x86_64.
# Called by scripts/fetch-duckdb.sh, which keeps the result beside the engine; not meant to be
# run alone.
#
#   scripts/build-fts.sh <duckdb version X.Y.Z> <output directory>
#
# Why a build: DuckDB's static archive (duckdb-static-libs-osx-*.tar.gz) has core_functions,
# autocomplete, icu, json, parquet, tpch and tpcds, and no fts; the installer offers fts only
# as a loadable extension, which cannot be shipped inside a notarized app (see
# scripts/build-httpfs.sh). fts is not in the DuckDB source tree either: it lives in
# github.com/duckdb/duckdb-fts. So the app links it, as DuckDB's own extension build does,
# from source:
#
#   1. the DuckDB sources of that version (github.com/duckdb/duckdb, tag v<version>): only its
#      headers and its build system are used, nothing of the engine is compiled into the app
#      from them;
#   2. duckdb-fts at the commit that this DuckDB version names for it
#      (.github/config/extensions/fts.cmake in those sources), with the patches DuckDB applies
#      to it (.github/patches/extensions/fts/*.patch, in order): what the official fts
#      extension of that version is built from. Nothing is pinned here; a DuckDB bump brings
#      its own fts along. The Snowball stemmers it needs are part of duckdb-fts (third_party).
#
# fts needs json at run time, which the engine links already. No other dependency.
#
# Needs the Command Line Tools plus cmake and ninja (`brew install cmake ninja`). About a
# minute per architecture; fetch-duckdb.sh runs it once per DuckDB version and keeps the result.
#
# Output: <out>/lib/libfts_extension.a (universal), <out>/licenses/, and <out>/fts-source.json
# with every input (URL, commit, SHA-256, patches) and the tools used.
set -euo pipefail

# The app's deployment target (Package.swift, Resources/Info.plist).
MIN_OS=13.0

VER="${1:?usage: build-fts.sh <duckdb version> <output directory>}"
OUT="${2:?usage: build-fts.sh <duckdb version> <output directory>}"
fail() { echo "build-fts: $*" >&2; exit 1; }
say() { echo "$*" >&2; }
sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
[[ "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "'$VER' is not a release version (X.Y.Z)"
for tool in cmake ninja patch cc lipo; do
  command -v "$tool" >/dev/null || fail "$tool not found. The static fts of the app's engine is built from source: brew install cmake ninja"
done

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
WORK="$OUT/work"
mkdir -p "$WORK/dl" "$WORK/src"

# fetch <url> <file>: downloads once; prints nothing.
fetch() {
  if [ ! -s "$2" ]; then
    say "build-fts: $1"
    curl --fail --silent --show-error --location --retry 3 --max-time 900 -o "$2.part" "$1" || fail "download failed: $1"
    mv "$2.part" "$2"
  fi
}
# unpack <archive> <directory that must appear>: each archive into the sources directory.
unpack() {
  [ -d "$2" ] || tar -xzf "$1" -C "$WORK/src" --no-same-owner --no-same-permissions
  [ -d "$2" ] || fail "$(basename "$1") did not unpack to $(basename "$2")"
}

DUCK_URL="https://github.com/duckdb/duckdb/archive/refs/tags/v$VER.tar.gz"
fetch "$DUCK_URL" "$WORK/dl/duckdb-$VER.tar.gz"
DUCK="$WORK/src/duckdb-$VER"
unpack "$WORK/dl/duckdb-$VER.tar.gz" "$DUCK"

# The fts commit this DuckDB version is paired with.
PAIRING="$DUCK/.github/config/extensions/fts.cmake"
[ -f "$PAIRING" ] || fail "the DuckDB $VER sources do not say which fts belongs to them ($PAIRING is missing)"
FTS_COMMIT="$(sed -n 's/^[[:space:]]*GIT_TAG[[:space:]]*\([0-9a-f]\{40\}\)[[:space:]]*$/\1/p' "$PAIRING" | head -1)"
[ -n "$FTS_COMMIT" ] || fail "no fts commit (GIT_TAG with 40 hex digits) in $PAIRING"
grep -q 'github.com/duckdb/duckdb-fts' "$PAIRING" || fail "$PAIRING does not name github.com/duckdb/duckdb-fts"
FTS_URL="https://github.com/duckdb/duckdb-fts/archive/$FTS_COMMIT.tar.gz"
fetch "$FTS_URL" "$WORK/dl/duckdb-fts-$FTS_COMMIT.tar.gz"
FTS="$WORK/src/duckdb-fts-$FTS_COMMIT"
# Always from the archive: the patches below must meet the sources as they were published.
rm -rf "$FTS"
unpack "$WORK/dl/duckdb-fts-$FTS_COMMIT.tar.gz" "$FTS"

# The patches DuckDB's own build applies to that commit (APPLY_PATCHES in the pairing), in order.
PATCHES=""
if grep -q 'APPLY_PATCHES' "$PAIRING"; then
  [ -d "$DUCK/.github/patches/extensions/fts" ] || fail "$PAIRING asks for patches, and the DuckDB sources have none for fts"
  for file in "$DUCK"/.github/patches/extensions/fts/*.patch; do
    [ -f "$file" ] || continue
    ( cd "$FTS" && patch -p1 --forward --silent < "$file" ) > "$WORK/patch.log" 2>&1 || { cat "$WORK/patch.log" >&2; fail "$(basename "$file") does not apply to duckdb-fts ${FTS_COMMIT:0:10}"; }
    PATCHES="$PATCHES$(basename "$file")=$(sha256 "$file") "
  done
  [ -n "$PATCHES" ] || fail "$PAIRING asks for patches, and the DuckDB sources have none for fts"
fi

CONFIG="$WORK/fts_static.cmake"
printf 'duckdb_extension_load(fts SOURCE_DIR %s INCLUDE_DIR %s/src/include)\n' "$FTS" "$FTS" > "$CONFIG"

build_arch() {  # arm64 | x86_64
  local arch="$1" build
  build="$WORK/build-$arch"
  say "build-fts: fts ${FTS_COMMIT:0:10} ($arch)"
  rm -rf "$build"
  cmake -G Ninja -S "$DUCK" -B "$build" \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_SHELL=OFF -DBUILD_UNITTESTS=OFF -DEXTENSION_STATIC_BUILD=1 \
    -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_OS" \
    -DDUCKDB_EXTENSION_CONFIGS="$CONFIG" \
    -DOVERRIDE_GIT_DESCRIBE="v$VER-0-g0000000000" -DEXT_VERSION_FTS="${FTS_COMMIT:0:10}" > "$WORK/fts-$arch-configure.log" 2>&1 ||
    { tail -30 "$WORK/fts-$arch-configure.log" >&2; fail "configuring fts ($arch) failed"; }
  # The extension only: nothing else of DuckDB is compiled.
  cmake --build "$build" --target fts_extension > "$WORK/fts-$arch-build.log" 2>&1 ||
    { tail -30 "$WORK/fts-$arch-build.log" >&2; fail "building fts ($arch) failed"; }
  [ "$(lipo -archs "$build/extension/fts/libfts_extension.a")" = "$arch" ] || fail "libfts_extension.a ($arch) has the wrong architecture"
}
build_arch arm64
build_arch x86_64

rm -rf "$OUT/lib" "$OUT/licenses"
mkdir -p "$OUT/lib" "$OUT/licenses"
lipo -create "$WORK/build-arm64/extension/fts/libfts_extension.a" "$WORK/build-x86_64/extension/fts/libfts_extension.a" -output "$OUT/lib/libfts_extension.a"
nm -g "$OUT/lib/libfts_extension.a" 2>/dev/null | grep "duckdb_extension_fts_describe" >/dev/null ||
  fail "libfts_extension.a has no duckdb_extension_fts_describe"
cp "$FTS/LICENSE" "$OUT/licenses/duckdb-fts-LICENSE.txt"
# The stemmers are Snowball's (BSD), carried in duckdb-fts.
SNOWBALL_LICENSE="$(find "$FTS/third_party/snowball" -maxdepth 2 \( -iname 'COPYING*' -o -iname 'LICENSE*' \) -type f | head -1)"
[ -z "$SNOWBALL_LICENSE" ] || cp "$SNOWBALL_LICENSE" "$OUT/licenses/snowball-LICENSE.txt"

/usr/bin/python3 -I - "$OUT/fts-source.json" "$VER" "$DUCK_URL" "$(sha256 "$WORK/dl/duckdb-$VER.tar.gz")" \
  "$FTS_COMMIT" "$FTS_URL" "$(sha256 "$WORK/dl/duckdb-fts-$FTS_COMMIT.tar.gz")" "$MIN_OS" "$PATCHES" \
  "$(cmake --version | head -1)" "ninja $(ninja --version)" "$(cc --version | head -1)" <<'PY'
import json, sys, time
(out, version, duck_url, duck_sha, commit, fts_url, fts_sha, min_os, patches, cmake, ninja, cc) = sys.argv[1:13]
doc = {
    "duckdbVersion": version,
    "ftsCommit": commit,
    "ftsCommitFrom": ".github/config/extensions/fts.cmake of the DuckDB sources",
    "patches": [{"file": name, "sha256": sha, "from": ".github/patches/extensions/fts of the DuckDB sources"}
                for name, sha in (item.split("=") for item in patches.split())],
    "downloads": [
        {"what": "DuckDB sources (headers, build system and the patches for fts)", "url": duck_url, "sha256": duck_sha},
        {"what": "duckdb-fts sources (with the Snowball stemmers)", "url": fts_url, "sha256": fts_sha},
    ],
    "built": "a static library for arm64 and x86_64, macOS %s and later, joined with lipo" % min_os,
    "tools": [cmake, ninja, cc],
    "libraries": ["libfts_extension.a"],
    "builtAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}
with open(out, "w", encoding="utf-8") as handle:
    json.dump(doc, handle, indent=2)
    handle.write("\n")
PY
# The sources and build trees are not kept: the library is the result.
rm -rf "$WORK"
say "build-fts: fts ${FTS_COMMIT:0:10} for DuckDB $VER, arm64 and x86_64 -> $OUT/lib"
