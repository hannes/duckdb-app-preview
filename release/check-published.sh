#!/usr/bin/env bash
# Asks the published feed whether this version and build may be released after what is there:
# the build (CFBundleVersion) must be above the published one, or no installed copy takes it
# for an update, and the version must be new, or it would be released twice under one tag.
#
#   check-published.sh <app version X.Y.Z> <app build N>
#
# The feed is PUBLIC_FEED_URL of release/release.env, fetched with curl (https only); nothing is
# sent but the request. PUBLISHED_FEED_FILE=<file> reads a file instead (the tests, or a feed
# that was fetched by hand).
#
# Exit status: 0 it may be released; 1 it must not (the reason is printed); 3 the feed could
# not be read, so nothing is known (the caller decides what that means).
set -euo pipefail

VERSION="${1:?usage: check-published.sh <app version> <app build>}"
BUILD="${2:?usage: check-published.sh <app version> <app build>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETTINGS="$("$HERE/load-env.sh")"
setting() { printf '%s\n' "$SETTINGS" | sed -n "s/^$1=//p"; }
FEED_URL="$(setting PUBLIC_FEED_URL)"
TAG_TEMPLATE="$(setting RELEASE_TAG_TEMPLATE)"
[ -n "$TAG_TEMPLATE" ] || TAG_TEMPLATE='v{version}'

FEED="${PUBLISHED_FEED_FILE:-}"
if [ -z "$FEED" ]; then
  case "$FEED_URL" in
    https://*) ;;
    *) echo "the published feed is not known: PUBLIC_FEED_URL is not an https address" >&2; exit 3 ;;
  esac
  FEED="$(mktemp -t published-feed)"
  trap 'rm -f "$FEED"' EXIT
  if ! curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --max-time 30 --max-filesize 4000000 \
       --output "$FEED" "$FEED_URL" 2>/dev/null; then
    echo "the published feed could not be fetched from $FEED_URL" >&2
    exit 3
  fi
fi
[ -f "$FEED" ] || { echo "the published feed $FEED is not there" >&2; exit 3; }

/usr/bin/python3 -I - "$HERE" "$FEED" "$VERSION" "$BUILD" "$TAG_TEMPLATE" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import appcast
feed, version, build, tag_template = sys.argv[2:6]
try:
    with open(feed, "rb") as handle:
        published = appcast.newest_published(handle.read())
except (OSError, ValueError) as exc:
    print("the published feed could not be read: %s" % exc, file=sys.stderr)
    sys.exit(3)
why = appcast.refusal(version, build, published, tag_has_build="{build}" in tag_template)
if why:
    print("error: " + why, file=sys.stderr)
    sys.exit(1)
if published is None:
    print("published: nothing yet; version %s (build %s) is the first" % (version, build))
else:
    print("published: version %s (build %s); version %s (build %s) is newer" % (published[1], published[0], version, build))
PY
