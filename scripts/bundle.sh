#!/bin/sh
# D112: builds <prefix>/3DAW.app from what `zig build` installed into <prefix>/bin. Run by
# `zig build app` (src/app/build_part.zig); scripts/package.sh zips its result for a release.
#
#   sh scripts/bundle.sh --prefix zig-out --version 0.1.2345 --build 2345 --build-id abc-20261210
#        [--minos 26.0] [--identity -]
#
# Signed with the hardened runtime and buildcfg/3DAW.entitlements (microphone, plug-ins), ad-hoc
# ("-") unless --identity names a certificate. Ad-hoc is enough for macOS to ask for the
# microphone for 3DAW itself instead of for the terminal; the grant is tied to the signature, so
# each new ad-hoc build asks again (docs/release.md: a stable identity keeps it).
set -eu
PREFIX= VERSION= BUILD= BUILD_ID= MINOS= IDENTITY=-
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX=$2; shift 2 ;;
    --version) VERSION=$2; shift 2 ;;
    --build) BUILD=$2; shift 2 ;;
    --build-id) BUILD_ID=$2; shift 2 ;;
    --minos) MINOS=$2; shift 2 ;;
    --identity) IDENTITY=$2; shift 2 ;;
    *) echo "bundle.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -n "$PREFIX" ] && [ -n "$VERSION" ] && [ -n "$BUILD" ] || { echo "bundle.sh: --prefix, --version and --build are required" >&2; exit 2; }
REPO=$(cd "$(dirname "$0")/.." && pwd)
BIN="$PREFIX/bin"
APP="$PREFIX/3DAW.app"
TMP="$PREFIX/.3DAW.app.tmp"
[ -x "$BIN/3daw" ] || { echo "bundle.sh: $BIN/3daw missing (zig build first)" >&2; exit 1; }
FONTS="$REPO/src/ui/deps/fonts"
[ -d "$FONTS" ] || { echo "bundle.sh: $FONTS missing (src/ui/fetch-deps.sh)" >&2; exit 1; }

rm -rf "$TMP"
mkdir -p "$TMP/Contents/MacOS" "$TMP/Contents/Resources/design/presets" "$TMP/Contents/Resources/src/ui/deps"
cp "$BIN/3daw" "$TMP/Contents/MacOS/"
[ -f "$BIN/3daw-plughost" ] && cp "$BIN/3daw-plughost" "$TMP/Contents/MacOS/"
for dylib in "$BIN"/lib*.dylib; do
  [ -f "$dylib" ] && cp "$dylib" "$TMP/Contents/MacOS/"
done
cp "$REPO/design/tokens.json" "$TMP/Contents/Resources/design/"
# licences (THIRD_PARTY_NOTICES.md): 3DAW's, the notices, and the Link SDK's when it is built in
mkdir -p "$TMP/Contents/Resources/licenses"
cp "$REPO/LICENSE" "$REPO/THIRD_PARTY_NOTICES.md" "$TMP/Contents/Resources/licenses/"
LINK_SDK="$REPO/src/link/deps/link"
if [ -f "$LINK_SDK/LICENSE.md" ]; then
  cp "$LINK_SDK/LICENSE.md" "$TMP/Contents/Resources/licenses/Ableton-Link-LICENSE.md"
  cp "$LINK_SDK/GNU-GPL-v2.0.md" "$TMP/Contents/Resources/licenses/Ableton-Link-GPL-2.0.md"
  cp "$LINK_SDK/modules/asio-standalone/LICENSE_1_0.txt" "$TMP/Contents/Resources/licenses/asio-BSL-1.0.txt"
fi
cp -R "$REPO/design/themes" "$TMP/Contents/Resources/design/"
cp "$REPO"/design/presets/*.zon "$TMP/Contents/Resources/design/presets/"
# the binary looks for fonts at <Resources>/src/ui/deps/fonts first, then <Resources>/fonts
cp -R "$FONTS" "$TMP/Contents/Resources/src/ui/deps/fonts"
ln -s src/ui/deps/fonts "$TMP/Contents/Resources/fonts"

# Lower the recorded minimum macOS (a native build records this Mac's exact version).
if [ -n "$MINOS" ]; then
  for f in "$TMP"/Contents/MacOS/*; do
    vtool -set-build-version macos "$MINOS" "$MINOS" -replace -output "$f.v" "$f" && mv "$f.v" "$f"
  done
else
  MINOS=$(sw_vers -productVersion | cut -d. -f1-2)
fi

ICON_KEY=
if [ -f "$REPO/design/icon/3DAW.icns" ]; then
  cp "$REPO/design/icon/3DAW.icns" "$TMP/Contents/Resources/3DAW.icns"
  ICON_KEY="<key>CFBundleIconFile</key><string>3DAW</string>"
elif [ -f "$REPO/design/icon/icon-1024.png" ]; then
  SET="$PREFIX/.3DAW.iconset"; rm -rf "$SET"; mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$REPO/design/icon/icon-1024.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$REPO/design/icon/icon-1024.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$SET" -o "$TMP/Contents/Resources/3DAW.icns" && rm -rf "$SET"
  ICON_KEY="<key>CFBundleIconFile</key><string>3DAW</string>"
fi

cat > "$TMP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>3DAW</string>
  <key>CFBundleDisplayName</key><string>3DAW</string>
  <key>CFBundleIdentifier</key><string>org.3daw.dev</string>
  <key>CFBundleExecutable</key><string>3daw</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>TDAWBuildId</key><string>$BUILD_ID</string>
  <key>LSMinimumSystemVersion</key><string>$MINOS</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>3DAW records audio from your input when a track is armed.</string>
  $ICON_KEY
</dict></plist>
PLIST
plutil -lint "$TMP/Contents/Info.plist" >/dev/null

ENT="$REPO/buildcfg/3DAW.entitlements"
# D199: keep entitlements + dylib fingerprint in Resources so thin overlay updates can verify
# ABI compatibility and re-seal the ad-hoc signature without downloading unchanged dylibs.
cp "$ENT" "$TMP/Contents/Resources/3DAW.entitlements"
(
  cd "$TMP/Contents/MacOS"
  for dylib in lib*.dylib; do
    [ -f "$dylib" ] && shasum -a 256 "$dylib"
  done | LC_ALL=C sort | shasum -a 256 | awk '{print $1}'
) > "$TMP/Contents/Resources/deps.sha256"
# inside out: libraries and helpers, then the main executable and the bundle (seals Resources)
for dylib in "$TMP"/Contents/MacOS/lib*.dylib; do
  [ -f "$dylib" ] && codesign --force --sign "$IDENTITY" --timestamp=none "$dylib"
done
[ -f "$TMP/Contents/MacOS/3daw-plughost" ] && codesign --force --sign "$IDENTITY" --timestamp=none --options runtime --entitlements "$ENT" "$TMP/Contents/MacOS/3daw-plughost"
codesign --force --sign "$IDENTITY" --timestamp=none --options runtime --entitlements "$ENT" "$TMP"
codesign --verify --deep --strict "$TMP"

rm -rf "$APP"
mv "$TMP" "$APP"
echo "3DAW.app $VERSION (build $BUILD, $BUILD_ID) -> $APP"
