# Themes (D29, D59, D76, D77)

3DAW's look is data. A **theme** is a JSON file in `design/themes/` that extends
`design/tokens.json`: colours, per-tool neons, shapes, frames, materials, control styles, type,
data-drawing styles, density, glow and global colour transforms. Layout, ids, hit targets and
behaviour are **not** themeable: a theme changes how the UI looks, never where things are or
what they do.

Shipped themes:

| id | name | what it is |
|---|---|---|
| `classic` | **Classic** (default at start-up, D77) | Live-style: Studio Dark re-tuned to the Live 12 Default Dark Neutral Medium lightness ladder measured in R18 §3.2 (D74), re-tinted with 3DAW's cool grey; mid-dark surfaces separated by darker gaps, soft grey text, colour for state only. Accents are 3DAW tokens; no Live hex value is stored |
| `console` | **Console** (D76, one click away) | R14 rev 3 look C: framed instrument modules on dark navy plates, chamfered frames with neon rims, inner rims and screws, a neon per tool, LED-cell data, 7-segment readouts, glowing dial rings, dotted glowing curves |
| `terminal` | Terminal (R14 look A, built-in) | black, 1 px hairline boxes with titles inset into the top edge, dot-grid displays, monochrome greys (track colours drawn as greys) plus one acid neon; numeric drag fields with a 1 px value rule instead of dials, rule bars, square handles, 1 px line data, no glow |
| `field` | Field (R14 look B, built-in) | borderless: every display is the tool's solid neon field with ink terrain data and a fat white curve; rounded dark cards with neon pill tabs, pill keys, fat sliders, disc handles, solid GR bars, no glow |
| `minimal` | Minimal (D64 "3DAW Minimal", D58 Raw skeleton) | near-black, no module frames, hairline display wells only, square corners, per-tool neon on data and set values only, thin value arcs, plain-text titles, line data, no glow |
| `3die`, `3die-specimen`, `3die-amber`, `3die-phosphor`, `3die-mono`, `3die-paper` | **3die** (D79, R17, experimental) | yellow-led dot-matrix data look in six variants: 3DAW Dot readouts, `> NAME` tags, status line, specimen-map browser, orb launcher next to ⌘K, outlined dot watermark. See `docs/theme/3die/README.md` |
| `soft-console`, `soft-console-light` | Soft Console (D95 experiment) | pastel hardware: violet-grey plates (or lavender paper), pastel clips and tools, peach / terracotta accent, 6/10 pt radii. Classic drawing (skin `studio`) |
| `arcade` | Arcade (D95 experiment) | saturated, game-like: deep indigo, candy-bright clips, tools and meters, yellow accent, 6/9 pt radii |
| `warm-paper` | Warm Paper (D95 experiment) | light: cream paper, ink text, mid-saturated clip colours that read on paper, vermilion accent, 5/9 pt radii |
| `nocturne` | Nocturne (D95 experiment) | dark blue-green with jewel tones at medium lightness, topaz accent, 5/8 pt radii |
| `vantage` | Vantage HUD (D195) | near-future HUD: near-black violet, violet accent, one diagonal corner cut, stepped knob scales; the Synth Station gets HUD drawing of its own. Study: `docs/ux/hud-look-study.md` |
| `studio-dark` | Studio Dark | the original look: `tokens.json` dark, flat grey panels, no frames, line data |
| `studio-light` | Studio Light | `tokens.json` light |

The workspace presets are built in their own threads (D76); they are theme files on this same
format. 3die (D79) adds the `die` skin and keys below.

### Skins: one instrument drawing, many looks

`skin` (`studio` / `console` / `terminal` / `field` / `minimal` / `die` / `hud`) picks the drawing family.
`studio` (Classic, Studio Dark/Light) keeps the original panel drawing. Every other value uses
the one instrument drawing (`skin.zig`, `console_ui.zig`, `console_eq.zig`, `console_fx.zig`
and the instrument paths in the tool panels), and that drawing reads the rest of the look:
frames (`none` / `line` / `rim`), knob form, bar and meter style, tab style, data styles and
the display well. So Terminal, Field and Minimal are theme files, not forks (R14 §4.6). A theme
without `skin` whose devices have `rim` frames is treated as `console`.

## Using themes

- **Workspace menu (D122, replaces the D77 top-bar toggle):** the grid button right of the
  Settings gear ▸ **Look: <current>** lists every look, the current one checked. MCP:
  `ui_click transport.layouts`, then the `Look: …` item. Classic stays the default (D77): the look
  closest to Live's default dark grey (measured in `docs/tests/live-default/report.md`).
- **Start-up:** `3daw --theme <id>` (default `classic`). Bench: `zig build bench-ui -- --theme <id>`.
- **⇧Space:** `Toggle look: Classic / Console`; or type `look`, `theme` or a look's name (fuzzy:
  `clsc`, `soft cons`): rows `Look: Classic`, `Look: Console`, `Look: Studio Dark`, … switch the
  whole UI instantly (D36).
- **MCP:** `ui_theme_list`, `ui_theme_get` (id, chain, warnings, resolved look, tool neons),
  `ui_theme_set {id}`, `ui_theme_patch {json}` (a live layer of theme keys over the current
  theme, D29; `"{}"` clears it; not saved).
- **Hot reload:** the current theme's files (its whole `extends` chain and `tokens.json`) are
  polled every 300 ms; saving a file restyles the running app on the next frame. A broken edit
  keeps the last good version and reports the error in `ui_theme_get`.

## Making a theme

1. Copy `design/themes/console.json` (or start from `{}`), give it an id (= file name) and a name:
   ```json
   { "$theme": { "id": "neon-night", "name": "Neon Night", "extends": "console", "variant": "dark" } }
   ```
2. Override only what you want; everything else comes from the parent. `extends` stacks
   (`neon-night` → `console` → `studio-dark` → `base`); `base` is `tokens.json` with the
   `variant` (`dark` / `light`).
3. Run `3daw --theme neon-night`, or `ui_theme_set {"id":"neon-night"}`, and edit the file live.
4. `ui_theme_get` lists guard-rail warnings (R14 §5.4). A failing theme still loads.

### Keys

| key | contents |
|---|---|
| `color` | any `tokens.json` colour key (`bg.app`, `surface.panel`, `text.primary`, `accent`, `focus.ring`, `state.record`, …) plus the look's own: `device.body`, `display.well`, `device.line`, `device.rim`, `screw`, `ghost`, `track.plate`, and `clip.tint` (0..1) |
| `clipColors` | the 16 clip colours |
| `radius` | `sm`, `md` |
| `meter` | D95: meter colours, low → clip: a list of up to 4 colours, or `{"stops": [{"db", "color"}, …]}` as in `tokens.json` (dB points stay unless given). LED meters (`control.meter: led`) keep their fixed LED colours |
| `tool` | per tool neon `a` and dim `b` (b defaults to `a` mixed 80 % into `display.well`): `eq`, `compressor`, `limiter`, `multiband`, `delay`, `saturator`, `reverb`, `tune`, `shaper`, `goodizer`, `plugin` (A44), `analyzer` (D79: the analysis devices) |
| `family` | `of: {tool: family}` with families `spectral`, `dynamics`, `time`, `pitch`, `other`; `colors: {family: ["#…", …]}` assigns a family's tool neons in tool order ("bundles") |
| `shape` | per element class (below): `corner` (`square` / `round` / `chamfer`, or `[TL, TR, BR, BL]`), `size` (pt, or per corner), `frame` (`none` / `line` / `rim`), `stroke`, `inset`, `inner`, `brackets`, `screws`, `tab`, `material` (`flat` / `gradient` / `scan` / `dots` / `grid`), `mat` (strength), `glow`. Qualified: `device[limiter]` narrows to one tool |
| `skin` | drawing family: `studio`, `console`, `terminal`, `field`, `minimal`, `die` (3die: instrument drawing + the `die` extras), `hud` (instrument drawing; the Synth Station draws its HUD details) |
| `die` | D79 3die extras (skin `die` only): `status`, `specimen`, `orb`, `round` (bools), `watermark` (text), `watermark.alpha`, `chevrons` (3 colours), `hot` (colour) — see `docs/theme/3die/README.md` |
| `control` | `knob` (`dial` Console tick ring; `field` Terminal drag field with a 1 px value rule; `slider` Field fat slider; `ring` / `wedge` / `disc` a thin value arc), `ticks`, `bar` (`fill` / `outline` LED cells / `rule` hairline + 1 px rule), `meter` (`bar` / `led`), `handle` (`disc` / `ring` / `square` / `diamond`), `segment`, `gap` (LED cell length and gap, pt), `tab` (`notch` / `inset` / `pill` / `text` / `tag`: how module, editor and clip titles sit; `tag` = 3die `> NAME` specimen tag) |
| `type` | `case` (`asis` / `upper`, for hand-placed labels), `numerals` (`font` / `seg7` / `dots`: 3DAW Dot 5×7), `readout` (7-segment digit height, pt) |
| `viz` | `spectrum`, `waveform`, `gr`, `pitch`, `curve` — each `line` / `terrain` / `cells` / `dots`; `curve.width`, `fill.top`, `cell` `[w, h]` pt, `dataColour` (`tool` / `frequency`); `well` (`dark` near-black well / `tool` the tool's neon field with ink data, R14 `surface.tool`), `data` (`tool` / `text`: colour of data masses on a dark well), `curveInk` (`text` / `tool`: colour of the main curve), `monochrome` (draw track and clip colours as greys; the project keeps its colours) |
| `density` | `unit`, `row`, `gutter`, `margin` (see "What a theme cannot change") |
| `glow` | global glow amount (A40: 0 in Studio; Console 1). Multiplies every glow radius |
| `transform` | A52, FL-style, applied to every colour after the stack: `hue` (degrees), `saturation` (×), `lightness` (−1..1), `contrast` (×, around mid grey). Data ramps (waveform colour presets) are not transformed in v1 |

Element classes: `panel`, `device`, `display`, `control`, `chip`, `button`, `header`,
`area.header`, `track.header`, `clip`, `transport`, `readout`, `overlay`.

Reserved for later (accepted, ignored): `frame`, `material` (top level), `glyphs`, `backdrop`.

### What a theme cannot change

- **Layout:** sizes in `tokens.json` (`size.*`, `type.size.*`, overlay geometry) are reset to the
  base after the stack resolves (`theme.lockLayout`), so areas, rows, hit targets and fonts stay
  put. `src/ui/theme_test.zig` renders the workspace and every tool editor with Studio and with
  Console and requires byte-identical MCP trees and hit nodes.
- **Density** therefore drives only what sits inside fixed rects (frame insets, cell pitch); a
  denser or airier *layout* is a workspace preset (D60), not a theme.
- **Ids, the MCP tree, the keyboard map, behaviour, value mapping**, and timing (D36).
- **Fonts:** v1 has Inter only (atlas faces are fixed at start-up). Upper-case labels apply to
  hand-placed text, not to text that sizes a layout box. Theme fonts need atlas reloads (later).
- **Semantic colours** stay recognisable: guard rails warn when `accent`, `focus.ring`,
  `modulation`, `automation`, `state.record`, `state.warn` come within ΔE76 20 of each other,
  when text is under 4.5:1, when a tool neon is under 3:1 on `display.well`, or when the focus
  ring is transparent (D57).

### D95 theme experiments

Soft Console (+ Light), Arcade, Warm Paper and Nocturne are in Layouts ▸ Looks and ⌘K `Theme: …`.
They keep Classic's drawing and change colour, radius and meter colours only, so the layout
invariance holds. Every text token passes AA on every surface, meters and tool colours 3:1 on their
wells (`src/ui/theme.zig` "D95" test; `python3 -I scripts/theme_contrast.py <ids>` prints the
numbers). Screenshots and the comparison: `docs/tests/theme-experiments/report.md`. Classic stays
the default.

## Renderer primitives (R14 §6)

All on the one-pipeline instanced renderer (`src/ui/draw.zig`, `src/ui/ui.wgsl`); CPU helpers in
`src/ui/prim.zig`; theme-driven widgets in `src/ui/skin.zig`.

| primitive | what | how |
|---|---|---|
| `Kind.shape` | rect SDF v2: per-corner square / round / chamfer with its own size, stroke-only mode, materials (gradient, scanlines, dots, grid), outer glow | corner kinds and glow radius in the high bits of `Instance.kind`, sizes in `uv`; chamfer = a 45° plane in the corner quadrant |
| `Kind.plot` | AA polyline, fill to the floor (terrain), fill from the top (GR), LED cells (from the floor or hanging), dotted curve, glow | samples in a per-frame storage buffer (binding 6) with a 4-float header (plot rect); line and dot curves are split into tight chunk quads, so the fragment work follows the curve |
| `Kind.arc` | ring segment (butt / round caps) or tick ring (dial scales), glow | angle range + thickness + tick step in `uv` |
| glow | additive halo around shapes, plots and arcs | written with alpha 0: under premultiplied `One, OneMinusSrcAlpha` that is a pure add — no blur pass, no extra pipeline |
| dot columns | Console waveforms | flag on the D49 audio body kinds, pitch in `radius` |
| `seg7`, `ledBar`, `tab`, `brackets`, `screw` | 7-segment readouts (with ghost 8s), LED bars, header tabs, frame brackets, screws | built from `shape` instances |

Checks: `zig build golden-ui` (34 GPU pixel checks, writes `docs/theme/primitives.png`, times a
busy Console EQ scene). Unit tests cover the CPU packing (`prim.zig`), theme resolution, hot
reload, transforms, guard rails (`theme.zig`) and the layout invariance (`theme_test.zig`).

## Screenshots

`python3 -I scripts/theme_shots.py --port 7491 --theme console --workspace arrange_session --audio` drives a running
`3daw --theme console --port 7491` over MCP: builds a demo song, opens each tool as a full editor
area and saves `ui_screenshot` PNGs to `docs/theme/<theme>/`. Console renders:
`docs/theme/console/` (see `docs/theme/console/NOTES.md` for the comparison with the R14 board);
Terminal, Field and Minimal: `docs/theme/terminal/`, `docs/theme/field/`, `docs/theme/minimal/`
(Arrange + Session preset, audio playing);
Classic (default) renders: `docs/theme/classic/`; the toggle: `docs/theme/toggle-classic.png` and
`docs/theme/toggle-console.png`; Studio Dark/Light: `docs/theme/studio/`.

## Classic tuning (UX audit, `claude/ux-audit-classic-55fb53`)

`design/themes/classic.json` takes the audit's `classic-tuning.json` deltas that fit the theme format.

**Adopted:**
- **Ladder colours:** `surface.inset`, `bg.app`, `line.divider` (= gap colour), `surface.panel`, `area.header`, `surface.raised`, `surface.hover` (#505355, so a selected header stands out), `line.grid`, `line.grid.bar`, `waveform.body`.
- **Text:** `text.primary` #c4c7ca (L* 80, ≥ 4.5:1 on every Classic surface), `text.secondary` #a3a6a9, `text.dim` #7f8184.
- **Interaction:** calmer `state.hover` #ffffff10 and `state.pressed` #ffffff24.
- **Overlays:** opaque `overlay.glass`, since there is no backdrop blur yet.
- **New roles, as optional tokens** (unset = Studio drawing unchanged), with small code hooks:
  - `control.fill` (#5c5f61): neutral value fills, one accent, one meaning; `control.well` (#1c1e20): bar wells;
  - `arrangement.lane` (#2a2c2f): lighter lanes; `selection.lane.alpha` (20): visible selected lane;
  - `text.on.accent` (#0e0e0e) and `control.text` (= text.primary): labels on lit and unlit buttons;
  - `loop.bar` (#8e9194): the grey loop brace.

**Rejected or deferred, and why:**
- `focus.ring = accent`: R14 §5.4 / D57 require focus and selection to stay distinguishable (guard rail: ΔE76 ≥ 20 between `accent` and `focus.ring`). Keeping the white ring; a softer non-accent ring could be proposed instead.
- `type.size.micro` 10, `size.scale`, `weight.button`, `family.value` (mono values): fonts and sizes are layout (D35). Themes are layout-locked, and the atlas has Inter only. These belong in `tokens.json` (a D35 call) or the renderer thread.
- `track.height.default` 68, `track.height.min` 17, `track.height.quantum`, `panel.bottom.default` 230: layout. They belong to the Arrange + Session workspace preset (`design/presets/arrange-session.zon`), not to a theme.
- `bg.desktop`, `surface.detail` as separate roles: the area tree has no desktop backdrop or distinct detail surface to hook them to yet (`area.header` already uses the detail value).
- `overlay.scrim`, `control.choice.style` (choosers for enum params), `control.tab.selected` (underline instead of fill): these are widget and dialog changes rather than token values. Left to the UX/widget work.
- `hit.target`: no change proposed (code issue F9).
