#!/usr/bin/env bash
# QA: starts, drives, captures and ends the QA copy of the app ("DuckDB QA.app", bundle
# identifier org.duckdb.DuckDB.qa) with a home directory of its own, one instance at a time,
# every run under a time limit. Nothing here touches the installed app or its files.
#
#   qa.sh launch [arguments of the app...]   starts it (limit: $QA_LIMIT seconds, default 900)
#   qa.sh d <drive command...>               scripts/qa/drive.swift against the running instance
#   qa.sh shot <name>                        its windows that are on screen, into $QA/shots/<name>[-n].png
#   qa.sh quit                               asks it to quit (kills it after 8 s), lists new crash reports
#   qa.sh kill9                              kill -9
#   qa.sh alive                              exit status 0 when it runs
#
# QA (the scratch folder; a folder under $TMPDIR when not set), QA_HOME (the home directory in effect) can be set from outside.
set -uo pipefail
QA="${QA:-${TMPDIR:-/tmp}/duckdb-app-qa}"
QA_HOME="${QA_HOME:-$QA/home}"
APP="$QA/qa-app/DuckDB QA.app"
DRIVE="$QA/drive"
PIDFILE="$QA/pid"
pid() { cat "$PIDFILE" 2>/dev/null || echo 0; }
alive() { local p; p="$(pid)"; [ "$p" != 0 ] && kill -0 "$p" 2>/dev/null; }

case "${1:-}" in
  launch)
    shift
    if alive; then echo "already running: $(pid)" >&2; exit 1; fi
    if pgrep -f "DuckDB QA.app/Contents/MacOS/DuckDB" >/dev/null; then echo "another QA instance is running" >&2; exit 1; fi
    mkdir -p "$QA_HOME" "$QA/shots" "$QA/logs"
    touch "$QA/launched"
    LOG="$QA/logs/run-$(date +%H%M%S).log"
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin USER="$USER" LOGNAME="$USER" TMPDIR="${TMPDIR:-/tmp}" \
      HOME="$QA_HOME" CFFIXED_USER_HOME="$QA_HOME" \
      DUCKDB_APP_SKIP_MOVE_OFFER=1 DUCKDB_APP_PATH_ANSWER=notnow DUCKDB_APP_NO_UPDATE_CHECK=1 \
      "$APP/Contents/MacOS/DuckDB" "$@" >"$LOG" 2>&1 &
    P=$!
    echo "$P" > "$PIDFILE"
    # The time limit, from outside the app.
    ( sleep "${QA_LIMIT:-900}"; kill -0 "$P" 2>/dev/null && { echo "time limit: killing $P" >> "$LOG"; kill -9 "$P"; } ) >/dev/null 2>&1 &
    echo "$!" > "$QA/watchdog"
    echo "pid $P log $LOG"
    ;;
  d)
    shift
    "$DRIVE" "$(pid)" "$@"
    ;;
  shot)
    name="${2:?name}"
    n=0
    "$DRIVE" "$(pid)" windows | awk '/layer=0 onscreen=true/ {print $1}' | while read -r id; do
      out="$QA/shots/$name$([ "$n" -gt 0 ] && echo "-$n").png"
      screencapture -x -o -l "$id" "$out" 2>/dev/null && echo "$out"
      n=$((n + 1))
    done
    ;;
  quit)
    p="$(pid)"
    if alive; then
      "$DRIVE" "$p" key q cmd
      for _ in $(seq 1 40); do alive || break; sleep 0.2; done
      if alive; then echo "did not quit in 8 s: kill"; kill "$p"; sleep 1; alive && kill -9 "$p"; fi
    fi
    [ -f "$QA/watchdog" ] && kill "$(cat "$QA/watchdog")" 2>/dev/null
    rm -f "$PIDFILE" "$QA/watchdog"
    echo "crash reports since launch:"
    find "$HOME/Library/Logs/DiagnosticReports" -newer "$QA/launched" -type f 2>/dev/null | sed 's/^/  /'
    ;;
  kill9)
    kill -9 "$(pid)" 2>/dev/null
    [ -f "$QA/watchdog" ] && kill "$(cat "$QA/watchdog")" 2>/dev/null
    rm -f "$PIDFILE" "$QA/watchdog"
    ;;
  alive)
    alive
    ;;
  *)
    echo "usage: qa.sh launch|d|shot|quit|kill9|alive" >&2; exit 2
    ;;
esac
