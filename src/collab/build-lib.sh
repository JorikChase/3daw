#!/bin/sh
# D199: skip spawning cargo when libcollab.{a,dylib} is already up to date with Rust sources.
# Sets @rpath/libcollab.dylib install_name via install_name_tool instead of RUSTFLAGS so all
# precompiled crate artifacts stay 100% cache-valid.
set -eu
cd "$(dirname "$0")"
EXT="${1:-a}"
OUT="target/release/libcollab.$EXT"
if [ -z "${TDAW_FORCE_CARGO:-}" ] && [ -f "$OUT" ]; then
  newest=$(find src Cargo.toml Cargo.lock -type f -newer "$OUT" 2>/dev/null | head -n 1 || true)
  [ -z "$newest" ] && exit 0
fi
cargo build --release --quiet
if [ -f target/release/libcollab.dylib ]; then
  install_name_tool -id @rpath/libcollab.dylib target/release/libcollab.dylib
fi
