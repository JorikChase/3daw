#!/bin/sh
# Builds the R22 ground-truth harness (gt) and the analysis tools. macOS 26 + Xcode CLT.
set -e
cd "$(dirname "$0")"
xcrun swiftc -O src/main.swift -o gt
xcrun swiftc -O tools/sheet.swift -o tools/sheet
xcrun swiftc -O tools/img.swift tools/sharp/main.swift -o tools/sharpness
xcrun swiftc -O tools/img.swift tools/crop/main.swift -o tools/cropper
xcrun swiftc -O tools/img.swift tools/field/main.swift -o tools/fieldtool
xcrun swiftc -O tools/profile/main.swift -o tools/profiler
echo "built: gt + tools/"
