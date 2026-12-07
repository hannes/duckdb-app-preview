#!/usr/bin/env bash
# Builds and releases DuckDB.app on this Mac, into dist/. Nothing is uploaded or published:
# the files in dist/ are what a release consists of, and putting them online is a separate,
# manual step (docs/DEVELOPING.md, "Releasing").
#
#   release/release-local.sh              fetch the DuckDB CLI, build, sign, notarize, staple,
#                                         make the disk image, the update archive and the feed
#   release/release-local.sh --dry-run    the same without notarization: nothing leaves this Mac
#                                         except the downloads; the result is NOT distributable
#   --allow-dirty                         do not insist on a clean git working tree
#
# What is built: the app as version APP_VERSION, build APP_BUILD of release/release.env (or of
# the environment; see release/set-version.sh), with the latest stable DuckDB inside (or
# DUCKDB_VERSION=X.Y.Z). The app's version has nothing to do with DuckDB's. The build must be
# above the one in the published feed and the version must not have been released before: that
# is checked first, against the feed at PUBLIC_FEED_URL (release/check-published.sh). If the
# feed cannot be fetched a release stops (RELEASE_WITHOUT_FEED_CHECK=1 to go on, for a first
# release at a new address). A dry run says what a release would be refused for and goes on.
#
# Needs on this Mac:
#   - the Command Line Tools (swift, codesign, notarytool, stapler, hdiutil); no Xcode
#   - the Developer ID Application identity named in release/release.env, in the login Keychain
#   - the Sparkle EdDSA private key in the login Keychain (account SPARKLE_KEYCHAIN_ACCOUNT),
#     or SPARKLE_ED_PRIVATE_KEY in the environment
#   - NOTARY_KEY_PATH (App Store Connect API key .p8), NOTARY_KEY_ID, NOTARY_ISSUER_ID: from the
#     environment, or from .local/notary.env (not committed; KEY=value lines, or one line
#     ". /path/to/another/notary.env" pointing at such a file; override the location with
#     RELEASE_NOTARY_ENV). The file is read as data, not executed. Values are never printed.
#
# Output, in dist/ (gitignored):
#   DuckDB-<version>.dmg           (<version>: the app's, 0.1.0) signed, notarized, stapled disk image: what people download
#   DuckDB.dmg                     the same disk image, byte for byte, under a name that does not change: what
#                                 .../releases/latest/download/DuckDB.dmg serves (the README's download button)
#   DuckDB-<version>-macos.zip     the app, signed, notarized, stapled: what Sparkle downloads
#   appcast-macos.xml             the feed (named as the last part of PUBLIC_FEED_URL), with the
#                                 archive's EdDSA signature
#   manifest-macos.json           the archive's facts and which DuckDB is inside, from where
#   release-macos.json            the summary: tag, files with checksums, notarization ids
#
# Optional: SKIP_TESTS=1 (do not run swift test and the release scripts' tests).
set -euo pipefail

usage() { echo "usage: release-local.sh [--dry-run] [--allow-dirty]" >&2; exit 2; }
DRY_RUN=0
ALLOW_DIRTY=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --allow-dirty) ALLOW_DIRTY=1 ;;
    *) usage ;;
  esac
done

fail() { echo "error: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT"

# ---- 1. what is being released
step "checking the tree"
DIRTY=0
# A git that fails (not a repository, a broken index, no git) prints nothing, which is not
# the same as "nothing has changed": then it is not known what is being released.
if COMMIT="$(git rev-parse HEAD 2>/dev/null)" && CHANGES="$(git status --porcelain 2>/dev/null)"; then
  [ -z "$CHANGES" ] || DIRTY=1
else
  [ "$ALLOW_DIRTY" = "1" ] ||
    fail "git cannot say what is being released (not a repository, or git status failed); pass --allow-dirty to release anyway"
  COMMIT="${COMMIT:-unknown}"
  DIRTY=1
fi
if [ "$DIRTY" = "1" ] && [ "$ALLOW_DIRTY" = "0" ]; then
  fail "the working tree is not clean (git status); commit first, or pass --allow-dirty"
fi
echo "commit $COMMIT$([ "$DIRTY" = "1" ] && echo " (with uncommitted changes)")"

# ---- 2. settings and credentials, checked before any time is spent building
step "checking settings and credentials"
ENV_APP_BUILD="${APP_BUILD:-}"
ENV_APP_VERSION="${APP_VERSION:-}"
# (Not "done < <(load-env.sh)": a refusal of release.env there goes unnoticed, and the release
# would carry on with whatever was read before the bad line, APP_BUILD=1 included.)
SETTINGS="$("$HERE/load-env.sh")"
while IFS= read -r line; do
  if [ -n "$line" ]; then export "$line"; fi
done <<< "$SETTINGS"
APP_BUILD="${ENV_APP_BUILD:-${APP_BUILD:-1}}"
export APP_BUILD
[[ "$APP_BUILD" =~ ^[1-9][0-9]{0,5}$ ]] || fail "APP_BUILD must be a number from 1, got '$APP_BUILD'"
APP_VERSION="${ENV_APP_VERSION:-${APP_VERSION:-}}"
export APP_VERSION
[[ "$APP_VERSION" =~ ^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$ ]] ||
  fail "APP_VERSION in release/release.env must be X.Y.Z (the app's own version), got '$APP_VERSION'"
[ -n "${CODESIGN_IDENTITY:-}" ] || fail "CODESIGN_IDENTITY is empty in release/release.env"
[ -n "${SPARKLE_PUBLIC_ED_KEY:-}" ] || fail "SPARKLE_PUBLIC_ED_KEY is empty in release/release.env"
case "${PUBLIC_FEED_URL:-}" in
  https://*/*.xml) ;;
  *) fail "PUBLIC_FEED_URL in release/release.env must be https://.../<name>.xml" ;;
esac
[ -n "${PUBLIC_DOWNLOAD_URL_TEMPLATE:-}" ] || fail "PUBLIC_DOWNLOAD_URL_TEMPLATE is empty in release/release.env"
TAG_TEMPLATE="${RELEASE_TAG_TEMPLATE:-}"
[ -n "$TAG_TEMPLATE" ] || TAG_TEMPLATE='v{version}'
FEED_NAME="${PUBLIC_FEED_URL##*/}"
IDENTITIES="$(security find-identity -v -p codesigning)"
case "$IDENTITIES" in
  *"\"$CODESIGN_IDENTITY\""*) ;;
  *) fail "the identity '$CODESIGN_IDENTITY' is not in a keychain on this Mac" ;;
esac
xcrun --find notarytool >/dev/null || fail "notarytool not found (install the Command Line Tools)"
xcrun --find stapler >/dev/null || fail "stapler not found (install the Command Line Tools)"

# Notarization settings that are not in the environment are read from .local/notary.env. The
# file is parsed as data, not executed; only the three known keys are taken. One level of
# ". /other/file" (or "source /other/file") is followed, so that the settings can live in one
# place for several projects.
read_notary_file() {  # file, depth
  local file="$1" depth="$2" line key value
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#export }"
    case "$line" in
      ''|'#'*) continue ;;
      ". "*|"source "*)
        if [ "$depth" = "0" ]; then
          value="${line#* }"
          case "$value" in "~/"*) value="$HOME/${value#\~/}" ;; esac
          read_notary_file "$value" 1
        fi
        continue ;;
    esac
    key="${line%%=*}"; value="${line#*=}"
    value="${value#\"}"; value="${value%\"}"; value="${value#\'}"; value="${value%\'}"
    case "$value" in "~/"*) value="$HOME/${value#\~/}" ;; esac
    case "$key" in
      NOTARY_KEY_PATH|NOTARY_KEY_ID|NOTARY_ISSUER_ID)
        if [ -z "${!key:-}" ]; then export "$key=$value"; fi ;;
    esac
  done < "$file"
}
if [ "$DRY_RUN" = "0" ]; then
  NOTARY_FILE="${RELEASE_NOTARY_ENV:-$ROOT/.local/notary.env}"
  read_notary_file "$NOTARY_FILE" 0
  echo "notarization settings: environment, then $NOTARY_FILE"
  : "${NOTARY_KEY_PATH:?set NOTARY_KEY_PATH to the App Store Connect API key (.p8)}"
  : "${NOTARY_KEY_ID:?set NOTARY_KEY_ID}"
  : "${NOTARY_ISSUER_ID:?set NOTARY_ISSUER_ID}"
  [ -f "$NOTARY_KEY_PATH" ] || fail "the notarization key file named by NOTARY_KEY_PATH was not found"
  NOTARY_KEY_PATH="$(cd "$(dirname "$NOTARY_KEY_PATH")" && pwd)/$(basename "$NOTARY_KEY_PATH")"
  export NOTARY_KEY_PATH NOTARY_KEY_ID NOTARY_ISSUER_ID
fi

# What is published: the build must be above it, and the version must be a new one. Before
# any time is spent building, and again on the built app (release/preflight.sh).
PUBLISHED=0
release/check-published.sh "$APP_VERSION" "$APP_BUILD" || PUBLISHED=$?
PREFLIGHT_PUBLISHED=must
case "$PUBLISHED" in
  0) ;;
  3) if [ "$DRY_RUN" = "1" ] || [ "${RELEASE_WITHOUT_FEED_CHECK:-0}" = "1" ]; then
       echo "note: going on without knowing what is published"
       PREFLIGHT_PUBLISHED=no
     else
       fail "it is not known what is published, so not whether build $APP_BUILD is above it (RELEASE_WITHOUT_FEED_CHECK=1 to release anyway)"
     fi ;;
  *) if [ "$DRY_RUN" = "1" ]; then
       # (The main line's APP_BUILD is not the next release's: a dry run there is still of use.)
       echo "note: a release of this would be refused; going on because this is a dry run"
       PREFLIGHT_PUBLISHED=no
     else
       fail "version $APP_VERSION (build $APP_BUILD) must not be released after what is published"
     fi ;;
esac
export PREFLIGHT_PUBLISHED

# ---- 3. the layout tools for the disk image, and the tests
VENV="$ROOT/.venv-release"
if ! "$VENV/bin/python" -c 'import ds_store, mac_alias' 2>/dev/null; then
  step "installing the disk image layout tools into .venv-release (pinned by hash)"
  /usr/bin/python3 -m venv "$VENV"
  "$VENV/bin/python" -m pip install -q --disable-pip-version-check --require-hashes --only-binary :all: --no-deps --no-compile \
    -r release/dmg/requirements.txt
fi
if [ "${SKIP_TESTS:-0}" = "1" ]; then
  echo "SKIP_TESTS=1: not running the tests"
else
  step "tests of the app's logic and the pseudo-terminal (swift test)"
  swift test 2>&1 | { grep -E '^✘|error:|Test run with|recorded an issue' || true; }
  [ "${PIPESTATUS[0]}" = "0" ] || fail "swift test failed"
  step "tests of the release scripts"
  (cd release && "$VENV/bin/python" -m unittest discover -s tests -t .)
fi

# ---- 4. build, stamp, check
step "building the app"
APP="$ROOT/build/DuckDB.app"
CODESIGN_IDENTITY=- DUCKDB_APP_OUT="$APP" scripts/build-app.sh
# VERSION is the app's own version from here on; DUCKDB_INSIDE is the DuckDB that was fetched.
VERSION="$APP_VERSION"
DUCKDB_INSIDE="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["duckdbVersion"])' "$APP/Contents/Resources/duckdb-source.json")"
release/preflight.sh "$APP" "$VERSION" "$APP_BUILD" "$DUCKDB_INSIDE"

DIST="$ROOT/dist"
ZIP="$DIST/DuckDB-$VERSION-macos.zip"
DMG="$DIST/DuckDB-$VERSION.dmg"
# The same image under the name that is the same in every release. Not in the feed: Sparkle downloads the zip.
DMG_FIXED="$DIST/DuckDB.dmg"
MANIFEST="$DIST/manifest-macos.json"
FEED="$DIST/$FEED_NAME"
SUMMARY="$DIST/release-macos.json"
NOTES="$DIST/.notes.txt"
export NOTARY_LOG="$DIST/.notary.log"
mkdir -p "$DIST"
# Earlier output of this script goes; anything else in dist/ (the local update test) stays.
rm -f "$DIST"/DuckDB-*.dmg "$DMG_FIXED" "$DIST"/DuckDB-*-macos.zip "$DIST"/appcast*.xml "$MANIFEST" "$SUMMARY" "$NOTES" "$NOTARY_LOG"
TAG="$("$VENV/bin/python" -I -c 'import sys; print(sys.argv[1].replace("{version}", sys.argv[2]).replace("{build}", sys.argv[3]))' "$TAG_TEMPLATE" "$VERSION" "$APP_BUILD")"

# ---- 5. Developer ID signature, notarization, stapling, the update archive
if [ "$DRY_RUN" = "1" ]; then
  step "signing (dry run: no notarization)"
  SKIP_NOTARIZE=1 release/sign-and-notarize.sh "$APP" "$ZIP"
else
  step "signing, notarizing, stapling the app"
  release/sign-and-notarize.sh "$APP" "$ZIP"
fi

# ---- 6. EdDSA signature and manifest
step "signing the update archive (EdDSA) and writing the manifest"
# release/notes/<app version>.md (the notes up to build 17 are named <duckdb version>.<build>.md).
if [ -f "release/notes/$VERSION.md" ]; then
  cp "release/notes/$VERSION.md" "$NOTES"
else
  printf 'DuckDB.app %s, with DuckDB %s inside.\n\nRelease notes of DuckDB: https://github.com/duckdb/duckdb/releases/tag/v%s\n' "$VERSION" "$DUCKDB_INSIDE" "$DUCKDB_INSIDE" > "$NOTES"
fi
EXPECTED_PUBLIC_ED_KEY="$SPARKLE_PUBLIC_ED_KEY" release/make-manifest.sh "$APP" "$ZIP" "$MANIFEST" "$NOTES"
rm -f "$NOTES"

# ---- 7. the disk image
step "building the disk image"
DMG_PYTHON="$VENV/bin/python" release/make-dmg.sh "$APP" "$DMG"
if [ "$DRY_RUN" = "1" ]; then
  SKIP_NOTARIZE=1 release/sign-and-notarize-dmg.sh "$DMG"
else
  step "signing, notarizing, stapling the disk image"
  release/sign-and-notarize-dmg.sh "$DMG"
fi
# Only now, when the image is final (signed, and notarized and stapled unless this is a dry run): a copy, not another image.
cp -p "$DMG" "$DMG_FIXED"
cmp -s "$DMG" "$DMG_FIXED" || { echo "error: $DMG_FIXED is not a copy of $DMG" >&2; exit 1; }

# ---- 8. the feed
step "writing the feed"
/usr/bin/python3 -I release/make-appcast.py --download-url-template "$PUBLIC_DOWNLOAD_URL_TEMPLATE" --tag-template "$TAG_TEMPLATE" \
  --expect-newest "$APP_BUILD" --out "$FEED" "$MANIFEST"

# ---- 9. the summary
/usr/bin/python3 -I - "$SUMMARY" "$TAG" "$VERSION" "$APP_BUILD" "$PUBLIC_FEED_URL" "$COMMIT" "$DIRTY" "$DRY_RUN" "$NOTARY_LOG" "$MANIFEST" "$DMG" "$DMG_FIXED" "$ZIP" "$FEED" <<'PY'
import hashlib, json, os, sys, time
out, tag, version, build, feed_url, commit, dirty, dry_run, notary_log, manifest_path = sys.argv[1:11]
files = sys.argv[11:]
def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()
notarization = {}
if os.path.isfile(notary_log):
    with open(notary_log, encoding="utf-8") as f:
        for line in f:
            what, submission, status = line.split()
            notarization[what] = {"submissionId": submission, "status": status}
with open(manifest_path, encoding="utf-8") as f:
    manifest = json.load(f)
summary = {
    "platform": "macos",
    "tag": tag,
    "version": version,
    "build": build,
    "feedUrl": feed_url,
    "distributable": dry_run == "0",
    "files": [{"name": os.path.basename(p), "bytes": os.path.getsize(p), "sha256": sha256(p)} for p in files],
    "notarization": notarization,
    "duckdb": manifest.get("duckdb"),
    "commit": commit + ("+uncommitted" if dirty == "1" else ""),
    "builtAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}
with open(out, "w", encoding="utf-8") as f:
    json.dump(summary, f, indent=2)
    f.write("\n")
PY
rm -f "$NOTARY_LOG"

if [ "$DRY_RUN" = "1" ]; then
  step "dry run complete: nothing was notarized. Do NOT distribute these files."
else
  step "DuckDB.app $VERSION (build $APP_BUILD, DuckDB $DUCKDB_INSIDE inside) is ready in dist/. Nothing was uploaded."
fi
echo "disk image:      $DMG"
echo "  the same as:   $DMG_FIXED   (for .../releases/latest/download/DuckDB.dmg)"
echo "update archive:  $ZIP"
echo "feed:            $FEED   (to be served at $PUBLIC_FEED_URL)"
echo "manifest:        $MANIFEST"
echo "summary:         $SUMMARY"
echo "release tag:     $TAG"
