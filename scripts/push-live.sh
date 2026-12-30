#!/bin/sh
# D199: Fast live-channel build & packager for https://3die.fr/3daw/updates/.
# Rebuilds ONLY changed parts incrementally (with dynamic deps), packs BOTH a full 3DAW-<ver>.zip
# AND a thin 3DAW-<ver>-overlay.zip (just the changed 3daw binary + Info.plist + design resources,
# skipping unchanged .dylibs and fonts), signs dist/live/update.json (schema 2), and verifies it.
#
# By default this runs locally and NEVER touches the VPS. Pass --publish when ready to upload.
#
# Usage:
#   sh scripts/push-live.sh [--notes "Fixed X"] [--key ~/.3daw-release.key] [--publish]
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO"

NOTES=""
KEY="${TDAW_RELEASE_KEY:-$HOME/.3daw-release.key}"
PUBLISH=0
BASE_URL="${TDAW_LIVE_URL:-https://3die.fr/3daw/updates}"
REMOTE="${TDAW_LIVE_REMOTE:-iori-vps:/var/www/3daw/updates/}"
MINOS="${TDAW_MINOS:-26.0}"

while [ $# -gt 0 ]; do
  case "$1" in
    --notes) NOTES=$2; shift 2 ;;
    --key) KEY=$2; shift 2 ;;
    --minos) MINOS=$2; shift 2 ;;
    --publish) PUBLISH=1; shift ;;
    *) echo "push-live.sh: unknown option $1" >&2; exit 2 ;;
  esac
done

export PATH="$(brew --prefix zig@0.16 2>/dev/null)/bin:/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
if [ -z "${TDAW_MACOS_SDK:-}" ] && [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 27 ]; then
  for d in /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk; do [ -d "$d" ] && TDAW_MACOS_SDK=$d; done
fi
[ -n "${TDAW_MACOS_SDK:-}" ] && { export TDAW_MACOS_SDK; export PATH="$REPO/tools/macos-sdk-shim:$PATH"; }

echo "[1/4] Incremental ReleaseFast build (dynamic deps, min macOS $MINOS)..."
MACOSX_DEPLOYMENT_TARGET=$MINOS zig build app -Doptimize=ReleaseFast -Ddynamic_deps=true -Dminos="$MINOS"

APP="$REPO/zig-out/3DAW.app"
VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
BUILD=$(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist")
BUILD_ID=$(plutil -extract TDAWBuildId raw "$APP/Contents/Info.plist")
DEPS_HASH=$(tr -d ' \r\n' < "$APP/Contents/Resources/deps.sha256")
[ -n "$NOTES" ] || NOTES=$(git log -1 --pretty=%s 2>/dev/null || echo "3DAW $VERSION")

OUT="$REPO/dist/live"
mkdir -p "$OUT"
FULL_ZIP="$OUT/3DAW-$VERSION.zip"
OVERLAY_ZIP="$OUT/3DAW-$VERSION-overlay.zip"
MANIFEST="$OUT/update.json"
rm -f "$FULL_ZIP" "$OVERLAY_ZIP"

echo "[2/4] Packing full bundle + thin overlay (deps_hash ${DEPS_HASH%"${DEPS_HASH#????????????}"})..."
(cd "$REPO/zig-out" && ditto -c -k --sequesterRsrc --keepParent 3DAW.app "$FULL_ZIP")

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/3DAW.app/Contents/MacOS" "$STAGE/3DAW.app/Contents/Resources"
cp "$APP/Contents/Info.plist" "$STAGE/3DAW.app/Contents/"
cp "$APP/Contents/MacOS/3daw" "$STAGE/3DAW.app/Contents/MacOS/"
[ -f "$APP/Contents/MacOS/3daw-plughost" ] && cp "$APP/Contents/MacOS/3daw-plughost" "$STAGE/3DAW.app/Contents/MacOS/"
cp -R "$APP/Contents/Resources/design" "$STAGE/3DAW.app/Contents/Resources/"
cp "$APP/Contents/Resources/3DAW.entitlements" "$APP/Contents/Resources/deps.sha256" "$STAGE/3DAW.app/Contents/Resources/"
(cd "$STAGE" && ditto -c -k --sequesterRsrc --keepParent 3DAW.app "$OVERLAY_ZIP")

echo "  full:    $(du -h "$FULL_ZIP" | awk '{print $1}')  ($FULL_ZIP)"
echo "  overlay: $(du -h "$OVERLAY_ZIP" | awk '{print $1}')  ($OVERLAY_ZIP)"

echo "[3/4] Writing & verifying manifest..."
KEY_ARGS=""
if [ -f "$KEY" ]; then
  KEY_ARGS="--key $KEY"
else
  echo "  WARNING: signing key $KEY not found — manifest will be UNSIGNED (fine for local dev, needed for signed builds)"
fi

# shellcheck disable=SC2086
zig build update-manifest -- make \
  --zip "$FULL_ZIP" --url "$BASE_URL/3DAW-$VERSION.zip" \
  --overlay "$OVERLAY_ZIP" --overlay-url "$BASE_URL/3DAW-$VERSION-overlay.zip" \
  --deps-hash "$DEPS_HASH" \
  --version "$VERSION" --build "$BUILD" --build-id "$BUILD_ID" \
  --min-macos "$MINOS" --notes "$NOTES" $KEY_ARGS --out "$MANIFEST"

PUBKEY=$(tr -d ' \r\n\t' < "$REPO/buildcfg/update_pubkey.hex")
if [ -f "$KEY" ] && [ -n "$PUBKEY" ]; then
  zig build update-manifest -- verify --manifest "$MANIFEST" --pubkey "$PUBKEY" --zip "$FULL_ZIP"
fi

echo "[4/4] Ready: $VERSION (build $BUILD, $BUILD_ID)"
if [ "$PUBLISH" = "1" ]; then
  echo "Publishing to $REMOTE..."
  # Upload zips BEFORE update.json so testers never fetch a manifest pointing to an unfinished upload.
  rsync -avP "$FULL_ZIP" "$OVERLAY_ZIP" "$REMOTE"
  rsync -avP "$MANIFEST" "$REMOTE"
  echo "Live at $BASE_URL/update.json"
else
  echo "Dry-run complete. To publish to 3die.fr, run:"
  echo "  sh scripts/push-live.sh --publish --notes \"$NOTES\""
  echo "or manually:"
  echo "  rsync -avP \"$FULL_ZIP\" \"$OVERLAY_ZIP\" \"$REMOTE\" && rsync -avP \"$MANIFEST\" \"$REMOTE\""
fi
