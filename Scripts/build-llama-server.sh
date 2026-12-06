#!/usr/bin/env bash
# llama-engine (D-039): build llama.cpp's llama-server from a pinned tag and commit for the
# app's GGUF models. Metal with the shader library embedded, static libraries, no curl or
# OpenSSL (it only ever listens on 127.0.0.1), deployment target = the app's (macOS 26).
# The result depends on macOS system frameworks only (checked with otool).
# Approach after Minions' scripts/build-llama-server.py (behavioural spec); written fresh here.
#   Scripts/build-llama-server.sh   → build.noindex/llama/llama-server (+ VERSION)
set -euo pipefail
cd "$(dirname "$0")/.."
TAG="v1.0.0"
COMMIT="b1b770d90d94cad9e9ea5b993bdbc383a522fb28"
OUT="build.noindex/llama"
command -v cmake >/dev/null || { echo "cmake not found: brew install cmake" >&2; exit 1; }
WORK="$(mktemp -d -t minions-llama)"
trap 'rm -rf "$WORK"' EXIT
SRC="$(cd "$WORK" && pwd -P)/llama.cpp"   # /var → /private/var breaks asset paths
echo "==> clone llama.cpp $TAG"
git clone -q --depth 1 --branch "$TAG" https://github.com/ggml-org/llama.cpp "$SRC"
HEAD="$(git -C "$SRC" rev-parse HEAD)"
[[ "$HEAD" == "$COMMIT" ]] || { echo "$TAG moved: $HEAD != $COMMIT" >&2; exit 1; }
echo "==> configure"
cmake -S "$SRC" -B "$SRC/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DLLAMA_CURL=OFF -DLLAMA_OPENSSL=OFF \
  -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=ON \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 > "$WORK/configure.log"
echo "==> build llama-server (a few minutes)"
cmake --build "$SRC/build" --target llama-server -j "$(sysctl -n hw.ncpu)" > "$WORK/build.log" 2>&1 \
  || { tail -40 "$WORK/build.log" >&2; exit 1; }
BIN="$SRC/build/bin/llama-server"
FOREIGN="$(otool -L "$BIN" | tail -n +2 | awk '{print $1}' | grep -v -E '^(/System/|/usr/lib/)' || true)"
[[ -z "$FOREIGN" ]] || { echo "non-system dependencies: $FOREIGN" >&2; exit 1; }
mkdir -p "$OUT"
cp "$BIN" "$OUT/llama-server"
echo "llama.cpp $TAG $COMMIT" > "$OUT/VERSION"
echo "OK — $OUT/llama-server ($TAG, ${COMMIT:0:7}); system frameworks only"
