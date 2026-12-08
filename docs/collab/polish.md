# Collaboration polish

Branch `claude/collab-polish`, 2026-12-08. Builds on the WS-M co-editing core (`src/collab`,
`libcollab`; D14, D15, D37, D38, A5, A9, A11) for two people working on one project (Jorik and his
collaborator). Desktop only: web collab needs the Rust wasm target, which is not approved.

## What changed

| Area | Behaviour | Where |
|---|---|---|
| Presence | Each peer's **playhead** (solid line while they play, dashed while stopped, flag with their initial on the ruler), **viewed range** (band along the ruler's bottom), **cursor**, **selection** (clips, MIDI clips, notes, session slots, selected track) and **open MIDI clip**, in their colour. Drawn in the arrangement, Session grid, Mixer strips and piano roll. | `collab.Presence` v3, `src/ui/collab_ui.zig` |
| Every look | Presence uses only the theme's `presence.1..8` tokens and plain lines/outlines, so all 18 built-in looks draw it (checked per look in the loopback pass). | `docs/collab/shots/B-presence-*.png` |
| Follow peer | Click a peer's avatar to follow them: your arrangement takes their zoom, range and top track, and your piano roll opens the clip they have open. A "Following Ana · Esc to stop" chip shows the state. Esc, your own scroll/zoom, or a click in the editors ends it. | `collab_ui.applyFollow` |
| Per-user undo | Already per user (R6 U1). New: a multi-command edit is **one** undo step for its user while shared, not N steps. Loro groups the commits, and the app closes the group at the end of each frame or when the edit key changes. | `Session.beginGroup/endGroup`, `App.sharedGroup` |
| New models | Session clips/scenes, takes/playlists, automation batches and MIDI depth get a focused concurrency fuzz (4 seeds × 120 rounds, both peers editing the same small project, grouped edits and undo/redo mixed in). Each round asserts byte-identical convergence, zero rejected updates, and that core still accepts edits on the merged project. Every focused Command variant must apply at least once. The existing all-variant fuzz still covers every Command variant. | `src/collab/tests_polish.zig` |
| Slot collisions | Two people filling the same empty session slot at once keep both clips. Core's rule decides which one plays (the first in the track's lists, the same on both peers). The slot shows a count badge, so the hidden clip is not lost silently. | `collab.slotOccupants`, `collab_ui.emitSlot` |
| Media | Clips whose file has not arrived show a striped **"Receiving media 42 %"** overlay with a progress bar. If the transfer stops they show "Media paused at 42 % · retry in 4 s" or "waiting for a peer". Failed and peerless fetches retry with backoff (1 → 30 s). Transfers **resume**: iroh-blobs keeps verified ranges on disk and the downloader asks only for the missing ones. | `Session.fetchDue`, `MediaStatus.retry_ms`, `collab_ui.emitMediaWaits` |
| Reconnect | A guest redials the host after a drop (backoff 0.5 → 15 s). A banner over the arrangement reads "Reconnecting… · 3 changes queued". | `libcollab supervise` |
| Offline queue | Edits made while disconnected land in the local document and sync on reconnect through the version-vector handshake. A new ACK frame tells each peer which of its ops a peer has confirmed, which gives the queued count. "Work offline" (MCP `session_offline`, or a click on the banner) closes links, including media transfers, and refuses new ones until you reconnect. | `c3d_pending_ops`, `c3d_set_offline` |
| Chat + notes | A small **Chat / Notes** panel opens from the top-bar Chat button, which shows an unread count. It is not modal. Messages and notes are stored in the shared document, so they reach a collaborator who was offline and are saved with the project. They are outside every undo stack. libcollab validates remote chat/notes values (lengths, types) like other ops. Notes are one last-writer-wins text, saved on "Save notes" or when the panel closes. | `Session.postChat/setNotes/extra`, `collab_ui.emitChat` |

The workspace tabs move left while you are sharing, so the Chat button and avatars never sit under
them. Motion stays instant (D36).

## MCP

New tools: `session_chat` (messages, notes, unread), `session_chat_send {text}`,
`session_notes_set {text}`, `session_offline {on}`.

`session_status` now also reports:
- `link {state, pending, reconnects}`
- per media `retry_ms`
- per peer `selected_track`, `editor`, `view_start`, `view_end`, `view_track`, `focus_clip`, `ppq`

UI-tree nodes:
- `transport.chat`, `transport.peer.<id>` (`following` state), `arrangement.link`
- `dialog.chat.*` (tabs, log, field, send, notes, save)
- `presence.peer.<id>` values now carry the playhead, view, editor and follow state.

## Wire and file format

Old builds still connect to new ones:
- **Presence v3** appends the view fields; v2 still decodes.
- **ACK** is frame kind 5; older peers ignore unknown kinds.
- **Chat** uses root maps `chat:<id>` + `idx:chat`, and **notes** uses the root map `notes`. Both are in `project.loro`. A pre-polish peer rejects them as unknown maps and repairs them away locally, so both sides should run this build.

## Tests

| What | Command | Result |
|---|---|---|
| Collab unit + iroh tests (11 existing + 8 new) | `perl -e 'alarm 2400; exec @ARGV' zig build test-collab` | 19/19 pass |
| UI (incl. new collab view test) | `zig build test-ui` | 166/166 pass |
| UI, MCP, appcore and app MCP flow suites | `zig build test-ui test-mcp test-appcore test-app` | 215/216 pass, 1 skipped |
| Two app instances on loopback | `zig build && python3 -I scripts/collab_pass.py --out <dir>` | 39/39 pass |

The new collab tests are:
- presence v3 round trip and v2 decoding
- grouped undo
- chat/notes: offline merge, not undoable, oversize remote text rejected
- focused new-model fuzz
- slot collision
- concurrent automation range writes and chord edits
- offline queue and reconnect in both directions (guest offline, host drop)
- a 192 MB transfer cut mid-way: it keeps its verified bytes, shows the waiting state, resumes from those bytes and verifies

The loopback pass launches host "Ana" and guest "Ben":
- Both run `--no-plugin-scan` with `TDAW_COLLAB_NETWORK=local`: iroh uses direct addresses only, with no relay or DNS traffic.
- Each has its own HOME, prefs and project folders.
- The audio device is on but nothing plays.

It checks share/join, the 40 MB take arriving by hash, presence (playhead, viewed range, selection), presence in all 18 looks, follow and Esc, per-user undo, chat, unread and notes, the offline queue and reconnect, `project_get` equality, and zero rejected updates. The pass wrote the screenshots in `shots/`, downscaled to 1440 px, and `shots/report.json`.

## Known limits / follow-ups

- **`--no-audio` playhead:** a locate never lands, because the engine only drains its command queue in the audio callback. Playhead presence therefore needs an audio device (or a pump for the device-less engine). This is existing engine behaviour, not changed here.
- **Notes merging:** concurrent typing in the notes is last-writer-wins on save, not a character merge. A Loro text container would merge, but needs a new op kind in the Zig↔Rust batch.
- **Slot collisions:** they are surfaced, not resolved. Moving the hidden clip to the next free slot would be a new Command.
- **Two machines:** not tested here. NAT, relay and the `n0` network mode are not covered by the loopback pass.
- **App build fix:** the build was broken at eb22ea6 because `palette.zig` used the optional `themeStore()` of the no-GPU window. It is fixed in its own commit on this branch.
