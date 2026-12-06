# M2 phase B, part 2: co-editing wired (WS-M → app)

Status 2026-12-06: green against the committed `src/ui` (scratch copy: `zig build test` 172 pass,
5 skips, incl. collab 7/7 and app-flow 9/9). Nothing committed.

## App (`src/app/app.zig`)
- `share` (UI) / `session_share` (MCP): fresh `collab.Session` in the project folder (old
  `project.loro` and `.collab/` removed first), `seed` from the open project, ticket kept for the
  Share dialog (`ui.Presence.ticket`). Local `core.History` is dropped while shared.
- `join{ticket}` / `session_join{ticket, folder?}`: a long job (worker thread) joins into a new folder
  (`Shared.3daw`, `Shared 2.3daw`…), materializes, then the UI thread installs it; media arrive by
  hash and are loaded into the store as each file lands ("Media n/m received" message).
- While shared: every command → `Session.apply(cmd, user)`, undo/redo → `Session.undo/redo(user)`;
  per frame `poll()`; on a change `materialize` → sanitize → local drag re-applied → `overlayDrags`
  → engine republish. UI drags (coalesce ≠ 0) → `Session.drag` + local apply; `release` when the key
  changes, another command comes, or 150 ms pass without a new value.
- Presence: `win.localPresence()` → `setPresence` (collab throttles to 30 Hz); `peers()` (self
  excluded) → `win.frameWith(…, Presence{peers, sharing, ticket})`.
- Media: imports and recorded takes are renamed to a peer-unique `media/<8 hex>-name.wav`, then
  `Session.addMedia` (BLAKE3); samples are stored under the shared id.
- `leave_session` / `session_leave`: `project.loro` saved, session closed, project kept, fresh History.
  Opening/creating another project leaves the session first.
- `project_file` never writes `.collab/` or `project.loro` (it writes only `project.json`; Save As
  copies only media files), so nothing needed changing there.

## Safety (`src/app/sanitize.zig`)
Every rebuild from the shared document is clamped to core's ranges before the engine or UI sees
it: non-finite or out-of-range gains/pans/tempo/sample rates/EQ bands, fades past the clip,
offsets past the media, invalid shapes (→ default), bad names, and clips without a length (dropped
from the view). Count in `session_status.sanitized` and the log. Unit test + app test with a hostile
peer writing NaN gain, pan 40, a fade of 2^50 ticks and an invalid shape straight into the doc:
clamped (gain 0, pan 1, fade = clip length), engine renders finite audio.

## MCP
`session_share` → `{ticket}`, `session_join{ticket, folder?}` (long job), `session_leave`,
`session_status` → `{role none|host|guest, user_id, ticket, revision, connected, sanitized,
peers[{user_id, name, colour, me, cursor, playhead, playing, selection}], media[{id, path, state,
done, total, loaded}]}`. `status_get.message` carries join/media messages.

## Test (`tests/app/flow.zig`)
Two Apps in one process, `.local` iroh, MCP servers on two ephemeral ports, each with its own UI
thread: host builds a song and shares; guest joins (≈25–60 ms); both add tracks, host imports media
mid-session, guest pans a host track, host sets gain; the guest loads the host's media by hash and
uses it in a clip; project JSON converges byte-identically (doc revision aside); host undo reverts
only the host's gain (guest's pan stays); both render the same WAV; guest leaves and keeps editing
locally. No windowed co-edit test (two windows in one process is not cheap with the current UI).

## Notes
- `src/mcp` needs no `collab` import (the Host interface stays plain); only app + tests import it.
- The sanitizer runs on the app's view; the document itself keeps the hostile values (WS-M:
  per-op validation in libcollab would stop them at import).
