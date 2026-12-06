#!/bin/sh
# WS-M dev test runner (until the integrator wires build_part.zig into build.zig).
#   src/collab/test.sh            unit + in-process iroh tests
#   src/collab/test.sh procs      also the two-OS-process test (tools/two_process.sh)
set -e
here="$(cd "$(dirname "$0")" && pwd)"
root="$here/../.."
(cd "$here" && cargo build --release --quiet)
cd "$root"
zig test -O Debug -lc \
  -framework SystemConfiguration -framework CoreFoundation -framework Foundation -framework Security \
  -liconv -lobjc \
  --dep core -Mroot=src/collab/root.zig -Mcore=src/core/root.zig \
  src/collab/target/release/libcollab.a
if [ "$1" = procs ]; then "$here/tools/two_process.sh"; fi
