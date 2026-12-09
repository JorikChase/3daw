# R23 — RCT-style isometric tile map (headless prototype)

Clean-room prototype of the RollerCoaster Tycoon building data model, adapted for 3MAGIC. The
design was studied in OpenRCT2's source (GPL-3.0); no code was copied. Full write-up:
[`docs/research/R23-rct-building.md`](../../docs/research/R23-rct-building.md).

- `src/tilemap.zig`: fixed element pool with per-tile runs and a `last` flag, compaction,
  height × quadrant clearance, query/execute/ghost actions, land and water raise/lower, slopes,
  auto-joining channels and cables, dams, flow flood fill, multi-tile objects, back-to-front
  instance emission, and dirty chunks. It also holds the 12 unit tests.
- `src/bench.zig`: benchmark on 64², 128² and 256² maps. Output is in `results/`.

```bash
zig build test
```

```bash
zig build bench
```
