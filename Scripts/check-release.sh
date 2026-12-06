#!/usr/bin/env bash
# tel-ci (debug-telemetry spec §9, D-122): refuse a build that carries debug telemetry.
#   Scripts/check-release.sh <App.app | binary> [...]
# Fails (exit 1, one line per finding) if any Mach-O file has the telemetry sentinel symbol or the
# strings MINIONS_DEBUG_TELEMETRY, `.telemetry` or `transcripts/`; if any signed code's
# entitlements hold a temporary exception; or if an app's bundle id ends in `.telemetry`.
# Scripts/release.sh runs it on the exported app before notarising; Scripts/validate.sh runs it on
# the root package's products and proves it catches a telemetry build.
set -euo pipefail
[[ $# -ge 1 ]] || { echo "usage: Scripts/check-release.sh <App.app | binary> [...]" >&2; exit 2; }
found=0
fail() { echo "release check: $*" >&2; found=1; }

check_binary() {
  local bin="$1"
  # Read whole outputs first: `cmd | grep -q` under pipefail fails on SIGPIPE and hides a hit.
  local symbols
  symbols=$(nm -U "$bin" 2>/dev/null || true)
  if grep -q "__minions_debug_telemetry_present" <<<"$symbols"; then
    fail "$bin has the debug telemetry sentinel symbol"
  fi
  local hits
  hits=$(strings -a "$bin" 2>/dev/null || true)
  hits=$(grep -E 'MINIONS_DEBUG_TELEMETRY|\.telemetry|transcripts/' <<<"$hits" | sort -u | head -5 || true)
  [[ -z "$hits" ]] || fail "$bin has telemetry strings: $(tr '\n' ' ' <<<"$hits")"
  local ent
  ent=$(codesign -d --entitlements - "$bin" 2>/dev/null || true)
  grep -q "temporary-exception" <<<"$ent" && fail "$bin is signed with a temporary-exception entitlement"
  return 0
}

for target in "$@"; do
  [[ -e "$target" ]] || { fail "$target doesn't exist"; continue; }
  if [[ -d "$target" ]]; then
    plist="$target/Contents/Info.plist"
    if [[ -f "$plist" ]]; then
      id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$plist" 2>/dev/null || true)
      [[ "$id" == *.telemetry ]] && fail "$target has the telemetry bundle id $id"
    fi
    while IFS= read -r -d '' f; do
      file -b "$f" | grep -q "Mach-O" && check_binary "$f"
    done < <(find "$target" -type f -perm -u+x -print0)
  else
    check_binary "$target"
  fi
done
[[ $found -eq 0 ]] && echo "release check: no debug telemetry in $*"
exit $found
