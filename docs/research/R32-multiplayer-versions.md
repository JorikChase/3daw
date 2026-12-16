# R32: Multiplayer between different 3DAW versions

2026-12-16. Research only, nothing implemented. Read against `main` at 4d16a3b.
Section 1 comes from reading the code. **None of it has been run with two different builds.**

## Answer first

- Mixed builds are not just unsupported, they look **destructive**. An older build treats anything newer
  as an invalid edit, "repairs" it, and the repair syncs to everyone.
- Today the only guard is a warning after joining ("some things may differ"), which is too late.
- **Until this is fixed, tester and host should run the same commit.** Save a copy of the project before sharing.
- Smallest fix for the next release: refuse the connection before any data moves unless both sides have
  the same document schema. It is a small change (section 3.1).
- Real cross-version sessions then need peers to exchange their schemas, stop deleting what they do not
  know, and show placeholders.

## 1. What breaks today

### 1.1 How it is encoded

| Part | Encoding | Version marker |
|---|---|---|
| Document | Loro 1.x CRDT. One flat map per entity (`track:<id>`), each field its own key, built by reflection over `core.Project` (`src/core/schema.zig`) | none |
| Order | Loro movable lists (`order:tracks`, …) | none |
| Wire | ALPN `3daw/collab/1`, frames `[kind u8][len u32][payload]`: AUTH, HELLO (version vector), UPDATE, EPH, RESYNC, ACK | ALPN only |
| Ticket | `3daw1.<endpoint>.<project>.<secret>`, exactly 4 parts | `3daw1` |
| Presence | hand-packed bytes in the ephemeral store | byte 0: accepts 2 or 3 only |
| Drag preview | the same op batch as a commit | none |
| Media, plug-in state | BLAKE3 hash and size in the document (`media:`, `blob:`), bytes over iroh-blobs | iroh-blobs ALPN |
| Build id | ephemeral key `build/<user>` (`src/app/netdiag.zig`) | warns only |

The receiver validates every remote op against rules derived from **its own** `core` types (enum names,
value ranges, exact byte lengths): `src/collab/src/validate.rs`. A failing op is merged, then undone by a
local `sys:repair` commit (`repair` in `src/collab/src/lib.rs`). Repair commits are ordinary local commits,
so they are broadcast.

### 1.2 What an older peer does with newer data

| Newer build sends | Older build | Effect on the session |
|---|---|---|
| New field on a known entity | deletes the key; if the entity arrived in the same batch, sets `del = true` | field lost, or **the whole entity is deleted for everyone** |
| New enum value (e.g. a new device kind) | same | value removed; a new device is deleted |
| New entity kind (unknown map) | deletes the root container | content hidden or lost |
| New order list | deletes the list | order lost |
| Fixed-size blob that changed length (D164 did this to Specimen slots) | rejects on length | value removed |
| New presence version byte | `error.Corrupt` | peer invisible |
| New frame kind | ignored | harmless |
| New value in the ticket | "bad ticket" | cannot join |

**Worst case: an older guest joins a newer host.** The first sync is the whole project, validated as
untrusted, and every entity is "new" to the guest's empty document. One added field on `Track` (writes
every field when seeding) would mark **every track deleted**, and that syncs back to the host.

The other direction (newer guest, older host) is milder but still bad: the host deletes what the guest
creates that uses anything new. A newer build *reading* older data is fine: missing keys keep defaults.

If a newer value does slip past (no rules, or the local load path), `decode` keeps the struct default, so
an unknown device kind silently becomes the default kind (`eq` is first in `DeviceKind`). An unknown map
kind in a dump is `error.Corrupt`.

`docs/collab/polish.md` says an older peer repairs unknown `chat:`/`notes` maps "locally". By the code the
repair is broadcast.

This is not a rare case: **57 non-merge commits since 2026-12-06** touched the files that define the schema.

### 1.3 Plug-ins and media

Hashes and blobs do not depend on the app version. Plug-in state is an opaque blob written by the plug-in,
so different plug-in versions are a separate risk. 3DAW already keeps a plug-in that rejects its state as a
pass-through placeholder with the settings kept, which is the right pattern to reuse. Not checked: whether a
peer *without* the plug-in can ever overwrite the shared state.

### 1.4 Saved projects

`project.json` is at `format_version = 9`. A newer version number is refused, which is safe. But:

- optional fields have been added without a bump (`Track.freeze`, `Track.transients`), and the loader uses
  `ignore_unknown_fields`, so an older build **drops them on the next save**;
- an unknown device kind fails the whole load with `BadProject`;
- a guest's Save writes its materialized view, so an older guest's copy loses what it does not know.

Not investigated: how an older build handles a newer R27 history folder (`refs` version 2 is checked and
anything else is `Corrupt`).

## 2. How others do it

**Negotiation**
- ALPN picks one protocol name from an offered list during the TLS handshake
  ([RFC 7301](https://www.rfc-editor.org/rfc/rfc7301.html)); iroh routes each connection by ALPN
  ([iroh protocols](https://docs.iroh.computer/concepts/protocols)). Good for hard breaks, too coarse for
  features, and a mismatch gives no readable reason.
- HTTP/2 peers send SETTINGS first and must ignore settings and frame types they do not know
  ([RFC 9113](https://www.rfc-editor.org/rfc/rfc9113.html)). This is the model for a capability frame.

**Schema evolution**
- Protocol Buffers keep unknown fields and write them back out
  ([proto3](https://protobuf.dev/programming-guides/proto3/#unknowns)).
- Cap'n Proto and FlatBuffers allow appending fields, never reusing or redefining them
  ([Cap'n Proto](https://capnproto.org/language.html#evolving-your-protocol),
  [FlatBuffers](https://flatbuffers.dev/evolution/)).

**CRDTs**
- Loro 1.0 promises a stable encoding ([export modes](https://loro.dev/docs/tutorial/encoding); found by
  search, the page refused a direct fetch). That covers bytes, not **our** schema.
- Yjs and Automerge sync whatever keys exist and leave schema meaning to the app
  ([Yjs updates](https://docs.yjs.dev/api/document-updates),
  [Automerge data modelling](https://automerge.org/docs/cookbook/modeling-data/)).
- Ink & Switch's [Cambria](https://www.inkandswitch.com/cambria/) translates between schemas with two-way
  "lenses". It is a research prototype and far more than we need while changes are mostly additive.

**Apps and games**
- Ableton Link's discovery messages are a versioned header plus `(key, size, value)` entries, and entries
  with no handler are skipped
  ([Payload.hpp](https://github.com/Ableton/link/blob/master/include/ableton/discovery/Payload.hpp)).
- Lockstep games such as Factorio demand the same version and mods
  ([desync wiki](https://wiki.factorio.com/Desynchronization)). We do not need that: we sync a document,
  not a simulation.
- Figma has a central server that orders edits
  ([Figma](https://www.figma.com/blog/how-figmas-multiplayer-technology-works/)), so it controls which
  client versions connect. I found no official account of its version handling. We have no such server, so
  peers must protect themselves.

## 3. Design

Old builds already in the field cannot be changed. **The protection has to sit in new builds: they must
not send data to a peer that would damage it.**

### 3.1 Step 0: handshake and hard gate (next release)

New frame `CAPS` (kind 6), sent by both sides right after AUTH and before HELLO:

```
proto_min u16 · proto_max u16 · schema_id [32] · compat_epoch u16
version str · build str · caps: list of str
```

- `schema_id` = BLAKE3 of the validation rules blob (`schema.rules`). It changes by itself when fields,
  enums, ranges or sizes change, so nobody has to remember to bump it. Different commits with the same
  schema can still play together.
- `compat_epoch` is bumped by hand when a field keeps its shape but changes meaning, which the hash
  cannot see.
- Send and import **nothing** (HELLO, UPDATE, EPH) until the peer's CAPS has arrived and passed.
- If the peer's first frame after AUTH is not CAPS, it is an old build: close. Old builds ignore frame 6,
  so no ticket or ALPN change is needed.
- New guest, old host: show "the host runs an older 3DAW". New host, old guest: the guest only sees a
  time-out (we cannot improve shipped builds); the host shows "Ana needs a newer 3DAW".
- Tests: matching peers join; a peer with no CAPS or another `schema_id` receives no UPDATE.

Size: **S**. Mostly `lib.rs` plus one call to pass the CAPS values in from Zig.

### 3.2 Step 1: keep what you do not understand

1. **Exchange schemas.** When `schema_id` differs but protocol and epoch match, each side also sends its
   rules blob. A receiver validates known keys with its own rules (unchanged) and unknown keys, maps, lists
   and enum values with the sender's. Declared-but-unknown data is merged and left alone. Undeclared junk is
   repaired as now. Peers are already authenticated, and limits on size stay local.
2. **Unknown keys and maps** then survive by construction: `diff` writes only fields that changed, so an
   old peer never rewrites what it cannot see.
3. **Unknown enum values** need a real "unknown" state instead of the default. Materialize a device as
   `unknown` carrying the raw name; never write it back.
4. **Placeholder UI:** "Needs a newer 3DAW (reverb2)". Audio passes through. Moving and deleting work;
   duplicate, copy and freeze are disabled unless they copy the raw document fields. A newer peer can freeze
   the track so older peers hear it.
5. **Format rules** (write them into DECISIONS): only add fields, with defaults; never reuse or redefine a
   name; fixed blobs grow at the end and readers accept longer ones; presence is append-only and readers
   accept higher versions and ignore the tail.

Size: **M** for the validator and schema exchange, **M** for placeholders.

### 3.3 When the gap is too big

| Situation | Result |
|---|---|
| Same `schema_id` | full editing |
| Protocol ranges overlap, same epoch, different schema | full editing with placeholders (after step 1; before it, refused) |
| Different epoch | refused at first. Listener (read-only) later, if wanted |
| No protocol overlap, or a peer without CAPS | refused, with the version needed |

Read-only is only safe if the old build is also stopped from committing repairs, so it has to be enforced
in the new build (ignore that peer's UPDATE frames).

### 3.4 Saved projects

- Bump `format_version` for **every** schema addition, or store `written_by` plus `min_reader` and check
  `schema_id`.
- Opening a project with newer additive content: open it, show placeholders, and make Save go to a copy.
- Load an unknown device kind as a placeholder that keeps its raw JSON, instead of `BadProject`.
- Keeping unknown JSON fields through a save is possible but not worth it before placeholders exist.

Size: **M**.

### 3.5 Compatibility tests

The repo has no `.github` workflows, so start as a local release-checklist script
(`tools/compat-test.sh`) and move it to CI when there is one.

- Add two worktrees: the previous release tag and `HEAD`. Build `src/collab/tools/peer.zig` in each and run
  them over localhost, as `two_process.sh` does (`NET=0`).

| Host | Guest | Must hold |
|---|---|---|
| old | old | converge (baseline) |
| new | new | converge |
| new | old | host's entities and values unchanged after the join and after a guest edit; before step 1: refused, host unchanged |
| old | new | the same, in the other direction |

- `two_process.sh` compares canonical bytes, which will differ across versions. Compare the newer side
  before and after, plus the subset of keys both know.
- Cheaper check for every commit: keep a rules blob and an op dump from each release as fixtures and assert
  the current build loads them.

Size: **M**.

## 4. Order of work

| # | Item | Size | Gives |
|---|---|---|---|
| 0 | CAPS frame and gate (3.1) | S | no more silent data loss |
| 1 | A two-build test reproducing 1.2, plus the gate test | S to M | proof, and a guard |
| 2 | Append-only rules (3.2.5) | S | future builds stay compatible |
| 3 | Schema exchange and non-destructive validation | M | mixed versions can edit |
| 4 | Placeholders | M | unknown devices are safe |
| 5 | Saved-file rules (3.4) | M | old builds stop dropping data |

S = one short agent session, M = one full session.

## 5. Decisions for Jorik

1. Ship the hard gate (step 0) now? It blocks every mixed-build session until step 3 lands, except builds
   whose schema is identical. Recommended: yes.
2. Should mixed versions **edit** (steps 3 and 4), or is "same schema or refused" enough until there is a
   public release? Recommended: gate now, steps 3 and 4 before the first public release.
3. How far back should support go? Recommended: the previous release only, older ones refused.
4. In a mismatch, who decides: always refuse, or let the host admit an older peer as listener?
   Recommended: refuse for now.
