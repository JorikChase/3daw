# WS-P — plugins (`src/plugins/`)

R5 port: VST3 + AU through the JUCE 9 headless C shim, CLAP hosted natively in Zig, crash-safe
scanning in child processes, and an out-of-process sandbox (D46) behind the same `Instance` API.
Decisions respected: D8 (JUCE only behind a C ABI, no JUCE UI of ours), D11, D41, D42 (the shim
dylib is AGPL-3.0 because JUCE 9 is AGPL-3.0-only), D46. Status 2026-12-06: phase A done, not wired.

## Integrator steps (phase B)
1. `buildcfg/ctx.zig`: add `plugins: *std.Build.Module = undefined,` to `Ctx`.
2. `build.zig`: `@import("src/plugins/build_part.zig").add(b, &c);` after core (it only needs `c.core`).
   Gives `c.plugins`, `zig build test-plugins`, and installs `zig-out/bin/3daw-plughost`
   (+ `libtdaw_pluginhost.dylib` when built).
3. Engine/app module: `mod.addImport("plugins", c.plugins)`. Nothing else to link: the module
   already links AppKit, Foundation, CoreFoundation and libobjc. JUCE is **not** linked; the shim
   is `dlopen`ed at first VST3/AU use.
4. VST3/AU need `src/plugins/fetch-deps.sh` once (git + cmake + Apple clang; clones JUCE 9.0.6
   into the git-ignored `src/plugins/deps/`, builds `deps/build/libtdaw_pluginhost.dylib` with
   editor support, 10.5 MB). Without it everything compiles and CLAP works; VST3/AU loads return
   `error.FormatUnavailable` and their tests skip.
5. Shipping: put `3daw-plughost` and `libtdaw_pluginhost.dylib` next to the app executable
   (or the dylib in `Contents/Frameworks`). Lookup: env `TDAW_PLUGHOST` / `TDAW_SHIM` → path baked
   in at build time → next to the running executable.
6. Delete `src/plugins/build_dev.zig` and `src/plugins/test.sh` (dev-only stand-ins until step 2).

## API (`@import("plugins")`)
```zig
// scanning (child processes; cache = ~/Library/Application Support/3DAW/plugins.json)
var cat = try plugins.Scanner.scan(gpa, .{});      // ScanOptions: dirs, au, timeout_ms, retry_blocked, full
defer cat.deinit();  // cat.plugins.items: []Info{format, uid, name, vendor, version, is_instrument, n_in, n_out, path, mtime}
                     // cat.blocked.items: crashed/hung/unloadable bundles with reason (shown with "Retry")
// loading
var host = plugins.Host.init(gpa, null);            // reads the cache, never scans
const inst = try host.load(gpa, device.plugin, sr, max_block);   // core.PluginRef; .sandbox picks the mode
// or host.loadWith(..., .{ .sandbox, .offline }) / plugins.loadInfo(gpa, info, sr, max_block, opts)
inst.process(ins, outs, frames);  // audio thread: []const []const f32 → []const []f32, any frames (split by max_block)
inst.latency();                   // samples, atomic
inst.setParam(id, value);         // main → audio SPSC queue (512), applied at the next block
_ = try inst.params(arena);       // []Param{id, name, min, max, default, value, steps}
const blob = try inst.getState(gpa); try inst.setState(blob);
try inst.openEditor(); inst.closeEditor();          // own NSWindow; sandboxed: window owned by the child
if (inst.idle()) rebuildPdc();    // main thread, every UI frame: JUCE pump, CLAP callbacks/restart, latency
inst.crashed(); inst.crashSignal(); inst.missedBlocks();   // sandbox status
inst.deinit();
```
- Param ids are the formats' stable ids (CLAP `clap_id`, VST3 ParamID, AU parameter id). CLAP values
  are plain (`min..max`); VST3/AU are normalized 0..1 (JUCE's view).
- `uid` (= `core.PluginRef.uid`): VST3 = 32 hex chars of the class id (TUID bytes in order; the shim
  reads it from the factory, JUCE only keeps a hash), AU = `type:subtype:manufacturer`, CLAP = plugin id.
  VST3/CLAP need a catalog entry (bundle path); AU loads without one.
- Channels: VST3/AU report all enabled buses (Surge XT Effects: 4 in = main + sidechain); missing
  inputs are fed silence, a mono input feeds both channels of a stereo plugin, a mono plugin output
  is copied to every caller output.
- `idle()` is where a CLAP restart (deactivate/activate after `request_restart` or latency change)
  happens. `inst.needsRestart()` says one is pending: take the instance out of the audio graph
  first (sandboxed instances handle this inside the child with a pause handshake).

## Files
| file | what |
|---|---|
| `root.zig` | exports |
| `host.zig` | `Host`, `Instance`, `loadInfo`, `LoadOptions` |
| `clap.zig`, `clap_abi.zig` | native CLAP host; hand-declared CLAP 1.2 ABI subset (no SDK, no translate-c) |
| `juce.zig` | dlopen'ed shim function table + VST3/AU instance |
| `shim/` | C ABI v2 over JUCE 9 (R5's shim + VST3 class ids, stable param ids, `tdaw_list`, GUI formats) |
| `scanner.zig` | `Scanner`, `Catalog` (JSON cache), child-side scan |
| `sandbox.zig` | shared-memory protocol, parent `Client`, child wait loop |
| `plughost.zig` | `3daw-plughost` (`--scan`, `--list-au`, `--sandbox`) |
| `editor.zig` | NSWindow from Zig via the ObjC runtime |
| `testplug.zig` | CLAP test plugin (64-sample delay × gain, crash and hang params) |
| `tests.zig` | tests below |

## Sandbox design (D46, R5 §2.5)
One `3daw-plughost --sandbox` child per sandboxed instance. Shared memory (`shm_open`, unlinked
once mapped) holds a header, a 512-entry param ring and 16 in + 16 out channels × max_block.
Hand-off: parent writes inputs, bumps `req_seq`, `sem_post`s only if the child declared itself
asleep; the child spins ~4000 iterations, then sleeps on a named semaphore; the parent spins until
`done_seq` or a deadline (0.8 × block time; offline: 10 s). Miss → silence + `missedBlocks()`,
the next block is skipped while the child is still busy. A monitor thread blocks in `waitpid`; a
dead child sets `crashed` (signal kept) and the instance outputs silence forever (reload = deinit +
load). Control calls (load/state/params/editor) go over a socketpair with `SO_NOSIGPIPE` and
timeouts; a hung child is SIGKILLed. Child stdout → stderr, stdin → /dev/null.

## Tests (`./test.sh` now; `zig build test-plugins` once wired)
11 tests, all pass on the dev Mac (2026-12-06), ~4 s:
- CLAP test plugin in process: latency 64 = measured impulse delay, params, gain via `setParam`,
  state round trip into a fresh instance renders identically.
- Sandbox = in-process bit-identical; state/params cross the boundary.
- Sandbox crash: test plugin segfaults in `process` → `crashed()` within ~1.5 ms, signal 11,
  silence, `getState` → `error.Crashed`, host fine.
- Sandbox hang: plugin spins forever → every block returns silence within the deadline
  (worst < 10 ms at 512/48 k), misses counted, not reported as a crash; deinit kills it.
- Scanner: crashing item → blocklisted "crashed the scanner (signal 11)", scan continues in a new
  child; missing bundle blocklisted; cache file feeds `Host.load`.
- Installed (skip if absent): Surge XT Effects CLAP/VST3/AU, in process and sandboxed — latency
  0 = measured; VST3 = AU bit-identical; CLAP = VST3 from block 2 (R5); sandbox = in process;
  state get→set→get byte-identical. Apple AUDelay loaded by `PluginRef` with no catalog.
  Ozone 12 Maximizer VST3: **810 reported = 810 measured**.
- Opt-in `TDAW_TEST_EDITOR=1`: Surge editors open/close as CLAP/VST3/AU, in process and sandboxed.
- Opt-in `TDAW_TEST_FULL_SCAN=1`: every standard location; dev Mac: 34 VST3 + 73 AU + 2 CLAP classes in 18.3 s, 2 blocklisted (Melodyne VST3/AU: not loadable), second pass from cache 0.0 s.

## Gaps / open
- Sandbox: child audio thread is QoS user-interactive, not a realtime thread joined to the engine's
  Audio Workgroup (`os_workgroup`) yet; needs the engine's workgroup handle (phase B).
- One child per sandboxed instance; the shared/per-vendor groupings of R5 §3.3 are not built.
- An in-process crash still takes the app down (unrecoverable); D46's "move to sandbox after a
  crash" needs the engine's per-thread current-plugin marker + crash report (phase B / app).
- No MIDI/note input yet (instruments load and run, but get no notes); no transport info to plugins.
- CLAP: only the main audio port; `clap.params` output events (editor gestures) are dropped, so
  automation recording from plugin editors is not wired; `params.flush` when not processing not used.
- VST3/AU param values are normalized only; no value↔text. Raw `.als` VST3/AU state import (R5 open 4)
  not done.
- CLAP bundles are never unloaded (unloading JUCE-based plugins crashed AppKit later); fine for a DAW.
- Editors: no resize-follow for VST3/AU editors that resize themselves; in-app (docked) embedding
  is the UI's job (needs a container contentView, R5 §2.4). MCP screenshots won't show editors.
- TCC: plugins reading ~/Documents (Surge) are denied under the test runner; the app needs onboarding copy (R5 open 8).
