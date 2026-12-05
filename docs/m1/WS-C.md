# WS-C — MCP server (M1)

Owner: WS-C. Code: `src/mcp/`, tests: `tests/mcp/`, build: `src/mcp/build_part.zig`.
Ported from `experiments/R8-mcp-testing/`. Run: `zig build test-mcp` (unit + end-to-end).

## What it is

- **Transport:** Streamable HTTP, JSON responses (no SSE), endpoint `/mcp`, bound to
  `127.0.0.1` only (never a LAN interface; remote = iroh later, D43). Default port **7480**;
  `port = 0` gives an ephemeral port; if 7480 is taken it falls back to ephemeral
  (`Config.fallback_ephemeral`). `SO_REUSEPORT` is *off* so two instances never share a port.
- **Security (D43):** no token on localhost. `Host` must be `127.0.0.1:P`, `localhost:P` or
  `[::1]:P`; an `Origin`, if present, must be `http://` + one of those. Otherwise **403**.
- **Protocol:** `2026-07-28` (stateless `server/discover`, `Mcp-Method` header check) and
  `initialize` for `2025-11-25` / `2025-06-18` / `2025-03-26`. Also `ping`, `tools/list`,
  `tools/call`, `resources/list`, `resources/templates/list`, `resources/read`.
- **Threads:** one accept thread + one thread per connection. They parse JSON, build a typed
  `mcp.Request`, post a `Job` to the `Mailbox`, and wait. They never touch app state.
- **Discovery file:** `~/Library/Application Support/3DAW/mcp/<pid>.json`, mode 0600,
  `{url, pid, transport, version, protocolVersions}`; `Discovery.remove` deletes it on exit.
  `discovery.findInstance` skips files whose pid is dead.
- **stdio bridge:** `mcp.runStdioBridge(io, gpa, .{ .url = null })` for the `3daw mcp`
  subcommand: newline-delimited JSON-RPC on stdin → POST → one line per response on stdout.

## Tools

Generated from `core.Command` by comptime reflection (`src/mcp/codec.zig`). Rule: split the tag on
`_`; the first noun (`track`, `clip`, `device`, `eq`) goes first, then the rest; no noun →
`project_` prefix. All names match the Claude API rule `^[a-zA-Z0-9_-]{1,128}$` (unit-tested). A new `Command` variant becomes a tool automatically, with its schema.

| Command tools (23) | |
|---|---|
| track | `track_add`, `track_remove`, `track_rename`, `track_set_color`, `track_set_gain`, `track_set_pan`, `track_set_mute`, `track_set_solo`, `track_set_arm`, `track_set_input`, `track_move` |
| clip | `clip_add`, `clip_move`, `clip_trim`, `clip_set_gain`, `clip_rename`, `clip_remove` |
| device / eq | `device_add`, `device_remove`, `device_set_bypass`, `eq_set_band` |
| project | `project_set_tempo`, `project_set_view_mode` |

Schema mapping: `Name` → string (maxLength 48), integers → integer (min/max for ≤32-bit),
`f32/f64` → number, enums → string enum, optionals → `["T","null"]` and not required, fields with
defaults → not required, nested structs (`EqBand`) → object, `[N]T` → fixed array.
`additionalProperties: false`; unknown fields are rejected with the field name.
Result: `{ok, command, created}` (`created` = new track/clip/device id or null).

Hand-written tools (17): `project_get`, `project_undo`, `project_redo`, `project_save`,
`project_open`, `transport_play`, `transport_stop`, `transport_locate {tick}`,
`transport_record {on}`, `transport_loop {on, start?, end?}`, `status_get`,
`media_import {path}`, `render_offline {start, end, path}`, `ui_get_tree`,
`ui_click {id | x,y}`, `ui_key {key, shift?, ctrl?, alt?, cmd?}`, `ui_screenshot {id?}` (PNG
image content).

Resources: `project://current`, `ui://tree`, `design://tokens` (`Config.tokens_json`).

Errors: bad arguments and host errors are tool results with `isError: true` and a message
(`NotFound`, `BadValue`, `invalid arguments: MissingField (field \`db\`)`); unknown tool is
JSON-RPC `-32602`.

## Host interface (`src/mcp/host.zig`)

```zig
pub const Host = struct { ptr: *anyopaque, vtable: *const VTable,
  pub const VTable = struct {
    eqBand: fn (*anyopaque, device: core.Id, band: u8) anyerror!core.EqBand, // current band, for partial eq_set_band
    applyCommand: fn (*anyopaque, core.Command) anyerror!core.project.Applied, // History.do(.., 0)
    undo: fn (*anyopaque) anyerror!bool,
    redo: fn (*anyopaque) anyerror!bool,
    projectJson: fn (*anyopaque, *std.json.Stringify) anyerror!void, // = mcp.writeProjectJson(s, &project)
    transport: fn (*anyopaque, Transport) anyerror!void,  // play | stop | locate(tick) | record(bool) | loop{on,start?,end?}
    status: fn (*anyopaque) Status,                         // playhead, playing, recording, loop, meters[]
    importAudio: fn (*anyopaque, path) anyerror!core.MediaId,
    renderOffline: fn (*anyopaque, Range, out_path) anyerror!void,
    saveProject: fn (*anyopaque, path) anyerror!void,
    openProject: fn (*anyopaque, path) anyerror!void,
    uiTree: fn (*anyopaque, *std.json.Stringify) anyerror!void, // schema 3daw.ui-tree/1
    click: fn (*anyopaque, ClickTarget) anyerror!ClickResult,    // .id or .point{x,y}; via the OS input queue
    key: fn (*anyopaque, KeyEvent) anyerror!void,
    screenshot: fn (*anyopaque, arena, node: ?[]const u8) anyerror![]u8, // PNG bytes in arena
  };
  pub fn of(comptime T: type, impl: *T) Host; // builds the vtable from T's same-named methods;
                                              // missing ones answer error.Unsupported
};
```

All methods run on the UI thread inside `mcp.service`. Slices passed in live in the job arena
and are valid only during the call.

## App wiring (integrator)

```zig
var mailbox: mcp.Mailbox = .{};
const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .tokens_json = tokens_json }); // port 7480
var disc = try mcp.Discovery.create(io, null, srv.port);
// UI thread, every frame, after OS input and before animation/layout:
_ = mcp.service(&mailbox, io, mcp.Host.of(App, &app), .{}); // budget: ≤32 jobs or ≤2 ms (R8 §10.2)
// exit (while the UI loop still services, since a connection may be waiting on a job):
srv.stop();
disc.remove(io);
// `3daw mcp` subcommand:
try mcp.runStdioBridge(io, gpa, .{});
```

`service` never blocks: it `tryLock`s the mailbox, runs at most `Budget.max_jobs` jobs or until
`Budget.max_ns` has passed (at least one job per frame), and the rest waits for the next frame.
The mailbox holds 256 jobs; when full, or when the UI thread does not pick a job up within
`Config.pickup_timeout_ms` (10 s), the call returns `isError` "Busy…". The audio thread is never
involved: `transport` goes to the engine through its usual UI→audio queue.

## Connecting Claude Code to a running 3DAW

`.mcp.json` in the project (or `claude mcp add --transport http 3daw http://127.0.0.1:7480/mcp`):

```json
{ "mcpServers": { "3daw": { "type": "http", "url": "http://127.0.0.1:7480/mcp" } } }
```

For stdio-only clients: `{ "command": "3daw", "args": ["mcp"] }` (once the app has the subcommand).

## Tests (`zig build test-mcp`, 17 tests)

- Unit (`src/mcp`): JSON↔Command round trip for **every** `Command` variant (reflection-driven,
  with optionals set and null), defaults on omitted fields, decode errors (missing, unknown,
  wrong type, range, enum, name too long), tool naming + uniqueness, schema for every command
  (required ⇔ no default and not optional), tools/list completeness, Host/Origin checks, hand
  tool argument parsing, mailbox FIFO/bound/cancel, service budget, discovery file (0600,
  found, removed), loopback-only client URLs.
- End-to-end (`tests/mcp/e2e.zig`): real server on an ephemeral port, fake Host owning
  `core.Project` + `core.History` on a "UI thread", MCP client over HTTP: initialize (previous
  version), server/discover (current), notification → 202, tools/list, add two tracks, faked
  import (+ unsupported-format error), add clips, move clip across tracks, trim, add EQ, set
  band, set tempo, error results, undo ×2 / redo, project_get and `project://current`
  verification, transport + status, UI tree/click/screenshot, tokens resource, unknown tool,
  foreign Host → 403, foreign Origin → 403, loopback Origin → 200, GET → 405; plus the stdio
  bridge over the same server.

## Known gaps / notes for the integrator

1. Tool names use `_` (not R8's `.`), since Claude's API rejects dots.
2. `eq_set_band` is a **partial update**: the MCP thread validates the args, the UI thread reads
   the band with `Host.eqBand`, merges only the sent fields over it, then applies `set_eq_band`
   (one undo step). No other command needs this: the remaining defaulted fields belong to create
   commands (`track_add` color/index, `clip_add` offset/name/color — null colour = track colour,
   `device_add` index) or are ignored for their target (`project_set_view_mode.id` with global).
3. Ids are JSON numbers (`u64`); fine below 2^53.
4. `render_offline` runs on the UI thread and blocks a frame for its duration (no progress,
   no worker pool yet; R8 §10.2 wants a worker). Same for save/open.
5. No SSE / progress notifications / `subscriptions/listen`; `listChanged` is false.
6. No read snapshot: read-only tools also wait for a frame (≤ ~8 ms at 120 Hz).
7. Each MCP edit is its own undo step (`coalesce = 0`); no `project_transaction` batch yet.
8. `Server.stop` must be called while the UI thread still services the mailbox.
9. Discovery path is macOS-only (`$HOME/Library/Application Support`), as M1 is.
10. No core changes were needed.
