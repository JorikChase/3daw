#!/bin/sh
# Build libcollab (Rust) then the Zig peer that links it.
set -e
cd "$(dirname "$0")"
(cd collab && cargo build --release)
zig build-exe peer.zig -O ReleaseSafe -lc -Lcollab/target/release -lcollab \
  -framework SystemConfiguration -framework CoreFoundation -framework Foundation -framework Security \
  -liconv -lobjc --name peer
echo built ./peer
