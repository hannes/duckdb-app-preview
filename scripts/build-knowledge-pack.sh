#!/bin/bash
# Builds the documentation pack the app's assistant looks things up in: one DuckDB file with
# the passages and a full-text index (Sources/Workbench/Ask/KnowledgePack.swift has the format).
#
#   scripts/build-knowledge-pack.sh <passages-dir> <out.duckdb>
#
#   <passages-dir>   *.jsonl files, one passage per line, in reading order:
#                    {"id": "csv/options", "title": "Reading CSV Files", "section": "Options",
#                     "topic": "formats", "url": "https://duckdb.org/docs/...", "body": "..."}
#                    A passage is one section of a page, at most about 1,500 characters
#                    (longer sections are split by the step that writes these files).
#   environment:
#     DUCKDB_CLI        the duckdb command line client to build with (default: the one
#                       scripts/fetch-duckdb.sh fetched, beside build/engine, else duckdb on the PATH).
#                       It must be of the version the app bundles: the pack is opened by it.
#     PACK_DUCKDB_VERSION   the DuckDB version the texts describe (default: what the client says)
#     PACK_SOURCE       where the texts are from: repository and commit, or a date
#     PACK_LICENCE      the licence of the texts and the attribution it asks for (one line;
#                       shown with every passage). REQUIRED for anything but the sample.
#
# What this step does NOT do, and what a release needs before it: writing the *.jsonl files
# from the documentation's sources (the Markdown of the DuckDB documentation for the bundled
# version, the 2.0 migration notes, the pages on CSV, Parquet, JSON, Excel, Iceberg, Delta
# and DuckLake, the extensions overview), with the licence of those sources checked and its
# notice put into PACK_LICENCE. Building needs the network once (INSTALL fts); the app never
# does: it loads the fts extension only when it is already there.
set -euo pipefail

if [ $# -ne 2 ]; then
    echo "usage: $0 <passages-dir> <out.duckdb>" >&2
    exit 64
fi
source_dir=$1
out=$2
root=$(cd "$(dirname "$0")/.." && pwd)
cli=${DUCKDB_CLI:-}
if [ -z "$cli" ]; then
    if [ -x "$root/build/engine/../duckdb" ]; then cli="$root/build/engine/../duckdb"; else cli=$(command -v duckdb || true); fi
fi
if [ -z "$cli" ] || [ ! -x "$cli" ]; then
    echo "build-knowledge-pack: no duckdb command line client (set DUCKDB_CLI)" >&2
    exit 69
fi
if ! ls "$source_dir"/*.jsonl >/dev/null 2>&1; then
    echo "build-knowledge-pack: no *.jsonl files in $source_dir" >&2
    exit 66
fi
version=${PACK_DUCKDB_VERSION:-$("$cli" -noheader -list -c "SELECT ltrim(version(), 'v')")}
quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }

rm -f "$out" "$out.wal"
"$cli" "$out" <<SQL
CREATE TABLE pack_info (key VARCHAR, value VARCHAR);
CREATE TABLE passages (ord INTEGER, id VARCHAR, title VARCHAR, section VARCHAR, topic VARCHAR, url VARCHAR, body VARCHAR);
INSERT INTO pack_info VALUES ('format', '1'), ('duckdb_version', $(quote "$version")), ('built_at', $(quote "$(date -u +%Y-%m-%d)")),
    ('source', $(quote "${PACK_SOURCE:-}")), ('licence', $(quote "${PACK_LICENCE:-}"));
INSERT INTO passages
    SELECT (row_number() OVER ())::INTEGER - 1, id, title, coalesce(section, ''), coalesce(topic, ''), coalesce(url, ''), body
    FROM read_json($(quote "$source_dir")  || '/*.jsonl', format = 'newline_delimited',
                   columns = {'id': 'VARCHAR', 'title': 'VARCHAR', 'section': 'VARCHAR', 'topic': 'VARCHAR', 'url': 'VARCHAR', 'body': 'VARCHAR'});
INSTALL fts;
LOAD fts;
PRAGMA create_fts_index('passages', 'id', 'title', 'section', 'body', stemmer = 'english', overwrite = 1);
CHECKPOINT;
SELECT count(*) AS passages, count(DISTINCT id) AS ids FROM passages;
SQL
duplicates=$("$cli" -readonly -noheader -list "$out" -c "SELECT count(*) - count(DISTINCT id) FROM passages")
if [ "$duplicates" != "0" ]; then
    echo "build-knowledge-pack: $duplicates passages share an id with another" >&2
    rm -f "$out"
    exit 65
fi
echo "build-knowledge-pack: wrote $out (DuckDB $version)"
