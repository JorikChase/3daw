#!/bin/sh
# Builds dist/3DAW.app and dist/3DAW-<build>.zip from a clean checkout of HEAD (uncommitted work is
# never packaged). Apple Silicon, macOS 26.0+ (Dawn and the JUCE shim are built for 26.0).
# Ad-hoc signed, not notarised: the first open needs right-click → Open (see READ-ME.txt).
# Usage: scripts/package.sh [git-ref]
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
REF=${1:-HEAD}
MINOS=${TDAW_MINOS:-26.0}   # scripts/setup.sh sets this Mac's version for local builds
ARCH=$(uname -m)
BUILD=$(git -C "$REPO" rev-parse --short "$REF")-$(date +%Y%m%d)
WORK=${TMPDIR:-/tmp}/3daw-package-$$
DIST="$REPO/dist"

echo "3DAW package: $BUILD (macOS $MINOS+, $ARCH)"
git -C "$REPO" worktree add --detach "$WORK" "$REF" >/dev/null
trap 'git -C "$REPO" worktree remove --force "$WORK" >/dev/null 2>&1 || true' EXIT

# git-ignored dependencies come from the main checkout
for d in src/ui/deps src/plugins/deps; do
  [ -e "$REPO/$d" ] && ln -s "$REPO/$d" "$WORK/$d"
done

(
  cd "$WORK"
  # Native build (an explicit -Dtarget makes Zig cross-compile without the SDK's frameworks).
  MACOSX_DEPLOYMENT_TARGET=$MINOS zig build -Doptimize=ReleaseFast -p "$WORK/out"
)
# Native builds record the host's exact macOS as the minimum; lower it to $MINOS, which is what
# Dawn and the JUCE shim are built for. Re-signed below.
for f in "$WORK/out/bin/3daw" "$WORK/out/bin/3daw-plughost" "$WORK/out/bin/libtdaw_pluginhost.dylib"; do
  [ -f "$f" ] || continue
  vtool -set-build-version macos $MINOS $MINOS -replace -output "$f.v" "$f" && mv "$f.v" "$f"
done

APP="$DIST/3DAW.app"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/design" "$APP/Contents/Resources/src/ui/deps"
cp "$WORK/out/bin/3daw" "$WORK/out/bin/3daw-plughost" "$APP/Contents/MacOS/"
[ -f "$WORK/out/bin/libtdaw_pluginhost.dylib" ] && cp "$WORK/out/bin/libtdaw_pluginhost.dylib" "$APP/Contents/MacOS/"
cp "$WORK/design/tokens.json" "$APP/Contents/Resources/design/"
cp -R "$WORK/design/themes" "$APP/Contents/Resources/design/"
mkdir -p "$APP/Contents/Resources/design/presets" && cp "$WORK"/design/presets/*.zon "$APP/Contents/Resources/design/presets/"
cp -R "$REPO/src/ui/deps/fonts" "$APP/Contents/Resources/src/ui/deps/fonts"
cp -R "$REPO/src/ui/deps/fonts" "$APP/Contents/Resources/fonts"

# The binary finds <exe>/../Resources by itself (no launcher: "3DAW" and "3daw" are the same
# file on case-insensitive APFS).

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>3DAW</string>
  <key>CFBundleDisplayName</key><string>3DAW</string>
  <key>CFBundleIdentifier</key><string>org.3daw.dev</string>
  <key>CFBundleExecutable</key><string>3daw</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>$MINOS</string>
  <key>LSArchitecturePriority</key><array><string>$ARCH</string></array>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>3DAW records audio from your input when a track is armed.</string>
</dict></plist>
EOF

codesign --force --sign - "$APP/Contents/MacOS/3daw" "$APP/Contents/MacOS/3daw-plughost"
[ -f "$APP/Contents/MacOS/libtdaw_pluginhost.dylib" ] && codesign --force --sign - "$APP/Contents/MacOS/libtdaw_pluginhost.dylib"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"

cat > "$DIST/READ-ME.txt" <<EOF
3DAW development build $BUILD
$ARCH Mac, macOS $MINOS or newer.

INSTALL
  1. Unzip and drag 3DAW.app to Applications.
  2. First open: right-click 3DAW.app > Open > Open. If macOS still refuses, open
     System Settings > Privacy & Security and click "Open Anyway" next to 3DAW,
     or run in Terminal:  xattr -dr com.apple.quarantine /Applications/3DAW.app
  3. Allow the microphone only if you want to record.

CO-EDITING
  - One of you opens a project and clicks Share; send the link privately
    (it contains the join secret, anyone with it can join).
  - The other clicks Join and pastes the link. Media sync by itself.
  - If something breaks, send the files from ~/Library/Logs/3DAW/.

3DAW is open source (AGPL-3.0). This build is not notarised by Apple.
EOF

ZIP="$DIST/3DAW-$BUILD.zip"
rm -f "$ZIP"
(cd "$DIST" && ditto -c -k --sequesterRsrc --keepParent 3DAW.app "3DAW-tmp.zip" && zip -q "3DAW-tmp.zip" READ-ME.txt && mv "3DAW-tmp.zip" "$ZIP")
echo "done: $ZIP ($(du -h "$ZIP" | cut -f1))"
