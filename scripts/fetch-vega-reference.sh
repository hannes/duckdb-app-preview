#!/bin/bash
# Fetches the two JavaScript bundles the chart tests compare against (Vega and Vega-Lite, both
# BSD-3) into build/vega-ref, and checks them. They are a reference for tests only: never part
# of the app, never in the repository. Versions and checksums: ThirdParty/vega/VERSIONS.txt.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/vega-ref
fetch() { # name url sha256
    local out="build/vega-ref/$1"
    if [ ! -f "$out" ] || [ "$(shasum -a 256 "$out" | cut -d' ' -f1)" != "$3" ]; then
        curl -sfL -o "$out" "$2"
    fi
    [ "$(shasum -a 256 "$out" | cut -d' ' -f1)" = "$3" ] || { echo "checksum of $1 is not $3" >&2; rm -f "$out"; exit 1; }
}
fetch vega.min.js https://cdn.jsdelivr.net/npm/vega@6.4.0/build/vega.min.js 8f6a3587cf8d4f42c7e08120e3eb05d067e746d554e39d2dcf52acc0bd5ba28f
fetch vega-lite.min.js https://cdn.jsdelivr.net/npm/vega-lite@6.5.0/build/vega-lite.min.js 83e215e84e308ee8688fa6503ba0f1cf8a3c05c0d61df2841a0b92bf86809e00
