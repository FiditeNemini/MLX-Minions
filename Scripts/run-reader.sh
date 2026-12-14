#!/usr/bin/env bash
# tel-reader (debug-telemetry spec §6, D-121): build Minions Log Reader and run it as a .app
# (bundle id dev.minions.logreader) that opens debug bundles (.zip) by drop, File › Open or Finder.
#   Scripts/run-reader.sh                 # release build, then launch
#   Scripts/run-reader.sh bundle.zip      # …and open that bundle
#   Scripts/run-reader.sh --no-build [zip]
# The reader runs MLX models in process (D-137: built in MinionsMLX; its core stays MLX-free in
# the root package); its only network use is a diagnosing server the user picks, on this Mac or
# the local network (D-128). It unzips with /usr/bin/ditto (D-117), so it
# isn't app-sandboxed. The app carries a snapshot of the tracked source, tests, scripts and
# developer docs (Contents/Resources/Source, with SOURCE_COMMIT) for that model to read.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
# Version shown in About: the latest release tag (v0.1.11 -> 0.1.11), build = commit count.
VERSION="$(git -C "$ROOT" describe --tags --abbrev=0 --match 'v*' 2>/dev/null | sed 's/^v//')"
VERSION="${VERSION:-0.1.0}"; BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
BUNDLE_ID="dev.minions.logreader"; NAME="Minions Log Reader"
if [[ "${1:-}" == "--no-build" ]]; then
  shift
else
  echo "building Minions Log Reader (release)"
  (cd MinionsMLX && swift build -c release --product MinionsLogReader)
fi
APP="$ROOT/.build/$NAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/MinionsMLX/.build/release/MinionsLogReader" "$APP/Contents/MacOS/MinionsLogReader"
# SwiftPM resource bundles, above all mlx-swift_Cmlx.bundle (the Metal kernels): MLX looks next
# to the executable, Bundle.main lookups use Contents/Resources (as in run-app.sh).
for b in "$ROOT"/MinionsMLX/.build/release/*.bundle; do
  rsync -a --delete "$b" "$APP/Contents/MacOS/"
  rsync -a --delete "$b" "$APP/Contents/Resources/"
done
[[ -f "$ROOT/branding/Minions.icns" ]] || "$ROOT/Scripts/make-icons.sh"
cp "$ROOT/branding/Minions.icns" "$APP/Contents/Resources/Reader.icns"
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
git diff --quiet HEAD 2>/dev/null || COMMIT="$COMMIT-dirty"
# D-128: the source snapshot the diagnosing model searches and reads. Tracked files only (no
# secrets, weights or build output), as they are in the working tree, so it matches COMMIT.
echo "copying the source snapshot ($COMMIT)"
SRC="$APP/Contents/Resources/Source"
rm -rf "$SRC"; mkdir -p "$SRC"
git ls-files -- Sources Tests MinionsMLX/Sources MinionsMLX/Tests docs/dev Scripts sandbox api \
    Package.swift MinionsMLX/Package.swift project.yml AGENTS.md \
  | grep -v '^Sources/MinionsPresentation/Help/HelpCorpusDocuments.swift$' \
  | while IFS= read -r f; do [[ -f "$f" ]] && printf '%s\n' "$f"; done \
  | rsync -a --files-from=- "$ROOT/" "$SRC/"
printf '%s\n' "$COMMIT" > "$SRC/SOURCE_COMMIT"
# D-130: release build numbers are the commit count; map the latest 1000 to commits so a
# release build's Feedback report (which names its build) can be matched to its source.
git rev-list --reverse HEAD | awk '{ print NR " " substr($1, 1, 7) }' | tail -1000 > "$SRC/BUILD_COMMITS"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>MinionsGitCommit</key><string>$COMMIT</string>
  <key>CFBundleExecutable</key><string>MinionsLogReader</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>Reader</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>MLX-Minions Debug Bundle</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array>
      <string>com.willdee.minions.debugbundle</string><string>public.zip-archive</string>
    </array>
  </dict><dict>
    <key>CFBundleTypeName</key><string>MLX-Minions Feedback Report or Audit Export</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array>
      <string>net.daringfireball.markdown</string><string>public.json-lines</string>
    </array>
  </dict></array>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>com.willdee.minions.debugbundle</string>
    <key>UTTypeDescription</key><string>MLX-Minions Debug Bundle</string>
    <key>UTTypeConformsTo</key><array><string>public.zip-archive</string></array>
  </dict></array>
</dict></plist>
PLIST
SIGN="${MINIONS_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development/{print $2; exit}')}"
SIGN="${SIGN:--}"
for b in "$APP"/Contents/MacOS/*.bundle "$APP"/Contents/Resources/*.bundle; do
  codesign --force --sign "$SIGN" "$b" 2>/dev/null
done
codesign --force --sign "$SIGN" --identifier "$BUNDLE_ID" "$APP" 2>/dev/null
if [[ $# -gt 0 ]]; then open -a "$APP" "$1"; else open "$APP"; fi
echo "launched $APP"
