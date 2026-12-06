#!/usr/bin/env bash
# Builds the MLX-Minions exit image (D-053): wireproxy from a pinned commit and the WireGuard
# entry program as static linux/arm64 binaries on this Mac, then Tor from Alpine on the hardened
# base with `container build`. Scan it with Trivy before pinning (sandbox/README.md).
#   Scripts/build-exit-image.sh            # builds mlx-minions-exit:local
set -euo pipefail
cd "$(dirname "$0")/.."
TAG="mlx-minions-exit:local"
# github.com/windtf/wireproxy (formerly pufferffish), 17 Sept 2026 after v1.1.3: go-socks5
# upgraded so UDP ASSOCIATE no longer binds all interfaces (same pin as Minions).
URL="https://github.com/windtf/wireproxy.git"
COMMIT="a4c5269015608fd202b61c746429ce9c278ae69e"
VERSION="1.1.3-a4c5269-mlxminions1"
# Go 1.27.4: stdlib fixes (CVE-2026-111943 x509, CVE-2026-97054 net/http) over 1.27.2. Go fetches
# this toolchain itself, checked against the Go checksum database.
GO_TOOLCHAIN="go1.27.4"
BUMPS=("golang.org/x/crypto@v0.58.1-0.20261009181718-2f1f834330b2" "golang.org/x/net@v0.62.0")

OUT=$(mktemp -d "${TMPDIR:-/tmp}/mlx-minions-exit.XXXXXX")
trap 'rm -rf "$OUT"' EXIT
export CGO_ENABLED=0 GOTOOLCHAIN="$GO_TOOLCHAIN"
echo "==> $(go version)"
echo "==> entry program tests (offline)"
(cd sandbox/exit/entry && GOFLAGS=-mod=mod go test -count=1 main.go wgconf.go wgconf_test.go)

echo "==> wireproxy $COMMIT"
git init --quiet "$OUT/src"
git -C "$OUT/src" fetch --quiet --depth 1 "$URL" "$COMMIT"
git -C "$OUT/src" checkout --quiet FETCH_HEAD
[[ "$(git -C "$OUT/src" rev-parse HEAD)" == "$COMMIT" ]] || { echo "wrong commit" >&2; exit 1; }
(
  cd "$OUT/src"
  export GOFLAGS=-mod=mod
  go mod download && go mod verify
  for bump in "${BUMPS[@]}"; do go get "$bump"; done
  go mod tidy
  go test -count=1 ./...
  GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w -X main.version=$VERSION" -o "$OUT/ctx/wireproxy" ./cmd/wireproxy
  cp LICENSE "$OUT/ctx/LICENSE-wireproxy"
)
(cd sandbox/exit/entry && GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w" \
  -o "$OUT/ctx/minions-wireproxy-entry" main.go wgconf.go)
echo "==> PIA adapter tests (offline) and build"
(cd sandbox/exit/pia && GOFLAGS=-mod=mod go test -count=1 main.go pia.go pia_test.go)
(cd sandbox/exit/pia && GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w" \
  -o "$OUT/ctx/minions-pia-wg" main.go pia.go)
cp sandbox/exit/pia/LICENSE-pia-manual-connections "$OUT/ctx/"
cp sandbox/exit/torrc sandbox/exit/minions-exit sandbox/exit/Exit.Dockerfile "$OUT/ctx/"

echo "==> container build $TAG"
container build --tag "$TAG" --file "$OUT/ctx/Exit.Dockerfile" "$OUT/ctx"
container image inspect "$TAG" | python3 -c 'import json,sys; d=json.load(sys.stdin)[0]; print("digest:", d["configuration"]["descriptor"]["digest"])' 2>/dev/null || true
echo "OK — built $TAG"
