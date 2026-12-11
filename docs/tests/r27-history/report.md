# R27 H1 + H2: the op-DAG history in the product, and the history as the crash backup

Thread R27 · D127 (engineer after research), D129 (keep every step, tiered compression), D119 (crash recovery), D124 (retired here, revised text in §7) · 2026-12-11 · branch `claude/r27-h1h2-050c65`

Research and prototype: [`docs/research/R27-undo-tree.md`](../../research/R27-undo-tree.md) (§5 design, §6 prototype, §8 migration plan), [`experiments/R27-undo-tree/`](../../../experiments/R27-undo-tree/).

## 1. Summary

- **H1:** `core.History` is now the operations DAG (`src/core/history/`), behind the same API: `do(gpa, p, cmd, coalesce)`, `undo`, `redo`, `undo_stack.items.len`. Linear undo/redo behaves exactly as before. A randomized test runs 600 operations (do, coalesced drags, undo, redo, changes made outside History) against a copy of the old snapshot History and compares the project state and stack depths after every operation. Every existing History/undo test in core, ui and the app passes unchanged.
- **Undo is fast:** W1 (the D119 "large" project, 1128 steps) undoes at **44–64 µs p50 and 79–331 µs p95** over all 1128 steps. The prototype measured 1.6 ms p95; the H1 target was < 0.5 ms. Most undos rebuild only the tracks they touched.
- **H2:** the history is stored on disk in `name.3daw/history/` (or in the session's recovery folder until the first save). It is **the crash backup**: D119's step files and D124's 30-step cap are gone. Every step is appended as it happens: one fsync per file per backup, written on the worker thread.
- **The large project's backup keeps all 1128 steps in 821 KiB** (727 KiB of it is the history; crash matrix, measured). D124 kept the last 30 steps in 37 358 KiB, and D119 before it kept 200 steps in 227 731 KiB. The target was < 2 MiB.
- **Undo survives quit and reopen.** Opening a project continues its history at the saved node, with that node's undo/redo stacks.
- **D129 tiers:** the newest steps are stored per object at the fastest deflate level. Older steps are sealed into segments deflated at the best level ("warm"). The oldest warm segments are merged into "cold" segments that keep one checkpoint per range. On a 12 000-step history the objects cost **1500 → 586 → 118 B/step** (hot → warm → cold).
- **Crash matrix (D119) re-run headless: 126/126.** Full suite: **946/961 passed, 15 skipped, 0 failed** (§6).

## 2. What was built

| file | what |
|---|---|
| `src/core/history/doc.zig` | The state as collab entity maps. `apply` writes an exact inverse and notes which tracks a batch touched. `diffScoped` finds changed tracks by memcmp against a shadow copy; `diffProject` is the full reference diff. `materialize`, and **`materializeInto`**, which brings the live Project along with the cheapest exact rebuild: a value overlay, the touched tracks only, or a full rebuild. Checkpoint buckets. |
| `src/core/history/store.zig` | Content-addressed (BLAKE3-128) objects in **tiers**. Hot: per-object records, deflated at the fastest level (also the `hot.pack` file format, crc32 per record). Warm and cold: sealed segments, one deflate stream at the best level each, with an index; inflated on demand into a small LRU cache. `SealJob` is built on the UI thread, compressed on the worker and installed on the UI thread. |
| `src/core/history/tree.zig` | The DAG: `record`, `amend` (coalesce), `jump` (inverse ops up to the common ancestor and forward ops down, or the nearest available checkpoint, whichever costs less), `merge` (kept for H4), checkpoints every 64 steps, tier planning (`nextTierJob`), node records (`nodes.log`, crc32), and `seat` (rebuild the document at a node from scratch). |
| `src/core/history/root.zig` | `History`: the old API on top of the tree (§3). |
| `src/core/history/persist.zig` | The folder format, `Sync` (collects what is not on disk yet; one `Batch` at a time; fsync batching), `load` (recovers the newest complete node), and the refs format. |
| `src/core/history/tests.zig` | DAG vs snapshot equivalence, persistence round trip, torn writes at every byte, lost or corrupt refs, steps written after the last refs, saved-node reopen, tiers on disk. |
| `src/core/schema.zig` | **Moved** from `src/collab/schema.zig`, because History, which lives in core, needs it. `collab` re-exports it under the same name; nothing else changed. |
| `src/app/recovery.zig`, `recovery_ctl.zig` | D119 rebuilt on the history. The manifest (version 2) names the history folder and its head; the session folder holds only `lock`, `manifest.json`, `history/` (Untitled only) and `media/` (copies of Untitled takes). Version-1 manifests are still recovered: their step files become history steps. |
| `src/mcp/*`, `src/app/app.zig` | New MCP tool **`recovery_answer {recover}`**. It answers the recovery offer the way the dialog's buttons do, so the crash matrix runs without a window. |
| `scripts/usertest_crash_recovery.py`, `scripts/usertest_lib.py` | Headless by default (`--headless`; `TDAW_USERTEST_WINDOW=1` for the windowed run). Expectations follow R27 (§5). |
| `experiments/R27-undo-tree/src/bench_h1h2.zig` | The H1/H2 benchmark (§4). The prototype still builds: it has its own copy of the old snapshot History as its baseline. |

### 2.1 How H1 keeps undo identical

- The stacks hold **DAG node ids** where the old ones held whole Projects, and they move the same way. `do` pushes the head and clears redo. `undo`/`redo` move the head between the stacks, and `undo` jumps to the node it popped. An edit after an undo starts a fork inside the DAG. Nothing is destroyed, and there is no UI for forks yet (H3).
- **Changes made outside History** are folded in before the next step or move as a *silent* node that never goes on the undo stack. Examples: io registering imported media, a save writing media fingerprints, tests poking the Project. This is exactly where the snapshot History put them, because they became part of the state the next snapshot captured. The randomized equivalence test covers this case.
- An empty step (a command that changed nothing) is still a step, as before. D129 removes the old in-app limit of 200 steps.
- **Incremental materialize:** a move notes which tracks its ops touched. A value-only move is overlaid onto the live Project (`schema.overlay`). A structural move on existing tracks rebuilds only those tracks, plus the project fields, from a partial dump and splices them in. A move that touches media, sources, scenes, locators or the track list, or a project with linked clips, gets a full rebuild. Every fast rebuild checks itself: if an entity was dropped for lack of another track's context, it falls back to the full rebuild.
- **Debug-build checks** (every Debug test run):
  - after every record, a full diff of the document against the Project must be empty, so the scoped diff missed nothing;
  - after every overlay or track rebuild, the Project must equal a full rebuild in canonical form and next id.

  They found two real gaps during development, both fixed:
  - stale order lists of emptied or removed tracks;
  - movable order lists keep the ids of removed entities. The reference diff now compares lists as `materialize` reads them.

### 2.2 How H2 stores it

```
Song.3daw/history/            (Untitled: <prefs>/recovery/<pid>/history/ until the first save)
  hot.pack       hot objects, append-only records "HO"+hash+lengths+codec+crc32+body
  seg-<id>.seg   warm/cold segments, written once (tmp, fsync, rename); header+index crc, blob crc
  nodes.log      116-byte node records + crc32, append-only; a coalesced step appends its node again (last wins)
  refs.bin       head, undo/redo stacks, saved node + its stacks (as runs of ids), crc32; tmp+fsync+rename
  lock           flock while a 3DAW writes here (a second instance keeps its history in memory)
```

- **One backup** is collected on the UI thread from what is not on disk yet (µs), and the worker writes it in this order:
  1. new segments;
  2. `hot.pack` (append, or rewrite after a seal), fsync;
  3. `nodes.log`, fsync;
  4. *(test crash hook "snapshot")*;
  5. `refs.bin`;
  6. delete superseded segments;
  7. compress a due tier job;
  8. the manifest, while there is unsaved work.

  Timing is unchanged from D119: a 0.3 s debounce, at most one backup every 2 s.
- **Recovery (`persist.load`):**
  1. Read the segments.
  2. Read `hot.pack` up to the first torn record.
  3. Read `nodes.log` up to the first torn record.
  4. The complete nodes are the dense ids whose parent and ops exist.
  5. `refs.bin` is the commit point. If it names complete nodes it is used, but **complete nodes newer than anything the refs name win**: those are steps written before a crash that came before the refs. The undo stack then continues from the refs' stack. A missing or corrupt refs file falls back to the newest complete node, with its ancestors as the undo stack.
  6. The document is rebuilt from the nearest available checkpoint plus forward ops.
- **Where the history lives:** in the project's own `history/` once the project has a folder with a project.json (saved or opened), otherwise in the session folder. The first save writes the whole history into the project and removes the session copy. Save As writes the whole history into the new folder; the old project's history stays as it was. A clean quit flushes the history synchronously, so undo survives quit and reopen.
- **Opening a project** continues its history at the saved node, with the stacks it had then. If the project file differs from that node (edited elsewhere), the difference is folded in as a silent node. A history that cannot be read, or has no saved node, is moved aside to `history-<ms>.old` and a new history starts. Edits made after the last save and then discarded by quitting stay inside the DAG as an unreachable branch: H3 can show them, H7 can collect them.
- **D129 tiers** (`tree.Policy`):
  - **hot:** the newest 512 nodes.
  - **warm:** the next ranges, sealed 256 nodes at a time. An object that newer nodes still name stays hot, so a checkpoint's buckets stay together.
  - **cold:** warm segments lying more than 4096 steps back, merged 8 at a time. Only the first available checkpoint of the merged range is kept; checkpoints are derivable from the ops.
  - Sealing and merging are compressed on the worker and swapped in on the UI thread.

## 3. Tests

| test | covers |
|---|---|
| `history: the DAG History matches the snapshot History step for step` | 600 random operations (adds, removes, moves, gains, renames, devices, track removal, coalesced drags, undo, redo, outside media registration) against the old snapshot History. After every operation, canonical state, next id and stack depths are compared. Afterwards, every undo-stack node is compared with its snapshot. Overlay and track rebuilds are exercised, each cross-checked against a full rebuild. |
| `tree: record, jump anywhere, fork, merge` | Exact states at every node after jumps in any order, all three rebuild modes, fork from the middle, 3-way merge. |
| `tree: tiers seal old steps into warm and cold segments` | All three tiers present; fewer checkpoints kept than flagged; every node still exact. |
| `history persist: flush, reload at the head, every undo step comes back` | Round trip with redo steps on disk, then undo of every step against the recorded states. |
| `history persist: a torn write at any byte` | `nodes.log` cut every 37 bytes and `hot.pack` every 53 bytes, refs gone. Loads at the newest complete node with the right state and undo depth. The history then keeps working: a new step after the torn tail is flushed, reloaded and undone. |
| `history persist: a corrupt refs file …; the saved node reopens with its stacks` | Reopen at the saved node, with an unsaved fork after it; one flipped byte in `refs.bin` → fallback. |
| `history persist: steps written after the last refs …` | A fork step and two more, whose refs never reached the disk, are recovered with the undo stack continued from the old refs. |
| `history tiers (D129): warm and cold segments on disk, reload` | Segments written, reloaded without corruption, jumps exact. |
| `store`, `doc` unit tests | Record parse and torn tail, segment file round trip and crc, exact inverse, scoped = full diff. |
| `app D119 …` (adapted) | Unchanged scenario. Undo-stack states are now read through `History.projectAt(node)` instead of as Project values, and the "crash" copy includes the `history/` subfolder. |
| `app R27: a backup keeps every undo step …; undo survives quit and reopen` (replaces `app D124`) | 45 steps, 40 undos, 40 redos: the backup holds the manifest only, no step files. The recovery offers all 45 steps (0 dropped) and restores identical undo states. Save; reopen → 45 undo steps back to the first state. |
| `recovery.zig` unit tests (rewritten) | Manifest v2 with a relative history path, sweeping stray and old step files, locks and `findCrashed`, Untitled media copies, version-1 manifest still loaded. |

## 4. Numbers

Benchmark: `experiments/R27-undo-tree`, `zig build bench-h1h2 --release=fast`, Apple Silicon, other sessions running. Raw outputs:
- [`bench-run1-load6.txt`](bench-run1-load6.txt): load average ≈ 6, taken before the final tier fix. Its W1 numbers stand; its W3 jump numbers are superseded.
- [`bench-run2-load17.txt`](bench-run2-load17.txt): final code, load average ≈ 17.

Expect run 1 to be closer to an idle machine.

### 4.1 W1: the D119 "large" project (65 tracks, 1024 clips, 1128 steps)

| | prototype (R27 §2) | **H1/H2, run 1** | H1/H2, run 2 (loaded) |
|---|---|---|---|
| record (do: apply + scoped diff + ops) | 61 µs p50 / 78 µs p95 | 62 / 83 µs (max 3.5 ms: a checkpoint) | 77 / 236 µs |
| **undo, every one of 1128 steps** | 15 µs p50 / **1.6 ms p95** | **45 µs p50 / 79 µs p95**, max 0.57 ms | 64 / 331 µs |
| ↳ value overlay (40) | | 27 / 29 µs | 30 / 71 µs |
| ↳ touched tracks only (1024) | | 45 / 74 µs | 66 / 329 µs |
| ↳ full rebuild (64) | 1.6–2 ms | 72 / 127 µs | 94 / 371 µs |
| redo, every step | | 55 / 89 µs | 74 / 391 µs |
| backup, UI thread (collect) | | 7 µs p50 / 169 µs p95 | 11 / 174 µs |
| backup, worker (append + fsync) | | 0.29 ms p50 / 0.38 ms p95 | 0.76 / 1.2 ms |
| tier seal (worker, deflate best) | | 28 ms × 2 | 35 ms × 2 |
| **history on disk, every step** | 857 KiB | **683 KiB** (hot 427, warm 128, nodes.log 128) | 719 KiB |
| reopen: load / materialize head / first undo | | 5.3 ms / 1.8 ms / 34 µs, exact | 8.4 / 3.9 ms / 93 µs |

The "full" undos here are cheap because they have to rebuild all tracks only after adding or removing tracks; those happen early in the history, when the project is small.

### 4.2 W3: 12 000 mixed steps on 16 tracks (2255 clips), every tier reached

Final code (run 2, loaded machine): hot 737 nodes, warm 5120, cold 6144.

| | |
|---|---|
| history on disk | **6078 KiB for 12 000 steps (519 B/step)**: hot.pack 1079, warm 2931 (incl. checkpoints), cold 708, nodes.log 1360 KiB |
| objects per step by tier (D129) | **hot 1500 B, warm 586 B, cold 118 B** |
| record | 112 µs p50 / 390 µs p95; max 19 ms (a checkpoint of the whole document on the UI thread) |
| backup UI thread / worker | 31 µs / 0.8 ms p50; p95 4.4 ms / 2.0 ms (a tier job built on the UI thread) |
| tier jobs on the worker | 117 ms p50, 178 ms max (47 jobs) |
| reopen | load 31 ms, materialize head 4.3 ms, exact, first undo 102 µs |
| undo of the last 2000 steps (hot into warm) | 249 µs p50 / 2.1 ms p95 (first touch of a warm segment inflates it) |
| jump head → hot node (≤ 737 steps back) | 12 ms p50 / 62–75 ms p95 |
| jump head → warm node | 10 ms p50 / 16 ms p95 (cached or not) |
| jump head → cold node | 10 ms p50 / 24 ms p95 not cached; 5.7 / 14 ms cached |

Jumps are internal for now; the History panel (H3) will use them. Their p95 in long histories is what H3 should tune (§8).

### 4.3 D119 crash matrix, re-run headless

`docs/tests/r27-history/crash-matrix/` (report, results). **126/126 checks.** The case list is the same as D119's, with these expectations changed for R27:

| case | D119/D124 expected | now |
|---|---|---|
| snapshot (killed between the backup's records and its refs + manifest) | the previous complete backup, 1 step | **the newest complete step, 2 steps**: the records were on disk, the refs and manifest were not |
| missing (a saved, reopened project) | 1 undo step | **3**: the 2 steps made before the save survive quit and reopen |
| large | 30 undo steps; the dialog says 170 were dropped | **all 1128 steps, 0 dropped; backup 821 KiB (727 KiB history)**, written 0.13–0.36 s after the last edit; UI 349–372 µs and worker 2.0–3.0 ms per backup; status_get p50 31–36 ms, max 35–43 ms (D124 run: 28.5 / 47 ms) |
| dialog checks | dialog nodes and clicks | headless: the offer is checked over MCP and answered with `recovery_answer` |

| backup of the large project | steps kept | on disk |
|---|---|---|
| D119 (snapshots, 200 in RAM) | 200 | 227 731 KiB |
| D124 (cap 30) | 30 | 37 358 KiB |
| **R27 H2** | **1128 (all)** | **821 KiB** (727 KiB history + Untitled media copy, manifest, lock) |

## 5. Things that changed for users

- **Undo is unlimited** (D129): the in-app cap of 200 steps is gone.
- **Undo survives quit and reopen**, and a recovered project comes back with its whole history.
- The recovery dialog never reports dropped steps; the line stays in the UI code but cannot show.
- `project.3daw/history/` appears in saved projects. It is small (W1: 0.7 MiB), and older tools ignore it, because project.json is still written on every save.
- The new MCP tool `recovery_answer`.

## 6. Test suite

`perl -e 'alarm 2700; exec @ARGV' zig build test --summary all`. src/plugins/deps and src/ui/deps were symlinked from the main checkout.

- Run 1 (before `recovery_answer` and the `jump` failure guard): **946/961 passed, 15 skipped, 0 failed** (101/101 steps).
- Run 2 (final code, this commit): **946/961 passed, 15 skipped, 0 failed** (101/101 steps). The per-module counts are core 78, ui 334, app-flow 26, app-unit 22, mcp 19, collab 21, engine 108 (+4 skipped), and the others as on main.

`test-core` takes ≈ 45–50 s in Debug, because every record and every fast rebuild is cross-checked against the full paths. The checks are off in release builds.

## 7. D124, revised (proposed text; DECISIONS.md not edited)

> **D124 (revised by R27 H2, with D129):** the crash backup is the project's history itself — `name.3daw/history/`, or the session's recovery folder until the project is first saved — holding every undo step and every fork, appended as it happens and fsynced in batches at the backup debounce (0.3 s after a change, at most every 2 s). A crash loses at most that interval and never undo history: recovery continues at the newest complete step with its whole undo/redo history, and undo also survives quit and reopen. There is no step cap: every step is kept (D129); older steps are packed harder (hot → warm → cold tiers), never dropped. D119's per-step project.json files and the recovery dialog's "older steps are gone" line are retired.

## 8. Limits and follow-ups

1. **Checkpoints are written on the UI thread.** Every 64 steps the document is cut into buckets: 3.5 ms max on W1, up to 19 ms on W3. Two ways to fix it: re-serialize only the buckets the ops since the last checkpoint touched (the touch tracking is already there), or build checkpoints on the worker from a document copy.
2. **The UI thread builds the tier job's raw bytes** (W3 p95 4.4 ms, max 16 ms). That work could move to the worker together with read-only access to the hot records.
3. **Jumps in long histories** (H3): 10–75 ms p95 on W3. The levers are the cost model (`ckpt_cost` 300), the checkpoint interval in the hot tier, and the segment cache (4). Cold ranges keep one checkpoint per 2048 steps by design (D129: smaller and slower).
4. **The prototype's GC is not ported** (H7). Garbage from coalesced drags is dropped when its range is sealed; unreachable branches stay until H7.
5. **The document arena** is rebuilt when it reaches 4× its live size (+1 MiB), checked every 256 records. W1 ends at 4.5 MiB of arena for 0.8 MiB of live data.
6. **`nodes.log` is 116 B per node uncompressed** (W3: 1.3 MiB of the 6 MiB). Packing it per segment would bring that down, as the R27 report already notes.
7. **A second 3DAW editing the same saved project** keeps its history in memory only (the folder's lock is held by the first). The project file has the same last-save-wins behaviour as before.
8. **Collab sessions** keep using Loro's history. While shared, outside edits are folded into the local DAG as silent nodes, so the crash backup still holds the current project. The one-DAG question (Q5) is open.
9. **Not built yet** (Q3–Q8 open): H3+ (History panel, compare, merge UI, caches, collab bridge, retention).
