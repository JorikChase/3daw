# R6 — Multiplayer: CRDT, presence, iroh transport, media sync

Thread R6 · fills SPEC §9 · decisions D14, D15 (and D4, D13) · 2026-12-05
Experiment: [`experiments/R6-multiplayer/`](../../experiments/R6-multiplayer/README.md)

## 1. Answer in 5 lines

1. **Use Loro (MIT) for the project document.** It is the only candidate with a movable list and a cycle-safe movable tree, a local-only UndoManager, a built-in presence store, shallow snapshots, and fast load and apply. In the experiment, Loro applied a remote knob change in **4–6 µs**, against 130 µs for Automerge and 180 µs for Yrs.
2. **Knobs:** a drag streams as ephemeral presence at ≤ 60 Hz, so everyone hears it and none of it enters history. On release we commit **one** last-writer-wins value. Undo is **per user**: it only reverts that user's own changes, never someone else's.
3. **Transport:** iroh 1.x (QUIC, hole-punching, relay fallback). Zig reaches it through **our own small Rust staticlib with a C ABI**, one library that bundles document, network and blob sync. We do not use `iroh-c-ffi`, which covers networking only. Media syncs by BLAKE3 hash over iroh-blobs. A link holds an iroh ticket plus a project key.
4. **Experiment works:** two Zig processes co-edit over iroh, local-only, and converge to byte-identical documents in 10 of 10 runs, with all conflict checks passing. Latency from commit to the remote side is **p50 ≈ 0.4 ms** on loopback. It also works with iroh's default n0 discovery. A 17 MB clip transfers by hash with verification.
5. **Relays:** development can use n0's free public relays. Before any public release we run unmodified upstream `iroh-relay` and `iroh-dns-server` (both MIT/Apache, so AGPL imposes no duty). **Running public relays is outward-facing, so it needs Jorik's go-ahead.**

## 2. Findings with sources

### 2.1 CRDT libraries (versions as of 2026-12-05)

| | **Loro** | **Automerge** | **Yrs / Yjs** | others |
|---|---|---|---|---|
| Version, licence | `loro` 1.20.0 (2026-12-04), MIT [1] | Rust `automerge` 0.12.0 (2026-09), MIT; JS line "Automerge 3" [5] | `yrs`/`yffi` 0.28.2 (2026-11), MIT [8] | diamond-types (ISC, text only) [11]; Eg-walker is an algorithm, not a library [12]; json-joy is TypeScript only |
| Types | Map, List, **MovableList**, **movable Tree**, Text, Counter [1] | Map, List, Text, Counter | Map, Array, Text, XML, subdocuments; no move, no tree | — |
| Mergeable lazily-created children | `ensure_mergeable_map/list/…` (new in 1.20; the old `get_or_create_container` is deprecated) [1] | Concurrent `put_object` on the same key leaves a conflict; one side wins | Same: last writer wins on the key | — |
| Undo | `UndoManager`, **local peer only**. Has grouping and origin exclusion, and keeps cursors stable across remote edits [2] | None in core. A paper exists [6] and a community wrapper [7] | `UndoManager` with `trackedOrigins` for local-only undo [9] | — |
| History | Full history plus time travel (`checkout`, `fork_at`, `revert_to`). **Shallow snapshot** drops old history [1] | Full history always. No shallow mode found | Deleted content is garbage-collected by default, so no time travel | — |
| Presence | `EphemeralStore`: timestamped LWW key-value with a timeout; replaces the old Awareness [3]. It **is** in the Rust crate as `loro::awareness::EphemeralStore`; we used it | Ephemeral messages in automerge-repo (JS) [10] | Awareness protocol (y-protocols) | — |
| C ABI | None official. `loro-ffi` uses UniFFI (Swift, Go, C#) [4] → we write our own shim (done, §4) | **`automerge-c`** header in the repo; maintenance level unverified [5] | **`yffi`** / `libyrs.h` [8] | — |

Notes:
- The published Loro benchmarks use a 182k-op text trace and date from 2024 [13]. For our domain we ran our own (§4.3).
- In our toolchain check, **yrs ≥ 0.27 needs Rust ≥ 1.95** (it uses `if let` guards). We benchmarked 0.26 on Rust 1.93.1.

### 2.2 iroh

- **Status:** iroh **1.0 shipped 2026-06-15** with a stable wire protocol and stable APIs. Wire breaks only come with a major version [14]. We built against `iroh` 1.6.0. Licence is MIT OR Apache-2.0; the files under `src/socket` were derived from Tailscale and are BSD-3 (bundled `LICENSE-BSD3`).
- **Presets** (we read `iroh-1.6.0/src/endpoint/presets.rs`):
  - `N0`: pkarr publish and resolve via `dns.iroh.link`, DNS lookup, and n0's production relays.
  - `N0DisableRelay`: the same lookup, with no relays.
  - `Minimal`: crypto provider only. Our local-only mode is `Minimal` plus `RelayMode::Disabled`.
- **Defaults:** by default the pkarr record publishes only the home relay URL, not direct IPs. Relays see endpoint IDs, IPs and who pairs with whom, but traffic is end-to-end encrypted [15].
- **Public relays:** free, rate-limited with no published numbers, no SLA, and meant for development and hobby use. n0 also sells paid shared and dedicated relays [16].
- **Self-hosting:** `iroh-relay` runs as a binary or Docker image, configured in TOML on ports 80/443, with ACME and optional QUIC address discovery on 7824. Access can be open, allow/deny, shared token or an HTTP callout. `iroh-dns-server` is available too. **Both are MIT/Apache** [17].
- **C FFI:**
  - `iroh-c-ffi` is official but limited: it is generated with safer-ffi (header `irohnet.h`), has no prebuilt binaries, and covers endpoints and streams only, with **no blobs or gossip** [18].
  - `iroh-ffi` uses UniFFI and targets Swift, Kotlin, Python and JS.
- **iroh-blobs 0.105.0:** BLAKE3 verified streaming with range requests. The crate itself says it is "**not yet considered production quality**" [19]. Licence MIT/Apache.
- **Other crates:** `iroh-gossip` 0.103 (HyParView/PlumTree); `iroh-docs` has had no release since 1.0; `iroh-tickets` 1.0.0, whose string form is a kind prefix plus base32 [20].
- **Prior art:**
  - Delta Chat's webxdc realtime channels run on iroh-gossip [21].
  - `loro-dev/iroh-loro` is a two-peer text demo [22].

### 2.3 Prior art for conflicts, presence and undo

- **Figma:**
  - The server is the authority, and properties resolve last-writer-wins.
  - Clients apply edits optimistically.
  - Reparenting uses a parent pointer plus a fractional index, and the server rejects cycles.
  - Undo principle: "undo, then redo, leaves the document unchanged", and you never undo other people's work [23].
- **Ableton Link** syncs tempo and phase only, not the document [24].
- **Audiomovers** streams audio only.
- **Soundtrap** launched live collaboration in 2022 without documenting its model [25].
- **No public technical write-ups** were found for BandLab or Flat.io.
- **Collaborative undo on registers:** Stewen & Kleppmann, PaPoC 2024 [6]. Local-first principles: Ink & Switch [26].

### 2.4 Licences (D4)

- MIT, Apache-2.0, BSD, ISC, Zlib, BSL-1.0, Unicode-3.0 and CDLA-Permissive-2.0 (webpki root data) can all go into an AGPL-3.0 work, with notices kept [27].
- `imbl` (pulled in by loro-internal) is **MPL-2.0**. That is file-level copyleft and GPL-compatible through MPL §3.3. We ship its source unmodified.
- One crate is "Apache-2.0 OR GPL-2.0-only"; we take Apache.
- **Sweep result:** none of the 478 crates in `libcollab`'s tree, iroh-blobs included, conflicts with AGPL-3. The method was `cargo metadata` grouped by licence string. Before shipping, a `cargo deny` gate should replace this ad-hoc sweep (see §6).
- **AGPL §13** only applies to a *modified* Program that users interact with over a network. An unmodified MIT/Apache `iroh-relay` carries no AGPL duty. If we ever fork the relay and license it AGPL, or link our AGPL code into it, we publish its source [27].

## 3. Options compared + recommendation

### 3.1 CRDT

| Criterion (weight) | Loro | Automerge | Yrs |
|---|---|---|---|
| Fits tracks/clips/racks/automation (high) | **Best.** MovableList for track order, Tree for groups and nested racks, mergeable child maps | Good for maps and lists. No move and no tree: reorder is delete + insert, so concurrent moves duplicate | Same limits as Automerge. GC drops history |
| Large-project load and apply (high) | **Fastest**: 3–7 ms lazy load, 4–6 µs per remote op | 288 ms load, 130 µs per op | 149 ms load, 180 µs per op, 845 B per op |
| File size (medium) | 4.9 MB (0.74 MB gzipped) with flat points. **14 MB** if every point is its own container | **0.68 MB**: columnar and compressed, the smallest | 14.5 MB (2.7 MB gzipped) |
| Undo in a shared doc (high) | Built in, local-only | Missing; we would build it | Built in |
| Presence (medium) | Built in (EphemeralStore) | automerge-repo has it in JS only | y-protocols awareness |
| History and versions (medium) | Full history plus shallow snapshot. **Gives us "project versions" for free** | Full history, no compaction | No history |
| C from Zig (medium) | Own shim (we need one for iroh anyway) | automerge-c exists | yffi exists |
| Licence | MIT | MIT | MIT |

**Recommendation: Loro.** Automerge's much smaller file does not outweigh missing undo, no move or tree, and roughly 25× slower apply. Loro's size gap closes once leaf items are stored as values (rule M3 below).

**Fallback:** the document schema stays library-neutral (maps keyed by ULID plus fractional-index `sort` fields, per R10/R7), so we could migrate to Automerge if Loro stalls.

### 3.2 Zig ↔ network/CRDT boundary

| Option | Verdict |
|---|---|
| `iroh-c-ffi` + `automerge-c` / `yffi` from Zig | Two C APIs, no blobs, and the network/CRDT glue (sync protocol, re-broadcast, resync) would be in Zig. Lots of FFI surface. ✗ |
| **One Rust staticlib (`libcollab`) with a narrow C ABI of about 30 functions** | Recommended and proven. Doc, presence, network, blobs and the tokio runtime stay in Rust; Zig sees opaque handles plus value calls. Cost: about **18 MB** in the stripped test binary. |
| Separate sidecar process over IPC | Crash isolation, but extra latency and lifecycle work. Keep as a fallback if the staticlib causes trouble with the RT engine. ✗ for v1 |

### 3.3 Topology and relays

| Option | Verdict |
|---|---|
| **v1: mesh over iroh with our own sync frames.** Every peer re-broadcasts what it imports; joiners dial the host from the ticket, then dial peers listed in presence | Recommended. Proven with two peers; re-broadcast is idempotent, so a star or any connected mesh converges. Target ≤ 8 editors |
| iroh-gossip for large sessions (10–100 listeners) | Later. 0.x, adds a dependency |
| iroh-docs | ✗. No release since 1.0, and it duplicates the CRDT |
| Relays: n0 public now, then **our own `iroh-relay` + `iroh-dns-server` (unmodified, MIT/Apache)** before release, with a user-configurable relay URL for self-hosters | Recommended. Needs Jorik's go-ahead (outward-facing, cost) |

## 4. Experiment

### 4.1 What was built

All under `experiments/R6-multiplayer/` (README has the commands):

- **`collab/`**: Rust staticlib (`libcollab.a`) exposing the C ABI in `include/collab.h`.
  - It holds one LoroDoc (the project), one EphemeralStore (presence and drag previews) and one iroh `Router`.
  - Sync protocol `3daw/collab/0`: one QUIC bi-stream per peer, frames of HELLO (version vector), UPDATE (Loro bytes), EPH (presence bytes) and RESYNC.
  - Every peer re-broadcasts what it imports. A RESYNC after broadcast lag triggers a version-vector handshake to fill gaps.
- **`peer.zig`** (Zig 0.16): links `libcollab.a` and runs as host A or joiner B.
- **`run.sh`**: starts two processes. B joins with A's ticket, and both run the scenario concurrently, using barriers written into the shared document itself. The two final canonical-JSON documents are then compared byte for byte.
- **`collab/examples/media_sync.rs`**: iroh-blobs fetch-by-hash between two local-only endpoints.
- **`bench/`**: the same toy project on Loro, Automerge 0.12 and Yrs 0.26.
  - Size: 200 tracks, 10k clips, 800 lanes × 250 points = 200k automation points, then 20k knob commits.
  - Each library and phase runs in its own process so peak RSS is measured separately.

**Outward traffic:**
- Default `MODE=0` is local-only: no relays and no address lookup, so nothing leaves the machine.
- One run used `MODE=1` (iroh's default N0 preset). That publishes a pkarr record to `dns.iroh.link` and connects to n0's public relays. Nothing else outward-facing was set up.
- **Not done: two machines.** It needs a second host. The same binary with `MODE=1` is the test.

### 4.2 Scenario and results: 10/10 local runs plus 1 run in `MODE=1` converged, every check PASS

| Concurrent action (A and B at the same time) | Outcome (identical on both peers) |
|---|---|
| A adds 2 tracks, B adds 2 tracks | 4 tracks on both |
| Both drag track 1 volume at 60 Hz (ephemeral), then release at −6 dB and −3 dB | Each saw the other's live drag. Committed value is **−3 dB** on both: LWW by Lamport clock, then peer id. Drags left no history |
| Both add a point to a `pan` lane that did not exist yet | **Both points kept** (lane created with `ensure_mergeable_map`) |
| Both move the same track to slots 0 and 1 | One position wins on both; no duplicate |
| Both rename the same track | One name wins on both ("Keys (B)") |
| A puts device X under Y; B puts Y under X | **No cycle.** One move applied (X under Y), the other ignored, same on both |
| B adds a clip, then undoes; A edits pan on the same track meanwhile | B's clip gone on both; A's edit kept. Undo never touched A's work |
| Presence (view, cursor, selection) | Both see both |

Measured on an Apple Silicon Mac, loopback, release builds:

| Metric | Result |
|---|---|
| Commit → remote import, 100 probes per side, 10 runs | **p50 0.35–0.44 ms**, p99 0.5–2.7 ms. Max outliers up to 39 ms (the host was loaded by other build threads) |
| Same, `MODE=1` (n0 discovery, peers still go direct on the LAN) | p50 0.46–0.54 ms, p99 1.6–3.3 ms |
| Burst of 2000 single-op commits, then peer acknowledgement | 49–77 ms (about 25–40 µs per commit end to end) |
| Toy document snapshot with full history | 144 KB |
| Media: 17.28 MB "recording" fetched by BLAKE3 hash | 0.25 s (69 MB/s, connection setup included), verified. A re-request of a blob already held takes 80 µs |

Benchmark (`bench/run.sh`, same workload for each library):

| | build | snapshot | gzip | load | full state read | peak RSS after load | remote knob op: apply / size |
|---|---|---|---|---|---|---|---|
| Loro, point = container | 1.2 s | 14.1 MB | 5.6 MB | 7 ms (lazy) | 574 ms | 160 MB | 6.4 µs / 104 B |
| **Loro, point = value `[t,v]`** | **0.3 s** | **4.9 MB** (shallow 3.9 MB) | **0.74 MB** | **3 ms** | 119 ms | **95 MB** | **3.9 µs / 104 B** |
| Automerge 0.12 | 9.9–27 s | **0.68 MB** | 0.62 MB | 288 ms | 93 ms | 163 MB | 127–716 µs / 140 B |
| Yrs 0.26 | 0.2 s | 14.5 MB | 2.7 MB | 149 ms | 162 ms | 394 MB | 180 µs / 845 B |

How to read the benchmark:
- "Full state read" formats the whole document as a string, so it is a rough relative number only.
- Automerge build times varied with machine load from the other threads; the range is shown.

**Takeaways:**
1. Loro is fastest on the hot paths: join/load and applying remote ops.
2. Modelling matters more than library choice for file size. Making 200k small points into containers costs about 3× size and 4× build time.
3. The sync protocol is about 200 lines of Rust and needs nothing beyond iroh streams.

## 5. Proposed SPEC text — §9 Multiplayer

> Proposed. Replaces the §9 stub in `docs/SPEC.md` when accepted.

### 9 Multiplayer  ← R6 (D14, D15)

#### Behaviour
1. **Share:** `Share…` in the title bar (or MCP `collab.share`) opens the session and shows a link like `3daw://join/<ticket>`, with a copy button and a QR code.
   - The link holds an iroh endpoint ticket (endpoint id, relay URL, direct addresses), the project id and a **join secret**.
   - Roles: *editor* (default) or *listener* (read-only).
   - Revoking a link rotates the secret.
2. **Join:** opening the link, or `File ▸ Join…` and pasting it, connects. The joiner receives the project snapshot, then live updates.
   - The arrangement is usable as soon as the document is in. Clips whose media has not arrived show a hatched placeholder with progress (§9.6).
   - Peaks arrive first, so waveforms draw before the audio does.
3. **Everyone edits at once.** There is no locking. Every edit applies locally at once and merges by the rules in §9.3.
4. **Presence:**
   - Each peer has a coloured cursor (playhead-relative position in the arrangement, pointer in the device view) and an outlined selection, both in their colour.
   - Peer avatars sit in the title bar. Clicking one **follows** that peer's view.
   - A knob being dragged by someone else shows their colour ring and name, and moves live.
   - Tokens come from R9: cursor at 30 Hz, 80 ms linear smoothing, 8 presence colours (`hash(user id) mod 8`), outline-only selection.
5. **Transport sync:**
   - Play, stop and locate are shared by default; "Solo transport" detaches you.
   - Tempo and time signature are document values.
   - The playhead position is presence data, and the other peers' engines align to it.
6. **Offline and leave:** every peer holds the whole project. Peers can drop and rejoin, and edits made offline merge on reconnect. A session keeps going without its original host if any connected peer re-shares.

#### Data model
- **Document:** one Loro document per project, saved as `project.loro` plus `updates/*.loro` (R10 §11.1).
- **M1 Entities:** tracks, clips, devices, rack nodes and edges, macros, lanes and sends are **mergeable maps keyed by ULID**, with named fields.
  - Create children with `ensure_mergeable_*` so two peers creating the same child concurrently merge instead of one side's content disappearing.
- **M2 Order:**
  - Track order uses one `MovableList` of track ids, so concurrent moves never duplicate.
  - Ordering inside a container (chains, clips by time) uses a fractional-index `sort` field or the value itself (R10).
  - Hierarchies (track groups, racks nested in racks) use `LoroTree`, which never forms a cycle under concurrent moves. This is tested: the later move is ignored.
- **M3 Leaf items:** automation points, notes, warp markers and shaper curve points are **plain immutable values in a map keyed by id**, e.g. `{t, v, curve}`.
  - Editing one replaces the entry (LWW per item).
  - Concurrent inserts never collide. Read order is by `t`.
  - This rule cuts file size about 3× and load time about 2× compared with one container per item (R6 bench).
- **M4 Scalars:** parameter values, names, colours, mute/solo, tempo and similar are LWW registers. Ties break by Lamport clock, then peer id, so every peer resolves the same way.
- **M5 Not stored in the document:**
  - Presence, drag previews, view state (scroll, zoom, chain vs node view per R7), meters and the playhead.
  - These live in an `EphemeralStore` with a 30 s timeout.
- **M6 Media and opaque blobs:**
  - Audio files, precomputed peaks (R2), plugin state (R5) and samples are content-addressed by **BLAKE3** (the same hash as iroh-blobs and R10's `media/<blake3>.<ext>`).
  - The document stores only `{hash, size, format}`.
- **M7 Graph validity:** concurrent rack edges that form a delay-free cycle are both kept. The engine ignores the later edge by Lamport order and the UI flags it (R7).
- **M8 History:**
  - The project file keeps full history, which gives version browsing and "restore to…" for free.
  - When history exceeds 4× the state size, or on `Save Clean Copy`, a **shallow snapshot** compacts it.
  - Joiners receive a full snapshot by default, or shallow on slow links.

#### Conflict rules for realtime parameters
- **P1 Drag (gesture in progress):**
  - The dragging peer's engine applies values locally right away.
  - The same values stream as ephemeral `drag/<param path> = {v, user, t}` at ≤ 60 Hz, throttled.
  - Remote engines apply the newest preview by timestamp with parameter smoothing, so everyone hears the move.
  - Previews never enter history or the undo stack.
- **P2 Release:** exactly one committed LWW write with the final value. Then the drag key is deleted.
- **P3 Two people on one knob:** both may drag; no hard locks.
  - While both drag, each hears their own drag locally and sees the other's ring.
  - After both release, the committed LWW value wins everywhere, so the result is deterministic.
  - The UI shows a 1 s "⇄ Ana" badge on the knob to the peer whose value lost.
- **P4 Automation recording:** recorded points are batched into one commit every 100 ms, as M3 leaf items. Two people recording the same lane both keep their points.
- **P5 Modulation and macros:** macro *value* follows P1–P2. Macro *mappings* are entities (M1).

#### Undo in a shared document
- **U1** Each peer has its own undo stack (Loro `UndoManager`). **Undo reverts only your own changes, never another peer's.**
- **U2** One user gesture = one undo step: group commits per gesture, including multi-object edits and a whole knob drag.
- **U3** System commits (barriers, probes, migrations, MCP agents running under their own identity) carry origin `sys:*` and are excluded from undo.
- **U4** If another peer has deleted or changed the target of your undo, the undo reapplies only your own delta. Undoing a change to a deleted object is a no-op. Undo followed by redo leaves the document unchanged.
- **U5** The undo stack is in memory per session. Persistent history is browsed through versions (M8), not undo.

#### Transport (iroh)
- **T1** iroh 1.x with an ALPN per protocol:
  - `3daw/collab/1`: document and presence sync frames HELLO(vv), UPDATE, EPH, RESYNC.
  - `iroh-blobs`: media.
  - `3daw/mcp/1`: remote MCP with a scoped token, per R8. Agents appear as presence peers.
- **T2** Authentication and roles:
  - Each install has a persistent iroh secret key, which is its device identity.
  - A joiner proves it holds the join secret in a first-frame handshake (HMAC over both endpoint ids).
  - Listeners' UPDATE frames are rejected.
  - Each peer validates incoming ops: ops from an unauthenticated peer are never imported.
- **T3** Topology:
  - Full mesh of up to 8 editors. Each peer re-broadcasts imported frames, which is idempotent.
  - Peers learn about each other through presence and dial each other.
  - Larger listen-only audiences go through iroh-gossip later.
- **T4** Discovery and relays:
  - Default is n0 DNS/pkarr plus relays during development.
  - Release builds default to **3DAW-run `iroh-relay` and `iroh-dns-server` instances**, unmodified upstream MIT/Apache. Relay URLs can be set in Preferences so self-hosters can use their own.
  - Same-LAN sessions use mDNS lookup and never need a relay.
  - Before printing a ticket, the app waits for `Endpoint::online()` so the ticket includes the relay URL.
- **T5 Threading:**
  - Networking and merges run on the collab runtime and the control thread (R3), **never on the audio thread**.
  - Parameter changes reach the engine through the same lock-free queue as local edits.
  - The UI polls `c3d_changes()` (or gets an event) once per frame.

#### Media sync (§9.6)
- **S1** On record or import, the file is hashed (BLAKE3) and added to the local blob store. The clip's `media` field holds the hash.
- **S2** A peer that lacks a referenced blob fetches it from any peer that has it, in this order: peaks first, then audio for clips near the playhead, then everything else.
  - Transfers are verified (BLAKE3/bao) and resume by range.
  - Content addressing de-duplicates across projects.
- **S3** Recording while others are connected: audio streams to peers as a growing blob after the take finishes. Live audio monitoring is out of scope here (Audiomovers-style streaming is a separate feature).

#### Engine
No document merges on the audio thread. A merge produces a parameter or graph diff that is pushed through the existing graph-update path (R3), with the same allocation rules as a local edit.

#### UI
Covers presence cursors, selection outlines, avatar row with follow mode, knob rings, the share dialog, the join dialog, media progress placeholders and a "Collaborators" panel listing peers, roles, connection type (direct or relay) and RTT. Motion and colours come from `design/tokens.json` (R9).

#### MCP (D13)
- **Tools:** `collab.share {role}`, `collab.join {link}`, `collab.leave`, `collab.peers`, `collab.follow {peer}`, `collab.revoke`.
- **Resource:** `collab://presence`.
- **Agents:** an agent driving 3DAW over MCP edits under its own peer identity and colour.

#### Tests
- **Convergence harness:** N in-process or multi-process peers apply random concurrent op scripts (property-based), then assert identical canonical JSON. The experiment's `run.sh` is the seed of this harness.
- **Golden conflict cases:** the eight cases in §4.2 of R6.
- **Partitions:** drop, reorder and delay frames; kill and rejoin a peer; edit offline, then merge.
- **Performance gates:** remote op apply < 50 µs; a 200-track project loads in < 100 ms; commit → remote p99 < 5 ms on LAN.
- **MCP UX test:** two app instances, agent A drags a knob, and agent B's screenshot shows A's ring.

#### Experiment
`experiments/R6-multiplayer/`: Zig ↔ `libcollab` (Rust: Loro + iroh). Two processes converge in 10/10 runs; p50 0.4 ms; media fetched by hash at 69 MB/s on loopback.

#### Open
See R6 §6.

## 6. Open questions and new decisions needed

1. **Decision: the CRDT is Loro.** Proposed as D-new, which extends D14 without contradicting it. R7 and R10 already assume it.
2. **Decision: one Rust staticlib (`libcollab`) is the collaboration core,** behind a C ABI called from Zig.
   - This adds Rust to the toolchain next to Zig (D7/D8 name Zig and C++/JUCE only).
   - Cost: a cargo build step and about 18 MB of binary.
   - Alternative: write sync and CRDT glue in Zig on top of `iroh-c-ffi` plus `automerge-c`. Rejected in §3.2.
3. **Stop-and-ask (outward-facing):** running 3DAW relays and a DNS server for releases.
   - Hosting cost is per region.
   - We keep them unmodified MIT/Apache to avoid AGPL §13 work.
   - Until then, development builds use n0's public relays, which n0 limits to development and hobby use.
4. **Not yet tested:**
   - Two machines across NAT (hole-punch rate, relay fallback RTT). Needs a second machine; run `MODE=1 ./run.sh` split across hosts.
   - More than 2 peers.
   - The join-secret handshake (T2), which is designed but not built.
5. **iroh-blobs is 0.x and "not production quality"** by its own README.
   - Pin it, and wrap it behind `c3d_blob_*` so we can swap in our own BLAKE3/bao protocol.
   - Its resume and range behaviour across reconnects has not been verified yet.
6. **Size of the Loro snapshot vs Automerge** (4.9 MB vs 0.7 MB for the test project): `project.loro` should be stored compressed (zstd), and joins should send it compressed.
7. **Answers to sibling asks:**
   - R10: media hash = **BLAKE3, the same as iroh-blobs**; history policy is M8.
   - R7: the rack model fits as-is. Params and positions follow M4/P1–P3; cycles follow M7; view mode is presence (M5).
   - R5: plugin state as a content-addressed blob plus a `StateRef` (LWW) fits M6.
   - R9: presence tokens are adopted. A stable colour per user identity is `hash(user id) mod 8`, with a collision bump when two peers in a session land on the same colour.
   - R8: remote MCP over iroh is adopted as T1 `3daw/mcp/1`.
8. **Toolchain notes:**
   - `yrs` ≥ 0.27 needs Rust 1.95 (local Rust is 1.93.1).
   - Pin the Rust version (`rust-toolchain.toml`) next to Zig 0.16 (A3).
   - Add a `cargo deny` licence gate in CI.

## Sources
[1] https://docs.rs/crate/loro/latest · https://github.com/loro-dev/loro (also read: `loro-1.20.0/src/lib.rs`)
[2] https://www.loro.dev/docs/advanced/undo
[3] https://www.loro.dev/docs/tutorial/ephemeral
[4] https://docs.rs/crate/loro-ffi/latest/source/README.md
[5] https://docs.rs/crate/automerge/latest · https://automerge.org/blog/automerge-3/ · https://github.com/automerge/automerge/tree/main/rust/automerge-c
[6] Stewen & Kleppmann, "Undo and Redo Support for Replicated Registers", PaPoC 2024, https://arxiv.org/abs/2404.11308
[7] https://github.com/onsetsoftware/automerge-repo-undo-redo/
[8] https://docs.rs/crate/yrs/latest · https://docs.rs/crate/yffi/latest
[9] https://docs.yjs.dev/api/undo-manager
[10] https://automerge.org/docs/reference/repositories/ephemeral/
[11] https://docs.rs/crate/diamond-types/latest
[12] https://arxiv.org/abs/2409.14252
[13] https://loro.dev/docs/performance · https://github.com/zxch3n/crdt-benchmarks
[14] https://iroh.computer/blog/v1 · https://iroh.computer/blog/iroh-1-1-0
[15] https://docs.iroh.computer/connecting/dns-address-lookup · https://docs.iroh.computer/about/faq
[16] https://docs.iroh.computer/relays/rate-limiting · https://docs.iroh.computer/concepts/relays
[17] https://docs.iroh.computer/iroh-services/relays/self-hosted · https://docs.rs/crate/iroh-relay/latest
[18] https://docs.iroh.computer/languages/c · https://github.com/n0-computer/iroh-c-ffi
[19] https://docs.rs/crate/iroh-blobs/latest · https://docs.iroh.computer/protocols/blobs/
[20] https://docs.rs/crate/iroh-gossip/latest · https://docs.rs/crate/iroh-docs/latest · https://docs.rs/crate/iroh-tickets/latest
[21] https://iroh.computer/solutions/delta-chat · https://webxdc.org/docs/spec/joinRealtimeChannel.html
[22] https://github.com/loro-dev/iroh-loro
[23] https://www.figma.com/blog/how-figmas-multiplayer-technology-works/
[24] https://ableton.github.io/link
[25] https://techcrunch.com/2022/08/09/spotifys-soundtrap-app-for-musicians-introduces-live-collaboration-and-auto-save/
[26] https://inkandswitch.com/local-first/
[27] https://www.gnu.org/licenses/agpl-3.0.en.html · https://www.gnu.org/licenses/license-list.html · https://www.apache.org/licenses/GPL-compatibility.html
