#!/usr/bin/env bash
# Build + test (gate) and format lint (gate) for the Minions root package.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> swift build"
swift build

echo "==> built-in themes up to date"
swift run -q minions themes --check

echo "==> help corpus up to date"
swift run -q minions help-corpus --check

echo "==> swift test"
swift test

# D-116: the recorder exists only in a telemetry build, so test it in one (own scratch path, since
# SwiftPM caches the manifest), and check a normal build carries no telemetry (spec §9).
echo "==> telemetry build: recorder and engine instrumentation tests"
MINIONS_DEBUG_TELEMETRY=1 swift test --scratch-path .build-telemetry --filter "MinionsTelemetryTests|EngineTelemetryTests"
echo "==> normal build: no telemetry compiled in"
if nm -U .build/out/Products/Debug/MinionsTelemetry.o | grep -q __minions_debug_telemetry_present; then
    echo "error: a normal build contains the telemetry recorder" >&2
    exit 1
fi
# tel-ci (D-122): the release check passes on this build's executables and catches a telemetry one.
Scripts/check-release.sh .build/debug/minions
if Scripts/check-release.sh .build-telemetry/debug/MinionsTelemetryTests.xctest >/dev/null 2>&1; then
    echo "error: the release check missed a telemetry build" >&2
    exit 1
fi

echo "==> swift format lint"
swift format lint --strict --recursive Sources Tests UITests MinionsMLX/Sources

echo "OK — Minions is green."
