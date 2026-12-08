#!/bin/sh
# D71: validates the built bundles (src/fxplug/build/bundles).
#   * VST3: Steinberg's validator (VST3 SDK 3.8, built here without Xcode), extensive mode.
#   * AU:   auval, but only for components that are registered with macOS, i.e. installed in
#           ~/Library/Audio/Plug-Ins/Components. Installing is a deliberate, separate step
#           (docs/plugins/fx-as-plugins.md); this script never copies anything there.
#   * The in-process round trip (CLAP/VST3/AU through 3DAW's own host) is `zig build test-fxplug`.
# Results: build/validation/<name>.{vst3,au}.txt
set -e
cd "$(dirname "$0")"
[ -x validator/build/validator ] || { cmake -S validator -B validator/build -DCMAKE_BUILD_TYPE=Release >/dev/null && cmake --build validator/build -j 8 >/dev/null; }
mkdir -p build/validation
fail=0
for b in build/bundles/*.vst3; do
  n=$(basename "$b" .vst3)
  if validator/build/validator -e "$b" > "build/validation/$n.vst3.txt" 2>&1; then r=ok; else r=FAIL; fail=1; fi
  echo "vst3  $r  $n  $(grep 'Result:' "build/validation/$n.vst3.txt" | tail -1)"
done
for c in build/bundles/*.component; do
  n=$(basename "$c" .component)
  sub=$(/usr/libexec/PlistBuddy -c "Print :AudioComponents:0:subtype" "$c/Contents/Info.plist")
  if auval -s aufx 2>/dev/null | grep -q "aufx $sub TDaw"; then
    if auval -strict -v aufx "$sub" TDaw > "build/validation/$n.au.txt" 2>&1; then r=ok; else r=FAIL; fail=1; fi
    echo "au    $r  $n  $(grep -E 'AU VALIDATION (SUCCEEDED|FAILED)' "build/validation/$n.au.txt" | tail -1)"
  else
    echo "au    skip  $n  (not installed: auval only sees registered components)"
  fi
done
exit $fail
