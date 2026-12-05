#!/bin/sh
# Same toy project (200 tracks, 10k clips, 200k automation points, 20k knob commits) on each CRDT.
set -e
cd "$(dirname "$0")"
cargo build --release -q
mkdir -p out
for lib in loro automerge yrs; do
  ./target/release/crdt-bench $lib build out/$lib.bin
  ./target/release/crdt-bench $lib load out/$lib.bin
done
