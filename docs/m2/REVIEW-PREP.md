# Review prep: two-city co-editing build (2026-12-06)

- **Paths**: without `--root`, resources come from `<exe dir>/../Resources` when it has
  `design/tokens.json` (the .app), else the cwd. Fonts: `<root>/src/ui/deps/fonts/…` (dev) or
  `<root>/fonts/…` (bundle). `3daw-plughost` + the JUCE shim dylib are found next to the exe (WS-P).
- **Build id**: `-Dbuild_id=…`, default `<git short hash>-<yyyymmdd>` (`src/app/build_part.zig`,
  `app_build` options). Shown in the window title "3DAW (<id>)", `status_get.build_id`,
  `session_status.build_id` + each peer's `build_id`. Peers exchange it on the presence channel
  (`build/<user>`); a mismatch puts a warning on the status line (never blocks).
- **Connection**: while shared and no newer message (6 s), the status line reads
  "Shared (host|guest) · N connected · path: unknown · RTT n ms · media a/b". RTT = a ping/pong
  round trip through the session's ephemeral channel every 2 s (`src/app/netdiag.zig`); it includes
  collab's presence propagation and frame pacing (≈200 ms on one Mac), so it is an upper bound,
  not the network RTT. `session_status.connection{path, rtt_ms, summary}`, per-peer `rtt_ms`.
  **Direct vs relay is not available**: libcollab has no connection-info call (WS-M ask:
  `c3d_conn_info(peer) → {direct|relay, rtt_ms}` from iroh's `Endpoint::conn_type`/`latency`).
- **Logs**: `~/Library/Logs/3DAW/3daw-<yyyymmdd-hhmmss>-<pid>.log`, newest 20 kept. Every `std.log`
  line (stderr too) + startup (build id, macOS version, resources, audio device, rate, buffer), jobs,
  session share (ticket with the join secret replaced by `<redacted>`)/join/close, collaborator
  joined/left, build mismatch, media fetch start/received/failed (path + bytes only), sanitizer
  clamps, plugin crashes, errors. No audio, no file contents. ⌘K "Reveal logs in Finder".
- **Crash breadcrumb**: SIGSEGV/SIGBUS/SIGILL/SIGABRT → one last line "CRASH signal N; last
  activity: …" (last command / UI request / long job), written with `write(2)`, then the default
  action (macOS crash report as usual).
- Tests: log file + rotation + redaction + crumbs (unit); co-edit test checks build ids, RTT and the
  summary. Not tested: an actual crash, a real two-city network (relay path).
