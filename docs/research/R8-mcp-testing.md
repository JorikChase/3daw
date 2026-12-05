# R8 — MCP, SDK & automated testing

Thread R8 · fills SPEC §10 · decisions respected: D2, D4, D6, D9, D13, D14, D15, D21, D22, D24
Experiment: [`experiments/R8-mcp-testing/`](../../experiments/R8-mcp-testing/) · 2026-12-05

## 1. Answer in 5 lines

1. The MCP server runs **inside every 3DAW process on its own I/O thread**. Every call that touches the project or UI goes through a mailbox that the **UI thread drains once per frame**, under a time budget. Engine commands reuse the UI's lock-free queue to the audio thread, so **MCP never runs on the audio thread and never locks it**.
2. Transport is **Streamable HTTP on `127.0.0.1`**. It speaks the current stateless MCP `2026-07-28` and also the `2025-11-25` initialize handshake. It checks Host and Origin, needs a **per-launch bearer token** published in a 0600 discovery file, and offers a `3daw mcp` stdio bridge for clients that only launch processes. Remote access goes over iroh (D15) with a scoped token. The server never binds `0.0.0.0`.
3. The **UI tree is an accessibility-style tree**. Each node has a stable dotted automation `id` (separate from its localised `name`), a `role`, bounds, visible bounds, states, value and actions. Input is injected through **the same queue as OS input**, so tests exercise the real path. Screenshots come from the last presented frame.
4. Testing has three layers on one surface:
   - **golden-audio** null tests (offline render → residual in dBFS, run across a sample-rate × block-size matrix);
   - a **UX workflow runner** that drives flows and checks every animation against `design/tokens.json` using a motion log the app records itself;
   - pixel/tree snapshots.
5. **Mods are MCP clients with capability-scoped tokens** (any language, out of process). In-process WASM scripting comes later. The native plugin format (D11) gets MCP tools by registering them with the host. There is **no `exec`-arbitrary-code tool**: the Blender bridge shows that denylists fail.

## 2. Findings with sources

### 2.1 MCP protocol state (Dec 2026)
- The current version is **`2026-07-28`**, and it is **stateless**:
  - there is no `initialize`; servers MUST implement `server/discover`;
  - the protocol version and client capabilities travel in each request's `_meta`;
  - `Mcp-Session-Id` and the GET/SSE stream are gone; `ping` is removed;
  - `resources/subscribe` is replaced by `subscriptions/listen`, a long-lived POST answered with SSE;
  - server-to-client requests become multi-round-trip `input_required` results.

  ([versioning](https://modelcontextprotocol.io/specification/versioning), [changelog](https://modelcontextprotocol.io/specification/2026-07-28/changelog), [schema.ts](https://raw.githubusercontent.com/modelcontextprotocol/modelcontextprotocol/main/schema/2026-07-28/schema.ts))
- **Streamable HTTP in 2026-07-28** ([spec](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http)):
  - one endpoint, POST only; GET and DELETE return 405;
  - headers `MCP-Protocol-Version`, `Mcp-Method` and `Mcp-Name` must match the body, or the server returns 400 / `-32020`;
  - **cancellation on HTTP means the client closes the response stream**;
  - progress notifications travel on the stream of the request they belong to.
- **Security in every version:**
  - servers MUST validate `Origin` (return 403), SHOULD bind 127.0.0.1 and SHOULD authenticate ([transports](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports));
  - OAuth 2.1 is optional and aimed at remote HTTP servers;
  - for stdio, credentials come from the environment;
  - for a *local* HTTP server the spec defines no token scheme, so that is our design choice ([authorization](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)).
- **Tool results** ([tools](https://modelcontextprotocol.io/specification/2026-07-28/server/tools)):
  - `image` and **`audio`** content types are base64 with a `mimeType`; a DAW can hand the model a WAV it can listen to;
  - `structuredContent` plus `outputSchema`, with the same JSON repeated as a text block for older clients;
  - `isError: true` marks a tool failure the model can correct; JSON-RPC errors are for protocol faults only.
- **Annotations:**
  - `readOnlyHint`, `destructiveHint` (defaults to true), `idempotentHint` and `openWorldHint` are hints only;
  - clients must treat them as untrusted;
  - `tools/list` must not vary per connection.

### 2.2 How other apps bridge to MCP (public code and docs only)

| App | Shape | Thread | Port / auth | Lesson for 3DAW |
|---|---|---|---|---|
| Blender ([mcp-for-blender](https://github.com/ahujasid/mcp-for-blender)) | Add-on TCP socket + external Python MCP server | Socket threads → `queue.Queue` → one persistent `bpy.app.timers` drain on the main thread. An earlier timer-per-command version silently dropped callbacks. | `localhost:9876`, no auth. Remote binding is behind a warning: "Remote clients can execute Python without authentication or encryption". | One persistent per-frame drain. Never expose `exec` (#261). A denylist "safe mode" was bypassed (#447). Tool-description poisoning (#214). No progress or cancel, and a dead client blocked the socket (#430). |
| TouchDesigner ([touchdesigner-mcp](https://github.com/8beeeaaat/touchdesigner-mcp)) | Node MCP server → WebServer DAT inside TD over REST, defined in **OpenAPI** with generated client and handlers | Inside TD callbacks (main cook thread is implied, not verified) | Port 9981. Host/Origin checks in HTTP mode. Separate API version with a compatibility handshake. | Generate the schema once and derive the tool list, docs and client from it. Version the in-app API separately from the bridge. |
| Ableton Live bridge ([ableton-mcp](https://github.com/ahujasid/ableton-mcp)) | Remote Script TCP server, JSON over a socket | First version: `schedule_message` onto the main thread. Now: a bounded queue drained in the main-thread tick, at most `MAX_COMMANDS_PER_TICK`, with a main-thread assertion. | `127.0.0.1:9877`, no auth | **Per-tick budget, bounded queue with an explicit "queue full" error, deadlines and cancel-on-disconnect** for multi-tick operations. |
| Figma desktop ([docs](https://developers.figma.com/docs/figma-mcp-server/local-server-installation)) | MCP built into the app | — | Streamable HTTP `127.0.0.1:3845/mcp`, a toggle, no token | Built-in plus a fixed localhost URL is the low-friction baseline users expect. |
| JetBrains IDEs ([docs](https://www.jetbrains.com/help/idea/mcp-server.html)) | Built-in, can auto-configure clients | — | Not documented | Dangerous tools (shell) need user confirmation unless "Brave Mode" is on; tools can be exposed one by one. |
| Unity AI Assistant ([docs](https://docs.unity3d.com/Packages/com.unity.ai.assistant@2.6/manual/integration/unity-mcp-get-started.html)) | Relay binary → Editor bridge | — | **Each new client is approved in Editor settings (Accept/Deny)** | First-connect approval is a good UX for local clients. |

### 2.3 UI-tree precedents
- **Chrome AX tree** ([pdl](https://github.com/ChromeDevTools/devtools-protocol/blob/master/pdl/domains/Accessibility.pdl)) has role, name, value and states, but **no bounds**.
- **Playwright aria snapshots** ([docs](https://playwright.dev/docs/aria-snapshots)) render as `role "name" [states]` with partial matching. Playwright MCP adds per-snapshot element refs and optional boxes ([repo](https://github.com/microsoft/playwright-mcp)).
- **Flutter semantics** keeps a separate, non-user-visible **`identifier` for automation** apart from the label ([docs](https://api.flutter.dev/flutter/semantics/SemanticsProperties/identifier.html)).
- **Qt `QAccessibleInterface`** has role, text, rect, states, actions and a value interface ([docs](https://doc.qt.io/qt-6/qaccessibleinterface.html)).
- → Our schema combines these: a Flutter-style stable id, Qt-style bounds and actions, and ARIA-style role and state names, so the same tree can later feed macOS AX and Windows UIA (accessibility for free).

### 2.4 Audio regression testing
- **Tracktion Engine tests** ([TestUtilities.h](https://github.com/Tracktion/tracktion_engine/blob/master/modules/tracktion_graph/tracktion_graph/tracktion_TestUtilities.h)):
  - bit-exact buffer compares, plus peak and RMS checks within a tolerance;
  - every test runs across **{44.1, 48, 96} kHz × {64, 256, 512, 1024} blocks × randomised block sizes**.
- **pluginval** ([repo](https://github.com/Tracktion/pluginval)) runs headless, exits 0 or 1, has strictness levels 1–10, and runs plugins out of process. We should run it on our own native-format plugins and inside R5's host.
- **No published standard for a null-test residual threshold was found.** The dBFS limits below are our own convention, which needs a decision (§6).

### 2.5 Sibling threads
- **R9 hand-over** (side-session note and `docs/research/R9-ux-motion.md`):
  - tokens v0.2.0 change `base` to 160 ms and add `view` (90 ms, opacity only), `morph` (240 ms) and `stagger`;
  - R9 proposes these MCP tests: input → first pixel ≤ 1 frame; view switch ≤ 90 ms + 1 frame; reduced motion ⇒ no non-zero transitions except view opacity; `ui.wait_idle`; `design.get_tokens`.
  - The experiment reads the token file at run time, so it picked up 180 → 160 with no code change.
- **R4** has no widget tree yet (`experiments/R4-ui-webgpu/src` holds render, text and tokens code). R8's stub tree (`src/ui.zig`) is the proposed contract R4 should expose (§5.3).

## 3. Options compared + recommendation

**Threading.**

| Option | Verdict |
|---|---|
| A. Handle MCP inline on the UI thread (poll the socket each frame) | ✗ A slow client or a big body stalls frames. |
| **B. I/O thread + mailbox drained by the UI thread each frame (budgeted)** | ✓ Same model as Blender and Ableton after their fixes. Measured round trip is about 1 frame. |
| C. MCP thread reads shared state under locks | ✗ Locks against UI and engine, risks torn state, and could eventually reach the audio thread. |
| B + **published read snapshots** | ✓ Recommended. The UI thread publishes an immutable tree snapshot each frame (atomic pointer swap), so reads (`ui.get_tree`, `ui.find`) answer without waiting for a frame. Writes still go through the mailbox. |

**Transport.**

| Option | Multi-client | Fits clients | Risk |
|---|---|---|---|
| stdio only | ✗ (one parent process) | Universal | Can't attach to a running instance. |
| **Streamable HTTP on 127.0.0.1 + stdio bridge** | ✓ agents, mods, test runner at once | ✓ (`3daw mcp` bridge for launch-only clients) | Local attack surface, handled by Origin/Host checks + token. |
| Bind a LAN interface + OAuth | ✓ | Few clients | Real exposure. Rejected: remote goes over iroh instead. |

**Localhost auth.**
- **Proposal:** a per-launch token on localhost too, beyond D13's "token for remote".
- Why: Origin and Host checks stop browsers, but other local users and processes on the machine could otherwise inject input.
- The token sits in `~/Library/Application Support/3DAW/mcp/<pid>.json` with mode 0600, alongside the URL. Same-user tools (the bridge, the test runner) read it, so setup stays zero-step.
- On top of that, a first-connect approval prompt (the Unity pattern) for clients that ask for `input` or `write` scopes outside dev mode.
- This is **a proposal that tightens D13**. It needs a decision (§6).

**Mods.**

| Option | Isolation | Latency | Languages | Verdict |
|---|---|---|---|---|
| **MCP client mods (out of process)** | Process boundary + scoped token | ~1 frame per call | Any | **v1** |
| In-process WASM (WAMR, Apache-2.0 with LLVM exception; wasm3, MIT; both AGPL-compatible, to be confirmed in a licence pass) | Sandbox + host-function capabilities | Sub-ms | Any → WASM | v2: custom panels and per-frame scripts |
| Native Zig/C plugin with full host access | None | Best | Zig/C | Only for DSP via the D11 native plugin format, under the audio-thread API. No UI or project access except through registered MCP tools. |
| Embedded Python or JS | Weak | OK | One | ✗ Licence, size, and it is the Blender `exec` problem again. |

**Recommendation:** threading B + snapshots; Streamable HTTP + stdio bridge; token everywhere; MCP-client mods first.

## 4. Experiment

**What was built** — `experiments/R8-mcp-testing/`, Zig 0.16, no dependencies:
- `src/ui.zig` is a stub of R4's window: a retained tree of 18 nodes (transport, browser, arrangement with 3 tracks and clips, detail view), a layout pass, a software rasteriser into a 640×400 RGBA framebuffer with colours from `design/tokens.json`, an input queue, and interruptible animations driven by the token durations and cubic-bezier easings. It records a **motion log** (declared token, measured duration, frames, whether interrupted).
- `src/mcp.zig` is a Streamable-HTTP MCP server on `127.0.0.1`:
  - JSON responses; `2026-07-28` `server/discover` plus legacy `initialize`; `tools/list`, `tools/call`;
  - `resources/list` and `resources/read` for `ui://tree` and `design://tokens`;
  - Host/Origin checks, a constant-time bearer-token check, the `Mcp-Method` header check, and 405 for GET.
- `src/main.zig`:
  - the main thread is the UI thread, a 120 Hz loop that drains the mailbox, then runs input → animation → layout → render;
  - the MCP thread posts `Job`s and blocks on an `Io.Event`;
  - it writes a 0600 discovery file `{url, token}`.
- Tools: `get_ui_tree`, `click` (by id or x/y, through the shared input queue), `screenshot` (window or node → `image/png`), `get_motion_log`, `wait_for_idle`, `set_reduced_motion`.
- `src/png.zig` is a minimal PNG encoder.
- `test/flow_test.py` is a stdlib-only external MCP client and the UX workflow test (31 checks).

**How to run**
```bash
cd experiments/R8-mcp-testing && zig build test && zig build e2e
```
```bash
zig build run -- --port 7480   # then: claude mcp add --transport http 3daw http://127.0.0.1:7480/mcp --header "Authorization: Bearer $(jq -r .token mcp.json)"
```

**Measured result** (Apple M3 Pro, macOS 26.6.2):
- **31/31 checks pass** in 4 consecutive runs (Debug ×3, ReleaseFast ×1).
- **Security:** no token → 401; foreign Origin → 403; rebinding Host → 403; GET → 405; `Mcp-Method` mismatch → 400; discovery file is 0600.
- **Round trip, `get_ui_tree`:** p50 8.1–8.9 ms, max 9.9–16.2 ms. This is **one frame of mailbox wait** (120 Hz = 8.3 ms). A node screenshot takes 2.9 ms, which is a lucky phase. This justifies the per-frame read snapshot in §3.
- **Click → feedback lands in the click frame (0 frames)** in every run: the input rule holds through the injected path.
- **Panel hide (`motion.duration.base` = 160 ms):** measured 160.1–167.3 ms. That is within +1 frame of quantisation, under a tolerance of 2 frames + 2 ms.
  - The easing token (`exit`) is recorded and checked.
  - Input during the animation is not blocked.
  - A reversal mid-flight starts from the current value.
  - Reduced motion gives 0 ms.
- **Payloads:**
  - the UI tree is 9.9 KB of JSON for 18 nodes (about 550 B per node, so about 2–3 MB for a 200-track project with clips: needs `root`, `depth` and visible-only filters);
  - a full screenshot is 1.37 MB as base64 JSON, because of uncompressed stored-deflate PNG; a node screenshot is 6.4 KB;
  - the real implementation needs real deflate or WebP plus a `max_size` argument.
- Pixel checks: the play button pixel equals token `state.play`, and the browser area turns `surface.panel` → `surface.inset` after the hide. Screenshots track UI state.
- **Bugs found by the test on the first run were in the test, not the server.** The test sampled a pixel on the detail panel's edge (y=300). It also read the tree one frame after the click and saw the exit easing's slow start (Δ≈0). Lesson: a UX test must poll with frame-aware waits or a virtual clock, never fixed sleeps.

## 5. Proposed SPEC text — §10 MCP, SDK & automated testing

### 10.1 Behaviour
- Every 3DAW instance (GUI or `--headless`) starts an MCP server at launch. Settings → MCP shows its state, connected clients with their scopes, and an off switch.
- A connected agent shows as a **collaborator with a presence colour and cursor** (D14 presence). Injected input is visible and attributable, and the user can revoke the client from the presence chip.
- Clients that ask for `input`, `project:write` or `engine` scopes get a one-time Allow/Deny prompt (remembered per client name and key). Dev mode and `--headless` skip the prompt.
- Long operations (offline render, export, analysis) report MCP progress and cancel when the client closes the request stream.

### 10.2 Architecture & threads
- **MCP I/O thread(s):** socket accept, HTTP, JSON parse and serialise, base64/PNG encode. These threads never touch project, UI or engine state.
- **UI thread:** owns the project model and widget tree. Each frame it drains the MCP mailbox **after OS input and before animation and layout**, within a budget of **≤ 2 ms or 32 jobs per frame**; the rest waits for the next frame.
  - The mailbox is bounded (256). When full, the tool returns `isError` "busy".
  - After layout, the UI thread publishes an **immutable read snapshot** (tree + project revision) by atomic pointer swap. Read-only tools answer from the snapshot without waiting for a frame.
- **Audio thread:** never runs MCP code and never sees MCP locks or allocations.
  - Engine tools become the same commands the UI sends over the lock-free UI → audio queue (§2).
  - Meters and transport state come from the existing audio → UI rings.
  - An MCP call can never make the audio thread do more than a UI click would.
- **Worker pool:** offline render, export, golden compare and screenshot encode.

### 10.3 Transport & security
- **Streamable HTTP**:
  - bound to `127.0.0.1` (and `[::1]`) only, default port 7480, falling back to an ephemeral port;
  - endpoint `/mcp`; protocol versions `2026-07-28` (stateless, `server/discover`) and `2025-11-25` (initialize);
  - JSON responses for short calls, an SSE response stream for calls with progress;
  - `subscriptions/listen` for `ui://tree`, `project://` and `engine://transport` change notifications.
- **Discovery file** `<app-support>/3DAW/mcp/<pid>.json` (mode 0600): `{url, token, pid, version}`. It is deleted on exit.
- **Auth:** a per-launch 128-bit bearer token is required on every request. Host and Origin must be loopback, otherwise 403. Token comparison is constant-time.
- **Scoped tokens** for mods and remote: `project:read`, `project:write`, `ui:read`, `input`, `screenshot`, `engine`, `render`, `test`, `fs:project`. A minted token carries a subset of these and an optional expiry.
- **stdio:** `3daw mcp` is a bridge that finds (or launches, with `--launch`) an instance through the discovery file and proxies stdio ↔ HTTP. `3daw --headless --mcp-stdio` serves stdio directly for CI.
- **Remote:** the server is never bound to a non-loopback interface. Remote agents connect as an iroh peer (D15) and present a scoped token. *(Proposal; see §6.)*
- **There is no tool that runs arbitrary code.** Extensibility comes from mods (§10.7).

### 10.4 Tool & resource catalogue
Names follow `namespace.verb`. Schemas are defined once in `sdk/mcp-schema.json`, from which the Zig dispatch, docs and a TypeScript/Python client are generated (the TouchDesigner OpenAPI lesson).

| Namespace | Tools (selection) | Scope | Annotations |
|---|---|---|---|
| `project` | `get` (tree: tracks, clips, devices, racks), `find`, `create_track`, `create_clip`, `set` (any model path), `delete`, `undo`, `redo`, `transaction` (batch, one undo step) | project:* | write tools `destructiveHint` where they delete |
| `engine` | `transport` (play/stop/record/locate/loop/tempo), `get_meters`, `set_param` (sample-accurate at a beat position), `render_offline` → WAV resource link, `listen` (short `audio/wav` content for the model) | engine, render | |
| `ui` | `get_tree` (root, depth, visible_only, since_revision), `find` (role/name/id pattern), `act` (semantic: press, toggle, select, set_value, focus, scroll_into_view, open_view), `wait_idle`, `get_motion_log` | ui:read, input | |
| `input` | `pointer` (move/down/up/drag along a timed path), `wheel`, `key` (with modifiers), `text` | input | events enter the OS input queue, tagged `source:mcp` |
| `screen` | `screenshot` (window or node id, `max_size`, png/webp) from the last presented frame | screenshot | readOnly |
| `test` | `clock` (real / virtual: freeze, step N frames), `golden_audio`, `golden_image`, `run_flow` | test | dev/headless only |
| `design` | `get_tokens`, `set_reduced_motion`, `set_theme` | ui:read | |
| `mod` | `register_tool`, `register_panel`, `list` | mod | |

Resources:
- `ui://tree` and `ui://tree/{id}`
- `project://current` and `project://track/{id}`
- `engine://transport`
- `design://tokens`
- `render://{job}.wav`

### 10.5 UI-tree schema (`3daw.ui-tree/1`)
```json
{ "schema": "3daw.ui-tree/1", "revision": 1234, "frame": 98765, "time_ms": 812345.2,
  "window": { "w": 1728, "h": 1117, "scale": 2.0 }, "focus": "arrangement.track.3", "animating": false,
  "root": { "id": "app", "role": "window", "name": "3DAW", "children": [ … ] } }
```
Node fields:
- `id` — stable dotted automation id, built from model ids, not from labels or positions. For example `arrangement.track.{trackId}.clip.{clipId}`. It is never localised.
- `role` — an ARIA-style vocabulary: window, toolbar, panel, button, toggle, slider, knob, listitem, track, clip, device, rack, chain, node, lane, breakpoint, menu, menuitem, textfield. It maps to macOS AX and Windows UIA.
- `name` — the localised label, plus an optional `description`.
- `bounds` and `visible_bounds` — logical px, window space.
- `states` — `visible`, `enabled`, `focused`, `pressed`, `checked`, `selected`, `expanded`, `armed`, `soloed`, `muted`.
- `value` — `{current, min, max, unit, display}` for sliders, knobs and params.
- `actions[]` — what `ui.act` accepts on that node.
- `model` — a link to `project://…` when the widget shows a model object.
- `virtual` — for virtualised lists: `{total, first, count}`. Off-screen items are reached with `scroll_into_view`.

### 10.6 Testing
**Golden audio** (`tests/golden/<name>.{wav,json}`):
- The engine renders offline and deterministically: fixed seeds, denormals flushed, a fixed render block size per run.
- Matrix: {44.1, 48, 96} kHz × {32, 256, 1024, random} blocks.
- Pass criteria:
  - length and latency are exact (PDC);
  - null residual peak **≤ −120 dBFS** for our Zig DSP on the same platform;
  - **≤ −90 dBFS** across platforms and SIMD paths;
  - third-party plugins use a spectral criterion: per-band STFT magnitude delta ≤ 0.1 dB.
- `--bless` rewrites the goldens, with the render parameters and build hash stored in the `.json`.
- Plugins (ours and R5's host) also pass pluginval at strictness ≥ 5 out of process.

**UX workflow runner** (`tests/flows/*.flow.json`, run by `3daw-test` over MCP, headless in CI):
- Each step is one of `act`, `input`, `expect` (tree predicate), `expect_motion` or `snapshot`.
- `expect_motion` checks the motion log entry against `design/tokens.json`: token name, easing name, and duration within [declared, declared + 1 frame] under the virtual clock, or + 2 frames + 2 ms under the real clock.
- Built-in rules run on every flow:
  - input feedback lands in the same frame;
  - no animation blocks input;
  - reduced motion ⇒ every non-instant duration is 0 except `view` opacity (R9);
  - audio- or pointer-bound visuals never appear in the motion log;
  - first pixel ≤ 1 frame after input.

**Image snapshots:** per-node screenshots compared with ΔE ≤ 2 per pixel and ≤ 0.1 % of pixels differing.

**CI:** `zig build test` (unit) → `zig build e2e` (MCP flows, golden audio) on macOS arm64 per PR.

### 10.7 Mods
- **v1: a mod is an MCP client**, in any language, with a `mod.json` manifest: name, version, entry command, requested scopes, and UI panels it draws through `mod.register_panel` (declarative widget JSON rendered by our UI, never arbitrary pixels).
  - 3DAW launches enabled mods as child processes and passes each a scoped token in the environment.
  - Mods may `mod.register_tool` to add MCP tools, which are namespaced `mod.<name>.*` and executed by the mod.
- **v2: in-process WASM** (WAMR or wasm3) for per-frame scripts and custom widgets. It uses the same capability scopes as host functions.
- **Native 3DAW plugins (D11)** may register MCP tools through the host API. These run on the UI thread and are never called from `process()`.
- **What mods may not touch:**
  - the audio thread (except DSP plugins through the plugin API);
  - files outside the project folder and their own data folder;
  - the network (unless granted `net`);
  - other mods' tools;
  - settings for MCP, security or the presence of other users.

### 10.8 Tests (for this section)
- `experiments/R8-mcp-testing` e2e (31 checks) moves to `tests/mcp/`.
- Add later: a mailbox-overflow → "busy" test; a test that an audio-thread xrun count is unchanged under a 1 kHz MCP call storm; a token-scope denial test.

### 10.9 Milestone 1 subset (D21)
Before M1 ships:
- `server/discover`, `ui.get_tree`, `ui.act`, `input.pointer`, `screen.screenshot`, `ui.wait_idle` and `get_motion_log`;
- `project.get`, `create_track`, `create_clip` and `set`;
- `engine.transport`, `render_offline` and `set_param` for the one built-in FX;
- one golden-audio test (that FX device) and one flow (record → play a clip).

## 6. Open questions / new decisions needed

1. **Localhost token (tightens D13).** D13 says "localhost by default, token for remote". R8 proposes a token **on localhost too**, from a 0600 discovery file, which keeps setup zero-step. It also proposes an Allow/Deny prompt for write/input scopes outside dev mode. *Needs Jorik's decision.*
2. **Remote = iroh only?** The proposal is never to bind a LAN interface, and to carry remote MCP over the iroh peer connection with a scoped token. This affects R6's transport design.
3. **Null-test thresholds** (−120 / −90 dBFS, 0.1 dB spectral) are our own convention, because no standard was found. *Confirm, or let R7 set them per device.*
4. **Default port 7480** is arbitrary. Check it for clashes, or go ephemeral-only plus discovery.
5. **The `server/discover` result shape** in the experiment (`supportedVersions`, `capabilities`, `serverInfo`) follows the changelog summary. Check it against `schema/2026-07-28/schema.ts` before M1. `subscriptions/listen` and the SSE progress stream were not built.
6. **R4 contract:**
   - R4's widget tree must give each node a stable `id`, `role` and `bounds`;
   - a node table the UI thread can snapshot;
   - a readback of the last presented frame, as an async GPU copy.
   The stub in `src/ui.zig` is the reference.
7. **Licence pass:** WAMR (Apache-2.0 with LLVM exception) and wasm3 (MIT) for v2 mods. Both are believed to be AGPL-3 compatible; confirm in the dependency licence audit.
8. **Agent-as-collaborator presence** (an agent shows up like a D14 peer) is a small new product decision. *Confirm.*
