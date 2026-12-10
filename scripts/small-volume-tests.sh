#!/bin/zsh
# The tests that need a disk they may fill: makes a disk image of 24 MB in a temporary folder, mounts it there
# (not shown in the Finder), runs the tests that are switched on by DUCKDB_APP_SMALL_VOLUME and takes it away again.
# usage: scripts/small-volume-tests.sh [more arguments for swift test]
set -u
cd "$(dirname "$0")/.." || exit 1
work=$(mktemp -d "${TMPDIR:-/tmp}/small-volume.XXXXXX") || exit 1
hdiutil create -size 24m -fs HFS+ -volname smallvolume -quiet "$work/small.dmg" || exit 1
mkdir -p "$work/mnt"
hdiutil attach "$work/small.dmg" -mountpoint "$work/mnt" -nobrowse -quiet || exit 1
DUCKDB_APP_SMALL_VOLUME="$work/mnt" swift test --filter 'aDiskThatIsReallyFull|theRoomOnAVolumeIsReadAnew' "$@"
code=$?
hdiutil detach "$work/mnt" -quiet || hdiutil detach "$work/mnt" -force -quiet
rm -rf "$work"
exit $code
