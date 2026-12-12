# Ableton Link (D139)

3DAW joins Link sessions through Ableton's own open-source
[Link SDK](https://github.com/Ableton/link) (GPL-2.0-or-later; see
[THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)). Link shares tempo, beat phase and,
optionally, start/stop between apps on the same network: other 3DAWs, Live, and any Link app.

## Using it

- **Control bar → Link** (Live layout) or **Settings ▸ Link ▸ Link on**. With other apps in the
  session the switch reads "1 Link", "2 Links", as Live's, and the status line says when one
  joins or leaves. The switch is saved in `settings.zon`.
- **Tempo** goes both ways: change it here and every peer follows; a peer's change becomes this
  project's tempo (a run of them is one undo step, like Tap Tempo). Joining a session takes the
  session's tempo.
- **Play** waits for the session's next bar (quantum = one bar of the time signature), then starts
  on the beat. Alone it starts at once. While playing the transport stays on the session's phase:
  a drift or a locate over 1 ms is corrected by moving the playhead (not while a Nudge is held or
  a tempo change is on its way, and not when a loop of a length other than whole bars wraps).
- **Settings ▸ Link ▸ Start Stop Sync**: Play and Stop are shared with peers that have it on too.
- The **web build** has no Link (a browser cannot do UDP multicast): its switch says so.

## How it is built

| Piece | File |
|---|---|
| Fetch the SDK (pinned tag + commit, asio submodule) | `src/link/fetch-deps.sh` → `src/link/deps/` (git-ignored) |
| Compile `abl_link` (C binding) into a static library | `src/link/build_part.zig` |
| Zig API over `abl_link`, stub when the SDK is missing | `src/link/root.zig` |
| Timeline math (phase, start offset, correction, tempo both ways) | `src/link/math.zig` |
| Audio thread: quantised start, phase lock, Start Stop Sync | `src/engine/linksync.zig`, `engine.zig` `cycleChunk` |
| App thread: tempo, quantum, peers, settings, headless clock | `src/app/link_ctl.zig` |
| UI: control-bar switch, Settings ▸ Link | `src/ui/live_ui.zig`, `src/ui/settings_menu.zig` |
| MCP | `transport_link` |

The audio thread uses only the SDK's realtime-safe path (`captureAudioSessionState` /
`commitAudioSessionState`, a session state made up front); `zig build test-rt` checks it makes no
allocation, lock or syscall. The UI thread uses the app path.

Without an audio device (`--no-audio`) the app runs the engine on the Link clock while Link is on,
so headless instances can be tested against each other.

## Tests

- `zig build test-link`: the timeline math; the SDK's beat/phase/time-at-beat/start-playing
  calls; two Link peers in one process joining over loopback, tempo both ways, phase, start/stop.
- `zig build test-engine`: quantised start alone and with a peer, two engines in phase, a locate
  put back on phase, Start Stop Sync both ways, the realtime tripwire.
- `scripts/usertest_link.py` → [docs/tests/link/](tests/link/report.md): two headless 3DAWs over MCP.
