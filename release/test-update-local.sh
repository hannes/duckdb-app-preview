#!/usr/bin/env bash
# Proves the updater end to end against a feed served from this Mac, without touching the
# released files: an OLDER copy of the app (stamped as the last build of the old version
# scheme, 2.0.1.17) asks http://127.0.0.1:<port> for
# updates and is offered the real archive from dist/, with its real EdDSA signature.
#
#   release/test-update-local.sh prepare [--automatic]   make dist/update-test/ (old app, feed)
#   release/test-update-local.sh run                     serve the feed and open the old app: a
#                                                        window with DuckDB appears and the app
#                                                        looks for an update at once
#   release/test-update-local.sh run --from-shell        the same, but nobody opens the app: its
#                                                        `duckdb` (Contents/Helpers/bin) is run in a
#                                                        pseudo-terminal, as someone typing it, and
#                                                        asks the app to look for an update (no window)
#   release/test-update-local.sh clean                   remove dist/update-test/
#
# Needs a finished release (or dry run) in dist/ and the app it was made from in build/.
#
# The old app is a copy of build/DuckDB.app with three things changed, then signed again with
# the release identity (it is not notarized; it never leaves this Mac):
#   - CFBundleVersion 2.0.1.17 and CFBundleShortVersionString 2.0.1: what the last release
#     before the app had a version of its own said. Every build number since (18, 19, ...) is
#     newer than that for Sparkle, so this copy is older than any release, and the test is
#     also the test of the step from the old scheme to the new one. UPDATE_TEST_OLD_BUILD and
#     UPDATE_TEST_OLD_VERSION give it another build and version (a build number below the
#     release's, to see the step from one new build to the next).
#   - SUFeedURL        http://127.0.0.1:<port>/<feed name>
#   - NSAppTransportSecurity / NSAllowsLocalNetworking, without which neither Sparkle nor the
#     system lets an app fetch plain http. A released app never has this (release/preflight.sh).
# The feed is written from the same manifest as the real one, with the archive's address
# pointing at this Mac (make-appcast.py --allow-local). Everything else is the real thing.
#
# A released app never installs an update by itself: Sparkle shows its window and a person
# decides (Info.plist, SUAllowsAutomaticUpdates off). So without --automatic, `run` ends with
# Sparkle's window on the screen, waiting for someone to click "Install Update" and then
# "Install and Relaunch"; the new version then opens with a window of its own.
#
# With --automatic the old copy (and only it) allows and switches on automatic updates:
# Sparkle downloads and verifies without a window and installs when the app quits. That lets
# the whole path be checked without anybody clicking: `run` types .quit into the window after
# UPDATE_TEST_QUIT_AFTER seconds (default 25; the download and unpacking must be done by
# then), the window closes, the app quits, and Sparkle puts the new version in place.
#
# What the old app is told for the test, through its environment (docs/DEVELOPING.md, "Testing ..."):
# a home directory of its own (dist/update-test/home), to look for an update at once, and,
# with --automatic, the line to type. Its preferences are the real ones of org.duckdb.DuckDB
# (macOS does not redirect them): Sparkle's SULastCheckTime there changes, as with any check.
#
# Environment: UPDATE_TEST_PORT (default 8123), UPDATE_TEST_WAIT (seconds to wait for the app
# to quit, default 180), UPDATE_TEST_QUIT_AFTER.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PORT="${UPDATE_TEST_PORT:-8123}"
WORK="$ROOT/dist/update-test"
OLD="$WORK/old/DuckDB.app"
SERVE="$WORK/serve"
fail() { echo "error: $*" >&2; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "$1" "$OLD/Contents/Info.plist"; }

case "${1:-}" in
  prepare)
    AUTOMATIC=0
    [ "${2:-}" = "--automatic" ] && AUTOMATIC=1
    MANIFEST="$ROOT/dist/manifest-macos.json"
    [ -s "$MANIFEST" ] || fail "dist/manifest-macos.json not found: run release/release-local.sh first"
    [ -d "$ROOT/build/DuckDB.app" ] || fail "build/DuckDB.app not found"
    SETTINGS="$("$HERE/load-env.sh")"          # a refusal of release.env ends the script here
    while IFS= read -r line; do if [ -n "$line" ]; then export "$line"; fi; done <<< "$SETTINGS"
    FEED_NAME="${PUBLIC_FEED_URL##*/}"
    ZIP_NAME="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["file"])' "$MANIFEST")"
    OLD_BUILD="${UPDATE_TEST_OLD_BUILD:-2.0.1.17}"
    OLD_VERSION="${UPDATE_TEST_OLD_VERSION:-2.0.1}"
    [[ "$OLD_BUILD" =~ ^[0-9]{1,6}(\.[0-9]{1,6}){0,3}$ ]] || fail "UPDATE_TEST_OLD_BUILD must be a build, got '$OLD_BUILD'"
    [[ "$OLD_VERSION" =~ ^[0-9]{1,6}(\.[0-9]{1,6}){2}$ ]] || fail "UPDATE_TEST_OLD_VERSION must be X.Y.Z, got '$OLD_VERSION'"
    [ -s "$ROOT/dist/$ZIP_NAME" ] || fail "dist/$ZIP_NAME not found"
    rm -rf "$WORK"
    mkdir -p "$WORK/old" "$SERVE"
    cp "$ROOT/dist/$ZIP_NAME" "$SERVE/$ZIP_NAME"
    /usr/bin/python3 -I "$HERE/make-appcast.py" --allow-local --download-url-template "http://127.0.0.1:$PORT/{file}" \
      --out "$SERVE/$FEED_NAME" "$MANIFEST"
    ditto "$ROOT/build/DuckDB.app" "$OLD"
    rm -f "$OLD/Contents/CodeResources"          # the stapled ticket of the release build, if any
    plist "Set :CFBundleVersion $OLD_BUILD"
    plist "Set :CFBundleShortVersionString $OLD_VERSION"
    plist "Set :SUFeedURL http://127.0.0.1:$PORT/$FEED_NAME"
    plist "Add :NSAppTransportSecurity dict"
    plist "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true"
    if [ "$AUTOMATIC" = "1" ]; then
      plist "Set :SUAllowsAutomaticUpdates true"
      plist "Add :SUAutomaticallyUpdate bool true"
    fi
    printf '%s\n' "$AUTOMATIC" > "$WORK/automatic"
    "$HERE/sign-app.sh" "$OLD" >/dev/null 2>&1 || fail "could not sign the old app"
    printf '%s\n' "$FEED_NAME" > "$WORK/feed-name"
    echo "prepared $OLD: version $(plist 'Print :CFBundleShortVersionString'), build $(plist 'Print :CFBundleVersion'), feed $(plist 'Print :SUFeedURL')$([ "$AUTOMATIC" = "1" ] && echo ", automatic updates on")"
    echo "serving directory: $SERVE"; ls -l "$SERVE"
    ;;
  run)
    [ -d "$OLD" ] || fail "run 'test-update-local.sh prepare' first"
    BEFORE="$(plist 'Print :CFBundleVersion')"
    # Only this Mac can reach the server (127.0.0.1), and it serves only the two public files.
    /usr/bin/python3 -I -m http.server "$PORT" --bind 127.0.0.1 --directory "$SERVE" > "$WORK/server.log" 2>&1 &
    SERVER=$!
    trap 'kill "$SERVER" 2>/dev/null || true' EXIT
    sleep 1
    kill -0 "$SERVER" 2>/dev/null || fail "the local server did not start (port $PORT in use?)"
    : > "$WORK/app.log"
    AUTOMATIC="$(cat "$WORK/automatic" 2>/dev/null || echo 0)"
    # A home of its own: DuckDB's history, the login shell's startup files and "when was the
    # last check" start empty and stay out of the real home directory.
    mkdir -p "$WORK/home/Library/Application Support"
    running() { pgrep -f "$OLD/Contents/MacOS/DuckDB" >/dev/null; }
    if [ "${2:-}" = "--from-shell" ]; then
      echo "running $OLD/Contents/Helpers/bin/duckdb --version in a pseudo-terminal (build $BEFORE) ..."
      HOME="$WORK/home" /usr/bin/script -q /dev/null "$OLD/Contents/Helpers/bin/duckdb" --version </dev/null | tr -d '\004\r' | sed 's/^\^D//'
      echo "stamp written by the program: $(ls "$WORK/home/Library/Application Support/DuckDB/" 2>/dev/null)"
      for _ in $(seq 1 20); do
        running && break
        sleep 0.5
      done
      pgrep -fl "$OLD/Contents/MacOS/DuckDB" || echo "the app was not started"
    else
      OPEN=(open --stdout "$WORK/app.log" --stderr "$WORK/app.log"
            --env "CFFIXED_USER_HOME=$WORK/home" --env "HOME=$WORK/home" --env DUCKDB_APP_TEST_CHECK_NOW=1)
      if [ "$AUTOMATIC" = "1" ]; then
        QUIT_AFTER="${UPDATE_TEST_QUIT_AFTER:-25}"
        OPEN+=(--env DUCKDB_APP_TEST_INPUT=.quit --env "DUCKDB_APP_TEST_INPUT_DELAY=$QUIT_AFTER")
        echo "opening $OLD (build $BEFORE): a window appears; .quit is typed into it after $QUIT_AFTER s ..."
      else
        echo "opening $OLD (build $BEFORE): a window appears, then Sparkle's; waiting until the app quits (at most ${UPDATE_TEST_WAIT:-180} s) ..."
      fi
      "${OPEN[@]}" "$OLD"
      for _ in $(seq 1 20); do
        running && break
        sleep 0.5
      done
      APP_PID="$(pgrep -f "$OLD/Contents/MacOS/DuckDB" | head -1 || true)"
      if [ -n "$APP_PID" ]; then
        sleep 3
        echo "---- the app (pid $APP_PID) and what it runs"
        ps -o pid=,ppid=,tty=,command= -p "$APP_PID" | cut -c1-160
        for child in $(pgrep -P "$APP_PID" || true); do ps -o pid=,ppid=,tty=,command= -p "$child" | cut -c1-160; done
      else
        echo "the app did not start"
      fi
    fi
    for _ in $(seq 1 "${UPDATE_TEST_WAIT:-180}"); do
      sleep 1
      running || break
    done
    if running; then
      echo "the app is still running: Sparkle is showing its update window and waits for a person (or the window is still open)."
    else
      # An update staged for installation is put in place by Sparkle's Autoupdate after the app quits.
      for _ in $(seq 1 60); do
        pgrep -f "Autoupdate" >/dev/null || break
        sleep 1
      done
    fi
    echo "---- the app's log"; cat "$WORK/app.log"
    echo "---- requests the local server saw"; cat "$WORK/server.log"
    echo "---- the app at $OLD is now version $(plist 'Print :CFBundleShortVersionString'), build $(plist 'Print :CFBundleVersion') (was build $BEFORE)"
    ;;
  clean)
    rm -rf "$WORK"
    ;;
  *)
    echo "usage: test-update-local.sh prepare [--automatic] | run [--from-shell] | clean" >&2
    exit 2
    ;;
esac
