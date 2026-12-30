#!/bin/sh
# Builds dist/3DAW.app and dist/3DAW-<version>.zip from a clean checkout of HEAD (uncommitted work
# is never packaged). Apple Silicon, macOS 26.0+ (Dawn and the JUCE shim are built for 26.0).
# The bundle itself is `zig build app` (scripts/bundle.sh: Info.plist with the git version, hardened
# runtime, microphone entitlement). Ad-hoc signed, not notarised (docs/release.md).
#
# Usage: scripts/package.sh [git-ref]
#   TDAW_RELEASE_URL=https://github.com/JorikChase/3daw/releases/download/v<version>/3DAW-<version>.zip
#   TDAW_RELEASE_KEY=<secret key file>   also writes dist/update.json (signed) for that URL
# Nothing is uploaded: publishing is the manual step in docs/release.md.
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
REF=${1:-HEAD}
MINOS=${TDAW_MINOS:-26.0}   # scripts/setup.sh sets this Mac's version for local builds
ARCH=$(uname -m)
WORK=${TMPDIR:-/tmp}/3daw-package-$$
DIST="$REPO/dist"

git -C "$REPO" worktree add --detach "$WORK" "$REF" >/dev/null
trap 'git -C "$REPO" worktree remove --force "$WORK" >/dev/null 2>&1 || true' EXIT

# git-ignored dependencies come from the main checkout
for d in src/ui/deps src/plugins/deps src/link/deps src/synth/deps; do
  [ -e "$REPO/$d" ] && ln -s "$REPO/$d" "$WORK/$d"
done
# D199: optional cache reuse for fast local packaging (TDAW_SHARE_CACHE=1)
CACHE_ARGS=
if [ "${TDAW_SHARE_CACHE:-0}" = "1" ]; then
  [ -d "$REPO/src/collab/target" ] && export CARGO_TARGET_DIR="$REPO/src/collab/target"
  CACHE_ARGS="--cache-dir $REPO/.zig-cache"
fi

(
  cd "$WORK"
  # Native build (an explicit -Dtarget makes Zig cross-compile without the SDK's frameworks).
  # D199: dynamic_deps=true splits heavy engines into .dylibs for fast relinks and thin updates.
  # shellcheck disable=SC2086
  MACOSX_DEPLOYMENT_TARGET=$MINOS zig build app -Doptimize=ReleaseFast -Ddynamic_deps=true -Dminos="$MINOS" $CACHE_ARGS -p "$WORK/out"
)
VERSION=$(plutil -extract CFBundleShortVersionString raw "$WORK/out/3DAW.app/Contents/Info.plist")
BUILD=$(plutil -extract CFBundleVersion raw "$WORK/out/3DAW.app/Contents/Info.plist")
BUILD_ID=$(plutil -extract TDAWBuildId raw "$WORK/out/3DAW.app/Contents/Info.plist")
echo "3DAW package: $VERSION (build $BUILD, $BUILD_ID; macOS $MINOS+, $ARCH)"

mkdir -p "$DIST"
APP="$DIST/3DAW.app"
rm -rf "$APP"
ditto "$WORK/out/3DAW.app" "$APP"
codesign --verify --deep --strict "$APP"

cat > "$DIST/READ-ME.txt" <<EOF
3DAW $VERSION (build $BUILD, $BUILD_ID)
$ARCH Mac, macOS $MINOS or newer.

INSTALL
  1. Unzip and drag 3DAW.app to Applications (or any folder you can write to:
     3DAW updates itself in place).
  2. First open: right-click 3DAW.app > Open > Open. If macOS still refuses, open
     System Settings > Privacy & Security and click "Open Anyway" next to 3DAW,
     or run in Terminal:  xattr -dr com.apple.quarantine /Applications/3DAW.app
  3. Allow the microphone only if you want to record. macOS asks for 3DAW itself.

UPDATES
  Settings (the gear) > Updates. A dot on the gear means a new version is ready to
  install; 3DAW checks GitHub every 6 hours ("Check automatically" turns it off).

CO-EDITING
  - One of you opens a project and clicks Share; send the link privately
    (it contains the join secret, anyone with it can join).
  - The other clicks Join and pastes the link. Media sync by itself.
  - If something breaks, send the files from ~/Library/Logs/3DAW/.

3DAW is open source (AGPL-3.0). This build is not notarised by Apple.
EOF

ZIP="$DIST/3DAW-$VERSION.zip"
rm -f "$ZIP"
# the updater unpacks this same zip next to the running app and takes the .app from it
(cd "$DIST" && ditto -c -k --sequesterRsrc --keepParent 3DAW.app "$ZIP" && zip -q "$ZIP" READ-ME.txt)
echo "done: $ZIP ($(du -h "$ZIP" | cut -f1))"

if [ -n "${TDAW_RELEASE_URL:-}" ]; then
  KEYARG=
  [ -n "${TDAW_RELEASE_KEY:-}" ] && KEYARG="--key $TDAW_RELEASE_KEY"
  (cd "$REPO" && zig build update-manifest -- make --zip "$ZIP" --url "$TDAW_RELEASE_URL" \
     --version "$VERSION" --build "$BUILD" --build-id "$BUILD_ID" --min-macos "$MINOS" \
     --notes "${TDAW_RELEASE_NOTES:-3DAW $VERSION}" $KEYARG --out "$DIST/update.json")
fi
