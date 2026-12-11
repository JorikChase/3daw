# R27 — One operations timeline for the whole project: undo tree, forks, crash recovery, merge

Thread R27 · decision D127 (research, then engineer; may revise D124) · touches D119 (crash recovery), D124 (30 steps in backups), D69 (linked clips), D37/D38 + R6 (collab, Loro) · 2026-12-11 · branch `claude/r27-undo-tree-5c9220`

Prototype: [`experiments/R27-undo-tree/`](../../experiments/R27-undo-tree/) (Zig 0.16, builds against `src/core`, `src/io`, `src/collab/schema.zig`). Raw outputs: `experiments/R27-undo-tree/results/`.

## 1. Answer in 8 lines

1. **Store changes, not projects.** Today every undo step is a whole `Project` clone in RAM (52.8 MiB for 200 steps of the D119 "large" project), and the crash backup writes each one as a full project.json: **222 MiB**. D124's 30-step cap, now on main (`32db81d`, merged in `f9718c8`), still writes **36.5 MiB** (measured: 37 358 KiB in the crash matrix) and throws 170 steps away; RAM is unchanged, because `History` still keeps 200 clones.
2. **The prototype keeps all 1128 steps of the same project in 857 KiB on disk** (op log + checkpoints, deflated). That is about 260× smaller than the pre-D124 200-step backup and **about 44× smaller than D124's 30-step backup, with 38× more steps**. A 60-step fork costs +30 KiB.
3. **One model for everything:** a DAG of steps. Each node holds a parent, a forward op batch and its exact inverse, a label, a time and an author. Some nodes also hold a checkpoint. Undo and redo move along an edge. A fork is a node with two children. A merge is a node with two parents. The crash backup is the DAG's append-only file.
4. **The ops are the collab schema's ops** (`src/collab/schema.zig`: flat `<kind>:<id>` entity maps of LWW fields, plus order lists). A solo step, a collab commit and a merged fork use the same vocabulary. The prototype rebuilds projects with the collab peer's own `schema.materialize`. Every jump in the benchmark matched the recorded project bit for bit (canonical BLAKE3).
5. **Sparse means content-addressed.** Ops, checkpoint buckets (one per track and entity kind), media and plugin state are stored under their hash. Forks share everything they have not changed. Procedural data (freezes, waveforms, stretched audio, analyses) is a cache keyed by the hash of its inputs. It is never history and never backed up.
6. **Speed:** recording a step costs 61 µs p50 (the clone today: 16 µs). Undo/redo costs 15 µs p50 and 1.6 ms p95, the p95 being a structural undo that rebuilds the project. A jump anywhere in 1427 nodes (mean distance 479 steps) costs 1.7 ms p50 and 4.1 ms p95. Switching between two forks costs 2.0 ms. Merging a fork back costs 6 ms.
7. **Recommendation:** replace `core.History` with the op DAG behind the same `do/undo/redo` API. Store it in `name.3daw/history/` next to project.json. Make it the crash backup, which retires D119's step files and D124's cap. Then add a History panel: a timeline/graph to jump, name, compare (A/B) and merge forks. Migration plan in §8.
8. **Biggest open choices for Jorik (§10):** keep every step forever or thin old unnamed ones; whether freezes of non-deterministic plug-ins are kept or re-rendered; where the History panel lives (Live has none); and whether solo history and Loro session history become one DAG.

## 2. Today, measured

Benchmark W1 replays the D119 crash-matrix "large" case through the real `Project.apply`: 1 track + 64 tracks, one media file, 1024 clips (16 per new track), then 40 track-gain edits. That makes 1128 undoable steps. ReleaseFast, Apple Silicon, one run each; see `results/bench-ckpt64.txt`.

| | before D124 (`core.History`, limit 200) | **main today: D124 shipped** (30 steps in backups) | R27 prototype |
|---|---|---|---|
| steps kept | last 200, one line | 200 in RAM; the backup keeps the last 30 undo (+ up to 30 redo); the recovery dialog says 170 were dropped | **all 1128**, every branch |
| RAM | 52.8 MiB (200 clones) | same | 6.9 MiB document + pack |
| crash backup on disk | **222.4 MiB** (D119 report: 227 731 KiB) | **36.5 MiB** (crash matrix on main: 37 358 KiB; the prototype's estimate from 30 step JSONs + current: 36.5 MiB) | **857 KiB** (pack 736 + nodes 121) |
| worker time to write backup | 219 ms toJson of 200 steps (+ fsync); D119 report: 66 ms incremental | crash matrix on main: 64–85 ms per backup, UI 879–898 µs | append the new step only (~1 KiB) |
| record one step | 16 µs p50 / 23 µs p95 (clone) | same (D124 changes only the backup) | 61 µs p50 / 78 µs p95 (scoped diff + inverse + hash + deflate) |
| undo / redo | ~0 µs (pointer swap) | same; after a crash only 30 steps come back | 15 µs p50, 1.6 ms p95, 2.0 ms max |
| jump N steps | N undos; only within the last 200 | same | any node: 1.7 ms p50, 4.1 ms p95 (mean distance 479) |
| fork | impossible: the next edit clears redo | same | free: a 60-step fork adds 30 KiB; switching costs 2.0 ms |

Other numbers:
- **Today's save:** project.json is 1205 KiB. The same state as one R27 checkpoint is 79 KiB deflated (969 KiB raw). Writing it takes 8.4 ms, or 2.2 ms when nothing changed (all buckets deduplicated). Loading takes 1.8 ms and materializing 1.6 ms.
- **W2:** 300 mixed edits (moves, trims, gains, fades, renames, 8-move EQ drags coalesced into one step, adds and removes, track moves) cost 398 B/step of ops. With checkpoints every 64 steps that rises to 1160 B/step.
- **Full-project diff instead of scoped:** recording costs 1.06 ms p50 on W1 and 2.3 ms on W2 (`results/bench-fulldiff.txt`). The scoped diff is §6.3.
- **Recording spikes:** 2.8–6.9 ms when a step also writes a checkpoint. In the product this runs on the backup worker, not the UI thread.

Checkpoint interval sweep (`results/bench-ckpt*.txt`; jump cost model = 300 steps):

| checkpoint every | W1 on disk | everything (1488 nodes) | undo p95 | random jump p50 / p95 | A↔B switch p50 |
|---|---|---|---|---|---|
| 16 | 998 KiB | 1560 KiB | 2.2 ms | 1.8 / 4.6 ms | 2.5 ms |
| **64 (proposed)** | **857 KiB** | **1279 KiB** | **1.6 ms** | **1.7 / 4.1 ms** | **2.0 ms** |
| 256 | 822 KiB | 1112 KiB | 2.1 ms | 2.1 / 4.7 ms | 2.3 ms |
| none (root only) | 740 KiB | 931 KiB | 1.9 ms | 1.9 / **8.9 ms** | 2.5 ms |

The undo p95 barely moves with the interval, because it is dominated by the full project rebuild (§6.5). The interval mainly bounds the worst-case jump. A checkpoint load (about 3.5 ms) is worth about 300 steps of op replay (about 10 µs each), so the cost model uses 300. At the first setting tried, 48, it chose checkpoints too often.

## 3. Survey

### 3.1 Undo trees and version histories in tools

| tool | model | persistent? | branches / compare | notes for 3DAW |
|---|---|---|---|---|
| **Vim** | Undo *tree*. `u`/`Ctrl-R` walk the current branch; `g-`/`g+` walk every state in time order; `:earlier`/`:later` take a count, a time span or a number of file writes (`:earlier 1f`) | `undofile` saves the tree beside the file on write | `:undolist` lists the leaves; no diff view | The redo rule "last visited child" and chronological travel are the right defaults. Jumping by *saves* fits a DAW well ([Vim undo.txt](https://vimhelp.org/undo.txt.html), [usr_32](https://vimhelp.org/usr_32.txt.html), [Neovim undo](https://neovim.io/doc/user/undo.html)) |
| **Emacs undo-tree** (T. Cubitt) | Replaces Emacs's linear undo-as-new-edits with an explicit tree; the visualizer shows the graph with timestamps and diffs, and you select a node with the keyboard | optional history file | Branch switching in the visualizer; diff of the selected state | Storing the tree is *more* compact than Emacs's undo-the-undo chain ([GNU ELPA undo-tree](https://elpa.gnu.org/devel/undo-tree.html), [Gentoo description](https://packages.gentoo.org/packages/app-emacs/undo-tree)). Its visualizer is the model for our History panel |
| **Blender** | An undo stack whose steps are *relative*: reaching a step loads every step in between. Global "memfile" steps store the whole file data, with unchanged blocks shared; edit-mode/sculpt stacks store only changes | no (session only); the step count is the real limit | no | Same lesson as our measurement: whole-state steps are what make undo memory-hungry; implicit sharing of unchanged data was added to memfile undo later ([developer docs: undo](https://developer.blender.org/docs/features/core/undo/), [PR #106903](https://projects.blender.org/blender/blender/pulls/106903), [T60695 slow global undo](https://developer.blender.org/T60695)) |
| **Photoshop** | History panel: a list of states; click to go back; *snapshots* are named states kept for the session; "non-linear history" keeps later states when you edit from an older one | no (lost on close) | Snapshots compare states without extra files | Named states + non-linear branch = our "name this version" and forks; we make them persistent ([History panel](https://helpx.adobe.com/photoshop/desktop/get-started/set-up-toolbars-panels/history-panel-overview.html), [snapshots](https://helpx.adobe.com/photoshop/desktop/get-started/set-up-toolbars-panels/create-work-snapshots.html), [community thread on losing states](https://community.adobe.com/t5/photoshop-ecosystem-discussions/photoshop-edit-history/m-p/12318939)) |
| **Figma** | Version history: an autosave checkpoint every 30 min, plus checkpoints around crashes/reconnects and named versions; restoring adds checkpoints so nothing is lost; *branches* that merge back (paid plans), recorded in history | yes (server) | Branch review and merge; compare | Checkpoint before and after applying a merge is a good rule; restoring = a new node, never a rewrite ([autosave blog](https://www.figma.com/blog/behind-the-feature-autosave/), [version history help](https://help.figma.com/hc/en-us/articles/360038006754), [branching](https://www.figma.com/best-practices/branching-in-figma/)) |
| **Google Docs** | Fine-grained edit log shown as versions; named versions (40 per doc); restore = a new version; owners can delete unnamed history | yes (server) | Diff highlighting between versions | Thin unnamed history, keep named versions forever ([Find what's changed](https://support.google.com/docs/answer/190843)) |
| **Ableton Live** | Linear undo. The history lives in an `Undo` file in Live's preferences folder, which also drives crash recovery; it is per session. Save / Save As create files; a `Backup` folder keeps the last 10 saved versions with a timestamp | backups of *saves*; the undo is not kept across sessions (long-standing user requests) | no compare; Save As copies the Set | 3DAW already matches Live's crash recovery (D119). R27 goes further: every save is a node, and the 10 backups become named nodes that cost almost nothing ([Backup Sets](https://help.ableton.com/hc/en-us/articles/360000377870-Backup-Sets), [Recovering after a crash](https://help.ableton.com/hc/en-us/articles/115001878844-Recovering-a-Set-manually-after-a-crash), [Saving projects](https://help.ableton.com/hc/articles/115000915804), [forum: undo lost on save](https://forum.ableton.com/viewtopic.php?p=1229394)) |
| **Pro Tools** | Undo History window, up to 64 levels (configurable; the setting exists to save RAM); the oldest falls off | no | Playlists and "restore last selection" play the role of alternatives | Even the reference DAW caps undo for memory: the whole-state cost is the industry's problem too ([Pro Tools First help: multiple undo](https://apps.avid.com/proToolsFirstHelp/version12.0/enu/Pro%20Tools%20First%20Help/ed1.basics.23.20.html)) |
| **Bitwig Studio** | Linear undo; plug-in parameter changes joined the undo history in 5.2. I found no undo-history panel or branching in the user guide or release notes | no | no | — ([Bitwig user guide](https://www.bitwig.com/userguide/latest/the_project_panel), [release notes](https://downloads.bitwig.com/stable/2.2/Release-Notes-2.2.html)) |

### 3.2 Event sourcing, CRDT histories, git
- **Event sourcing** keeps the sequence of changes as the source of truth and rebuilds state by replay. *Snapshots* bound replay time: load the latest snapshot, replay only the later events. The snapshot interval trades storage against replay latency, which is exactly our checkpoint sweep ([Fowler](https://martinfowler.com/eaaDev/EventSourcing.html), [Microsoft pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/event-sourcing), [microservices.io](https://microservices.io/patterns/data/event-sourcing.html)). Our variant also stores the *inverse* of each event, so moving backwards never needs a snapshot.
- **Automerge** keeps every change and stores the whole history in a compressed columnar format. In the 2.0 announcement, a text document's full history took 129 KB against 146 MB in 0.14, with only about 30 % overhead over the plain state. It supports fork and merge of documents ([Automerge 2.0](https://automerge.org/blog/automerge-2/), [binary format](https://automerge.org/automerge-binary-format-spec/), [3.0](https://automerge.org/blog/automerge-3/)). Ink & Switch's Patchwork notebooks explore branches, diffs and history views for local-first apps on top of it ([Patchwork: version control](https://www.inkandswitch.com/patchwork/notebook/2024-version-control/08/)).
- **Yjs** needs garbage collection off (`gc: false`) to keep snapshots restorable. Users report that GC-off documents grow and slow down, and they fall back to computing diffs from snapshots ([discuss.yjs.dev: GC and snapshots](https://discuss.yjs.dev/t/garbage-collection-and-version-snapshotting/1839), [UndoManager and GC](https://discuss.yjs.dev/t/undo-manager-disables-gc-makes-doc-size-grow-unbounded/3797)). The lesson: a CRDT's tombstones and history are *for merging*, and a user-facing timeline needs its own retention policy.
- **Loro** (3DAW's collab CRDT, R6) supports `checkout` (read-only time travel), `fork_at` (a new document at a past version) and *shallow snapshots* (state without older history). R6 M8 already plans to keep full history in `project.loro` and compact it with a shallow snapshot when it exceeds 4× the state ([docs.rs loro](https://docs.rs/loro/=1.16.2/), [loro-internal fork.rs](https://docs.rs/loro-internal/1.13.9/src/loro_internal/fork.rs.html), [changelog](https://cdn.jsdelivr.net/npm/loro-crdt@1.11.0/CHANGELOG.md); R6 §M8). R6 measured the Loro snapshot of its test project at 4.9 MB (R6 §open questions). Our bucketed checkpoint of a far larger project is 79 KiB, because it holds state only, without CRDT metadata.
- **git**: content-addressed objects (blobs, trees, commits), a commit DAG with merge commits, and packfiles that delta-compress similar objects (window 10, depth 50 by default) behind an index for random access ([Pro Git: packfiles](https://git-scm.com/book/en/v2/Git-Internals-Packfiles), [pack format](https://git-scm.com/docs/gitformat-pack.html)). Our store is git's model at a smaller grain: a node is a commit carrying its diff, a checkpoint is a tree, and buckets are blobs. The pack is append-only, so a crash never corrupts history.

### 3.3 Persistent data structures and content addressing
- **Persistent data structures** keep every version readable. *Path copying* and *fat nodes* make an update cost O(1) amortized space ([Driscoll, Sarnak, Sleator, Tarjan 1989](https://www.cs.cmu.edu/~sleator/papers/Persistence.htm); [MIT 6.854 notes](https://courses.csail.mit.edu/6.854/21/Notes/n02-persistent.html)). Our checkpoint buckets are path copying at one level: a change re-hashes its bucket and the manifest, and all other buckets are shared.
- **Prolly trees** (Noms → Dolt) are content-addressed B-trees whose chunk boundaries come from the content. Identical subtrees across versions are stored once, small edits touch few chunks, and the shape does not depend on edit order, so diffs compare hashes ([Dolt docs](https://docs.dolthub.com/architecture/storage-engine/prolly-tree), [chunker blog](https://dolthub.com/blog/2022-06-27-prolly-chunker)). This is the upgrade path if one track ever holds tens of thousands of notes or automation points, where one bucket per (track, kind) gets too coarse (§6.4).
- **Content-defined chunking** (Rabin, Gear, FastCDC) finds duplicate regions inside large changed files ([FastCDC, USENIX ATC '16](https://www.usenix.org/conference/atc16/technical-sessions/presentation/xia)). **For audio it is not needed.** 3DAW is non-destructive: media files are immutable once recorded or imported, and edits are clip metadata. Whole-file BLAKE3 (already used for collab media, R6 M6 / R10) dedupes them completely. Delta compression between takes buys nothing either, because different takes are different signals. The lossless lever for audio is FLAC (roughly half the size of WAV), which belongs to R10's format work, not to history.

## 4. What is stored and what is recomputed

"Non-procedural" = a user decision or something captured from outside, which cannot be derived. "Procedural" = a pure function of non-procedural data. Measured or derived from the code:

| data | kind | today | R27 |
|---|---|---|---|
| Commands (edits, moves, parameters, names, takes, comping, transients and tune notes the user placed) | **non-procedural** | in RAM as whole-project clones; on disk only as 200 full JSONs in the crash backup | **ops in the DAG**: ~400 B/step deflated (W2), 70–120 B for a parameter |
| Recorded / imported audio, samples | **non-procedural** | `media/NNNN-name.wav`, copied in on import (D120) | **content-addressed by BLAKE3**, written once, shared by every fork. Never in ops. Ops name `{hash, size}` (as collab does) |
| Plug-in state | **non-procedural** (opaque) | `plugins/<hash>.bin` (already content-addressed) | unchanged. A state change is an op naming the new hash |
| Project structure state | derived from ops | project.json (1205 KiB for W1) | still written on save for compatibility. Checkpoints (79 KiB) inside history |
| Freeze audio | **procedural** if rendering is deterministic | f32 stereo WAV in `media/`: **22 MiB per minute per frozen track** (`engine/export.zig trackWav` → `.f32`) | **cache** under `history/cache/<hash of inputs>`, evictable. Re-rendering a 3-min track at the offline speed of ~100× realtime (R13, plug-ins not loaded) takes about 2 s. Native devices are deterministic since D125. Third-party plug-ins may not be: open question §10 Q2 |
| Bounce in place (originals kept in the "Bounced" playlist) | procedural while the originals exist | WAV in media | cache while the originals are reachable. It becomes **non-procedural** at flatten (`flatten_track` deletes the sources): the media is then pinned |
| Waveform overviews / peaks | procedural | computed in RAM at load (not stored) | cache keyed by media hash (R6 M6 already lists peaks as blobs). Never history |
| Time-stretched audio (warp) | procedural | rendered in real time; no file | unchanged |
| Analyses (transient detection, pitch/tune detection, spectrograms) | procedural, but the *user's edits* to their results are not | recomputed | the detector output is a cache keyed by (media hash, algorithm version); user edits are ops |
| Renders, mixdowns, stems | procedural; exported outside the project | — | not in history. A render can store the node id it was made from, for "which version is this mixdown?" |
| Crash-backup undo steps | (duplicate of history) | **222 MiB** (D119) | **0 extra**: the history *is* the backup |

The rule for the engine: *a cache entry's key is the hash of everything it depends on* (media hashes plus the canonical ops state of the track and devices plus the renderer version). Then forks share caches automatically, and GC can drop any cache without losing work.

## 5. Design for 3DAW

### 5.1 The DAG
```
node = { parents: [p, (merge-p)], fwd: ops#, inv: ops#, checkpoint?: manifest#,
         label ("Move clip 'c3'"), command tag, time, author (user / agent / peer),
         next_id, flags (saved, named, recovered) }
```
- **Undo** = move to the parent. **Redo** = move to the last visited child (Vim's rule). The next edit after an undo creates a sibling: a **fork**. Nothing is ever destroyed by editing.
- **Coalescing:** one gesture (a knob drag, one MCP batch, `applyGrouped`) amends the head node instead of adding one. This is the same grouping key `History.do` uses today.
- **Jump** to any node: apply inverses up to the common ancestor, then forwards down. If that path is longer than ~300 steps, load the target's nearest checkpoint and replay forward instead.
- **Merge / "bring this change back":** a 3-way merge at field level (§6.6), recorded as a node with two parents. Undoing the merge is one undo.
- **IDs:** a fork allocates new entity ids from its own range (the prototype uses `fork << 40`), so two forks never create the same clip id. In collab this is already handled by peer-derived ids.

### 5.2 Ops = the collab schema
`S map key value` (LWW field), `O list ids` (order), plus `D`/`R`/`X` (delete a key / an entity map / a list) and `N next_id`. The inverse is captured while the forward batch is applied, so it is exact by construction. The entity maps and field keys come from reflection over the core structs (`schema.encode`), so a field added to core is versioned with no extra code, as it is already synced. **The risk is the same as collab's:** renaming a core field changes its key, so history needs the same key-migration table collab will need (one table for both).

### 5.3 Storage inside the project folder
```
Song.3daw/
  project.json            the current head, written on save (unchanged; older 3DAW and tools still read it)
  media/                  immutable audio (today's NNNN-name.wav; later media/<blake3>.<ext>, R10 §11.1)
  plugins/<hash>.bin      plug-in state blobs (today)
  history/
    pack-0001.pack ...    append-only, content-addressed (BLAKE3-128), deflate (zstd later) objects:
                          op batches, checkpoint buckets, checkpoint manifests
    nodes.log             append-only fixed records (one per node), fsynced in batches
    refs.json             head, saved node, named versions and forks:
                          [{name:"Chorus idea", node, color, note, created, author}]
    cache/                procedural results by input hash (freezes, peaks, analyses); never backed up
```
- **Crash recovery (D119) becomes:** append the new nodes and objects, then fsync, then rewrite `refs.json` (atomic rename) at the same debounce as today. After a crash, the newest complete node record is the recovered head, with its full history. Today's `e<gen>-<rev>.json` step files and the 30-step cap go away. Untitled projects keep their history in the session folder, as today's media copies do.
- **Forks are linked inside the project:** `refs.json` names every fork and version. Live's "Save As" maps to **"Save as fork"** (a ref in the same folder, sharing all media and history). **"Export fork as project"** writes a new `.3daw` whose `history/origin` points to the parent project and node, like git alternates: media are hard-linked and nothing is copied.
- **project.json stays the interchange copy.** Opening a project with no `history/` creates a root node from project.json, so old projects simply start a history.

### 5.4 History panel (UI sketch)

Live has no history view, so this is a 3DAW addition. Proposed: a right-side panel (or a bottom tab in the Arrangement), also reachable from ⇧Space.

```
 History                          [Steps ▾] [● Forks] [⚑ Named]    ⌕
 ─────────────────────────────────────────────────────────────────────
 ⚑ "Mix v2"        ●  Set Track 4 Gain −6 dB            14:32  Jorik
                   ●  Move 3 clips                      14:31
                   │ ●  Rename clip "take 3"   ◀ fork "Chorus idea"  14:28   (B)
                   │ ●  Add EQ Eight to Bass                          14:27
                   ├─╯
 💾 saved          ●  Trim clip "c12"                   14:20
                   ●  …  212 steps  (folded)
 ⚑ "Rough"         ●  Import 4 files                    13:02
 ─────────────────────────────────────────────────────────────────────
  ⟲ jump   ⇄ compare A/B   ⤵ bring change over   ⑂ fork here   ✎ name
```
- **Click** a node to preview it: the arrangement shows that state. **Enter** (or "Continue from here") makes it the head. The next edit forks automatically.
- **⌘Z / ⇧⌘Z** follow the current branch. **⌥⌘Z / ⌥⇧⌘Z** step through every state in time order (Vim `g-`/`g+`), so undoing past a fork is always possible.
- **Compare A/B:** pick two nodes (⌥-click). The engine holds both materialized projects (≈2 ms each), and a toggle (or a key) switches which one plays at the same playhead: an audio A/B. The arrangement overlays the visual diff, with changed clips outlined, removed clips ghosted and changed parameters badged. The diff is the op set between the two nodes, which is cheap because it is the jump path.
- **Bring change over:** select nodes on a fork, then apply their field changes to the head as one step (a cherry-pick). **Merge fork:** a 3-way merge with a conflict list (field by field: "Clip c3 gain: mine −6 dB / fork −3 dB"). The default keeps mine; one click takes theirs.
- **Folding:** long runs of unnamed steps fold into "… 212 steps". Saves (💾), named versions (⚑), recoveries and merges are always shown.

### 5.5 Garbage collection and retention
- Every node on a path from a ref to the root is reachable: the head, forks, named versions and saves. GC copies reachable objects into a new pack and drops the rest. The prototype does this for real: dropping a 60-step fork frees 30 KiB.
- **Thinning instead of deleting:** an old run of unnamed steps can be squashed into one node. Compose the forward ops, keeping the last value per key, and reverse the inverses. The run keeps its endpoints (saves, named versions, fork points) and loses only the in-between states. A proposed default (§10 Q1): keep every step from the last 30 days and the current session, and thin older unnamed runs to one node per save.
- **Media GC:** a media file is pinned while any reachable node references it. Unreferenced media goes to the trash (never deleted outright), as Live's "Collect and Save" / "Manage files" would show it.
- **Size guard:** R6 M8's rule ("when history exceeds 4× the state, compact") fits as the trigger for offering thinning. In W1, history is 857 KiB against a 79 KiB checkpoint, about 11×, after 1128 steps.
- **Privacy:** "Save clean copy" / export without history (a shallow copy: one root node), because history shows every step and every abandoned idea.

### 5.6 Collab (R6) and how the models relate
- Loro already keeps the full operation history of a session (`project.loro`, R6 M8), and its per-user `UndoManager` gives "undo only my own changes" (R6 U1). That stays: concurrent per-user undo is a CRDT job.
- **Proposal:** session commits appear in the same DAG as nodes, with their author (from the commit origin `u:<user>`). The node stores the Loro frontier (version) instead of its own ops, because Loro already has them. A fork of a shared project is `fork_at(frontier)`, and leaving the session turns it back into a solo branch. Merging a fork back into the session is applying its ops as one commit, which is the same field-level LWW the session already uses.
- So there is **one timeline UI** for solo and shared work. Solo projects use the light op log (79 KiB per checkpoint) instead of a full Loro document (MB-sized).

### 5.7 Export (.als, AAF) and import
- `.als` and AAF hold one state, with no undo history ([R18](R18-ableton.md), [R20](R20-pro-tools.md)). Export = materialize the chosen node, then run today's writers. The History panel gets **"Export this version / fork as Live Set…"**.
- Exporting several forks gives one `.als` per fork in a Live Project folder that shares one `Samples/` folder. This is how Live itself keeps several Sets in one Project ([Saving Live Sets into unique Live Projects](https://help.ableton.com/hc/en-us/articles/360002864179)).
- Live's own `Backup/` timestamps have no equivalent we can write. A named version can be written as `Name [2026-12-11 143200].als` in `Backup/`, so Live users see it.
- Import of `.als`/AAF/`.flp` creates the root node "Imported from X". Re-importing a newer `.als` of the same Set can become a node on top, with diffs as ops, which also gives "what changed in Live since I imported?".

## 6. The prototype (what it does, what it proves)

`experiments/R27-undo-tree/src/hist.zig`, about 1260 lines with a unit test; `src/main.zig` is the benchmark.

1. **`Doc`:** the state as collab entity maps (`<kind>:<id>` → field → encoded value) plus order lists. It is built from the collab seed stream (`projectFields` + `mediaOps` + `diff(empty, p)`), which is exactly what a session seeds Loro with.
2. **`apply`:** applies a batch and writes its exact inverse. It flags *structural* batches (entities added or removed, moved between tracks, reordered) so the caller knows whether a value overlay is enough.
3. **`diffScoped`:** keeps a shadow copy of the Project (the same clone `History.do` makes today) and finds changed tracks by `memcmp`. It runs the collab `schema.diff` on those tracks only, plus the project-level lists. Recording falls from 1.06 ms to 61 µs p50 on W1, because the cost follows the edit, not the project. The full diff stays as the reference path (`--full-diff`).
4. **`Store`:** BLAKE3-128 content addressing, deflate, one append-only pack. Of 6642 puts, 3032 were deduplicated, mostly unchanged checkpoint buckets.
5. **Checkpoints:** one bucket per (track, entity kind) plus globals. A checkpoint writes only the buckets that changed since *any* earlier checkpoint on any fork. **Limit:** a single huge track (thousands of notes) rewrites a big bucket. Prolly-tree chunking (§3.3) is the fix if needed.
6. **`jump`:** common-ancestor walk or checkpoint and replay, with a cost model. Then the live Project is either *overlaid* (`schema.overlay`, value-only moves: 12 µs) or *rebuilt* (`schema.materialize`, 1.6–2 ms for 65 tracks/1024 clips). **The rebuild is the p95 of undo.** An incremental materialize that rebuilds only the tracks the batch touched (the scope is already known) would bring structural undo under ~0.3 ms. That is the first engineering follow-up.
7. **`merge`:** collects the keys each side touched since the common ancestor (from the forward ops). It takes the fork's values for keys only the fork touched. Keys touched on both sides are conflicts: the head wins by default, or `theirs`. The result is one two-parent node. In the benchmark, a 60-step fork merged 2960 field values, with 11 conflicts, in 4.4 ms plus a 1.9 ms rebuild.
8. **`gc`:** keeps reachable nodes, renumbers them and copies live objects raw.
9. **Verification:** with `--verify`, every node's project is hashed (canonical form from collab) when recorded. Every undo, redo, random jump, fork switch, merge and post-GC jump is then compared against that hash. All matched, at checkpoint intervals 16 and 64 (`results/verify.txt`). `zig build test` round-trips record → undo → fork → merge → undo merge → GC on a small project.

Not done in the prototype: writing on a worker thread with fsync batching, crash-safe refs, the incremental materialize, key migration for renamed fields, thinning, the UI, and the collab bridge. The node record (110 B with three hashes) is now 14 % of the disk use. It could be varint-packed and compressed per batch.

## 7. D124, revised (proposal for Jorik; DECISIONS.md not edited)

D124 (shipped on main) was a good stop-gap: it took the big backup from 222 to 36.5 MiB. With the op DAG the backup holds **every** step (1128 here) in 857 KiB, about 2 % of D124's 30 snapshots, so the cap would only throw work away. D124's `undo_dropped` count and the dialog line that says how many steps were lost can go too. Proposed replacement text:

> **D124 (revised by R27):** the crash backup is the project's history itself: every undo step, every fork, appended as it happens (`name.3daw/history/`), so a crash loses at most the last debounce interval and never undo history. No step cap. Old unnamed steps are thinned by the retention policy (R27 §5.5), never by the backup.

## 8. Migration plan

| step | what | done when |
|---|---|---|
| **H1** core history module | `src/core/history/` (Doc, ops, store, DAG) from the prototype. `History` keeps its API (`do`, `undo`, `redo`, coalesce key) so App, MCP and tests change little. Scoped diff with a shadow; incremental materialize per touched track | `zig build test` green with History swapped. Undo p95 < 0.5 ms on W1. The D119/D121/D118 usertests pass |
| **H2** persistence + crash recovery | `history/` pack + nodes + refs. The backup worker appends instead of writing JSON. Recovery reads the newest complete node. Re-run the D119 crash matrix (14 cases) | D119 matrix 124/124. "large" backup < 2 MiB. Undo survives quit and reopen |
| **H3** History panel | timeline/graph, jump, preview, fork, name version, ⌥⌘Z chronological travel, folding | usertest: fork, jump, name, reopen |
| **H4** compare + merge | A/B audio toggle and visual diff between two nodes; cherry-pick; 3-way merge with a conflict list | usertest with known conflicts |
| **H5** caches | freeze, peaks and analyses in `history/cache/` keyed by input hash, evictable; freeze re-render on demand | a fork switch reuses caches; deleting the cache loses nothing |
| **H6** collab bridge | session commits as DAG nodes (Loro frontiers); fork a session; merge a fork into a session | two-process test (`test-collab-procs`) plus fork/merge |
| **H7** retention + GC | thinning policy, media GC to trash, "Save clean copy", export fork as project / as `.als` | settings and usertest |

H1–H2 alone replace D124 (36.5 MiB, 30 steps) with a sub-MiB backup that keeps every step. H3–H4 deliver what D127 asks for.

## 9. Risks
- **Field renames break old history** (keys are reflected field names). Mitigation: one key-migration table shared with collab, plus a schema version in each pack.
- **Non-deterministic plug-ins** make "procedural" freezes unreproducible. Mitigation: pin those freezes (keep them as media) and mark them in the cache index (§10 Q2).
- **Memory of the document** (6.9 MiB arena for W1 in the prototype, never compacted) must be bounded in the product. Rebuild the doc from a checkpoint when the arena doubles.
- **The memcmp scope** relies on clones copying bytes exactly (they do: `cloneLists`). A missed change would corrupt history silently. The product should keep a debug-build check that compares the scoped diff with the full diff.

## 10. Questions for Jorik
1. **Retention:** keep every step forever, or thin old unnamed steps? The proposal is to keep 30 days plus the session, then one node per save, with named versions and forks kept forever.
2. **Freezes of third-party plug-in tracks:** re-render on demand like other caches (small projects, 2 s per 3-min track), or always keep them as media (22 MiB/min/track) because a plug-in may not render the same way twice?
3. **Where the History panel lives:** a right-side panel, a bottom tab, or only the ⇧Space palette plus a popover (Live has no such view, so it cannot be "Live-faithful", D122)?
4. **"Save As" semantics:** keep Live's "new Set file" behaviour, or make Save As create a named fork inside the same project by default ("Export as project" makes the copy)?
5. **Collab:** one DAG for solo and session history (§5.6), with Loro frontiers as nodes?
6. **History in shared or exported projects:** include it by default, or strip it ("clean copy") when sending a project to someone?
7. **D124:** approve the revised text in §7?
8. **Undo semantics:** tree undo (⌘Z = parent; ⌥⌘Z = time order across branches, as proposed), or Emacs-style "undo is itself a step" (linear, never loses anything, harder to read)?
