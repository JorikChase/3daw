# WS-M (M3): collaboration for automation and modulation, plus the M2 collab gaps

Owner: WS-M. Scope: `src/collab/`. Status 2026-12-06: done. `zig build test-collab` passes 9/9 in about 37 s.
`src/collab/tools/two_process.sh` passed 3 of 3 runs. Nothing is committed.

## 1. Schema covers the M3 lists (fixes the red build)
- There are five new entity kinds: `auto_lane`, `auto_point`, `modulator`, `route` and `blob`. Each track has four new order lists:
  `order:{auto_lanes,auto_points,modulators,routes}:<tid>`.
- `ParamAddr` is stored as one atomic 12-byte value (`addr`), so `owner` and `param` can never come from
  two different writes.
- A point's track comes from its lane. A route's track comes from its modulator.
- **Purge cascades**:
  - Local edits are the same as core's: the diff tombstones what `purgeTargets` removed.
  - Concurrent edits are handled when the project is rebuilt. A lane or route whose target parameter no longer exists is dropped. The same applies to a point whose lane is gone and a route whose modulator is gone. Undoing the removal brings them back.
- **Duplicate lanes** (two peers add a lane for the same parameter at once): the lane with the smallest id is shown.
  - The points of the other lane are shown on the winning lane, so both people's points are kept (R6 P4).
  - When the winning lane is removed, `Session.apply` also tombstones the hidden one in the same undo step, so it does not come back.
- **Fades longer than the clip are no longer clamped.** core's `trim_clip` keeps them, so the M2 clamp broke the check that a local edit matches core exactly. The engine or app clamps at render time.
- `randomCommand` covers all 47 commands, with a bias towards automation and macros.
  - Fuzz: 5 seeds × 80 rounds. Every variant is applied on every seed.
  - The two peers' projects are byte-identical after every sync.
  - After each local edit, the freshly rebuilt project equals the result of `core.Project.apply`.
  - Validation rejects nothing from honest peers.

## 2. Connection info
- `Session.connInfo(endpoint) -> {path: direct|relay|unknown, rtt_ms}` reads the selected path from iroh's `Connection::paths()`: `is_relay`, `rtt`.
- `Presence.endpoint` (presence format version 2) carries each peer's endpoint id, so the app can go from presence to connection info.
- C functions: `c3d_conn_info`, `c3d_conn_peers`, `c3d_endpoint_bytes`.
- In a star topology, guest-to-guest shows `unknown`.

## 3. Libcollab validates incoming ops (`src/collab/src/validate.rs`)
- Remote bytes are imported into a shadow copy of the document first.
  - The new ops are exported as Loro JSON, and every op is checked.
  - Only an update that passes completely reaches the real document. Otherwise it is dropped whole, counted, the reason is kept, and the shadow is rebuilt.
- **Where the rules come from:** `schema.rules()` builds them from core at session open and sends them with `c3d_set_rules`.
  - Field types, enum names and integer widths come from reflection, so new core enums cannot drift.
  - Value ranges come from a table that mirrors `core.Project.apply`.
- **What is checked:**
  - Rejected outright: NaN and infinity, unknown maps or keys, nested containers, and order lists holding non-ids.
  - Shape points: point count, value ranges, and x must never go backwards.
  - References must point to ids that exist somewhere in the document's history: `track`, `clip.media`, `lane.clip`, `auto_point.lane`, `route.modulator`, `modulator.source`, and `addr.owner` (a track or a device).
- `Session.rejectedCount()` returns the count. Project files loaded with `c3d_load` are trusted and not checked.
- The app's sanitizer stays as the second line. Drag overlays (presence) are not validated; decode skips non-finite floats.
- The test forges six bad updates (NaN, out-of-range tempo, dangling track reference, bad shape, unknown map, bad enum). Each is rejected and the state is unchanged; a valid update still goes through afterwards.

## 4. Plugin state as a hashed blob
- `Session.addBlob(bytes)` hashes the bytes with BLAKE3 and returns `{hash, path, size}`.
  - It writes `<project>/plugins/<first 16 bytes of the hash, hex>.bin`.
  - It adds the file to iroh-blobs and registers `blob:<key>` with the full hash in the document. Registration is not undoable.
- `PluginRef.state_path` stays a plain path. 64 hex characters do not fit `Name`'s 48 bytes, so the path carries a 128-bit prefix and the full hash is looked up in the document.
- `syncMedia()` also fetches the state blobs referenced by devices. `blobStatus(path)` reports progress.

## Test results
- **In-process over iroh:** connection info shows direct with an RTT between 0 and 1000 ms. A 17 KB state blob is fetched by hash and the bytes match.
- **M3 conflicts:** duplicate lanes merge their points; a concurrent device removal purges the other peer's lane and route on that device; undo restores everything; both peers end equal.
- **Two processes, 3 runs:**
  - 240–310 accepted edits per process, including automation lanes, points and routes.
  - Byte-identical result, 0 rejected.
  - Links reported direct, RTT 1–10 ms (measured during the 17 MB media transfer).

## Integrator notes
- No build changes are needed: `build_part.zig` is unchanged.
- I found `target/release/libcollab.a` rebuilt by another process from stale sources at 21:16, and cargo then saw it as up to date. `touch src/collab/src/lib.rs` forces a rebuild if that happens again.
- `Session.side` replaces `Session.media`. The app does not use the old field.

## Gaps
- A rejected update is dropped as a whole, so one bad op blocks the sender's later updates that depend on it. That sender then needs to rejoin.
- `eq#.slope_db` is checked against 6..96 but not for being a multiple of 6.
- Unused blob files and tombstoned entities are never garbage-collected (shallow snapshot later).
- The two-machine NAT run is still Jorik's to do.
