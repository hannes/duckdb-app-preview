#!/usr/bin/env bash
# Builds DuckDB's httpfs extension (https://, s3:// and the like) as a static library for the
# engine inside the app, for one DuckDB version, arm64 and x86_64. Called by
# scripts/fetch-duckdb.sh, which keeps the result beside the engine; not meant to be run alone.
#
#   scripts/build-httpfs.sh <duckdb version X.Y.Z> <output directory>
#
# Why a build: DuckDB's installer offers the engine as static libraries, but httpfs only as a
# loadable extension, and a loadable extension cannot be shipped inside a notarized app (it
# cannot be signed again: DuckDB's own signature sits behind the Mach-O file). So the app
# links it, as DuckDB's own extension build does, from source:
#
#   1. the DuckDB sources of that version (github.com/duckdb/duckdb, tag v<version>): only its
#      headers and its build system are used, nothing of the engine is compiled into the app
#      from them;
#   2. duckdb-httpfs at the commit that this DuckDB version names for it
#      (.github/config/extensions/httpfs.cmake in those sources): the commit the official
#      httpfs extension of that version is built from. Nothing is pinned here; a DuckDB bump
#      brings its own httpfs along;
#   3. OpenSSL, which httpfs needs for hashing and encryption: version and SHA-256 are pinned
#      below (a third-party source, like Sparkle and SwiftTerm in Package.swift; bump
#      deliberately). Static, no command line tools, no engines, no modules.
#   libcurl, which httpfs uses for its requests, is the one macOS ships (/usr/lib/libcurl.4.dylib):
#   nothing of curl is built or bundled, and certificates are checked against the system's trust.
#
# Needs the Command Line Tools plus cmake and ninja (`brew install cmake ninja`); perl and make
# are part of macOS. Takes a few minutes per architecture; fetch-duckdb.sh runs it once per
# DuckDB version and keeps the result.
#
# Output: <out>/lib/libhttpfs_extension.a, libssl.a, libcrypto.a (universal), <out>/licenses/,
# and <out>/httpfs-source.json with every input (URL, commit, SHA-256) and the tools used.
set -euo pipefail

OPENSSL_VERSION=3.5.9
OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
# The app's deployment target (Package.swift, Resources/Info.plist).
MIN_OS=13.0

VER="${1:?usage: build-httpfs.sh <duckdb version> <output directory>}"
OUT="${2:?usage: build-httpfs.sh <duckdb version> <output directory>}"
fail() { echo "build-httpfs: $*" >&2; exit 1; }
say() { echo "$*" >&2; }
sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
[[ "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "'$VER' is not a release version (X.Y.Z)"
for tool in cmake ninja perl make cc lipo; do
  command -v "$tool" >/dev/null || fail "$tool not found. The static httpfs of the app's engine is built from source: brew install cmake ninja"
done

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
WORK="$OUT/work"
mkdir -p "$WORK/dl" "$WORK/src"

# fetch <url> <file>: downloads once; prints nothing.
fetch() {
  if [ ! -s "$2" ]; then
    say "build-httpfs: $1"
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

# The httpfs commit this DuckDB version is paired with.
PAIRING="$DUCK/.github/config/extensions/httpfs.cmake"
[ -f "$PAIRING" ] || fail "the DuckDB $VER sources do not say which httpfs belongs to them ($PAIRING is missing)"
HTTPFS_COMMIT="$(sed -n 's/^[[:space:]]*GIT_TAG[[:space:]]*\([0-9a-f]\{40\}\)[[:space:]]*$/\1/p' "$PAIRING" | head -1)"
[ -n "$HTTPFS_COMMIT" ] || fail "no httpfs commit (GIT_TAG with 40 hex digits) in $PAIRING"
grep -q 'github.com/duckdb/duckdb-httpfs' "$PAIRING" || fail "$PAIRING does not name github.com/duckdb/duckdb-httpfs"
HTTPFS_URL="https://github.com/duckdb/duckdb-httpfs/archive/$HTTPFS_COMMIT.tar.gz"
fetch "$HTTPFS_URL" "$WORK/dl/duckdb-httpfs-$HTTPFS_COMMIT.tar.gz"
HTTPFS="$WORK/src/duckdb-httpfs-$HTTPFS_COMMIT"
unpack "$WORK/dl/duckdb-httpfs-$HTTPFS_COMMIT.tar.gz" "$HTTPFS"

OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
fetch "$OPENSSL_URL" "$WORK/dl/openssl-$OPENSSL_VERSION.tar.gz"
[ "$(sha256 "$WORK/dl/openssl-$OPENSSL_VERSION.tar.gz")" = "$OPENSSL_SHA256" ] ||
  fail "checksum mismatch for openssl-$OPENSSL_VERSION.tar.gz: have $(sha256 "$WORK/dl/openssl-$OPENSSL_VERSION.tar.gz"), want $OPENSSL_SHA256"

CONFIG="$WORK/httpfs_static.cmake"
printf 'duckdb_extension_load(httpfs SOURCE_DIR %s INCLUDE_DIR %s/src/include)\n' "$HTTPFS" "$HTTPFS" > "$CONFIG"

build_arch() {  # arm64 | x86_64
  local arch="$1" target prefix ssl build
  case "$arch" in
    arm64) target=darwin64-arm64-cc ;;
    x86_64) target=darwin64-x86_64-cc ;;
  esac
  prefix="$WORK/openssl-$arch"
  if [ ! -f "$prefix/lib/libcrypto.a" ] || [ ! -f "$prefix/lib/libssl.a" ]; then
    say "build-httpfs: OpenSSL $OPENSSL_VERSION ($arch)"
    ssl="$WORK/src/openssl-$OPENSSL_VERSION-$arch"
    rm -rf "$ssl"; mkdir -p "$ssl"
    tar -xzf "$WORK/dl/openssl-$OPENSSL_VERSION.tar.gz" -C "$ssl" --strip-components=1 --no-same-owner --no-same-permissions
    # No directory of certificates or configuration on disk is ever consulted (the app verifies
    # TLS through the system's libcurl, not through OpenSSL).
    ( cd "$ssl" && ./Configure "$target" no-shared no-tests no-apps no-docs no-engine no-dso no-module no-legacy \
          --prefix="$prefix" --openssldir="/private/var/empty/duckdb-app-no-openssl-dir" "-mmacosx-version-min=$MIN_OS" > "$WORK/openssl-$arch-configure.log" 2>&1 \
        && make -j"$(sysctl -n hw.ncpu)" build_libs > "$WORK/openssl-$arch-build.log" 2>&1 \
        && make install_dev > "$WORK/openssl-$arch-install.log" 2>&1 ) || { tail -30 "$WORK"/openssl-"$arch"-*.log >&2; fail "OpenSSL ($arch) did not build"; }
  fi
  build="$WORK/build-$arch"
  if [ ! -f "$build/extension/httpfs/libhttpfs_extension.a" ]; then
    say "build-httpfs: httpfs ${HTTPFS_COMMIT:0:10} ($arch)"
    rm -rf "$build"
    cmake -G Ninja -S "$DUCK" -B "$build" \
      -DCMAKE_BUILD_TYPE=Release -DBUILD_SHELL=OFF -DBUILD_UNITTESTS=OFF -DEXTENSION_STATIC_BUILD=1 \
      -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_OS" \
      -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_USE_STATIC_LIBS=TRUE \
      -DDUCKDB_EXTENSION_CONFIGS="$CONFIG" \
      -DOVERRIDE_GIT_DESCRIBE="v$VER-0-g0000000000" -DEXT_VERSION_HTTPFS="${HTTPFS_COMMIT:0:10}" > "$WORK/httpfs-$arch-configure.log" 2>&1 ||
      { tail -30 "$WORK/httpfs-$arch-configure.log" >&2; fail "configuring httpfs ($arch) failed"; }
    # The extension only: nothing else of DuckDB is compiled.
    cmake --build "$build" --target httpfs_extension > "$WORK/httpfs-$arch-build.log" 2>&1 ||
      { tail -30 "$WORK/httpfs-$arch-build.log" >&2; fail "building httpfs ($arch) failed"; }
  fi
  [ "$(lipo -archs "$build/extension/httpfs/libhttpfs_extension.a")" = "$arch" ] || fail "libhttpfs_extension.a ($arch) has the wrong architecture"
}
build_arch arm64
build_arch x86_64

rm -rf "$OUT/lib" "$OUT/licenses"
mkdir -p "$OUT/lib" "$OUT/licenses"
lipo -create "$WORK/build-arm64/extension/httpfs/libhttpfs_extension.a" "$WORK/build-x86_64/extension/httpfs/libhttpfs_extension.a" -output "$OUT/lib/libhttpfs_extension.a"
for lib in libssl.a libcrypto.a; do
  lipo -create "$WORK/openssl-arm64/lib/$lib" "$WORK/openssl-x86_64/lib/$lib" -output "$OUT/lib/$lib"
done
nm -g "$OUT/lib/libhttpfs_extension.a" 2>/dev/null | grep "duckdb_extension_httpfs_describe" >/dev/null ||
  fail "libhttpfs_extension.a has no duckdb_extension_httpfs_describe"
cp "$HTTPFS/LICENSE" "$OUT/licenses/duckdb-httpfs-LICENSE.txt"
cp "$WORK/src/openssl-$OPENSSL_VERSION-arm64/LICENSE.txt" "$OUT/licenses/openssl-LICENSE.txt"

/usr/bin/python3 -I - "$OUT/httpfs-source.json" "$VER" "$DUCK_URL" "$(sha256 "$WORK/dl/duckdb-$VER.tar.gz")" \
  "$HTTPFS_COMMIT" "$HTTPFS_URL" "$(sha256 "$WORK/dl/duckdb-httpfs-$HTTPFS_COMMIT.tar.gz")" \
  "$OPENSSL_VERSION" "$OPENSSL_URL" "$OPENSSL_SHA256" "$MIN_OS" \
  "$(cmake --version | head -1)" "ninja $(ninja --version)" "$(cc --version | head -1)" <<'PY'
import json, sys, time
(out, version, duck_url, duck_sha, commit, httpfs_url, httpfs_sha, ssl_version, ssl_url, ssl_sha, min_os, cmake, ninja, cc) = sys.argv[1:15]
doc = {
    "duckdbVersion": version,
    "httpfsCommit": commit,
    "httpfsCommitFrom": ".github/config/extensions/httpfs.cmake of the DuckDB sources",
    "opensslVersion": ssl_version,
    "downloads": [
        {"what": "DuckDB sources (headers and build system only)", "url": duck_url, "sha256": duck_sha},
        {"what": "duckdb-httpfs sources", "url": httpfs_url, "sha256": httpfs_sha},
        {"what": "OpenSSL sources (version and checksum pinned in scripts/build-httpfs.sh)", "url": ssl_url, "sha256": ssl_sha},
    ],
    "built": "static libraries for arm64 and x86_64, macOS %s and later, joined with lipo" % min_os,
    "opensslConfigure": "no-shared no-tests no-apps no-docs no-engine no-dso no-module no-legacy",
    "libcurl": "not included: the system's /usr/lib/libcurl.4.dylib",
    "tools": [cmake, ninja, cc],
    "libraries": ["libhttpfs_extension.a", "libssl.a", "libcrypto.a"],
    "builtAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}
with open(out, "w", encoding="utf-8") as handle:
    json.dump(doc, handle, indent=2)
    handle.write("\n")
PY
# The sources and build trees (more than a gigabyte) are not kept: the libraries are the result.
rm -rf "$WORK"
say "build-httpfs: httpfs ${HTTPFS_COMMIT:0:10} for DuckDB $VER and OpenSSL $OPENSSL_VERSION, arm64 and x86_64 -> $OUT/lib"
