#!/usr/bin/env bash
# Stamps the version into a built app bundle, before signing. The one place that decides what
# the bundle says its version is.
#
#   set-version.sh <DuckDB.app> <app version X.Y.Z> <app build N>
#
#   CFBundleShortVersionString = X.Y.Z   what people see: the app's own version (APP_VERSION)
#   CFBundleVersion            = N       what Sparkle compares with the feed's sparkle:version
#
# Both come from release/release.env. N is one running number (APP_BUILD) that goes up with
# every release and is never set back; the version is for people and plays no part in what is
# newer. Neither says which DuckDB is inside: that is Contents/Resources/duckdb-source.json.
#
# Up to build 17 the build was <duckdb version>.<counter> (2.0.1.17). A plain number orders
# after all of those in Sparkle, which compares number by number from the left: 18 is newer
# than 2.0.1.17, and 19 is newer than 18 (release/sparkle-compare.swift asks Sparkle itself).
set -euo pipefail

APP="${1:?usage: set-version.sh <app> <app version> <app build>}"
VERSION="${2:?usage: set-version.sh <app> <app version> <app build>}"
BUILD="${3:?usage: set-version.sh <app> <app version> <app build>}"
PLIST="$APP/Contents/Info.plist"

if ! [[ "$VERSION" =~ ^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$ ]]; then
  echo "error: version must be X.Y.Z (numbers only), got '$VERSION'" >&2
  exit 1
fi
if ! [[ "$BUILD" =~ ^[1-9][0-9]{0,5}$ ]]; then
  echo "error: the app build must be a number from 1, got '$BUILD'" >&2
  exit 1
fi
[ -f "$PLIST" ] || { echo "error: $PLIST not found" >&2; exit 1; }

set_key() {
  /usr/libexec/PlistBuddy -c "Set :$1 $2" "$PLIST" 2>/dev/null ||
    /usr/libexec/PlistBuddy -c "Add :$1 string $2" "$PLIST"
}
set_key CFBundleShortVersionString "$VERSION"
set_key CFBundleVersion "$BUILD"
plutil -lint "$PLIST" >/dev/null
echo "$(basename "$APP") version set to $VERSION (build $BUILD)"
