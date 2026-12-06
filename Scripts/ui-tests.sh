#!/usr/bin/env bash
# p6-xcuitests: build the xcodegen project and run the UI tests. They drive the real app, so
# they take over the mouse and keyboard for about two minutes; nothing touches your own data
# (each test uses a throwaway data folder and an empty models folder).
#   Scripts/ui-tests.sh                 # build for testing, then run
#   Scripts/ui-tests.sh --build-only    # just build (no takeover)
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null 2>&1 || { echo "xcodegen not found: brew install xcodegen" >&2; exit 1; }
xcodegen generate --quiet
# Build output outside ~/Documents: a test runner loaded from there makes macOS ask for
# Documents access on every run (each build is a new unsigned identity).
ARGS=(-project Minions.xcodeproj -scheme MinionsApp-macOS -destination 'platform=macOS,arch=arm64'
  -derivedDataPath "$HOME/Library/Developer/Xcode/DerivedData/MLX-Minions-UITests")
echo "==> build for testing"
xcodebuild "${ARGS[@]}" -quiet build-for-testing
[[ "${1:-}" == "--build-only" ]] && { echo "OK — built"; exit 0; }
echo "==> UI tests (they take over the mouse and keyboard)"
xcodebuild "${ARGS[@]}" test-without-building
