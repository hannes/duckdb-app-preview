#!/usr/bin/env bash
# Draws the pictures of the README again, into docs/images.
#
#   scripts/readme-pictures.sh
#
# What draws them: the app's own executable and the Quick Look previews' check tool, as `swift build` leaves
# them. No window appears on any screen and nothing of the screen is recorded: each window is drawn by the app
# itself (Sources/DuckDB/Window/Shots.swift; the scenes are in Sources/DuckDB/Window/ReadmeShots.swift).
#
#   overview.png, ask.png, models.png   DuckDB --render-shots <dir> --readme --only ask
#   sql.png, terminal.png               DuckDB --render-shots <dir> --readme --only sql
#   settings.png                        DuckDB --render-shots <dir> --readme --only settings
#   quicklook.png                       quicklook-check --render <the database the sql scene made> <file>
#
# With what: the sample data of the start page (scripts/build-demo-data.sh, run here when build/demo is empty)
# and the DuckDB command line client in build/duckdb (scripts/fetch-duckdb.sh), for the terminal. The answers
# in Ask are played by the scripted stand-in for the model; no model file is needed.
#
# Where: everything but the pictures goes to a folder of this run's own, which is also its home ($HOME and
# CFFIXED_USER_HOME), so that no file or preference of the account is read or written. README_PICTURES_WORK
# names that folder; without it, it is a temporary one that is removed at the end.
#
# A picture of more than 600 KB fails the run: the README is read on a web page.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
fail() { echo "readme-pictures: $*" >&2; exit 1; }

if [ -n "${README_PICTURES_WORK:-}" ]; then
  WORK="$README_PICTURES_WORK"
  mkdir -p "$WORK"
else
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/duckdb-readme-pictures.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
fi
WORK="$(cd "$WORK" && pwd)"
RUN="$WORK/run"            # the home of the app while it draws (the database of the sql scene is made here)
OUT="$WORK/pictures"
rm -rf "$RUN" "$OUT"
mkdir -p "$WORK/home" "$RUN" "$OUT"
export HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home"

CLI="$(ls -d "$ROOT"/build/duckdb/*/duckdb 2>/dev/null | sort -V | tail -1 || true)"
[ -n "$CLI" ] && [ -x "$CLI" ] || fail "no DuckDB client in build/duckdb: run scripts/fetch-duckdb.sh first"
DEMO="$ROOT/build/demo/penguins"
[ -f "$DEMO/penguins.parquet" ] && [ -f "$DEMO/penguins_raw.parquet" ] || scripts/build-demo-data.sh >/dev/null
export DUCKDB_APP_DEMO_DATA="$DEMO"

swift build --product DuckDB
swift build --product quicklook-check
BIN="$(swift build --show-bin-path)"

"$BIN/DuckDB" --render-shots "$OUT" --readme --home "$RUN" --cli "$CLI"
QUICKLOOK_CHECK_SCRATCH="$WORK/quicklook" "$BIN/quicklook-check" --render "$RUN/penguins.duckdb" "$OUT/quicklook.png" --width 1000 --height 620
# (The preview's picture carries the colour profile of this Mac's display; the others are written in sRGB by the app.)
sips --matchTo "/System/Library/ColorSync/Profiles/sRGB Profile.icc" "$OUT/quicklook.png" >/dev/null

mkdir -p docs/images
for name in overview ask models sql terminal quicklook settings; do
  file="$OUT/$name.png"
  [ -f "$file" ] || fail "$name.png was not drawn"
  size="$(stat -f %z "$file")"
  [ "$size" -le 600000 ] || fail "$name.png is $((size / 1000)) KB: more than 600 KB"
  cp "$file" "docs/images/$name.png"
  echo "docs/images/$name.png  $((size / 1000)) KB"
done
