#!/usr/bin/env bash
# Builds the sample data of the start page: the Palmer penguins as two Parquet files.
#
#   scripts/build-demo-data.sh          prints the folder it filled, on stdout (last line)
#
# From where: the two CSV files of the palmerpenguins R package, version 0.1.0, at a pinned
# commit of its repository; each is checked against the SHA-256 pinned below before anything
# reads it. Licence: CC0 1.0 (ThirdParty/palmerpenguins/NOTICE.md has the citations).
#
# With what: the DuckDB command line client that scripts/fetch-duckdb.sh left in
# build/duckdb/<version>/ ($DUCKDB to use another), run with a home of its own, so that no
# ~/.duckdbrc is read and nothing is written outside build/.
#
# Into: build/demo/penguins/ (penguins.parquet, penguins_raw.parquet, NOTICE.md and
# source.json: the URLs, the sums of what they served and of what was made, the DuckDB version).
# Nothing here goes into the bundle by itself: that is one copy in scripts/build-app.sh, to
# Contents/Resources/Demo/penguins, when the sample is wanted in the app.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMMIT="e5bfd5f2c7da95b0823e9501b9013eb2ef124fa7"      # tag v0.1.0
BASE_URL="https://raw.githubusercontent.com/allisonhorst/palmerpenguins/$COMMIT/inst/extdata"
SUM_PENGUINS="f204db2c753b0937caac3cb35258562c14f073e4bbc76be24b4c51ce22767a93"
SUM_RAW="144f623143c9360fd77322a4f86acb06dc198814dbd2669724c63e6457b907bd"
fail() { echo "build-demo-data: $*" >&2; exit 1; }

DUCKDB="${DUCKDB:-}"
if [ -z "$DUCKDB" ]; then
  DUCKDB="$(ls -d "$ROOT"/build/duckdb/*/duckdb 2>/dev/null | sort -V | tail -1 || true)"
fi
[ -n "$DUCKDB" ] && [ -x "$DUCKDB" ] || fail "no DuckDB client in build/duckdb: run scripts/fetch-duckdb.sh first"

OUT="$ROOT/build/demo/penguins"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/duckdb-demo-data.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/download" "$WORK/home" "$WORK/out"

fetch() {   # name, pinned sum
  curl --fail --silent --show-error --location --max-time 60 -o "$WORK/download/$1" "$BASE_URL/$1"
  local sum
  sum="$(shasum -a 256 "$WORK/download/$1" | cut -d' ' -f1)"
  [ "$sum" = "$2" ] || fail "$1 is not the file that was pinned (SHA-256 $sum, expected $2)"
}
fetch penguins.csv "$SUM_PENGUINS"
fetch penguins_raw.csv "$SUM_RAW"

# (The paths are the script's own, in a folder it made: no quote can be in them but the one
# of a user's folder name, which is doubled.)
q() { printf "%s" "$1" | sed "s/'/''/g"; }
HOME="$WORK/home" "$DUCKDB" -init /dev/null -batch :memory: <<SQL
.bail on
COPY (
  SELECT * FROM read_csv('$(q "$WORK/download/penguins.csv")', header = true, nullstr = 'NA',
    columns = {'species': 'VARCHAR', 'island': 'VARCHAR', 'bill_length_mm': 'DOUBLE', 'bill_depth_mm': 'DOUBLE',
               'flipper_length_mm': 'INTEGER', 'body_mass_g': 'INTEGER', 'sex': 'VARCHAR', 'year': 'INTEGER'})
) TO '$(q "$WORK/out/penguins.parquet")' (FORMAT parquet, COMPRESSION zstd);
COPY (
  SELECT * FROM read_csv('$(q "$WORK/download/penguins_raw.csv")', header = true, nullstr = 'NA',
    columns = {'study_name': 'VARCHAR', 'sample_number': 'INTEGER', 'species': 'VARCHAR', 'region': 'VARCHAR', 'island': 'VARCHAR',
               'stage': 'VARCHAR', 'individual_id': 'VARCHAR', 'clutch_completion': 'VARCHAR', 'date_egg': 'DATE',
               'culmen_length_mm': 'DOUBLE', 'culmen_depth_mm': 'DOUBLE', 'flipper_length_mm': 'INTEGER', 'body_mass_g': 'INTEGER',
               'sex': 'VARCHAR', 'delta_15_n': 'DOUBLE', 'delta_13_c': 'DOUBLE', 'comments': 'VARCHAR'})
) TO '$(q "$WORK/out/penguins_raw.parquet")' (FORMAT parquet, COMPRESSION zstd);
SQL

rows() { HOME="$WORK/home" "$DUCKDB" -init /dev/null -batch -noheader -list :memory: -c "SELECT count(*) FROM '$(q "$1")'"; }
[ "$(rows "$WORK/out/penguins.parquet")" = "344" ] || fail "penguins.parquet does not have 344 rows"
[ "$(rows "$WORK/out/penguins_raw.parquet")" = "344" ] || fail "penguins_raw.parquet does not have 344 rows"

VERSION="$(HOME="$WORK/home" "$DUCKDB" --version | awk '{print $1}')"
cp "$ROOT/ThirdParty/palmerpenguins/NOTICE.md" "$WORK/out/NOTICE.md"
sum() { shasum -a 256 "$1" | cut -d' ' -f1; }
cat > "$WORK/out/source.json" <<JSON
{
  "name": "palmerpenguins",
  "version": "0.1.0",
  "commit": "$COMMIT",
  "licence": "CC0-1.0",
  "duckdb": "$VERSION",
  "sources": [
    {"url": "$BASE_URL/penguins.csv", "sha256": "$SUM_PENGUINS"},
    {"url": "$BASE_URL/penguins_raw.csv", "sha256": "$SUM_RAW"}
  ],
  "files": [
    {"name": "penguins.parquet", "rows": 344, "bytes": $(stat -f%z "$WORK/out/penguins.parquet"), "sha256": "$(sum "$WORK/out/penguins.parquet")"},
    {"name": "penguins_raw.parquet", "rows": 344, "bytes": $(stat -f%z "$WORK/out/penguins_raw.parquet"), "sha256": "$(sum "$WORK/out/penguins_raw.parquet")"}
  ]
}
JSON

rm -rf "$OUT"
mkdir -p "$(dirname "$OUT")"
mv "$WORK/out" "$OUT"
echo "$OUT"
