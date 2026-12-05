#!/bin/sh
# Wraps a built binary in a minimal .app so LaunchServices treats it as a regular GUI app.
# usage: ./bundle.sh wgpu|dawn   → zig-out/R4-<backend>.app ; run with:
#   open -n -W zig-out/R4-wgpu.app --stdout /dev/tty --args --root "$PWD" --bench 10 --hz 120
set -e
cd "$(dirname "$0")"
BE=${1:-wgpu}
APP=zig-out/R4-$BE.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp zig-out/bin/r4-timeline-$BE "$APP/Contents/MacOS/r4"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>r4</string>
<key>CFBundleIdentifier</key><string>dev.3daw.r4-$BE</string>
<key>CFBundleName</key><string>R4 $BE</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PL
echo "$APP"
