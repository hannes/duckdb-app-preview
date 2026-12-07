#!/bin/bash
# Writes Tests/VegaLiteTests/Fixtures/ported.json: what the JavaScript originals (d3 and Vega,
# as bundled in Vega 6.4.0) give for the cases of scripts/chart-reference/fixtures.js, for the
# unit tests of the ports in Sources/VegaLite/Ported. Uses the system's JavaScriptCore shell;
# the time zone is fixed so that the file does not depend on where it was made. Mac only.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f build/vega-ref/vega.min.js ] || scripts/fetch-vega-reference.sh
jsc=/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc
pre=$(mktemp)
cat > "$pre" <<'JS'
var console = {log(){}, warn(){}, error(){}, info(){}, debug(){}};
globalThis.setTimeout = (f) => { Promise.resolve().then(f); return 0; }; globalThis.clearTimeout = () => {};
if (typeof structuredClone === 'undefined') globalThis.structuredClone = (v) => JSON.parse(JSON.stringify(v));
JS
TZ=America/Los_Angeles "$jsc" "$pre" build/vega-ref/vega.min.js scripts/chart-reference/fixtures.js > Tests/VegaLiteTests/Fixtures/ported.json
rm -f "$pre"
wc -c Tests/VegaLiteTests/Fixtures/ported.json
