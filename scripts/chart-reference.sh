#!/bin/bash
# Runs the real Vega-Lite and Vega (in the system's JavaScriptCore) over the chart corpus and
# writes, for every spec, the compiled Vega spec, Vega's scenegraph and its SVG into
# build/chart-ref/out. For looking at what the reference does while working on Sources/VegaLite;
# the comparison itself is the test target VegaLiteReferenceTests. Mac only. Nothing here is
# part of the app.
#   scripts/chart-reference.sh [spec file or corpus folder] [--native-text]
set -euo pipefail
cd "$(dirname "$0")/.."
ref=build/vega-ref
[ -f "$ref/vega.min.js" ] && [ -f "$ref/vega-lite.min.js" ] || scripts/fetch-vega-reference.sh
mkdir -p build/chart-ref/out
tool=build/chart-ref/refdump
if [ ! -x "$tool" ] || [ scripts/chart-reference/main.swift -nt "$tool" ] || [ Tests/VegaLiteReferenceTests/ReferenceRunner.swift -nt "$tool" ]; then
    swiftc -O -o "$tool" Tests/VegaLiteReferenceTests/ReferenceRunner.swift scripts/chart-reference/main.swift
fi
src="${1:-Tests/VegaLiteReferenceTests/Corpus}"
[ $# -gt 0 ] && shift
"$tool" "$ref/vega.min.js" "$ref/vega-lite.min.js" "$src" build/chart-ref/out "$@"
