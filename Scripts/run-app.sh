#!/usr/bin/env bash
# Build the Minions SwiftUI app and run it as a minimal .app bundle (bundle id dev.minions.app),
# with MINIONS_MODELS pointing at the repo's models/ folder. Dev convenience — the signed/notarised
# app is Scripts/build-app.sh (xcodegen).
#   Scripts/run-app.sh            # release build, then launch
#   Scripts/run-app.sh --no-build # relaunch the last build
#   Scripts/run-app.sh --tweak    # release build with Tweakbench on (-DTWEAKBENCH; ⌥⌘T panel)
#   Scripts/run-app.sh --telemetry  # debug telemetry build (D-119): records prompts and tool data
#                                   # to Application Support/dev.minions.app.telemetry/Telemetry;
#                                   # own bundle id, data folder, Keychain items and badged icon
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
# Version shown in About: the latest release tag (v0.1.11 -> 0.1.11), build = commit count.
VERSION="$(git -C "$ROOT" describe --tags --abbrev=0 --match 'v*' 2>/dev/null | sed 's/^v//')"
VERSION="${VERSION:-0.1.0}"; BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
# The telemetry build has its own scratch path: SwiftPM caches the manifest, which reads the switch.
BUILD=".build"; BUNDLE_ID="dev.minions.app"; NAME="MLX-Minions"; ICON="$ROOT/branding/Minions.icns"
if [[ "${1:-}" == "--telemetry" ]]; then
  BUILD=".build-telemetry"; BUNDLE_ID="dev.minions.app.telemetry"; NAME="MLX-Minions (Telemetry)"
  echo "building the debug telemetry app (records prompts, tool data and file paths)"
  (cd MinionsMLX && MINIONS_DEBUG_TELEMETRY=1 swift build -c release --product MinionsApp --scratch-path "$BUILD")
elif [[ "${1:-}" == "--tweak" ]]; then
  (cd MinionsMLX && swift build -c release --product MinionsApp -Xswiftc -DTWEAKBENCH)
elif [[ "${1:-}" != "--no-build" ]]; then
  (cd MinionsMLX && swift build -c release --product MinionsApp)
fi
APP="$ROOT/MinionsMLX/$BUILD/$NAME.app"
mkdir -p "$APP/Contents/MacOS"
cp "$ROOT/MinionsMLX/$BUILD/release/MinionsApp" "$APP/Contents/MacOS/Minions"
# SwiftPM resource bundles — above all mlx-swift_Cmlx.bundle (the Metal kernels: without it MLX
# aborts with "Failed to load the default metallib" on the first GPU op). MLX looks next to the
# executable; Bundle.main lookups use Contents/Resources.
mkdir -p "$APP/Contents/Resources"
for b in "$ROOT"/MinionsMLX/$BUILD/release/*.bundle; do
  rsync -a --delete "$b" "$APP/Contents/MacOS/"
  rsync -a --delete "$b" "$APP/Contents/Resources/"
done
# llama-engine (D-039): GGUF models run on llama-server beside the executable.
if [[ -x "$ROOT/build.noindex/llama/llama-server" ]]; then
  cp "$ROOT/build.noindex/llama/llama-server" "$APP/Contents/MacOS/llama-server"
else
  echo "note: llama-server isn't built (Scripts/build-llama-server.sh); GGUF models won't run"
fi
[[ -f "$ROOT/branding/Minions.icns" ]] || "$ROOT/Scripts/make-icons.sh"
if [[ "$BUILD" == ".build-telemetry" ]]; then
  ICON="$ROOT/MinionsMLX/$BUILD/Minions-Telemetry.icns"
  if [[ ! -f "$ICON" || "$ROOT/Scripts/badge-icon.swift" -nt "$ICON" ]]; then
    SET="$(mktemp -d)/Minions.iconset"; mkdir -p "$SET"
    swift "$ROOT/Scripts/badge-icon.swift" "$ROOT/branding/icon-1024.png" "$SET/badged.png"
    for spec in 16:1 16:2 32:1 32:2 128:1 128:2 256:1 256:2 512:1 512:2; do
      pt=${spec%%:*}; scale=${spec##*:}; suffix=""; [[ $scale == 2 ]] && suffix="@2x"
      sips -z $((pt * scale)) $((pt * scale)) "$SET/badged.png" --out "$SET/icon_${pt}x${pt}${suffix}.png" >/dev/null
    done
    rm "$SET/badged.png"
    iconutil -c icns "$SET" -o "$ICON"
  fi
fi
cp "$ICON" "$APP/Contents/Resources/Minions.icns"
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
git diff --quiet HEAD 2>/dev/null || COMMIT="$COMMIT-dirty"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>MinionsGitCommit</key><string>$COMMIT</string>
  <key>CFBundleExecutable</key><string>Minions</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>Minions</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
# Sign with a stable identity so the Keychain's "Always Allow" survives rebuilds: an ad-hoc
# signature is a hash of this build, so macOS re-asked for every Keychain item on every launch.
# Uses the first Apple Development certificate (by fingerprint: names can repeat); local only,
# nothing is sent to Apple. MINIONS_SIGN_IDENTITY overrides; "-" means ad-hoc.
SIGN="${MINIONS_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development/{print $2; exit}')}"
SIGN="${SIGN:--}"
for b in "$APP"/Contents/MacOS/*.bundle "$APP"/Contents/Resources/*.bundle; do
  codesign --force --sign "$SIGN" "$b" 2>/dev/null
done
[[ -x "$APP/Contents/MacOS/llama-server" ]] && codesign --force --sign "$SIGN" "$APP/Contents/MacOS/llama-server" 2>/dev/null
codesign --force --sign "$SIGN" --identifier "$BUNDLE_ID" "$APP" 2>/dev/null
[[ "$SIGN" == "-" ]] && echo "signed ad-hoc (no Apple Development certificate): Keychain will re-ask after rebuilds"
LOG="$ROOT/MinionsMLX/$BUILD/Minions.log"
# Models: $MINIONS_MODELS, else the app's own folder when it holds one, else the repo's models/.
# The app's own folder avoids macOS asking for Documents access on every rebuild (an unsigned
# dev build gets a new identity each time, so an approval never sticks).
APP_MODELS="$HOME/Library/Application Support/MLX-Minions/Models"
if [[ -z "${MINIONS_MODELS:-}" ]]; then
  if [[ -n "$(ls -A "$APP_MODELS" 2>/dev/null)" ]]; then MINIONS_MODELS="$APP_MODELS"; else MINIONS_MODELS="$ROOT/models"; fi
fi
MINIONS_MODELS="$MINIONS_MODELS" nohup "$APP/Contents/MacOS/Minions" > "$LOG" 2>&1 &
echo "launched $APP (pid $!, log $LOG)"
