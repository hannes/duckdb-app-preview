#!/usr/bin/env bash
# Prints the settings in release/release.env as KEY=value lines.
# Only the known keys, only well-formed single-line values: this file is input to the release.
#
#   load-env.sh [release.env]
#
# Callers read it as data, and stop when this fails:
#   SETTINGS="$(load-env.sh)"; while IFS= read -r line; do export "$line"; done <<< "$SETTINGS"
set -euo pipefail

FILE="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/release.env}"
[ -f "$FILE" ] || { echo "error: $FILE not found" >&2; exit 1; }

while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    ''|'#'*) continue ;;
  esac
  key="${line%%=*}"
  value="${line#*=}"
  case "$key" in
    PUBLIC_FEED_URL|PUBLIC_DOWNLOAD_URL_TEMPLATE|RELEASE_TAG_TEMPLATE|APP_VERSION|APP_BUILD|SPARKLE_PUBLIC_ED_KEY|SPARKLE_KEYCHAIN_ACCOUNT|CODESIGN_IDENTITY) ;;
    *) echo "error: unknown key '$key' in $FILE" >&2; exit 1 ;;
  esac
  if [[ "$value" == *[![:print:]]* ]]; then
    echo "error: $key has a non-printable character" >&2; exit 1
  fi
  printf '%s=%s\n' "$key" "$value"
done < "$FILE"
