#!/usr/bin/env bash
# How long a quit takes, and that it leaves no helper of the model behind: runs the session
# check `quit-timing` of the debug build (swift build) in a home of its own under $TMPDIR, once
# for each situation named, and prints what the quit log of that home says.
#
#   scripts/perf/quit-timing.sh [plain|model|answering|statement|last-window ...]      (default: plain statement)
#
# plain       two windows with their databases, nothing at work
# statement   a statement is running in the editor
# last-window the last window is closed while a statement runs, and the app quits by itself
# model       the model is loaded and idle       (DUCKDB_APP_MODEL_PATH=<file.gguf>; read only)
# answering   the model is writing an answer     (the same)
#
# The exit status is 1 when a quit took more than 1.5 s, did not happen, or left a helper.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BIN="$ROOT/.build/debug/DuckDB"
[ -x "$BIN" ] || { echo "error: no $BIN (swift build)" >&2; exit 2; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/duckdb-quit-timing.XXXXXX")"
[ $# -gt 0 ] || set -- plain statement
failed=0
for what in "$@"; do
  home="$WORK/$what"
  mkdir -p "$home"
  env -i PATH=/usr/bin:/bin USER="$USER" LOGNAME="$USER" TMPDIR="${TMPDIR:-/tmp}" HOME="$home" CFFIXED_USER_HOME="$home" \
    DUCKDB_APP_SKIP_MOVE_OFFER=1 DUCKDB_APP_MODEL_PATH="${DUCKDB_APP_MODEL_PATH:-}" \
    "$BIN" --render-shots "$home/shots" --home "$home/work" --session-check "quit-timing:$what" > "$home/run.log" 2>&1
  status=$?
  sleep 0.5
  log="$home/Library/Application Support/DuckDB/Logs/quit.log"
  took="$(grep -o 'quit took .*' "$log" 2>/dev/null | tail -1)"
  left="$(grep -o 'left [0-9]* ms after the quit began' "$log" 2>/dev/null | tail -1)"
  # (Only helpers of this checkout: its own build of llama-server.)
  helpers="$(pgrep -fl "$ROOT/build/llama/out" || true)"
  echo "$what: status $status; ${took:-no quit in the log}; ${left:-the process did not say when it left}; helpers left: ${helpers:-none}"
  if [ "$status" != 0 ] || [ -z "$took" ] || [ -z "$left" ] || [ -n "$helpers" ]; then
    failed=1
    grep -E 'FAILED|quit timing' "$home/run.log" | tail -5 | sed 's/^/    /'
  fi
done
[ "$failed" = 0 ] && rm -rf "$WORK" || echo "kept: $WORK"
exit "$failed"
