# Plugin parameters, modulation and panels — architecture

Status: design, 2026-12-06. Decisions D51–D54. Builds on D11, D41, D46, R5, M2 phase B3.

## 1. Parameters as first-class targets (D51)

```
ParamAddr = { device: core.Id, param: u32 }     // plugin param id, or a built-in device's param index
```

- **Core:** a `Param` table per device holds `{addr, name, min, max, default, steps, unit}` (filled from
  `Instance.params()` for plugins, from a static table for EQ/Shaper). Every lane, modulator, macro
  mapping and MCP call names a `ParamAddr`. Built-in devices get the same treatment, so one code path
  drives everything.
- **Automation lanes** generalise the M2 shaper `Lane`: `Lane{ target: ParamAddr | track gain/pan, kind:
  automation | shaper, points/shape }`. Points are ticks + value + bend (same curve math as shapes).
- **Capture from native editors:** VST3 `performEdit`/`beginEdit`/`endEdit`, AU parameter listeners
  and CLAP `params.flush` output events are forwarded from the plugin host to the UI thread as
  `param_touch {addr, value, begin|change|end}`. With record armed this writes automation
  (latch/touch); without it, it updates the panel and is synced to collaborators.

## 2. Modulation (D52)

```
value(t) = clamp( automation(t) + Σ modulator_i(t) · depth_i , min, max )
```

- **Modulators** live on a track (or rack): LFO (shape from the shaper engine, tempo-synced), envelope
  follower, ADSR (triggered by MIDI later), random/S&H, macro knob. Each has `{id, kind, params,
  routes: [{addr, depth, bipolar}]}`.
- **Engine:** evaluated per block on the audio thread into a small per-param offset buffer
  (sub-block resolution 32 samples, interpolated). Delivered to plugins as:
  - CLAP: `CLAP_EVENT_PARAM_MOD` (non-destructive modulation, sample-accurate) — the plugin's own
    value stays at automation, so its editor shows the base value.
  - VST3/AU: timed parameter events in the JUCE shim (base + offset), sent only when changed by more
    than one step of the parameter's resolution. Requires shim ABI v3 (timed event list per block).
  - Built-in devices: read the offset buffer directly.
- **UI:** drag a modulator's handle onto any knob (ours or a panel's) → route; the knob shows a
  modulation ring; Alt-drag sets depth. D36: rings show the live value, nothing animates.
- **MCP:** `modulator_add`, `route_add{modulator, addr, depth}`, `lane_add_param{addr}` come for free
  from core commands.

## 3. 3DAW panels (D53)

A panel is a ZON file read once into typed Zig structs, rendered by our UI with tokens:

```zig
.{
    .plugin = "com.xfer.serum2",          // CLAP id / VST3 class id / AU triple
    .version = 1,
    .size = .{ 640, 320 },                 // logical pt; the panel scales and reflows
    .sections = .{
        .{ .title = "Filter", .widgets = .{
            .{ .knob = .{ .param = 412, .label = "Cutoff" } },
            .{ .knob = .{ .param = 413, .label = "Res" } },
            .{ .xy = .{ .x = 412, .y = 413 } },
        } },
        .{ .title = "Env", .widgets = .{
            .{ .curve = .{ .attack = 101, .decay = 102, .sustain = 103, .release = 104 } },
        } },
    },
}
```

- **Widgets (v1):** knob, slider, toggle, menu (stepped params), xy, curve (ADSR / generic), meter
  (plugin output), label, group, spacer. New widget types are Zig code in `src/ui/panels/`.
- **Where they live:** `~/Library/Application Support/3DAW/panels/<plugin-uid>.zon` (user), shipped
  defaults in the app, and per-project overrides in `<project>.3daw/panels/` (synced to collaborators).
- **Fallback:** without a file, the generic parameter grid (M2) is shown; "Save as panel" writes a
  starter ZON from it.
- **Hot reload:** the file is watched; edits apply on the next frame.
- **MCP:** `panel_get{uid}`, `panel_set{uid, zon}` (validated against the schema, errors with line
  numbers), `panel_suggest{uid}` returns the parameter list grouped by name prefixes, so Claude can
  draft a panel ("make me a panel for Serum's filter section").
- **Native 3DAW plugins (D41):** the `com.3daw.ui` extension ships the same ZON, so their UI is a panel.

## 4. Native editors: dock or float (D54)

- In-process plugin: its `NSView` is added as a child of a 3DAW area (an "Editor" editor type in the
  Blender-style area system, D27), sized to the area; plugin resize requests resize the area where
  possible, otherwise the editor scales/scrolls inside it.
- Sandboxed plugin: floating window (cross-process view embedding is not public API on macOS).
- MCP screenshots blank native editor rects with a label unless Screen Recording is granted (R5 §6).

## 5. Build order (proposed M3 slice)

1. Core: `ParamAddr`, param tables, generalised lanes, modulators + routes, commands.
2. Plugin host: param-change capture from editors (all formats), shim ABI v3 timed events, CLAP
   param_mod, per-thread "current plugin" crash marker (M2 gap).
3. Engine: automation + modulation evaluation, offset delivery, golden tests (automation ramp on a
   CLAP test-plugin param = analytic reference; modulation offset sample-accurate).
4. UI: automation lanes for any param, modulator strip, drag-to-route, modulation rings, panel
   renderer + ZON loader + hot reload, docked editor area.
5. MCP tools + tests; a shipped example panel for Surge XT Effects.
