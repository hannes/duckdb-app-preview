#!/usr/bin/env bash
# Builds the app's disk image: the app on the left, a link to /Applications on the right,
# a background picture that says "Drag DuckDB to Applications".
#
#   make-dmg.sh <DuckDB.app> <DuckDB-X.Y.Z.dmg>
#
# The result is NOT signed or notarized; release/sign-and-notarize-dmg.sh does that. The app is
# copied as it is (already signed, notarized and stapled in a release).
#
# No Finder and no GUI session are involved, so this also runs without a logged-in session:
#   - the background is drawn by release/dmg/make-background.swift (two resolutions, joined into
#     one TIFF so that Retina screens get the sharp one)
#   - the window layout is written straight into the volume's .DS_Store by
#     release/dmg/dmg_layout.py from the numbers in release/dmg/layout.json
#   - then the image is opened read-only again and the layout is read back and checked
#
# Format: read-only, LZFSE compressed (ULFO; smaller and faster to open than zlib, readable by
# every macOS the app supports), HFS+ (the alias record that names the background picture
# holds 32 bit file ids, which APFS does not have; it is also smaller for an image this size),
# no licence agreement.
#
# Environment:
#   DMG_PYTHON   a Python that has release/dmg/requirements.txt installed
#                (default: .venv-release/bin/python in the repository root)
set -euo pipefail

APP="${1:?usage: make-dmg.sh <app> <out.dmg>}"
OUT="${2:?usage: make-dmg.sh <app> <out.dmg>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAYOUT="$HERE/dmg/layout.json"
PYTHON="${DMG_PYTHON:-$HERE/../.venv-release/bin/python}"
fail() { echo "error: $*" >&2; exit 1; }

[ -d "$APP" ] || fail "$APP is not an app bundle"
APP="$(cd "$APP" && pwd)"
[ "$(basename "$APP")" = "DuckDB.app" ] || fail "the bundle must be named DuckDB.app"
[ -x "$PYTHON" ] || fail "$PYTHON not found: create the environment of release/dmg/requirements.txt or set DMG_PYTHON"
"$PYTHON" -c 'import ds_store, mac_alias' 2>/dev/null || fail "$PYTHON lacks ds_store / mac_alias (release/dmg/requirements.txt)"
# The volume is named after the version it holds ("DuckDB 0.2.3"), so that two versions can be
# mounted at once and told apart. The version is the bundle's own.
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || true)"
VOLNAME="$("$PYTHON" "$HERE/dmg/dmg_layout.py" volume-name "$LAYOUT" "$VERSION")" || fail "cannot name the volume for version '$VERSION'"
BACKGROUND="$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["background"])' "$LAYOUT")"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/duckdb-dmg.XXXXXX")"
# The real path, without symlinks (/var is one): the reference to the background picture is
# made from the mounted path, and through a symlink it comes out wrong.
WORK="$(cd "$WORK" && pwd -P)"
MNT="$WORK/mnt"
ATTACHED=0
cleanup() {
  if [ "$ATTACHED" = "1" ]; then hdiutil detach "$MNT" -force >/dev/null 2>&1 || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$MNT" "$(dirname "$OUT")"

# ---- 1. the background picture
swift "$HERE/dmg/make-background.swift" background "$LAYOUT" "$WORK/art"
tiffutil -cathidpicheck "$WORK/art/background.png" "$WORK/art/background@2x.png" -out "$WORK/art/background.tiff" 2>/dev/null
[ -s "$WORK/art/background.tiff" ] || fail "could not write the background TIFF"

# ---- 2. a writable image, filled by hand
SIZE_MB=$(( $(du -sm "$APP" | awk '{print $1}') + 24 ))
hdiutil create -quiet -size "${SIZE_MB}m" -fs HFS+ -volname "$VOLNAME" -type UDIF "$WORK/rw.dmg"
hdiutil attach "$WORK/rw.dmg" -readwrite -nobrowse -noverify -noautoopen -mountpoint "$MNT" >/dev/null
ATTACHED=1
ditto "$APP" "$MNT/DuckDB.app"
ln -s /Applications "$MNT/Applications"
mkdir -p "$MNT/$(dirname "$BACKGROUND")"
cp "$WORK/art/background.tiff" "$MNT/$BACKGROUND"
"$PYTHON" "$HERE/dmg/dmg_layout.py" write "$LAYOUT" "$MNT" "$VERSION"
rm -rf "$MNT/.fseventsd" "$MNT/.Trashes" 2>/dev/null || true
sync
hdiutil detach "$MNT" >/dev/null
ATTACHED=0

# ---- 3. compress into the read-only image that ships
rm -f "$OUT"
hdiutil convert -quiet "$WORK/rw.dmg" -format ULFO -o "$OUT"

# ---- 4. open what ships, read-only, and check it
hdiutil verify -quiet "$OUT" || fail "hdiutil verify failed"
hdiutil attach "$OUT" -readonly -nobrowse -noverify -noautoopen -mountpoint "$MNT" >/dev/null
ATTACHED=1
"$PYTHON" "$HERE/dmg/dmg_layout.py" verify "$LAYOUT" "$MNT" "$VERSION"
# The app in the image must be the app we were given: the same code directory hash, and a
# signature that still seals every file in the bundle.
cdhash() { codesign -dvvv "$1" 2>&1 | sed -n 's/^CDHash=//p'; }
[ -n "$(cdhash "$APP")" ] && [ "$(cdhash "$APP")" = "$(cdhash "$MNT/DuckDB.app")" ] ||
  fail "the app in the image is not the app that was given"
codesign --verify --deep --strict "$MNT/DuckDB.app" || fail "the app in the image has an invalid signature"
REPS="$(tiffutil -info "$MNT/$BACKGROUND" 2>/dev/null | grep -c 'Image Width')"
[ "$REPS" = "2" ] || fail "the background TIFF has $REPS resolution(s), expected 2"
hdiutil detach "$MNT" >/dev/null
ATTACHED=0

echo "wrote $OUT ($(stat -f %z "$OUT") bytes), volume \"$VOLNAME\""
