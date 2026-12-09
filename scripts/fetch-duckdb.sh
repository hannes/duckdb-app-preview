#!/usr/bin/env bash
# Fetches the official DuckDB CLI for macOS the way DuckDB's own installer does
# (https://install.duckdb.org, source: github.com/duckdb/duckdb-install-scripts), checks it,
# and leaves it in build/duckdb/<version>/ for scripts/build-app.sh.
#
#   scripts/fetch-duckdb.sh             prints the directory it filled, on stdout (last line)
#
# Two things are fetched, both of the same version: the CLI (sections 1 to 4) and the engine
# the app links for its own windows (section 5: static libraries and C headers, in
# <dest>/engine, with build/engine pointing at them). Two more are built for that engine, which
# needs cmake and ninja: httpfs (section 6, scripts/build-httpfs.sh) and full-text search
# (section 7, scripts/build-fts.sh). At the end all of the engine's libraries are linked into
# the one dynamic library the app and its Quick Look extension load (section 8,
# scripts/build-duckdb-dylib.sh; a few seconds, nothing is compiled).
#
# Which version: $DUCKDB_VERSION when set (a leading "v" is dropped), else the latest stable
# release named by https://duckdb.org/data/latest_stable_version.txt. Only releases (X.Y.Z).
#
# From where: https://install.duckdb.org/v<version>/, as install.sh:
#   2.x and later   duckdb-cli-<dist>.tar.gz   (a tar with one member, duckdb)
#   1.x             duckdb_cli-<dist>.gz       (the gzipped binary)
# with <dist> = osx-universal. If there is no universal build, osx-arm64 and osx-amd64 are
# fetched and joined with lipo.
#
# Nothing is pinned in the repository: no version, no checksum. What is checked instead, before
# the binary is run or bundled:
#   - its code signature is valid and is a Developer ID signature of DuckDB's team
#     ($DUCKDB_TEAM_ID, default 7NCTQWA3HA): checked as a code requirement, per architecture
#   - it has both architectures (arm64, x86_64)
#   - `duckdb --version` says the version that was asked for
# A download is untrusted until then: each one is unpacked in its own new directory, and only
# the one member named duckdb is taken out of an archive.
#
# What was used is recorded in build/duckdb/<version>/source.json: version, how it was chosen,
# each URL with the SHA-256 of what it served, the SHA-256 of the binary.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEAM_ID="${DUCKDB_TEAM_ID:-7NCTQWA3HA}"
BASE_URL="https://install.duckdb.org"
LATEST_URL="https://duckdb.org/data/latest_stable_version.txt"
fail() { echo "fetch-duckdb: $*" >&2; exit 1; }
say() { echo "$*" >&2; }
sha256() { shasum -a 256 "$1" | awk '{print $1}'; }

# ---- 1. the version
if [ -n "${DUCKDB_VERSION:-}" ]; then
  VER="${DUCKDB_VERSION#v}"
  CHOSEN="DUCKDB_VERSION"
else
  VER="$(curl --fail --silent --show-error --location --retry 3 --max-time 60 "$LATEST_URL")" ||
    fail "could not read the latest stable version from $LATEST_URL (set DUCKDB_VERSION to build offline from the cache)"
  VER="$(printf '%s' "$VER" | tr -d '[:space:]')"
  VER="${VER#v}"
  CHOSEN="$LATEST_URL"
fi
[[ "$VER" =~ ^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$ ]] ||
  fail "'$VER' is not a release version (X.Y.Z)"

DEST="$ROOT/build/duckdb/$VER"
# Developer ID Application, issued by Apple, for this team. Stronger than reading the
# TeamIdentifier line: the certificate chain itself must say so.
REQUIREMENT="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$TEAM_ID\""

# verify <binary> <what>: signature and team, for every architecture in it.
verify_signature() {
  local bin="$1" what="$2" arch
  for arch in $(lipo -archs "$bin"); do
    codesign --verify --strict --arch "$arch" -R="$REQUIREMENT" "$bin" 2>/dev/null ||
      fail "$what ($arch): the code signature is missing, broken, or not a Developer ID signature of team $TEAM_ID"
  done
  [ "$(codesign -dv "$bin" 2>&1 | sed -n 's/^TeamIdentifier=//p')" = "$TEAM_ID" ] ||
    fail "$what: TeamIdentifier is not $TEAM_ID"
}
# The version a verified binary reports: "v2.0.0 (Name) abcdef" -> 2.0.0
reported_version() {
  env -u AI_AGENT HOME=/var/empty "$1" --version 2>/dev/null | sed -n 's/^v\([0-9][0-9.]*\)[[:space:]].*$/\1/p' | head -1
}
check_binary() {
  local bin="$1" archs
  [ -f "$bin" ] && [ ! -L "$bin" ] || fail "$bin is not a regular file"
  archs=" $(lipo -archs "$bin" 2>/dev/null) "
  case "$archs" in *" arm64 "*) ;; *) fail "the CLI has no arm64 slice (has:$archs)" ;; esac
  case "$archs" in *" x86_64 "*) ;; *) fail "the CLI has no x86_64 slice (has:$archs)" ;; esac
  verify_signature "$bin" "the DuckDB CLI"
  # Only now is it run. (The host runs its own architecture; the other slice carries the same
  # team's signature, checked above.)
  local got; got="$(reported_version "$bin")"
  [ "$got" = "$VER" ] || fail "the CLI reports version '${got:-?}', expected $VER"
}

# ---- 2. already there? Checked again in full; the cache is not trusted more than a download.
CLI_READY=""
if [ -x "$DEST/duckdb" ] && [ -s "$DEST/source.json" ] &&
   [ "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("binarySha256",""))' "$DEST/source.json" 2>/dev/null)" = "$(sha256 "$DEST/duckdb")" ]; then
  check_binary "$DEST/duckdb"
  say "fetch-duckdb: DuckDB $VER (chosen by $CHOSEN) is already in $DEST; signature and version checked again"
  CLI_READY=1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/duckdb-fetch.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

if [ -z "$CLI_READY" ]; then
# ---- 3. download, each archive into its own new directory
case "$VER" in
  1.*) NAME_FMT="duckdb_cli-%s.gz" ;;
  *)   NAME_FMT="duckdb-cli-%s.tar.gz" ;;
esac
SOURCES="$WORK/sources.tsv"   # url <tab> sha256, one line per download
: > "$SOURCES"

# fetch_dist <dist>: downloads and unpacks into $WORK/<dist>/bin/duckdb. Returns 1 if the
# server has no such file; any other problem is fatal.
fetch_dist() {
  local dist="$1" name url code dir
  # shellcheck disable=SC2059
  name="$(printf "$NAME_FMT" "$dist")"
  url="$BASE_URL/v$VER/$name"
  dir="$WORK/$dist"
  mkdir -p "$dir/dl" "$dir/bin"
  say "fetch-duckdb: $url"
  code="$(curl --silent --show-error --location --retry 3 --max-time 900 -o "$dir/dl/$name" -w '%{http_code}' "$url")" ||
    fail "download failed: $url"
  case "$code" in
    200) ;;
    403|404) rm -rf "$dir"; return 1 ;;
    *) fail "download failed with HTTP $code: $url" ;;
  esac
  printf '%s\t%s\n' "$url" "$(sha256 "$dir/dl/$name")" >> "$SOURCES"
  case "$name" in
    *.tar.gz)
      # Only the member "duckdb", a plain file, whatever else the archive may hold.
      [ "$(tar -tzf "$dir/dl/$name" | grep -c -x -e 'duckdb' -e './duckdb')" = "1" ] ||
        fail "$name does not contain exactly one duckdb"
      tar -xzf "$dir/dl/$name" -C "$dir/bin" --no-same-owner --no-same-permissions "$(tar -tzf "$dir/dl/$name" | grep -x -e 'duckdb' -e './duckdb')"
      ;;
    *.gz)
      gunzip -c "$dir/dl/$name" > "$dir/bin/duckdb"
      ;;
  esac
  [ -f "$dir/bin/duckdb" ] && [ ! -L "$dir/bin/duckdb" ] || fail "$name did not unpack to a file named duckdb"
  chmod 755 "$dir/bin/duckdb"
  xattr -c "$dir/bin/duckdb" 2>/dev/null || true
}

if fetch_dist osx-universal; then
  BIN="$WORK/osx-universal/bin/duckdb"
  HOW="universal build as served"
else
  say "fetch-duckdb: no universal build for $VER; fetching both architectures"
  fetch_dist osx-arm64 || fail "no osx-arm64 build of DuckDB $VER at $BASE_URL"
  fetch_dist osx-amd64 || fail "no osx-amd64 build of DuckDB $VER at $BASE_URL"
  # Each half is checked before the two are joined. Joining keeps each slice's own signature.
  verify_signature "$WORK/osx-arm64/bin/duckdb" "the arm64 CLI"
  verify_signature "$WORK/osx-amd64/bin/duckdb" "the x86_64 CLI"
  mkdir -p "$WORK/joined"
  lipo -create "$WORK/osx-arm64/bin/duckdb" "$WORK/osx-amd64/bin/duckdb" -output "$WORK/joined/duckdb"
  BIN="$WORK/joined/duckdb"
  HOW="osx-arm64 and osx-amd64 joined with lipo"
fi

# ---- 4. check, then keep
check_binary "$BIN"
MINOS="$(vtool -show-build "$BIN" | awk '$1 == "minos" {print $2}' | sort -t. -k1,1n -k2,2n | tail -1)"
rm -rf "$DEST"
mkdir -p "$DEST"
cp "$BIN" "$DEST/duckdb"
/usr/bin/python3 -I - "$DEST/source.json" "$VER" "$CHOSEN" "$HOW" "$(sha256 "$DEST/duckdb")" "$TEAM_ID" "${MINOS:-}" "$SOURCES" <<'PY'
import json, sys, time
out, version, chosen, how, binary_sha, team, minos, sources = sys.argv[1:9]
downloads = []
with open(sources, encoding="utf-8") as handle:
    for line in handle:
        url, sha = line.rstrip("\n").split("\t")
        downloads.append({"url": url, "sha256": sha})
doc = {
    "duckdbVersion": version,
    "versionChosenBy": chosen,
    "downloads": downloads,
    "assembled": how,
    "binarySha256": binary_sha,
    "signatureTeamId": team,
    "minimumSystemVersion": minos,
    "fetchedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}
with open(out, "w", encoding="utf-8") as handle:
    json.dump(doc, handle, indent=2)
    handle.write("\n")
PY
say "fetch-duckdb: DuckDB $VER (chosen by $CHOSEN), $HOW"
while IFS=$'\t' read -r url sha; do say "  $url"; say "    sha256 $sha"; done < "$SOURCES"
say "  signature: Developer ID, team $TEAM_ID; --version reports $VER; minimum macOS ${MINOS:-?}"
say "  -> $DEST/duckdb (sha256 $(sha256 "$DEST/duckdb"))"
fi   # the CLI

# ---- 5. the engine for the app's own windows: DuckDB's static libraries of the same version
#
# The app's UI mode runs DuckDB in its own process (Sources/CDuckDB, Sources/DuckDBEngine). What
# it links is what DuckDB's installer offers as the "static" component (DUCKDB_INSTALL=static):
#   https://install.duckdb.org/v<version>/duckdb-static-libs-osx-{arm64,amd64}.tar.gz
# There is no universal archive; the two are joined with lipo. Kept from them: the engine and
# the extensions the official CLI links too (core_functions, autocomplete, icu, json, parquet),
# what INSTALL and LOAD need (duckdb_loadable_extensions, duckdb_httplib), and the C headers.
#
# These archives carry no signature. What is checked instead: every expected member is there
# and is a plain file, both archives have the same headers, each library has its architecture,
# and a three-line C program linked against the engine reports the version that was asked for
# (the Swift tests check that again for the linked package). URL and SHA-256 of each download
# are recorded in <dest>/engine/source.json.
ENGINE="$DEST/engine"
ENGINE_LINK="$ROOT/build/engine"      # what Package.swift reads; points at the version fetched last
ENGINE_LIBS="duckdb_static core_functions_extension autocomplete_extension icu_extension json_extension parquet_extension duckdb_loadable_extensions duckdb_httplib"
ENGINE_HEADERS="duckdb.h duckdb_v2.h duckdb_static_extension.h"

# engine_version <dir>: what the engine in <dir> says it is, e.g. v2.0.1 (host architecture).
engine_version() {
  local dir="$1" probe="$WORK/probe"
  mkdir -p "$probe"
  printf '#include <stdio.h>\n#include "duckdb.h"\nint main(void) { puts(duckdb_library_version()); return 0; }\n' > "$probe/probe.c"
  cc -w -I "$dir/include" "$probe/probe.c" "$dir/lib/libduckdb_static.a" -lc++ -o "$probe/probe" 2>"$probe/log" ||
    { cat "$probe/log" >&2; return 1; }
  "$probe/probe"
}
check_engine() {
  local dir="$1" lib header got archs
  for lib in $ENGINE_LIBS; do
    [ -f "$dir/lib/lib$lib.a" ] && [ ! -L "$dir/lib/lib$lib.a" ] || fail "the engine has no lib$lib.a"
    archs=" $(lipo -archs "$dir/lib/lib$lib.a" 2>/dev/null) "
    case "$archs" in *" arm64 "*) ;; *) fail "lib$lib.a has no arm64 slice (has:$archs)" ;; esac
    case "$archs" in *" x86_64 "*) ;; *) fail "lib$lib.a has no x86_64 slice (has:$archs)" ;; esac
  done
  for header in $ENGINE_HEADERS; do
    [ -s "$dir/include/$header" ] || fail "the engine has no $header"
  done
  got="$(engine_version "$dir")" || fail "a program linked against the engine does not build"
  [ "$got" = "v$VER" ] || fail "the engine reports version '${got:-?}', expected v$VER"
}
link_engine() {
  # A header whose name is the instruction: Sources/CDuckDB/include/shim.h includes it first, so
  # that a build without the engine stops with "'run-scripts-fetch-duckdb-first.h' file not found".
  printf '// Written by scripts/fetch-duckdb.sh: the DuckDB engine of the app is here.\n#define DUCKDB_APP_ENGINE_VERSION "%s"\n' "$VER" \
    > "$ENGINE/include/run-scripts-fetch-duckdb-first.h"
  mkdir -p "$ROOT/build"
  rm -f "$ENGINE_LINK"
  ln -s "duckdb/$VER/engine" "$ENGINE_LINK"
}

ENGINE_READY=""
if [ -s "$ENGINE/source.json" ] && [ -d "$ENGINE/lib" ]; then
  check_engine "$ENGINE"
  say "fetch-duckdb: the engine (static libraries) of DuckDB $VER is already in $ENGINE; contents and version checked again"
  ENGINE_READY=1
fi

if [ -z "$ENGINE_READY" ]; then
ENGINE_SOURCES="$WORK/engine-sources.tsv"
: > "$ENGINE_SOURCES"
STAGE="$WORK/engine"
mkdir -p "$STAGE/lib" "$STAGE/include"
for dist in osx-arm64 osx-amd64; do
  name="duckdb-static-libs-$dist.tar.gz"
  url="$BASE_URL/v$VER/$name"
  dir="$WORK/static-$dist"
  mkdir -p "$dir/dl" "$dir/out"
  say "fetch-duckdb: $url"
  code="$(curl --silent --show-error --location --retry 3 --max-time 900 -o "$dir/dl/$name" -w '%{http_code}' "$url")" ||
    fail "download failed: $url"
  [ "$code" = "200" ] || fail "download failed with HTTP $code: $url (static libraries exist for DuckDB 2.0 and later)"
  printf '%s\t%s\n' "$url" "$(sha256 "$dir/dl/$name")" >> "$ENGINE_SOURCES"
  # Only the members that are wanted, each exactly once, whatever else the archive may hold.
  members=""
  for lib in $ENGINE_LIBS; do members="$members lib$lib.a"; done
  for member in $members $ENGINE_HEADERS; do
    found="$(tar -tzf "$dir/dl/$name" | grep -x -e "$member" -e "./$member" || true)"
    [ "$(printf '%s\n' "$found" | grep -c .)" = "1" ] || fail "$name does not contain exactly one $member"
    tar -xzf "$dir/dl/$name" -C "$dir/out" --no-same-owner --no-same-permissions "$found"
    [ -f "$dir/out/$member" ] && [ ! -L "$dir/out/$member" ] || fail "$name: $member is not a plain file"
  done
done
for header in $ENGINE_HEADERS; do
  cmp -s "$WORK/static-osx-arm64/out/$header" "$WORK/static-osx-amd64/out/$header" ||
    fail "$header differs between the arm64 and the amd64 archive"
  cp "$WORK/static-osx-arm64/out/$header" "$STAGE/include/$header"
done
for lib in $ENGINE_LIBS; do
  [ "$(lipo -archs "$WORK/static-osx-arm64/out/lib$lib.a")" = "arm64" ] || fail "lib$lib.a of the arm64 archive is not arm64"
  [ "$(lipo -archs "$WORK/static-osx-amd64/out/lib$lib.a")" = "x86_64" ] || fail "lib$lib.a of the amd64 archive is not x86_64"
  lipo -create "$WORK/static-osx-arm64/out/lib$lib.a" "$WORK/static-osx-amd64/out/lib$lib.a" -output "$STAGE/lib/lib$lib.a"
done
check_engine "$STAGE"
/usr/bin/python3 -I - "$STAGE/source.json" "$VER" "$ENGINE_SOURCES" "$ENGINE_LIBS" "$ENGINE_HEADERS" <<'PY'
import json, sys, time
out, version, sources, libs, headers = sys.argv[1:6]
downloads = []
with open(sources, encoding="utf-8") as handle:
    for line in handle:
        url, sha = line.rstrip("\n").split("\t")
        downloads.append({"url": url, "sha256": sha})
doc = {
    "duckdbVersion": version,
    "downloads": downloads,
    "assembled": "osx-arm64 and osx-amd64 static libraries joined with lipo",
    "libraries": ["lib%s.a" % name for name in libs.split()],
    "headers": headers.split(),
    "libraryVersion": "v" + version,
    "fetchedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}
with open(out, "w", encoding="utf-8") as handle:
    json.dump(doc, handle, indent=2)
    handle.write("\n")
PY
rm -rf "$ENGINE"
mv "$STAGE" "$ENGINE"
say "fetch-duckdb: the engine of DuckDB $VER: static libraries, arm64 and x86_64 joined with lipo"
while IFS=$'\t' read -r url sha; do say "  $url"; say "    sha256 $sha"; done < "$ENGINE_SOURCES"
say "  no signature to check; duckdb_library_version() of a linked program reports v$VER"
say "  -> $ENGINE"
fi   # the engine

# ---- 6. httpfs for the engine, built from source
#
# The app ships https:// and s3:// support inside its engine. DuckDB's download has httpfs only
# as a loadable extension, so scripts/build-httpfs.sh builds it as a static library: from the
# httpfs commit that the DuckDB sources of this version name, with OpenSSL (pinned there), for
# both architectures. Once per DuckDB version; the result is kept in <dest>/httpfs and its
# three libraries are put beside the engine's. A DuckDB version without a matching httpfs (or a
# Mac without cmake and ninja) fails here, with the reason: the app is not built without it.
HTTPFS_LIBS="httpfs_extension ssl crypto"
httpfs_ready() {
  local lib
  [ -s "$DEST/httpfs/httpfs-source.json" ] || return 1
  for lib in $HTTPFS_LIBS; do
    [ -f "$DEST/httpfs/lib/lib$lib.a" ] || return 1
    case " $(lipo -archs "$DEST/httpfs/lib/lib$lib.a" 2>/dev/null) " in *" arm64 "*) ;; *) return 1 ;; esac
    case " $(lipo -archs "$DEST/httpfs/lib/lib$lib.a" 2>/dev/null) " in *" x86_64 "*) ;; *) return 1 ;; esac
  done
  [ "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("duckdbVersion",""))' "$DEST/httpfs/httpfs-source.json" 2>/dev/null)" = "$VER" ]
}
if httpfs_ready; then
  say "fetch-duckdb: httpfs for the engine of DuckDB $VER is already in $DEST/httpfs"
else
  say "fetch-duckdb: building httpfs for the engine (a few minutes, once per DuckDB version)"
  "$ROOT/scripts/build-httpfs.sh" "$VER" "$DEST/httpfs" || fail "httpfs for the engine could not be built (scripts/build-httpfs.sh); the app needs it"
  httpfs_ready || fail "scripts/build-httpfs.sh left no complete httpfs in $DEST/httpfs"
fi
for lib in $HTTPFS_LIBS; do
  cmp -s "$DEST/httpfs/lib/lib$lib.a" "$ENGINE/lib/lib$lib.a" 2>/dev/null || cp "$DEST/httpfs/lib/lib$lib.a" "$ENGINE/lib/lib$lib.a"
done
mkdir -p "$ENGINE/licenses"
cp "$DEST/httpfs/licenses/duckdb-httpfs-LICENSE.txt" "$DEST/httpfs/licenses/openssl-LICENSE.txt" "$ENGINE/licenses/"
cp "$DEST/httpfs/httpfs-source.json" "$ENGINE/httpfs-source.json"
# ---- 7. full-text search (fts) for the engine, built from source
#
# The app searches its documentation with DuckDB's fts extension (PRAGMA create_fts_index,
# match_bm25). DuckDB's static archive has no fts (it has core_functions, autocomplete, icu,
# json, parquet, tpch, tpcds), so scripts/build-fts.sh builds it as a static library, as
# httpfs above: from the duckdb-fts commit that the DuckDB sources of this version name, with
# the patches they carry for it, for both architectures. Once per DuckDB version; the result
# is kept in <dest>/fts and its library is put beside the engine's.
fts_ready() {
  [ -s "$DEST/fts/fts-source.json" ] && [ -f "$DEST/fts/lib/libfts_extension.a" ] || return 1
  case " $(lipo -archs "$DEST/fts/lib/libfts_extension.a" 2>/dev/null) " in *" arm64 "*) ;; *) return 1 ;; esac
  case " $(lipo -archs "$DEST/fts/lib/libfts_extension.a" 2>/dev/null) " in *" x86_64 "*) ;; *) return 1 ;; esac
  [ "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("duckdbVersion",""))' "$DEST/fts/fts-source.json" 2>/dev/null)" = "$VER" ]
}
if fts_ready; then
  say "fetch-duckdb: fts for the engine of DuckDB $VER is already in $DEST/fts"
else
  say "fetch-duckdb: building fts for the engine (a minute or two, once per DuckDB version)"
  "$ROOT/scripts/build-fts.sh" "$VER" "$DEST/fts" || fail "fts for the engine could not be built (scripts/build-fts.sh); the app needs it"
  fts_ready || fail "scripts/build-fts.sh left no complete fts in $DEST/fts"
fi
cmp -s "$DEST/fts/lib/libfts_extension.a" "$ENGINE/lib/libfts_extension.a" 2>/dev/null || cp "$DEST/fts/lib/libfts_extension.a" "$ENGINE/lib/libfts_extension.a"
cp "$DEST/fts/licenses/"*.txt "$ENGINE/licenses/"
cp "$DEST/fts/fts-source.json" "$ENGINE/fts-source.json"
link_engine
say "  -> build/engine points at $ENGINE"

# ---- 8. the engine as one dynamic library
#
# What the package links on the Mac (Package.swift) and what the bundle carries in
# Contents/Frameworks: every library above, linked whole into build/engine/lib/libduckdb-app.dylib.
# Does nothing when the library is newer than the archives.
"$ROOT/scripts/build-duckdb-dylib.sh" >&2 || fail "the engine's dynamic library could not be built (scripts/build-duckdb-dylib.sh)"
echo "$DEST"
