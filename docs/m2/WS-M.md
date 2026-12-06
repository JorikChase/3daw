# WS-M — collaboration (`src/collab/`)

M2 workstream M: R6 ported into the app tree. Loro document for the whole `core.Project`, per-user
undo, presence, knob drags, iroh transport with a join-secret handshake, media by BLAKE3 over
iroh-blobs. Decisions: D14, D15, D37, D38, A5, A9, A11. Status 2026-12-06: delivered, all tests
green; two-machine run is Jorik's.

## Files

| Path | What |
|---|---|
| `src/collab/src/lib.rs` | Rust `libcollab` (staticlib): Loro doc + EphemeralStore + iroh router (`3daw/collab/1`, gated `iroh-blobs`) + FsStore. Byte formats documented at the top. |
| `src/collab/Cargo.toml`, `Cargo.lock`, `rust-toolchain.toml` | loro 1.20, iroh 1.6, iroh-blobs 0.105, blake3 1.8; Rust pinned to 1.93.1 |
| `src/collab/include/collab.h` | C ABI reference (35 functions) |
| `src/collab/ffi.zig` | Zig externs |
| `src/collab/schema.zig` | Doc schema: `diff` (Project pair → ops), `materialize` (dump → Project), `canonical` |
| `src/collab/root.zig` | Public Zig API (`Session`, `Presence`, …) |
| `src/collab/tests.zig` | Tests + test kit (random commands, temp dirs), exported as `collab.testkit` |
| `src/collab/tools/peer.zig`, `tools/two_process.sh` | Two-OS-process e2e |
| `src/collab/build_part.zig` | Runs cargo, links the staticlib, registers `test-collab`, `test-collab-procs` |
| `src/collab/test.sh` | Dev runner until wired (`./test.sh procs` adds the two-process run) |

Build outputs (`src/collab/target/`, `tools/out/`) are git-ignored by `src/collab/.gitignore`.
Blob store per project: `<project_dir>/.collab/blobs/` (should be ignored by the project file
writer / version control); document snapshot: `<project_dir>/project.loro`.

## API (Zig, `@import("collab")`)

```zig
const s = try Session.create(gpa, project_dir, .{ .user_id = "u-ana", .name = "Ana" }); // loads project.loro
try s.seed(&solo_project);                 // fresh doc from an open M1 project (ids kept, media hashed)
const ticket = try s.shareTicket(gpa);     // "3daw1.<iroh ticket>.<project key>.<join secret>"
const j = try Session.join(gpa, dir_b, ident_b, ticket); // error.Rejected on a wrong secret

_ = try s.apply(cmd, "u-ana");             // validated by core.Project.apply on a scratch copy
if (try s.materialize(&app_project)) {}    // rebuild after remote changes; p.revision = doc revision
_ = try s.undo("u-ana"); _ = try s.redo("u-ana"); // per user, never reverts other users
try s.drag(cmd, user); _ = try s.release(cmd, user); try s.overlayDrags(&engine_view); // P1–P3
s.setPresence(.{ .cursor_tick, .cursor_track, .playhead, .playing, .view, .selection });
const ps = try s.peers(gpa);               // colour = fnv(user id) mod 8, collisions bumped (A5)
const mid = try s.addMedia("media/take.wav", sr, ch, frames); // BLAKE3, id derived from hash
_ = try s.poll();                          // per frame: presence keep-alive, refresh, start media fetches
s.mediaStatus(mid);                        // .local / .fetching{done,total} / .failed / .missing
try s.save();                              // project.loro with full history
```
`createWith`/`joinWith` take `Options{ .network = .n0 (default, A11) | .local | .offline }`.

## Schema (R6 M-rules)

- `project` map: LWW scalars (name, tempo, beats/bar, sample rate, global view mode).
- `idx:<kind>` + `<kind>:<id>` maps for track, clip, device, lane, media. Fields come from
  reflecting over the core structs (a new core field syncs with no change here); nested structs and
  arrays flatten to dotted keys (`eq3.freq_hz`, `plugin.uid`, `shape.depth`) so two people editing
  different EQ-band fields both win. Shape points are one value (`shape.pts`), so a merged curve
  is always valid. Parent is a field (`track`); pinned lanes follow their clip's track.
- Removal = tombstone `del=true` (undo of a removal restores children and positions exactly).
- Order = movable lists `order:tracks`, `order:{clips,devices,lanes}:<tid>`, written as "this
  order" ops that keep the longest run in place (one drag = one `mov`). Materialize filters lists
  by the entity's own parent, so concurrent cross-track moves never duplicate.
- Media key = BLAKE3 hex; `MediaId` = first 4 hash bytes | 0x8000_0000 (seeded M1 ids stay small).
- New entity ids = `(loro peer id & 0x7fffffff | 1) << 32 | counter`, so peers never collide.
- Merge-only invalid states are repaired the same way on every peer: fades clamped to clip length.

## Wire / security (R6 T2)

Dialer's first frame: `blake3_keyed(secret, "3daw-join-v1" ‖ project ‖ dialer id ‖ acceptor id)`;
acceptor answers with the swapped MAC (mutual). Both endpoint ids are authenticated by iroh's TLS,
so the MAC cannot be replayed. Unauthenticated peers get `AUTH_FAIL`, never see the doc, and are
refused by the blobs protocol. `rotateSecret()` revokes old links for new joins.

## Tests (2026-12-06, Apple Silicon)

`src/collab/test.sh` (= `zig build test-collab` once wired; verified in a scratch copy of the
build): 7/7 pass in ~35 s.
- seed + materialize round trip of a 300-command project.
- Fuzz: 5 seeds × 60 rounds, both peers apply 1–10 random commands of every `Command` variant
  (all 31 variants applied, ~70–170 rejected per seed, undo/redo mixed in) concurrently offline,
  then sync: byte-identical canonical projects every round; after each local apply the
  freshly materialized doc equals `core.Project.apply`'s result exactly.
- Per-user undo across peers and for two local users (agent identity); undo of a track removal.
- Conflicts: concurrent cross-track clip moves, track moves, fades vs trim, pinned lane.
- In-process iroh: ticket join, wrong secret → `error.Rejected` (no peer added), presence,
  drag preview + release (preview cleared remotely), 3 MB media fetched by hash, bytes equal.
- `tools/two_process.sh`: two OS processes, 400 concurrent random edits each, converge
  byte-identically; joiner fetches a 17.28 MB take by hash in ~140 ms; 9/9 local runs plus 1 run
  with `NET=1` (n0 preset, A11) passed.

Sizes: `libcollab.a` 64 MB (archive); the two-process peer binary is 19.2 MB (ReleaseSafe),
15.2 MB stripped — most of it libcollab. Cold cargo build ~2–3 min, no-op ~0.2–1 s.

## Found and fixed

Loro's EphemeralStore ignores a remote write whose ms timestamp equals the stored one, so two
writes to one key in the same millisecond lost the second (a drag's release-delete stayed visible
remotely). `c3d_eph_set` now waits for the clock to move per key. Lagged broadcasts now resend
presence as well as resync the doc.

## Gaps / next

- **Two machines across NAT** (Jorik): `NET=1 src/collab/tools/two_process.sh` split across hosts
  needs a small change (ticket via copy/paste); or two app instances once Phase B wires it.
- Topology is a star with re-broadcast (host + guests); guest-to-guest dialing for a host-less
  session (R6 T3) and listener role (read-only) are not built.
- Remote ops are imported without per-op validation (T2 "validate incoming ops"); materialize is
  defensive (unknown keys ignored, invalid fades clamped) but a malicious authenticated peer could
  write odd values (e.g. out-of-range gain). Plugin state blobs (`state_path`) are synced as a path,
  not yet as a content-addressed blob.
- Undo stacks are in memory (U5); `drag` throttles to 60 Hz by dropping intermediate values.
- `Session` is single-threaded (UI thread). Phase B: replace `core.History` with `Session` while
  shared, call `poll()` per frame, `materialize` into the app project, push diffs to the engine.
- 32-bit peer tag in ids: collision chance ~n²/2³² per session.
- `cargo deny` licence gate not added (R6 §2.4 sweep still holds; blake3 is CC0/Apache).
