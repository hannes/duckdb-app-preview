#!/usr/bin/env bash
# Regenerates Resources/AppIcon.icns from the drawing in Resources/AppIcon.svg, whose mark has the
# shapes of the official DuckDB icon in ThirdParty/logo
# (see ThirdParty/logo/README.md for where that comes from). The result is committed; run this
# only when the drawing changes.
#
#   scripts/make-icon.sh [preview.png]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/duckdb-icon.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
swift "$ROOT/scripts/make-icon.swift" "$ROOT/Resources/AppIcon.svg" "$TMP/AppIcon.iconset" ${1:+"$1"}
iconutil -c icns "$TMP/AppIcon.iconset" -o "$ROOT/Resources/AppIcon.icns"
echo "wrote $ROOT/Resources/AppIcon.icns"
