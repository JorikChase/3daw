#!/bin/sh
# Fetches wgpu-native (the WebGPU implementation of the Linux / Windows ports, docs/ports/README.md)
# into src/ui/deps/wgpu/<target>/ (git-ignored). Needs the gh CLI. Pinned and checksum-verified.
# macOS keeps Dawn (src/ui/fetch-deps.sh).
set -e
cd "$(dirname "$0")"
TAG=v29.0.1.1   # gfx-rs/wgpu-native, MIT OR Apache-2.0
fetch() { # <target triple> <asset> <sha256>
  dir="deps/wgpu/$1"
  if [ -f "$dir/lib/libwgpu_native.a" ]; then return; fi
  tmp=$(mktemp -d)
  gh release download "$TAG" -R gfx-rs/wgpu-native -p "$2" -D "$tmp"
  echo "$3  $tmp/$2" | shasum -a 256 -c -
  mkdir -p "$dir"
  unzip -qo "$tmp/$2" -d "$dir"
  rm -rf "$tmp"
}
fetch x86_64-linux-gnu    wgpu-linux-x86_64-release.zip       95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a
fetch aarch64-linux-gnu   wgpu-linux-aarch64-release.zip      015fcdf1dbae82e614a783cc38017e5399ae0927a889fe9b69c9b664bc61b47a
fetch x86_64-windows-gnu  wgpu-windows-x86_64-gnu-release.zip d471e3614733c1d4ddd61bfd19868356477d0d37bf531bf8c6cb64a7f579bd2a
echo "src/ui/deps/wgpu ready ($TAG)"
