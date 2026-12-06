# R12 — Clay as the layout layer under our WebGPU renderer

Thread R12 · relates to SPEC §4 (UI), D9, D26, D36, D40, D50, D53 · 2026-12-06 · status: **spike done** (`experiments/R12-clay/`)

## 1. Answer in 5 lines

1. Clay **v0.14** (nicbarker/clay, zlib, single C header, 4.4k lines) works from Zig 0.16 through a **70-line hand binding** over `@cImport`. It drives our existing renderer: Clay render commands → `src/ui` draw list → the same Dawn pipeline, tokens and glyph atlas.
2. The transport bar, the EQ device panel (curve + band chips) and the ⌘K overlay (floating, clipped scroll list, chips) were rebuilt in Clay. Layout takes **0.009–0.019 ms**; the frame holds **120 Hz with 0/720 missed** and CPU p50 0.88 ms.
3. Clay ids map cleanly to our **MCP tree**: bounds come for free from `Clay_GetElementData`, and hit-testing goes through `Clay_GetPointerOverIds`, with 39/39 leaves resolving to their own MCP id. A D53 **ZON panel** reflows under live resize, and its layout takes 4 µs.
4. Costs:
   - **Anonymous Clay ids collide**: 15 errors in a 6.5k-element tree, so every element needs an explicit id.
   - Custom-drawn parts (curves, handles, knobs, waveforms) keep our own drawing and hit-testing.
   - Clay's scroll momentum breaks D36, so we keep our own scroll offsets.
   - Authoring goes through `Clay__*` internals, because Clay's macros don't cross into Zig.
5. **Recommendation: adopt for panels + overlays only.** That covers ZON plugin panels (D53), device panels, ⌘K, dialogs, menus and future settings. Keep the hand layout for the arrangement/timeline (time-mapped, virtualised geometry), where Clay adds nothing and costs layout time.

## 2. Findings with sources

- **Release and licence:** [nicbarker/clay](https://github.com/nicbarker/clay), latest tag **v0.14** (2025-06-06), zlib/libpng (vendored with `LICENSE.md`), which is AGPL-3 compatible. The repo is active (pushed 2026-05), with 18.5k stars.
- **Bindings:** [johan0A/clay-zig-bindings](https://github.com/johan0A/clay-zig-bindings) ("zclay" 0.2.2) also pins Clay v0.14, but it re-declares Clay's structs in Zig and follows its own Zig version cadence. **Chosen: a thin hand binding** (`src/clay.zig`, ~70 lines):
  - `@cImport` of the vendored header is the single source of truth, with no extra dependency and no Zig-version pin.
  - The `CLAY()` macro does not cross into Zig, so we call what it expands to: `Clay__OpenElement`, `Clay__ConfigureOpenElement`, `Clay__CloseElement` and `Clay__OpenTextElement`. These are exported, and all bindings wrap them, but they are double-underscore names: pin the version.
- **Zig 0.16 translate-c** fails on `arm_neon.h`. Fix: define `CLAY_DISABLE_SIMD` for the Zig-side translation only; the C implementation still compiles with NEON. Clay's packed enums arrive as `u8` fields and need `@intCast`.
- **Memory:** one fixed arena from `Clay_MinMemorySize`: 6.1 MB by default (8k elements), 12.3 MB at 16k elements and 32k text-cache words. There is no per-frame allocation. Code adds about 122 KB of `__text` (clay.o, -O2).
- **Anonymous ids:** `Clay__HashNumber(childIndex, parentId)` hashes the *sum* of the two, so a 250×20 grid (6,501 elements) produced **15 "duplicate ID" errors**. Indexed explicit ids (`Clay__HashString(label, index, 0)`, no string formatting) gave 0. We want stable ids for MCP anyway (R8), so the rule is simply: id every element.
- **Text:** Clay calls our measure callback, which uses the stb glyph atlas from `src/ui`, so metrics match the hand UI exactly. Clay does no shaping, so the HarfBuzz plan (R4) is unchanged. Text slices must stay alive until the render commands are consumed; per-frame strings go in a frame arena.
- **Scrolling and D36:** `Clay_UpdateScrollContainers` implements drag scrolling **with momentum** (`scrollMomentum`), which is motion D36 forbids. We don't call it: our code owns the offset and passes it as `clip.childOffset`, clamped with `Clay_GetScrollContainerData`. Wheel scrolling is instant. Clay has no other animation.
- **Density and tokens:** sizes, gaps and paddings are plain points, so the dense 11 pt / 17–28 pt row grid reproduces exactly. Corner radii are per corner (we use one value). Borders come as one command per element and we draw them as four rects. Positions are floats: we snap glyph baselines when emitting, as the hand UI does.
- **Floating elements** (⌘K) attach to the root with a z-index and **capture the pointer** (`CLAY_POINTER_CAPTURE_MODE_CAPTURE`): the arrangement under the palette is not hit. Clipped rows outside the list are not hit either.
- **Custom elements** (`CLAY_RENDER_COMMAND_TYPE_CUSTOM`) carry a pointer to our payload: play/stop/record icons, meters, the EQ curve and handles, knobs, XY pad, ADSR. Clay lays out their box; drawing and **sub-element hit-testing (EQ band handles, curve points) stay ours**, exactly as today.

## 3. Options compared + recommendation

| Option | For | Against |
|---|---|---|
| **Adopt for all UI** | One layout system; declarative everywhere | The arrangement is time-mapped, virtualised geometry (200 tracks, 8.5k clips, lanes, fades, presence). Clay would lay out every declared element (0.68 ms for 6.5k elements against our current 0.2–0.9 ms for the *whole* frame) and still needs our own culling, hit-testing and drag logic. Big rewrite, little gain |
| **Adopt for panels + overlays** ✅ | These are box-flow UIs, Clay's sweet spot: ⌘K, dialogs, device panels, **ZON plugin panels (D53)** with reflow on resize, settings, menus. About 3× less layout code, and MCP bounds come for free | Two layout styles in one app; Clay pinned at v0.14 (internal `Clay__*` API); explicit ids required |
| Don't adopt | No new dependency | D53 panels need a flow and reflow engine anyway; writing our own means re-deriving Clay (grow/fit/percent, floating, clip, pointer capture) |

**Recommendation: adopt Clay for panels and overlays** (D53 ZON panels first, then ⌘K, Share/Join, device panels), behind our `kit` layer. Rules:
- every element gets an explicit id, which doubles as the MCP id;
- we own scroll offsets (no `Clay_UpdateScrollContainers`);
- custom elements for anything drawn;
- one Clay context per area;
- pin v0.14 and re-test before any upgrade.

The arrangement, ruler and lanes stay hand-laid-out.

## 4. Experiment

**Built** (`experiments/R12-clay/`, about 1,270 lines of Zig + vendored `clay.h`):
- `clay.zig`: the binding.
- `kit.zig`: declaration builder with defaults, token colours, measure callback, MCP registry plus tree and hit-test, render-command → draw-list converter, custom drawing.
- `screens.zig`: transport, EQ device panel, ⌘K overlay, ZON panel, synthetic tree.
- `zon_panel.zig`: the D53 example parsed with `std.zon.parse`.
- `main.zig`: the window run; `tests.zig`: 5 headless tests.

It reuses `src/ui` (Cocoa window, Dawn renderer, tokens, glyph atlas) and `src/core` read-only.

**Run:** `cd experiments/R12-clay && zig build test` (5/5), then `zig build --release=fast && ./zig-out/bin/r12-clay --all`. Interactive: `./zig-out/bin/r12-clay --screen palette`, or `--screen zon` (resize the window; Esc quits).

**Measured** (M3 Pro, 1440×900 pt @2×, ReleaseFast, 300 runs each):

| Screen | Clay layout mean / p99 | Render commands → draw list | Instances | MCP nodes |
|---|---|---|---|---|
| Transport + EQ device panel | 0.009 / 0.010 ms | 0.059 ms | 2,378 | 27 |
| + ⌘K overlay (floating, clipped list, chips) | 0.018 / 0.023 ms | 0.062 ms | 2,800 | 50 |
| ZON panel (D53) | 0.002 / 0.003 ms | 0.003 ms | 1,452 | 7 |
| Synthetic 250×20 cells (6,501 elements, ¼ with text) | 0.680 / 0.816 ms | 0.019 ms (Clay culls off-screen) | 6,221 | — |

- **ZON:** parse 0.16 ms. Live resize through 900×520 → 640×320 → 480×620: layout 4 µs each, reflowing from side by side to stacked under 560 pt.
- **120 Hz** (main + ⌘K open, pointer moving): 120.0 fps, **0/720 missed**, interval p99 10.3 ms. CPU p50 0.88 / p99 1.15 ms, covering events + layout + draw list + encode + submit and excluding the drawable wait. GPU 0.53 ms/frame offscreen.
- **Hit-testing:** 39/39 leaf elements resolve to their own MCP id (main screen + visible ⌘K rows). Tree: 50 nodes, valid JSON, unique ids, parents first.
- **Code size, same screens** (lines of screen code):

  | Screen | Clay | Hand (`src/ui`) |
  |---|---|---|
  | Transport | 31 | ~84 |
  | Device panel | 38 + ~30 custom EQ drawing | ~135 |
  | ⌘K | 51 | ~160 |
  | **Total** | **~150** | **~380** |

  The hand UI also has about 100 lines of per-screen tree writers, which Clay replaces with one generic 10-line writer. Clay adds a one-time `kit.zig` of ~380 lines, shared by every future panel.

**Screenshots:** `results/clay-main.png`, `clay-palette.png`, `clay-zon-0/1/2.png` (PNG gitignored-size; JPEG previews `results/*.jpg`). The look matches `src/ui`: tokens, Inter, glass overlay, chips, TOP HIT.

## 5. Proposed SPEC text — §4 UI, layout engines

> Two layout engines share one renderer (WebGPU draw list, tokens, glyph atlas):
> (a) **hand layout** for time-mapped views (arrangement, ruler, lanes, piano roll), virtualised and culled per frame;
> (b) **Clay v0.14** (zlib, vendored) for box-flow UI: ZON plugin panels (D53), device panels, ⌘K and dialogs.
>
> Clay rules:
> - every element has an explicit id, which is its MCP id;
> - scroll offsets are owned by the UI (instant, D36; Clay's momentum is never used);
> - drawn content goes in custom elements, with our own sub-element hit-testing;
> - one fixed Clay arena per context; per-frame strings in a frame arena.
>
> Budget: ≤ 0.1 ms Clay layout per panel/overlay at 120 Hz.

## 6. Open questions / new decisions needed

1. **Decision:** adopt Clay for panels and overlays (not the arrangement)? If yes, this becomes the D53 renderer and replaces the planned in-house flow engine.
2. Pinning: `Clay__*` authoring functions are internal API. Upgrade to v0.15+ only with this test suite. zclay could replace the hand binding if it tracks Zig 0.16+.
3. Clay has no flex-wrap (v0.14). ZON reflow is our rule (switch direction under a width). Knob grids that should wrap need a small wrap helper.
4. Multiple Clay contexts (one per area/panel) and their memory (6–12 MB each at current limits) need sizing once areas (D27) land.
5. Text: HarfBuzz shaping later means the measure callback must cache shaped runs (Clay caches by string hash already).
