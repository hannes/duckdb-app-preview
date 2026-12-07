#!/usr/bin/env bash
# Builds the helper that runs the local model: llama.cpp's `llama-server` at a pinned release
# tag, from source, statically linked, with Metal, for arm64 and x86_64, joined into one
# universal file. Command Line Tools, cmake and ninja only (no Xcode: with
# GGML_METAL_EMBED_LIBRARY the Metal kernel SOURCES are put into the binary and compiled by
# the Metal framework at first use; the `metal` compiler, which only Xcode has, is not called).
#
#   scripts/build-llama.sh [arm64|x86_64|both]      (default: both)
#
# Environment (all optional):
#   LLAMA_WORK      where to work. Default: build/llama.
#   LLAMA_TARBALL   a copy of the tag's source archive that is already on this Mac (checked
#                   against the pinned SHA-256); without it the archive is downloaded once.
#   JOBS            parallel compile jobs. Default 8.
#
# Output: $LLAMA_WORK/out/<arch>/bin/llama-server, $LLAMA_WORK/out/universal/llama-server
# (stripped; what scripts/build-app.sh puts at Contents/Helpers/llama-server),
# out/universal/source.json (tag, archive hash, flags) and out/universal/LICENSE.
# The last line printed is the universal helper's path.
#
# Nothing is fetched during the build: the embedded web UI, HTTPS and llama.cpp's own model
# download are switched off, so the helper can neither serve a page nor fetch anything.
# The flags are those of the measurement experiment (the numbers in ARCHITECTURE.md were
# made with exactly this build).
set -euo pipefail
TAG=b12814
TARBALL_SHA256=03e9bac857047dc984ca4a8ade9c79883bbdcc9a4a7d5177bdf40a88a541cad8   # github archive of the tag (commit e7ec6361)
MIN_OS=13.0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
L="${LLAMA_WORK:-$ROOT/build/llama}"
fail() { echo "error: $*" >&2; exit 1; }
command -v cmake >/dev/null || fail "cmake is needed (brew install cmake)"
command -v ninja >/dev/null || fail "ninja is needed (brew install ninja)"
mkdir -p "$L/dl" "$L/src"
TB="$L/dl/llama-$TAG.tar.gz"
if [ ! -s "$TB" ]; then
  if [ -n "${LLAMA_TARBALL:-}" ]; then
    cp "$LLAMA_TARBALL" "$TB"
  else
    curl --fail --silent --show-error --location -A curl/8 -o "$TB" "https://github.com/ggml-org/llama.cpp/archive/refs/tags/$TAG.tar.gz"
  fi
fi
[ "$(shasum -a 256 "$TB" | awk '{print $1}')" = "$TARBALL_SHA256" ] || fail "the llama.cpp archive does not have the pinned SHA-256"
[ -f "$L/src/CMakeLists.txt" ] || tar -xzf "$TB" -C "$L/src" --strip-components 1

FLAGS=(-DCMAKE_BUILD_TYPE=Release "-DCMAKE_OSX_DEPLOYMENT_TARGET=$MIN_OS"
  -DBUILD_SHARED_LIBS=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF
  -DLLAMA_BUILD_COMMON=ON -DLLAMA_BUILD_TOOLS=ON -DLLAMA_BUILD_SERVER=ON
  -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_APP=OFF
  -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_CONNECT=OFF -DLLAMA_OPENSSL=OFF
  -DLLAMA_BUILD_IS_DEV=OFF)

build() {
  local arch="$1" B="$L/build-$1" O="$L/out/$1"
  echo "==> llama-server $TAG ($arch)" >&2
  cmake -S "$L/src" -B "$B" -G Ninja "-DCMAKE_OSX_ARCHITECTURES=$arch" "${FLAGS[@]}" > "$B.configure.log" 2>&1 || { tail -30 "$B.configure.log" >&2; exit 1; }
  ninja -C "$B" -j "${JOBS:-8}" llama-server > "$B.build.log" 2>&1 || { tail -40 "$B.build.log" >&2; exit 1; }
  mkdir -p "$O/bin"
  cp "$B/bin/llama-server" "$O/bin/llama-server"
}
case "${1:-both}" in
  arm64|x86_64) build "$1" ;;
  both) build arm64; build x86_64 ;;
  *) echo "usage: build-llama.sh [arm64|x86_64|both]" >&2; exit 2 ;;
esac

# The universal helper: whichever architectures have been built (both, for a release).
U="$L/out/universal"
mkdir -p "$U"
SLICES=()
for arch in arm64 x86_64; do
  [ -x "$L/out/$arch/bin/llama-server" ] && SLICES+=("$L/out/$arch/bin/llama-server")
done
lipo -create "${SLICES[@]}" -output "$U/llama-server"
strip -S -x "$U/llama-server" 2>/dev/null
chmod 755 "$U/llama-server"
cp "$L/src/LICENSE" "$U/LICENSE"
ARCHS="$(lipo -archs "$U/llama-server")"
cat > "$U/source.json" <<EOF
{"name": "llama.cpp", "tag": "$TAG", "archive": "https://github.com/ggml-org/llama.cpp/archive/refs/tags/$TAG.tar.gz",
 "archiveSHA256": "$TARBALL_SHA256", "architectures": "$ARCHS", "minimumSystemVersion": "$MIN_OS",
 "flags": "$(printf '%s ' "${FLAGS[@]}" | sed 's/ $//')"}
EOF
[ "$ARCHS" = "x86_64 arm64" ] || [ "$ARCHS" = "arm64 x86_64" ] || echo "note: the helper has only: $ARCHS (build both for a release)" >&2
echo "$U/llama-server"
