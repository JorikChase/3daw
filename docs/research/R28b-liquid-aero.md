# R28b — Liquid Aero: floating glass panes over the base UI (engineering note)

**Status: decided as D187 (2026-12-17) and built (2026-12-18, §10).** Originally an exploration for discussion. Follows Jorik's note on the R28 moodboard:
a *cleaner, more modern liquid-glass spin* on Frutiger Aero, "where the glass and the UI is so
native you have floating dispersive and blurry panels like they were floating over the base UI".
Sources are numbered `[n]` and listed in §9; the moodboard
([R28-moodboard.html](R28-moodboard.html), new sections *Modern & liquid glass*, *Successor
aesthetics*, *Techniques*, *Now / prototypes*) links the same ones as cards.

**Answer in short.**
- The line from Frutiger Aero to today runs through **flat** (the break, 2013), **glassmorphism**
  (2020, CSS `backdrop-filter`), **Fluent Acrylic / Mica** (Windows 10/11) and **Apple Liquid
  Glass** (2025). Liquid Glass is the first mainstream system that *lenses* (refracts) rather than
  only blurs, and it was immediately criticised for legibility, after which Apple added a
  *Tinted* option and leaned on Reduce Transparency / Increase Contrast (§1, §6).
- 3DAW can do this natively and cheaply: the R22 glass renderer already captures the backdrop
  per run of glass instances and blurs it at half resolution. A floating pane adds **one wide
  frost** (in-shader taps on the half-res blur, or a dual-Kawase chain for big panes), an **edge
  lens** (displacement along the SDF normal inside a bezel), **dispersion** (R, G, B sampled at
  slightly different displacements), a **lit rim**, a **soft lifted shadow**, and a
  **contrast-guaranteed veil** (§3, §4).
- Measured on an M1 MacBook Pro at 2× (1440×900 pt): one frosted pane adds **~0.85 ms** to a
  ~2.9 ms frame; the Clear look ~0.43 ms; four panes at once ~2.8 ms (§7.3). That works, but it's
  over the 0.5 ms budget proposed here. The fixed cost is the per-pane backdrop copy + blur
  (~0.34 ms even for the opaque fallback), so the reach and pass trimming in §4.4 comes first.
- Glass belongs on **floating** things only (floats, menus, palette, dialogs, tooltips, the
  Specimen orb tray), never on docked areas, and never under dense data without the veil (§5).
- Four looks were prototyped over the real arrangement: **Frost**, **Clear + dispersion**,
  **Aero sky** and **Brutal glass**, plus the **Reduce Transparency** fallback (§7).

---

## 1. Where the aesthetic went after Frutiger Aero

*(sources in §9)*

The canonical description (CARI, R28 §1) closes Frutiger Aero around 2013, when iOS 7 and Metro
made UI flat. What happened next, in the order it matters for us:

1. **Successor and sibling aesthetics**: CARI's own neighbouring entries are *Metalheart*
   (the darker chrome sibling, c. 1998–2004) [2] and *Neo-Y2K* (the late-2010s revival) [1]. The
   subgenre names fans use (*Frutiger Eco*, *Dark Aero*, *Technozen*, *Helvetica Aqua Aero*)
   come only from community pages [3, 4]. We couldn't verify *Frutiger Metro* or *Aurora*. The press
   reads Liquid Glass as Aero's return [5–7]. For 3DAW they map onto looks we
   already have: *Eco* ↔ the Greenhouse (D164), *Dark Aero* ↔ the Abyss mood, *Metro* ↔ the
   brutally minimal default (D169).
2. **Glassmorphism (2020)** — the frosted card on a colourful blob background; a web trend built
   on CSS `backdrop-filter`. It kept Aero's *blur + tint + rim* and dropped the nature, the gloss
   and the meaning (glass for its own sake). Critiques are consistent: contrast depends on
   whatever is behind; it fails WCAG easily; it costs GPU on low-end devices.
3. **Fluent Acrylic and Mica (2017 / 2021)** — Microsoft's answer to the cost and legibility
   problems: Acrylic blurs live but adds noise, a tint and an *exclusion* layer for text, and
   falls back to a solid colour on battery saver; **Mica** samples the wallpaper *once* and tints
   with it, so it is nearly free and never sits under moving content.
4. **Apple Liquid Glass (2025)** — a material that **lenses** the content behind it (bending at
   the rounded edges), reflects its surroundings with specular highlights, adapts light/dark to
   the content underneath, and morphs between shapes. Two variants (*regular*, which adapts and
   protects text; *clear*, which needs a dimming layer for legibility). The first betas drew
   heavy legibility criticism; iOS 26.1 added a *Tinted* (more opaque) option, and the
   accessibility settings Reduce Transparency and Increase Contrast make it frosted / bordered.
5. **Today's makers** — designers rebuilding liquid glass in the browser with SVG displacement
   maps and WebGL/WebGPU shaders, Figma kits, open-source libraries; and Aero artists moving to
   cleaner 3D renders (§9 *Artists*).

The through-line Jorik is asking for is therefore *Liquid Glass's optics + Aero's light and
optimism + Mica's restraint*: glass that is physically convincing (lens, dispersion, rim,
shadow) but used only where floating matters, over a calm, legible base UI.

## 2. What "native" floating glass means here

A pane is "native" when it is drawn by the same renderer, in the same frame, from the same
pixels as the UI under it — not a screenshot, not an OS window effect. 3DAW draws its whole UI in
one instanced WebGPU pass (R4, `src/ui/draw.zig`, `ui.wgsl`); the R22 work (D109/D123) added
`Kind.glass`: when a frame has glass, the renderer draws everything before the first glass
instance, copies that region of the frame into a **scene** texture, blurs it at half
resolution, and draws the glass sampling both (`gpu.zig` `encodeGlass`, "glass in runs"). A
floating pane is just another glass run at the end of the draw list — it sees *everything*
below it: clips, waveforms, the playhead, meters, menus.

The five optical ingredients, each mapped to an operation:

| Ingredient | What the eye reads | Operation (per pane pixel) |
|---|---|---|
| **Frost** | "frosted glass", calm behind text | Gaussian of the backdrop, σ 6–16 pt |
| **Lens** | "thick, rounded slab" | sample the backdrop *displaced* along the edge normal inside a bezel (Snell-like: displacement ∝ the bezel surface's slope) |
| **Dispersion** | "real glass", rainbow fringe at edges | the lens displacement scaled ×(1−k), ×1, ×(1+k) for R, G, B |
| **Rim / specular** | "lit object in a space" | thin bright line along the edge, strongest where the normal faces the one key light (top-left, R28 §5.2.3), a dimmer exit rim opposite |
| **Shadow / depth** | "floating above" | soft shadow offset down (σ ≈ 13 pt, 10 pt drop) + a contact shade at the edge |

Plus the two legibility ingredients that make it usable (§6): **saturation** of what shows
through (keeps colour identity while the veil darkens it) and the **contrast-guaranteed veil**.

## 3. Shader model (as prototyped)

`src/ui/aero_pane.wgsl` (appended to `ui.wgsl`, reached via `Kind.glass` with bit 24) and
`src/ui/aero_float.zig`. Per pixel of a pane with half-size `hs`, corner radius `r`, `ppt` px/pt:

1. **SDF and normal.** Rounded-box distance `d` (negative inside) and its outward normal `n`,
   as R22's `glassFrag`. Depth inside the edge `din = −d / ppt` (points).
2. **Lens.** Inside a bezel of width `B` pt: `t = clamp(1 − din/B)`, displacement
   `δ = A · (1 − √(1 − t²))` pt — the slope of a circular bezel profile, so the image bends
   hardest right at the edge and not at all in the flat middle. Samples are taken at
   `p + n·δ`, i.e. the pane shows backdrop from *beyond* its edge, compressed into the rim, which
   is what makes it read as a thick lens rather than a hole. (Frost: B 10, A 5; Clear: B 22, A 16.)
3. **Dispersion.** Three lookups at `δ(1−k)`, `δ`, `δ(1+k)` for R, G, B, only where `δ > 0`
   (the bezel), one lookup in the flat middle. k = 0.10–0.32. Same as R22's switch fringe, but
   wider.
4. **Frost.** σ ≤ 4.8 pt: R22's `backdropAt` (in-shader Gaussian of the sharp scene blended into
   the half-res blur). σ > 4.8 pt: 28 taps on the half-res blurred texture along a golden-angle
   spiral, Gaussian-weighted, rotated per pixel by interleaved gradient noise — so
   σ² = 4.8² + σ_spiral² and the residual tap pattern becomes fine grain (which reads as frost,
   not as ghost copies).
5. **Saturation** ×1.15–1.35 of what shows through (Apple's vibrancy and Acrylic both boost
   saturation so colours survive the frost and tint).
6. **Tint**, then the **veil** (§6.2), then **gloss** (Aero sky only: a soft highlight over the
   top 40 %, faint aqua glow pooled at the bottom — the 2006 gel, toned down 4×), **grain**
   (±0.6–1.7 %), **rim** (line `e^(−din/0.7)` × (0.18 + 0.75·lit + 0.45·exit) + inner glow
   `e^(−din/6)`), and the **shadow** outside the shape (quad padded 40 pt).

Everything stays in the frame's sRGB-encoded space like the rest of `ui.wgsl`; luminance for the
veil is computed with γ 2.2 so the ratios match WCAG's definition.

## 4. Render cost and pipeline

### 4.1 Passes today (R22 runs) and what a pane adds

Per glass run (`gpu.zig encodeGlass`):
1. UI pass up to the run (already paid without glass).
2. **Copy** the run's *reach* (the glass rect grown by refraction reach 56 pt + 3σ_b) from the
   frame into `scene` (a texture-to-texture copy; on Metal this is a blit, ~bandwidth only).
3. **Blur** H at half resolution into `half_a`, **blur** V into `half_b` (9-tap binomial via 5
   bilinear taps, σ_b = 4.8 pt).
4. UI pass of the run with the backdrop bound, then the rest of the list.

A floating pane is one more run. With `aero_float.zig` the pane content (text, bars) follows
the glass instance, so a pane costs exactly one extra copy + two half-res blur passes over its
reach + its own fragments. **No new pipeline, bind group or texture** — the prototype only adds
a fragment branch.

### 4.2 Blur radius budget

| Pane look | σ (pt) | Method | Taps / px (middle) | Taps / px (bezel) |
|---|---|---|---|---|
| Clear | 1.2 | sharp in-shader 3×3 | 9 | 27 (×3 dispersion) |
| Brutal | 6 | spiral on half-res | 28 | 28 |
| Sky | 10 | spiral on half-res | 28 | 84 |
| Frost | 14 | spiral on half-res | 28 | 84 |

Rule proposed: **σ ≤ 16 pt** for UI glass (beyond that, text behind is gone anyway and the reach
— hence copy and blur area — grows as 3σ). For σ > 16 pt or panes larger than ~600×400 pt, switch
from spiral taps to a **dual-Kawase chain** (downsample ×½ four times with 5 taps, upsample back
with 8 taps; cost independent of σ, ~13 taps/px total over a geometric series of areas), which is
the standard real-time wide blur (KWin's blur, ARM's bandwidth paper, §9 *Techniques*).

### 4.3 Measured

See §7.3. The per-pane copy + half-res blur of the reach (~0.34 ms) is the floor; frost taps
and the 3× dispersion lookups in the bezel add ~0.1–0.5 ms on top.

### 4.4 Caching

- **Static backdrop**: hash the draw-list slice inside the pane's reach (instance bytes) each
  frame; if unchanged, skip copy + blurs and reuse `half_b` (keeps an idle DAW at ~0 extra GPU).
  The playhead and meters invalidate it while playing, which is fine: the passes are cheap and
  bounded by the reach, not the window.
- **Mica mode for docked areas**: never blur docked areas live; sample the backdrop/wallpaper
  plate once per theme change into a tiny tint texture (R28 §5.2.2). This is how Windows keeps
  Mica cheap.
- **Many panes**: up to 4 reach regions per run already exist (`glassRegions`); beyond that
  they merge into one union rect. Overlapping panes are separate runs so the top pane sees the
  lower one (correct optics, double cost) — cap simultaneous floating glass at 3; menus over a
  float are the realistic worst case.
- **Trim the reach**: the prototype pane inherits R22's reach (56 pt refraction + 3σ) on top of
  a 40 pt shadow pad. A pane's lens reaches ≤ 20 pt and its spiral ≤ 2.2σ, so a pane-specific
  reach (≈ 20 + 2.2σ pt around the *shape*, not the shadow quad) roughly halves the copy and
  blur area. Draw the shadow as a separate rect instance so it is not part of the glass quad.
- **Opaque costs nothing**: the Reduce Transparency variant must be an ordinary rect, not a glass
  instance (it still triggers the backdrop passes in the prototype).
- **Battery / thermal**: follow Acrylic: on Low Power Mode or when the frame budget is
  exceeded for 1 s, panes fall back to the opaque look (variant 4) until the next theme change.

### 4.5 Web build

The browser renderer compiles the same `ui.wgsl` (+ `aero_pane.wgsl`) and has the same glass-run
logic in `3daw.js`, so the panes work there too; `backdrop-filter` is not used.

## 5. Where floating glass goes (and doesn't)

| Surface (existing) | Glass? | Look | Why |
|---|---|---|---|
| D68 floating areas (any editor floated over the arrangement) | **Yes** | Frost (regular) | the "floating over the base UI" case itself |
| Context menu / radial menu (D81, D170) | **Yes** | Frost, small σ 10 | short-lived, over busy content; must be crisp |
| ⌘K palette, ⌘R render dialog, Settings ▸ Audio, crash recovery | **Yes** | Frost + darker veil floor | modal-ish; legibility first |
| Dwell tooltips (D96) | Optional | Clear, tiny | tiny surface, lens shows what's under the pointer |
| Specimen orb tray / floating orbs (D159, D165) | **Yes** | Clear + dispersion | glass objects, not text surfaces |
| Transport bar, docked browser/mixer/devices | **No** | Opaque or Mica tint | docked, dense data, always on screen (D169) |
| Arrangement, piano roll, meters | **Never** | — | the base UI everything floats over |

## 6. Legibility rules

### 6.1 Rules

1. **Text over glass meets WCAG 2.x 1.4.3 at the glyph**: ≥ 4.5:1 for text under 18 pt
   (≥ 3:1 for large text and for non-text controls, 1.4.11), measured against the *veiled*
   backdrop, not against an assumed panel colour.
2. **One text polarity per pane**: light text on dark glass (Frost, Clear, Brutal) or dark text
   on light glass (Sky). Never white on pale glass (R28 §5.4).
3. **Frost under text**: σ ≥ 10 pt wherever text sits; the Clear look is for objects, icons and
   large labels only (Apple's own guidance for the clear variant is a dimming layer).
4. **Smallest text on glass 10 pt** semibold (our micro 9 pt only on opaque).
5. **No glow on text**; at most a 1-px soft shadow on the Clear look.
6. **Contrast debug overlay**: the Inspector can colour any glyph whose measured ratio falls
   below 4.5:1 (reuses `theme.zig`'s guard rail maths).

### 6.2 Contrast-guaranteed veil (the prototype's mechanism)

Per pixel, after frost and tint, compute the backdrop's luminance `Y`. For light text
(`Y_text ≈ 1`), 4.5:1 needs `Y ≤ 1.05/4.5 − 0.05 ≈ 0.183`. Mix toward the veil colour `V`
by `a = max(floor, (Y − Y_max)/(Y − Y_V))`: just enough darkening where the backdrop is bright,
none where it is already dark — so the glass stays as clear as it can while every pixel under
the text keeps the ratio. Dark text (Sky) mirrors it with `Y ≥ Y_min`. Because it runs on the
*frosted* value, the veil varies smoothly and never shows the clips' edges. This is the same idea
as Acrylic's exclusion layer and Liquid Glass's adaptive regular variant, made explicit and
measurable.

### 6.3 Reduce Transparency, Increase Contrast, Reduce Motion

- **Reduce Transparency** (macOS `accessibilityDisplayShouldReduceTransparency`, CSS
  `prefers-reduced-transparency`): panes draw variant 4 — opaque surface in the pane's own
  colour, rim and shadow kept (depth survives, translucency goes). Prototype render:
  `opaque.jpg`.
- **Increase Contrast**: a 1-pt solid border in the text colour at 40 %, veil floor raised to
  0.6.
- **Reduce Motion** and **D36**: panes appear and move *instantly* in the default build; the
  glass optics are static per frame (refraction follows the content because the content moved,
  not because the glass animates).

## 7. Prototypes (offscreen renders)

### 7.1 How to run

*(Historical: the `TDAW_AERO_GLASS` prototype was removed when D187 was built, §10; the
renders below are from it. The real glass is tested by `scripts/usertest_glass.py`.)*

```bash
TDAW_AERO_GLASS=all HOME=<scratch home> zig-out/bin/3daw --offscreen --no-audio --no-plugin-scan --port 7497
```

```bash
python3 -I scripts/aero_glass_shots.py --port 7497 --out <dir> --name all
```

`TDAW_AERO_GLASS` = `all` | comma list of `frost`, `clear`, `sky`, `brutal`, `opaque`;
`TDAW_AERO_GLASS_FOLLOW=1` puts the first pane on the pointer (driven with MCP `ui_hover`). Unset
(the default), nothing changes: `aero_float.config()` returns null and no instance is emitted.

Cost: `TDAW_AERO_GLASS_BENCH=<file>` times the frame once each time `<file>` appears (120 offscreen
renders of the same draw list with vs without the panes, `GpuWindow.benchList`), printed to
stderr.

### 7.2 Renders

All in `docs/showcase/aero-glass/`. They're JPEGs from the app's own offscreen frame: the default
look and the real arrangement, with 8 tracks of colourful clips behind.

| File | What |
|---|---|
| `all-four.jpg` | Frost, Clear + dispersion, Aero sky, Brutal side by side over the clips |
| `frost.jpg`, `clear.jpg`, `sky.jpg`, `brutal.jpg` | each pane alone on the pointer, close-up at 2× |
| `opaque.jpg` | the Reduce Transparency fallback |
| `move.gif`, `move-strip.jpg` | the Frost pane gliding across the clips (10 frames; 4 in the strip) |

### 7.3 Cost (M1 MacBook Pro, macOS 27, 2880×1800 px frame)

| Panes on screen | Frame without | Frame with | Added |
|---|---|---|---|
| Frost (σ 14) | 2.91 ms | 3.77 ms | +0.86 ms |
| Aero sky (σ 10, dispersion 0.10) | 2.91 | 3.80 | +0.89 |
| Brutal (σ 6, no lens) | 2.91 | 3.60 | +0.69 |
| Clear + dispersion (σ 1.2) | 2.91 | 3.34 | +0.43 |
| Opaque (Reduce Transparency) | 2.91 | 3.26 | +0.34 (only the backdrop passes) |
| All four | 2.09 | 4.90 | +2.81 |

The "without" frame differs in the all-four run because no pointer hover was drawn. These are
whole-frame offscreen timings, not GPU timestamps, so read them as relative numbers.

### 7.4 Observations

- **Frost** reads as glass *and* stays legible: the 9 pt line holds over the green hats clip and
  the magenta vox clip. The veil only darkens where the clips are bright.
- **Clear + dispersion** is the most "liquid": the edge lens drags the clips into the rim with a
  thin RGB split. But the clips stay sharp behind the text, which then competes with waveforms
  even with the veil. It's for objects (orbs, tooltips, the bubble knob), not for text panels.
  That matches Apple's own advice for the clear variant.
- **Aero sky** is the most Aero and the calmest. Dark text on light glass is the strongest
  contrast of all four, and the gloss band at a quarter strength reads modern, not 2007.
- **Brutal glass** fits the D169 default best: no lens, a hard border and a hard offset shadow.
  It is the cheapest frosted look and the most legible light-text pane.
- **Opaque** keeps the depth (rim + shadow), so turning transparency off doesn't flatten the UI.
- Shadows are weak over the dark default look (dark on dark). Over the light Aero backdrop
  they'd read; on dark themes the rim and lens carry the depth instead.
- The moving strip shows the payoff of native glass: the lens and dispersion follow the clips
  under the pane every frame, with no extra work.

### 7.5 Problems found while rendering

- **Offscreen runs hang when the display sleeps**: `vsync.zig` waits forever on the
  CVDisplayLink semaphore, and with the display asleep no tick ever arrives, so MCP calls answer
  "Busy". The renders here used a local, uncommitted 50 ms timeout on that wait. A real fix (a
  timeout or the timer fallback from `vsync_timer.zig` when `--offscreen`) belongs to whoever
  owns the window/vsync code.
- After a hard kill, the next launch shows the D119 crash-recovery dialog. The shot script gives
  each run a fresh `HOME`.

## 8. Fit with existing decisions

- **D109 / D123 (R22 glass switches and slider)**: same renderer, same backdrop capture, same
  one-light rim. The panes reuse `backdropAt` and the half-res blur; the R22 measured profiles
  stay the switches' and slider's look. A shipped version would give panes their own LUT row
  (`glass_lut.zig` profile) instead of the hard-coded `paneVariant` table.
- **Themes / looks**: a pane look is a theme token set (`look.zig`), e.g. `float_glass =
  frost|clear|sky|brutal|opaque`, `float_sigma`, `float_tint`, `float_veil_floor`. Suggested
  defaults: Default look (D169 brutal minimal) → **Brutal glass** or **Frost** dark; Aero /
  Alien Studio → **Aero sky**; 3die → Frost with the yellow tint (as D109); Specimen Greenhouse
  (D164) → Sky with leaf-green accents; Abyss → Frost (Dark Aero).
- **D36 / D104 (motion)**: no animation in the default build. Inside Alien Studio (D65) or a
  `MotionProfile` that allows it, panes may *lift* on open (shadow 4 → 10 pt, scale 0.98 → 1, the
  R22 critically damped spring ω ≈ 26) and the lens may follow drag velocity slightly. OS Reduce
  Motion and headless `t = 0` pin it.
- **D99 / D101 / D142 (Alchemy)**: "brutal-minimal dispersive optical glass" in D142 is exactly
  the Clear/Brutal pair here; the same shader can serve the vials' glass.
- **D164 / D165**: Greenhouse panes = Sky look with leaf accents; orbs refract the timeline with
  the Clear look's lens + dispersion.
- **D169 (legible default)**: glass never on the default build's docked surfaces; the veil rule
  is the guard.

Files a shipped version would touch (owned by other threads today): `ui.wgsl` dispatch (1 line,
done here), `gpu.zig` shader concat (1 line, done), `web.zig` (1 line, done), `window.zig` hook
(prototype only; a real version emits panes from `areas_view.zig` floats and `ctx_menu.zig`),
`look.zig`/`tokens.zig` (pane tokens — *Default look* thread), `ctx_menu.zig`/radial (*Default
look* thread), `render_ui.zig` (*Arrangement* thread), `help_ui.zig` (*? guides* thread),
`src/ui/specimen*` (*Alchemy* thread).

## 10. D187 as built (2026-12-18)

Jorik's decision: floating panels (menus, command palette, dialogs, floating areas) and objects
(tooltips, the bubble knob) are **Clear + dispersion** glass with a soft backing under text;
the default look's own glass is **Brutal**, Alien Studio and Greenhouse use **Aero sky**; docked
areas stay solid; Reduce Transparency falls back to solid.

**How Clear and the look's style fit together.** The *body* is always Clear (`aero_pane.wgsl`
variant 1): no frost, the edge lens with RGB dispersion, light dimming. The *edge* comes from
the look (`float_glass.edgeOf`): **Brutal** = a hard 1 pt white border, a hard 6 pt offset
shadow, corners ≤ 3 pt; **Aero sky** = a faint sky→aqua tint, the lit specular rim, a soft gloss
band and a soft lifted shadow, corners ≥ 10 pt. Every non-Aero look (3die, Console, …) gets the
Brutal edge. So the optics say "liquid glass" everywhere and the frame says which look you're in.

**Code.**
- `src/ui/float_glass.zig`: `panel(v, e, rect, radius)` draws the Clear pane and arms text
  backings, or returns false (glass off or Reduce Transparency), and the caller draws its old
  solid background. `drawKit`/`kit` do the same for layout-kit dialogs. The `TDAW_AERO_GLASS`
  gate and `aero_float.zig` are gone.
- `draw.zig`: `Emitter.glass_pane` and `textBacking`. Any text run inside the current pane
  inserts a feathered backing right after the pane, so the backings join the pane's glass run
  (no extra backdrop copy). Runs on one row merge; the text's own colour sets the contrast target
  in the shader (`Y_bg ≤ (Y_t+0.05)/4.6−0.05` under light text, `≥ 4.6(Y_t+0.05)−0.05` under dark).
- Wired surfaces: list menus and radial pills (`ctx_menu.zig`; all pills plus their backings in
  one run), the palette / collab / presence overlay frame (`palette.glass`), the render, audio
  settings, crash-recovery and missing-media dialogs, the shortcuts overlay (`help_ui.zig`),
  dwell tooltips (`presence_ui.zig`) and floating areas (`areas_view.zig`; detached windows
  stay native). The bubble knob is already R22 glass (D123) and is unchanged.
- Setting: Settings ▸ Glass ▸ *Clear glass panels* / *Solid panels*, saved in the workspace
  prefs (`"glass": "on"|"off"`), MCP `ui_glass`. macOS Reduce Transparency is polled with
  Reduce Motion every ~2 s (`objc.reduceTransparency`).

**Performance pass.**
- Pane reach is the shape + 14 pt lens, not the shadow-padded quad + R22's 56 pt + 3σ. That's
  less than half the copied area.
- Clear has no frost: 1 tap in the middle, 3 in the dispersive bezel (was 9 / 27).
- Backings blur the sharp backdrop themselves (5 taps), so a run of Clear panes and backings
  skips both half-res blur passes and copies no blur margin.
- Regions inside an earlier region aren't blurred twice.
- Luminance without `pow`.

Measured by `scripts/usertest_glass.py` (`TDAW_GLASS_BENCH`: the same frame rendered 120 times
offscreen with and without the glass instances, M1 MacBook Pro, 2880×1800 px):

| Panel | Default (Brutal) | Alien Studio (Aero sky) | 3die (Brutal) |
|---|---|---|---|
| List menu | 0.18 ms | 0.23 ms | 0.19 ms |
| Radial menu, per pill (10 pills, one run) | 0.018 ms | 0.024 ms | 0.017 ms |
| ⌘K palette | 0.40 ms | 0.46 ms | 0.40 ms |
| ⌘⇧R render dialog (≈760×360 pt) | 0.78 ms | 0.85 ms | 0.79 ms |
| Floating area (420×360 pt) | 0.49 ms | — | — |
| Glass off / Reduce Transparency | 0.000 ms | | |

Budget ≤ 0.5 ms per panel at 2×: met for menus, radial pills, the palette, floating areas and
tooltips. Not met for the full-size render dialog. Cost ≈ 0.18 ms fixed (the frame pass has to
end so the backdrop can be copied) + ≈ 0.22 ms per 100k pt² of glass. The R28b prototype's
frosted pane cost 0.86 ms at 212×196 pt.

**Known limits.**
- A floated editor paints its own opaque wells, so mostly its frame and header read as glass.
- Greenhouse's panels live in the Alchemy thread's `src/ui/specimen_proto_b.zig`;
  `float_glass.panelStyled(v, e, r, radius, .sky)` is the hook for them.
- The web renderer (`3daw.js`) keeps R22's wider reach and blur passes: correct, just not
  trimmed.
- The offscreen display-asleep hang from §7.5 was already fixed on main (`vsync.zig` waits at
  most 50 ms).

## 9. Sources

 All opened and checked on 2026-12-13. The same list is in the moodboard as cards. Community pages are marked.

**Successors**

1. [Neo-Y2K](https://cari.institute/aesthetics/neo-y2k) — CARI. CARI's closest real successor entry: late-2010s Y2K revival, saturated colour, Metalheart forms converging.
2. [Metalheart](https://cari.institute/aesthetics/metalheart) — CARI. Darker chrome-and-depth sibling (c. 1998–2004): a reference for a Dark Aero / Abyss variant.
3. [Subgenres: Eco, Dark Aero, Technozen…](https://chrislemke.github.io/website_designs/examples/Frutiger_Aero.html) — unattributed reference page · community. Lists Frutiger Eco, Dark Aero (glossy black, neon accents), Technozen, Four Colors. Not CARI: treat names as fan taxonomy.
4. [Frutiger Aero and its sub-genres](https://gurlworld.com/frutiger-aero-the-iconic-2000s-tech-and-corporation-aesthetic-and-its-sub-genres/) — Nataly Ornelas, G.URL, 2024 · community blog. Eco, Helvetica Aqua Aero, Floral Metro; notes Cybercore is the style most confused with Aero.
5. [Liquid Glass as Aero's return](https://t3n.de/news/apple-frutiger-aero-gen-z-design-2000er-liquid-glass-1601885/) — Nils Bolder, t3n, 2025. Press reads Liquid Glass as a Frutiger Aero echo: gloss, blurred depth, round corners.
6. [From Aqua and Aero to Liquid Glass](https://mezha.ua/en/articles/vid-aqua-ta-aero-do-liquid-glass-chomu-apple-povertayetsya-do-sklyanogo-interfeysu-302604/) — Taras Mishchenko, Mezha, 2025. Aqua → Vista → Liquid Glass lineage; warns blur costs legibility and speed.
7. [Liquid Glass makes me miss Aero Glass](https://www.windowscentral.com/apple/apple-liquid-glass-wwdc-sorry-imitation-of-windows-vista-aero) — Windows Central, 2025. The 'Vista returns' framing in the Windows press (headline-level source).

**Modern & liquid glass**

8. [Liquid Glass announced](https://www.apple.com/newsroom/2025/06/apple-introduces-a-delightful-and-elegant-new-software-design/) — Apple Newsroom, Jun 2025. Reflects and refracts its surroundings, takes colour from content, adapts light/dark, specular highlights on motion.
9. [Meet Liquid Glass (WWDC25 219)](https://developer.apple.com/videos/play/wwdc2025/219/) — Apple, 2025. Lensing bends light; Regular adapts, Clear needs a dimming layer; shadows deepen as glass grows.
10. [Get to know the new design system (WWDC25 356)](https://developer.apple.com/videos/play/wwdc2025/356/) — Apple, 2025. Glass is a functional layer floating above content; concentric radii = parent radius − padding.
11. [Applying Liquid Glass to custom views](https://developer.apple.com/documentation/SwiftUI/Applying-Liquid-Glass-to-custom-views) — Apple Developer, 2025. Group glass in one container for speed and morphing; limit glass effects on screen.
12. [Glass (.regular / .clear / .identity)](https://developer.apple.com/documentation/swiftui/glass) — Apple Developer, 2025. Three variants plus tint and interactive modifiers: the shape of our look tokens.
13. [Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass) — Apple Developer, 2025. Sparingly, on key functional elements only; never glass on glass; test reduced transparency/motion.
14. [HIG: Color (Liquid Glass)](https://developer.apple.com/design/human-interface-guidelines/color) — Apple, 2025. Glass has no colour of its own; tint only primary actions; small labels go monochrome.
15. [iOS 26.1 Clear / Tinted toggle](https://www.macrumors.com/2025/10/20/ios-26-1-liquid-glass-toggle/) — Juli Clover, MacRumors, Oct 2025. Tinted raises opacity and contrast system-wide: users want a glass-strength choice.
16. [Mica material](https://learn.microsoft.com/en-us/windows/apps/design/style/mica) — Microsoft Learn. Samples the wallpaper once, opaque; solid fallback on battery saver or transparency off. Our docked-area model.
17. [Fluent 2: Material](https://fluent2.microsoft.design/material) — Microsoft. Mica = base, Acrylic = transient menus and popovers, Smoke = dimming under modals.
18. [System backdrops](https://learn.microsoft.com/en-us/windows/apps/develop/ui/system-backdrops) — Microsoft Learn. TintColor, TintOpacity, LuminosityOpacity, FallbackColor: the parameter set for our pane tokens.
19. [Glassmorphism in user interfaces](https://hype4.academy/articles/design/glassmorphism-in-user-interfaces) — Michał Malewicz, Hype4, c. 2020. Where the glassmorphism name comes from.
20. [backdrop-filter](https://developer.mozilla.org/en-US/docs/Web/CSS/backdrop-filter) — MDN. The CSS primitive behind glassmorphism (Baseline 2024); blur only, no lensing.
21. [Glassmorphism meets accessibility](https://axesslab.com/glassmorphism-meets-accessibility-can-frosted-glass-be-inclusive/) — Nicko Syropoulos, Axess Lab, 2025. Blur alone is not enough: a semi-opaque layer behind text, honour reduced transparency.
22. [Moving beyond flat design](https://smashingmagazine.com/2026/12/moving-beyond-flat-design-interactive-experiences) — Soumyo Chaki, Smashing Magazine, Dec 2026. Glass only sparingly; keep controls and text stable whatever the background does.
23. [Liquid Glass: mixed reviews](https://techcrunch.com/2025/06/10/love-it-or-hate-it-apples-new-liquid-glass-design-is-getting-mixed-reviews) — Sarah Perez, TechCrunch, Jun 2025. Beta 1: unreadable notifications on bright wallpapers; too little blur in Control Center.
24. [iOS 26 beta 2 fixes Control Center](https://www.macrumors.com/2025/06/23/ios-26-b2-control-center/) — Juli Clover, MacRumors, Jun 2025. Apple's first fix: more opacity behind controls.
25. [Clear/Tinted setting is a win](https://9to5mac.com/2025/10/21/ios-26-1s-new-liquid-glass-setting-is-a-win-for-apple-and-users-alike/) — Ryan Christoffel, 9to5Mac, Oct 2025. A user-facing glass-opacity preference as precedent.
26. [Soaping up Liquid Glass](https://sixcolors.com/post/2025/11/soaping-up-liquid-glass-less-transparency-more-contrast/) — Glenn Fleishman, Six Colors, Nov 2025. Tinted changes little; Reduce Transparency and Increase Contrast are the real fixes.

**Glass makers now**

27. [Liquid Glass in the browser](https://kube.io/blog/liquid-glass-css-svg/) — Chris Feijoo (Kube), 2025. Snell refraction over a convex-squircle bezel baked into a displacement map, plus a rim specular.
28. [liquid-glass](https://github.com/shuding/liquid-glass) — Shu Ding · MIT. Rounded-rect SDF + smoothstep edge into an SVG displacement filter: the minimal recipe.
29. [liquid-glass-react](https://github.com/rdev/liquid-glass-react) — Max Rovensky. Displacement, blur, saturation, chromatic aberration and 'elasticity' as props.
30. [liquid-glass-react demo](https://liquid-glass.maxrovensky.com) — Max Rovensky. Sliders for refraction, blur and aberration: tune strengths by eye.
31. [liquidGL](https://github.com/naughtyduk/liquidGL) — NaughtyDuk (Edgar Pérez, Abhinav Robinson). WebGL lens over live page content; blue disperses further than red, strongest at the bevel.
32. [Infinite liquid glass grid (WebGPU/TSL)](https://tympanus.net/codrops/2026/09/08/building-an-infinite-liquid-glass-grid-with-three-js-webgpu-and-tsl/) — Filip Kantedal / Shader studio, Codrops, 2026. Single-pass SDF bevel, refraction, per-channel dispersion and Schlick Fresnel rim in WebGPU.
33. [liquid-glass-studio](https://github.com/iyinchao/liquid-glass-studio) — iyinchao. Smooth-min merged SDF shapes, dispersion, Fresnel and glare angle; a parameter playground.
34. [Codrops demos: glass](https://tympanus.net/codrops/demos/?tag=glass) — Codrops (Hans Chiu, BL/S, Yong Su, Felix Turner…). A curated, credited index of current glass and refraction demos.
35. [Fluid Glass](https://chiuhans111.github.io/fluidglass/) — Hans Chiu, 2025. Fluid glass over a clock: motion inside glass without moving the UI.
36. [Figma Glass out of beta](https://forum.figma.com/product-updates-3/glass-is-officially-out-of-beta-50185) — Figma, Jan 2026. Glass on any shape or text, an edge-light ('splay') control, bound to design variables.
37. [Liquid Glass music player](https://dribbble.com/jurgenploeger) — Jurgen Ploeger (Dribbble). A music-adjacent liquid glass concept: the closest genre neighbour we found.
38. [Car Thing with a Liquid Glass UI](https://www.yankodesign.com/?p=568483) — concept by Bukvity Lorisz · Yanko Design, 2025. Glass screen as an accent over physical knobs: glass for display, matte for control.

**Techniques**

39. [Bandwidth-efficient rendering (dual filter)](https://community.arm.com/cfs-file/__key/communityserver-blogs-components-weblogfiles/00-00-00-20-66/siggraph2015_2D00_mmg_2D00_marius_2D00_notes.pdf) — Marius Bjørge, ARM, SIGGRAPH 2015. Dual-Kawase: 4 down + 4 up passes ≈ 97×97 blur at 7 % of a Gaussian's bandwidth.
40. [Gaussian blur with linear sampling](https://www.rastergrid.com/blog/2010/09/efficient-gaussian-blur-with-linear-sampling/) — Daniel Rákos, rastergrid, 2010. 9 taps in 5 bilinear fetches; exactly the weights in our glass.wgsl blur.
41. [Next-gen post processing (CoD: AW)](https://www.iryoku.com/next-generation-post-processing-in-call-of-duty-advanced-warfare/) — Jorge Jimenez, SIGGRAPH 2014. Mip-pyramid blur with tent upsampling; also the noise we use to rotate frost taps.
42. [KWin dual-Kawase blur](https://phabricator.kde.org/D9848) — Alex Nemeth, KDE, 2018. A desktop compositor's strong, cheap blur: proof for wide frost in a UI.
43. [Schlick's approximation](https://en.wikipedia.org/wiki/Schlick%27s_approximation) — Schlick 1994 · Wikipedia. Fresnel R0 ≈ 0.04 for n = 1.5, rising as (1 − cos θ)^5: why the rim is bright and thin.
44. [WCAG 2.2 · 1.4.3 Contrast (Minimum)](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html) — W3C WAI. 4.5:1 text, 3:1 large; background images count: the veil's target.
45. [WCAG 2.2 · 1.4.11 Non-text Contrast](https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html) — W3C WAI. 3:1 for control boundaries and states on glass.
46. [APCA in a nutshell](https://git.apcacontrast.com/documentation/APCA_in_a_Nutshell) — Myndex. Lc 75 body minimum, 60 content, 45 headlines: a perceptual check for small UI type.
47. [prefers-reduced-transparency](https://developer.mozilla.org/en-US/docs/Web/CSS/@media/prefers-reduced-transparency) — MDN. Maps to macOS/iOS Reduce Transparency and Windows Transparency effects (web build).
48. [prefers-contrast](https://developer.mozilla.org/en-US/docs/Web/CSS/@media/prefers-contrast) — MDN. more / less: the Increase Contrast hook for the web build.
49. [accessibilityDisplayShouldReduceTransparency](https://developer.apple.com/documentation/appkit/nsworkspace/accessibilitydisplayshouldreducetransparency) — Apple Developer. When true, use opaque backgrounds; observe the change notification.
50. [UISettings.AdvancedEffectsEnabled](https://learn.microsoft.com/en-us/uwp/api/windows.ui.viewmanagement.uisettings.advancedeffectsenabled) — Microsoft Learn. The Windows 'Transparency effects' switch to read.
51. [NSVisualEffectView](https://developer.apple.com/documentation/appkit/nsvisualeffectview) — Apple Developer. Vibrancy: system label colours work best on blur; behind- vs within-window blending.
52. [HIG: Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility) — Apple. Reduce Motion: avoid z-depth animation and animating in and out of blur.
53. [HIG: Motion](https://developer.apple.com/design/human-interface-guidelines/motion) — Apple, 2025. Brief, cancellable, none on frequent interactions: agrees with D36.
54. [Animate with springs (WWDC23)](https://developer.apple.com/videos/play/wwdc2023/10158/) — Apple, 2023. Bounce 0 = no overshoot; our R22 critically damped spring for a pane lift.

Not verified: *Frutiger Metro* and *Frutiger Aurora* appear only in fan-wiki search snippets, so we don't use them here; *Frutiger Eco*, *Dark Aero* and *Technozen* appear only on community pages ([3], [4]), not on CARI. The Codrops article's date (Sep 2026) is taken from its URL.
