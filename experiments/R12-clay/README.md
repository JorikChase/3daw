# R12: Clay layout spike

Clay v0.14 (nicbarker/clay, zlib, `vendor/clay.h` + `vendor/LICENSE.md`) as the layout layer under
3DAW's own WebGPU renderer. Reuses `src/ui` (window, Dawn renderer, tokens, glyph atlas) and
`src/core` read-only. Report: `docs/research/R12-clay.md`.

```sh
zig build test                                   # 5 headless layout/tree/hit-test/ZON tests
zig build --release=fast && ./zig-out/bin/r12-clay --all   # screenshots, tree, timings, 120 Hz bench
./zig-out/bin/r12-clay --screen palette          # interactive (also: main, zon); Esc quits
```
Needs `src/ui/deps` (run `src/ui/fetch-deps.sh` once).
