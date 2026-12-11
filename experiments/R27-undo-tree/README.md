# R27 prototype — project-wide operations DAG (undo tree + forks)

Report: [`docs/research/R27-undo-tree.md`](../../docs/research/R27-undo-tree.md).

A standalone Zig 0.16 build. It uses 3DAW's own `src/core` (Project, Command, today's `History`),
`src/io/project_file.zig` (today's project.json and backup step files) and
`src/collab/schema.zig` (the collab field model; pure Zig, so the Rust/Loro library is not needed).

```
zig build test                         # exact round-trip: record, undo, redo, fork, jump, merge, GC
zig build --release=fast
./zig-out/bin/r27                      # benchmark against today's History + crash backup
./zig-out/bin/r27 --verify --no-baseline   # check every jump against the recorded project (canonical BLAKE3)
./zig-out/bin/r27 --ckpt 16|64|256 --ckpt-cost 300 --full-diff --out DIR
```

| file | what |
|---|---|
| `src/hist.zig` | `Doc` (state as collab entity maps), op batches with exact inverses (`apply`), `diffProject` (full) and `diffScoped` (changed tracks only), content-addressed deflated `Store`, bucketed `writeCheckpoint` / `loadCheckpoint`, `Tree` (record, amend/coalesce, jump via common ancestor or checkpoint, undo, redo, 3-way field merge, GC) |
| `src/main.zig` | the benchmark (workloads W1 = D119 "large" case, W2 = 300 mixed edits, undo/redo, random jumps, fork, merge, GC) |
| `results/` | outputs of the runs quoted in the report |

The workload is synthetic but goes through the real `Project.apply`: 65 tracks, one media, 1024 clips,
40 gain edits (W1, 1128 steps, the D119 crash-matrix "large" project), then 300 random edits
(moves, trims, gains, fades, renames, EQ knob drags coalesced into one step, adds/removes, track moves).
