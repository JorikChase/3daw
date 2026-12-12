# Ableton Link (D139)

3DAW joins Link sessions through Ableton's own open-source
[Link SDK](https://github.com/Ableton/link) (GPL-2.0-or-later; see
[THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)). Link shares tempo, beat phase and,
optionally, start/stop between apps on the same network: other 3DAWs, Live, and any Link app.

## Using it

- **Control bar → Link** (Live layout) or **Settings ▸ Link ▸ Link on**. With other apps in the
  session the switch reads "1 Link", "2 Links", as Live's, and the status line says when one
  joins or leaves. The switch is saved in `settings.zon`.
- **Tempo** goes both ways: change it here and every peer follows (an undo step, like any edit;
  undoing it sends the old tempo to the session); a peer's change becomes this project's tempo
  without an undo step (D146), and undoing something else does not take it back. Joining a
  session takes the session's tempo. (A History-panel jump to an older state is a change made
  here: that state's tempo goes to the session.)
- **Play** waits for the session's next bar (quantum = one bar of the time signature), then starts
  on the beat. Alone it starts at once. While playing the transport stays on the session's phase
  (not while a Nudge is held or a tempo change is on its way, and not when a loop of a length
  other than whole bars wraps), D145:
  - an error under **1 ms** is left alone;
  - **1–20 ms** (clock drift between machines, a tempo arriving a frame late, a short stall) is
    **glided out**: the playback rate is trimmed by at most **0.25 %** (4.3 cents) until the
    phase lines up (1 ms takes 0.4 s, 20 ms 8 s). Nothing skips: the block is rendered from a few
    more or fewer source samples and resampled (4-point Hermite); a glide takes exactly the
    whole samples it set out to, so it ends back on the plain samples;
  - **over 20 ms** (a long stall, a peer's new phase), and any error right after a locate, a
    start or Link switched on (a new position is not drift), **jumps** the playhead at once.

  While recording the transport is left alone (no glide, no jump: the take stays sample-true).
- **Settings ▸ Link ▸ Start Stop Sync**: Play and Stop are shared with peers that have it on too.
- The **web build** has no Link (a browser cannot do UDP multicast): its switch says so.

## How it is built

| Piece | File |
|---|---|
| Fetch the SDK (pinned tag + commit, asio submodule) | `src/link/fetch-deps.sh` → `src/link/deps/` (git-ignored) |
| Compile `abl_link` (C binding) into a static library | `src/link/build_part.zig` |
| Zig API over `abl_link`, stub when the SDK is missing | `src/link/root.zig` |
| Timeline math (phase, start offset, correction, tempo both ways) | `src/link/math.zig` |
| Audio thread: quantised start, phase lock (glide / jump), Start Stop Sync | `src/engine/linksync.zig` (`LinkSync`, `Glide`), `engine.zig` `cycleChunk`, `renderGlide` |
| App thread: tempo, quantum, peers, settings, headless clock | `src/app/link_ctl.zig` |
| UI: control-bar switch, Settings ▸ Link | `src/ui/live_ui.zig`, `src/ui/settings_menu.zig` |
| MCP | `transport_link` (glides, jumps, trim_ppm; `drift_ms` test hook) |

The audio thread uses only the SDK's realtime-safe path (`captureAudioSessionState` /
`commitAudioSessionState`, a session state made up front) and the glide's buffers are made with
the Link peer, off the audio thread; `zig build test-rt` checks it makes no allocation, lock or
syscall (a glide included). The UI thread uses the app path.

Without an audio device (`--no-audio`) the app runs the engine on the Link clock while Link is on,
so headless instances can be tested against each other.

## Tests

- `zig build test-link`: the timeline math; the SDK's beat/phase/time-at-beat/start-playing
  calls; two Link peers in one process joining over loopback, tempo both ways, phase, start/stop.
- `zig build test-engine`: quantised start alone and with a peer, two engines in phase, a locate
  put back on phase, Start Stop Sync both ways, the realtime tripwire; D145: the resampler takes
  exactly the extra samples and never steps (a 200 Hz sine through glides of ±100, 7, −1 samples
  in odd block sizes), a 5 ms drift glided out in 2 s at −2500 ppm, 30 ms and a locate jump.
- `scripts/usertest_link.py` → [docs/tests/link/](tests/link/report.md): two headless 3DAWs over MCP
  (D146: undo steps of a peer's and a local tempo; D145: a forced 5 ms drift glided out, 30 ms
  jumped).
