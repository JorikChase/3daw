# R36 — Curated Style Packs & Immersive UI Genres

**Status:** Wave 1 Architecture & Design Dossier (for Wave 2/3 UI Builders)  
**Target files:** `src/ui/look.zig`, `src/ui/panel_looks.zig`, `src/ui/layout_look_ui.zig`, `src/ui/workspace.zig`, `src/ui/areas_view.zig`, `src/ui/settings_menu.zig`, `design/themes/`

---

## 1. Current State & Gaps

3DAW already has a strong three-layer theming stack:
1. **Base Look (`design/themes/*.json`, `src/ui/look.zig`)**: 42 themes registered in `sm.themes` (`src/ui/settings_menu.zig:84-130`), covering `Skin` (`.studio`, `.console`, `.terminal`, `.field`, `.minimal`, `.die`, `.hud`), `Shape` per `Class`, `Control` (`ButtonStyle`, `KnobStyle`, `BarStyle`, `MeterStyle`, `HandleStyle`, `TabStyle`), `Type` (`Case`, `Numerals`), `Viz` (`VizStyle`, `WellStyle`, `monochrome`), `Aero` backdrop/glass, and `Die` extras.
2. **Per-Panel Look & Palette (`src/ui/panel_looks.zig`)**: Every `at.Node` carries `look` and `palette` (`workspace.zig:39-40`), swapped transparently via `plooks.begin` / `plooks.end`.
3. **Live Zen + Blender Overrides (`plooks.StyleOverride`, `src/ui/panel_looks.zig:51-155`)**: App-wide live overrides for widgets (`button`, `knob`, `bar`, `meter`, `tab`, `handle`, `corner`, `radius`, `frame`, `brackets`, `screws`, `viz`, `monochrome`, `numerals`, `label_case`, `glow`) plus Zen color transforms (`hue`, `saturation`, `lightness`, `contrast`, `tint_color`, `tint_strength`, `accent_color`) with automatic `theme.fixText(t)` contrast repair.

### Concrete Gaps Blocking Immersive 1-Click Genres
- **Gap 1 — `StyleOverride` is not persisted:** `workspace.Prefs` (`src/ui/workspace.zig:133-157`) saves `app_look`, `app_palette`, `palettes`, `glass`, and `motion`, but omits `v.plook.style`. Every Customize tweak vanishes on relaunch.
- **Gap 2 — No 1-click "Style Pack" abstraction:** Switching between a Retro OS desktop, a hardware MPC/Elektron rig, and an editorial studio currently requires picking a base theme, toggling glass, clicking 6+ widget chips in `Customize`, and manually styling individual panels (e.g. dark OLED well for `device_chain` inside a light OS chrome).
- **Gap 3 — Preview lacks `StyleOverride`:** `plooks.Preview` (`src/ui/panel_looks.zig:43-47`) only previews `{ look, pal }`, so hovering a Style Pack card cannot preview widget/corner/glow/tint transforms live.

---

## 2. Style Pack Architecture

### 2.1 Core Types (`src/ui/style_packs.zig` — new pure-data + apply module)

```zig
const lk = @import("look.zig");
const tk = @import("tokens.zig");
const prim = @import("prim.zig");
const at = @import("area_tree.zig");
const plooks = @import("panel_looks.zig");

pub const PackCategory = enum(u8) { retro_os, hardware, studio_mood };

/// Optional per-role panel override applied when `apply_pairings` is enabled.
/// Matches any live area in the current workspace whose `node.editor` is in `editors`.
pub const RolePairing = struct {
    editors: []const at.Editor,
    look: []const u8,
    palette: []const u8 = "",
    glass: ?at.Glass = null,
};

pub const StylePack = struct {
    id: []const u8,
    label: []const u8,
    category: PackCategory,
    tagline: []const u8,
    /// Theme JSON id in `design/themes/<base_look>.json` (registered in `sm.themes`).
    base_look: []const u8,
    /// Optional separate palette theme id ("" = base_look's own colours).
    base_palette: []const u8 = "",
    /// App-wide Clear Glass preference (`null` = leave user's setting untouched).
    glass_off: ?bool = null,
    /// Exact widget, chrome, viz, type, and color-transform preset.
    style: plooks.StyleOverride = .{},
    /// Optional role-based panel pairings (e.g., dark OLED device well inside retro light OS).
    pairings: []const RolePairing = &.{},
    /// Swatch preview colours (bg, panel, inset, accent, text, dim) for the Style Pack card.
    swatch: [6]u32,
};
```

### 2.2 Applying & Previewing a Pack (`src/ui/panel_looks.zig`)

1. **Extend `plooks.Preview`:** Add `pack: struct { id: at.Name }` alongside `.app` and `.area`. On hover, `plooks.preview` loads `base_look` + `base_palette`, runs `pack.style.apply(&tok)`, and swaps `v.tok` temporarily (restored by `endPreview`).
2. **1-click Commit (`plooks.applyPack(v, pack, apply_pairings)`):**
   - Calls `plooks.mark(v)` so a single **⌘Z** restores the prior look, palette, `StyleOverride`, `glass_off`, and all panel node looks.
   - Sets `v.plook.active_pack = .from(pack.id)`, `v.plook.style = pack.style`, `v.plook.pal_next = .from(pack.base_palette)`.
   - If `pack.glass_off` is non-null, sets `v.glass_off = pack.glass_off.?`.
   - Requests `.{ .set_look = .{ .id = pack.base_look } }`.
   - If `apply_pairings` is true: iterates `av.tree(v).nodes[0..n_nodes]`; clears old pack-assigned panel looks, then applies matching `RolePairing` entries (`n.look`, `n.palette`, optional `n.glass`), and calls `tree.touch()`.
   - Calling any manual `style_*` override in Customize keeps `v.plook.style` edited and clears `active_pack` (or marks it modified `"<pack>*"`).
3. **1-Click Integration in `src/ui/layout_look_ui.zig`:**
   - Add `Op.pack` and `Op.pack_pairings` (toggle, default `true`).
   - In the `Looks` tab (above the 42-theme filter row), render a compact **Style Packs** section with 3 category pills (`Retro OS` · `Hardware` · `Studio Moods`) + `Pair panel looks` toggle + 12 rich 2-row cards (148×68 pt each: mini-chrome preview showing corner shape, button style glyph, 3-colour bar, title, and 3-word tagline).
   - Add `Style Packs` shortcut in `⇧Space` command palette (`pal_aka` keywords: `"pack win95 aqua vista mpc elektron 808 eurorack ssl techno dub swiss"`).

---

## 3. Curated Style Pack Catalog (12 Shipped Packs + 3 Expansion Packs)

All palettes below are verified to pass **WCAG AA ≥ 4.5:1** across `text.primary / surface.panel`, `text.dim / surface.panel`, and `text.on.accent / accent` (actual minimum across all 15 packs is **5.59:1**).

### 3.1 Palette & Contrast Matrix

| # | Pack ID | Name | Category | Base Theme JSON | `bg.app` | `surface.panel` | `surface.inset` | `text.primary` | `text.dim` | `accent` | `text.on.accent` | WCAG (`pri` / `dim` / `acc`) |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 1 | `win95-classic` | **Win 95/98 Classic** | Retro OS | `win311` *(existing)* | `#008080` | `#c0c0c0` | `#ffffff` | `#000000` | `#363636` | `#000080` | `#ffffff` | 11.5 / 6.6 / 16.0 |
| 2 | `osx-aqua` | **Mac OS X Aqua (2001)** | Retro OS | `osx-aqua` *(new)* | `#d8dee6` | `#e8ecf2` | `#ffffff` | `#12161c` | `#4a525e` | `#005cc5` | `#ffffff` | 15.3 / 6.7 / 6.3 |
| 3 | `vista-aero` | **Vista Aero Glass** | Retro OS | `vista-aero` *(new)* | `#0a1b28` | `#112738` | `#081520` | `#eef7ff` | `#9dc0d8` | `#38b6ff` | `#041420` | 14.1 / 8.0 / 8.3 |
| 4 | `dos-turbo` | **DOS / Turbo Vision** | Retro OS | `dos-turbo` *(new)* | `#000088` | `#0000aa` | `#000055` | `#ffffff` | `#a8c4ff` | `#ffff55` | `#000044` | 13.3 / 7.6 / 18.2 |
| 5 | `mpc-tactile` | **MPC / Akai Tactile** | Hardware | `mpc-tactile` *(new)* | `#d2cec5` | `#dedad0` | `#16181c` | `#181715` | `#524e47` | `#c42828` | `#ffffff` | 12.8 / 5.9 / 5.7 |
| 6 | `elektron-oled` | **Elektron OLED Matrix** | Hardware | `elektron-oled` *(new)* | `#070809` | `#0e1012` | `#040506` | `#f2f5f7` | `#8d969e` | `#ff5e1a` | `#080400` | 17.4 / 6.3 / 6.7 |
| 7 | `tr-808-909` | **Roland TR-808/909** | Hardware | `tr-808-909` *(new)* | `#1a1918` | `#262422` | `#121110` | `#f4efe6` | `#aba296` | `#f05a1e` | `#120700` | 13.5 / 6.1 / 5.9 |
| 8 | `eurorack-patch` | **Eurorack Modular Patch** | Hardware | `eurorack-patch` *(new)* | `#c8ccd0` | `#dadde0` | `#141618` | `#141618` | `#4a4f55` | `#005fb8` | `#ffffff` | 13.3 / 6.1 / 6.3 |
| 9 | `ssl-neve-desk` | **SSL / Neve Analog Desk** | Hardware | `analog-console` *(existing)* | `#141619` | `#1e2227` | `#0e1013` | `#edf1f5` | `#94a0ad` | `#e5a93c` | `#140d00` | 14.1 / 6.0 / 9.3 |
| 10 | `club-techno-oled` | **Club Techno OLED** | Studio Mood | `3die` *(existing)* | `#000000` | `#07080a` | `#000000` | `#f2f6f8` | `#8a949e` | `#00e5ff` | `#001418` | 18.4 / 6.5 / 12.3 |
| 11 | `dub-tape-warmth` | **Dub Tape Warmth** | Studio Mood | `console` *(existing)* | `#16110d` | `#211913` | `#0f0b08` | `#f2e6d4` | `#b09b82` | `#e08a2e` | `#140a00` | 14.1 / 6.5 / 7.3 |
| 12 | `editorial-swiss` | **Editorial Swiss** | Studio Mood | `swiss-grid` *(existing)* | `#e4e6e6` | `#f4f5f5` | `#ffffff` | `#0c0c0c` | `#525454` | `#cc1818` | `#ffffff` | 17.9 / 7.0 / 5.7 |

**Phase 2 Expansion Packs (3 additional packs, verified WCAG AA):**

| # | Pack ID | Name | Category | Base Theme JSON | `bg.app` | `surface.panel` | `surface.inset` | `text.primary` | `text.dim` | `accent` | `text.on.accent` | WCAG (`pri` / `dim` / `acc`) |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 13 | `amiga-wb` | **Amiga Workbench** | Retro OS | `amiga-wb` *(new)* | `#004c99` | `#0055aa` | `#003366` | `#ffffff` | `#cce4ff` | `#ff8800` | `#000000` | 7.3 / 5.6 / 8.8 |
| 14 | `beos-r5` | **BeOS R5** | Retro OS | `beos-r5` *(new)* | `#d4d4d4` | `#dcdcdc` | `#f4f4f4` | `#101010` | `#4a4a4a` | `#f2c200` | `#101010` | 13.9 / 6.5 / 11.3 |
| 15 | `vapor-dreamglass` | **Vapor / Dreamglass** | Studio Mood | `alien-studio-abyss` *(existing)* | `#180d29` | `#24153d` | `#110920` | `#f7ecff` | `#bfa6db` | `#ff6ad5` | `#1a0414` | 14.7 / 7.8 / 7.7 |

### 3.2 Widget Chrome, Geometry, Viz & Panel Pairing Specification

Every field below maps 1:1 to `plooks.StyleOverride` (`src/ui/panel_looks.zig:51-77`) and `look.zig` enums.

| Pack ID | `button` | `knob` | `bar` | `meter` | `tab` | `handle` | `corner` / `radius` | `frame` / `brackets` / `screws` | `viz` / `mono` | `numerals` / `case` | `glow` / `glass_off` | Optional Per-Panel Role Pairings |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| `win95-classic` | `.bevel` | `.disc` | `.fill` | `.bar` | `.text` | `.square` | `.square` / `0` | `.line` / `false` / `false` | `.line` / `false` | `.font` / `.asis` | `0.0` / `true` | `device_chain`, `tool` → `win311` (dark display wells built in) |
| `osx-aqua` | `.gel` | `.ring` | `.fill` | `.bar` | `.pill` | `.disc` | `.round` / `8` | `.line` / `false` / `false` | `.terrain` / `false` | `.font` / `.asis` | `0.15` / `false` | `device_chain`, `tool` → `soft-console-light` |
| `vista-aero` | `.gel` | `.ring` | `.fill` | `.led` | `.pill` | `.ring` | `.round` / `6` | `.line` / `false` / `false` | `.terrain` / `false` | `.font` / `.asis` | `0.45` / `false` | `mixer`, `control_bar` → `vista-aero` (`glass = .clear`); `device_chain` → `liquid-obsidian` |
| `dos-turbo` | `.outline` | `.field` | `.rule` | `.bar` | `.inset` | `.square` | `.square` / `0` | `.line` / `true` / `false` | `.cells` / `false` | `.font` / `.upper` | `0.0` / `true` | `browser`, `inspector`, `cmdline` → `terminal` |
| `mpc-tactile` | `.bevel` | `.disc` | `.fill` | `.led` | `.notch` | `.square` | `.round` / `2` | `.rim` / `false` / `true` | `.cells` / `false` | `.seg7` / `.upper` | `0.10` / `true` | `device_chain`, `tool`, `step_seq` → `pocket-lcd` *(iconic backlit LCD screen inside off-white chassis)* |
| `elektron-oled` | `.outline` | `.dial` | `.outline` | `.led` | `.inset` | `.square` | `.square` / `1` | `.line` / `true` / `false` | `.dots` / `true` | `.dots` / `.upper` | `0.25` / `true` | `device_chain`, `synth_station`, `step_seq` → `3die-amber` *(amber/orange OLED scopes)* |
| `tr-808-909` | `.bevel` | `.dial` | `.outline` | `.led` | `.notch` | `.disc` | `.round` / `2` | `.rim` / `false` / `true` | `.cells` / `false` | `.seg7` / `.upper` | `0.30` / `true` | `step_seq`, `mixer` → `console` *(classic red/orange/yellow/white step-key palette in clipColors)* |
| `eurorack-patch` | `.chamfer` | `.dial` | `.rule` | `.led` | `.tag` | `.ring` | `.chamfer` / `3` | `.rim` / `true` / `true` | `.line` / `false` | `.font` / `.upper` | `0.0` / `true` | `synth_station`, `tool` → `op-tactile`; `device_chain` → `minimal` *(dark module faceplates)* |
| `ssl-neve-desk` | `.bevel` | `.dial` | `.fill` | `.led` | `.notch` | `.disc` | `.round` / `3` | `.rim` / `false` / `true` | `.terrain` / `false` | `.font` / `.upper` | `0.25` / `true` | `mixer` → `analog-console`; `arrangement` → `studio-dark` |
| `club-techno-oled` | `.chamfer` | `.dial` | `.outline` | `.led` | `.tag` | `.diamond` | `.chamfer` / `4` | `.rim` / `true` / `false` | `.dots` / `false` | `.dots` / `.upper` | `0.55` / `true` | `device_chain`, `tool`, `mixer` → `3die` (`tint_color=#00e5ff`, `tint_strength=0.06`) |
| `dub-tape-warmth` | `.tinted` | `.wedge` | `.fill` | `.led` | `.notch` | `.disc` | `.round` / `4` | `.rim` / `false` / `true` | `.terrain` / `false` | `.seg7` / `.upper` | `0.40` / `true` | `device_chain`, `tool` → `crt-amber`; `arrangement` → `nocturne` |
| `editorial-swiss` | `.outline` | `.ring` | `.rule` | `.bar` | `.text` | `.square` | `.square` / `0` | `.line` / `false` / `false` | `.line` / `true` | `.font` / `.upper` | `0.0` / `true` | `browser`, `info`, `history` → `3die-paper` |
| *13. `amiga-wb`* | `.bevel` | `.field` | `.rule` | `.bar` | `.inset` | `.square` | `.square` / `0` | `.line` / `false` / `false` | `.cells` / `false` | `.dots` / `.upper` | `0.0` / `true` | `device_chain` → `amiga-wb` |
| *14. `beos-r5`* | `.bevel` | `.slider` | `.fill` | `.bar` | `.notch` | `.square` | `.square` / `0` | `.line` / `false` / `false` | `.line` / `false` | `.font` / `.asis` | `0.0` / `true` | `device_chain`, `mixer` → `macos9-platinum` |
| *15. `vapor-dreamglass`* | `.pill` | `.ring` | `.fill` | `.led` | `.pill` | `.diamond` | `.round` / `10` | `.line` / `false` / `false` | `.terrain` / `false` | `.font` / `.asis` | `0.75` / `false` | `device_chain`, `tool` → `synthwave` (`glass = .clear`); `accent_color=#ff6ad5` |

### 3.3 Implementation Notes on New Base Theme JSONs

- Packs 1, 9, 10, 11, 12, 15 work **immediately** over existing `design/themes/*.json` files (`win311`, `analog-console`, `3die`, `console`, `swiss-grid`, `alien-studio-abyss`) plus their `StyleOverride` color/widget overrides (zero new JSON required for initial launch!).
- Packs 2–8 (`osx-aqua`, `vista-aero`, `dos-turbo`, `mpc-tactile`, `elektron-oled`, `tr-808-909`, `eurorack-patch`) should ship as dedicated ~75-line JSON files in `design/themes/` following `win311.json` / `analog-console.json` / `alien-studio.json`, registered in `sm.themes` (`src/ui/settings_menu.zig:84`) and `layout_look_ui.swatches` (validated by `zig build test-ui -Dtest-filter="D191 look swatches"` and `settings_menu.zig:446`).
- **TR-808/909 `clipColors` signature:** Lead with Roland's 4 iconic step-key colours: `#e83b28` (Red), `#f0741e` (Orange), `#f2c82e` (Yellow), `#ebe6dc` (Cream) so arrangement clips and step sequencer lanes immediately read as an 808/909 faceplate.
- **Vista Aero Glass:** Set `"backdrop": { "kind": "abyss", "sky": ["#153b54", "#0c2233", "#050f18"], "floaters": 0, "shafts": 0.45 }` and `"glass": { "strength": 0.55, "tint": "#112738b8", "gutter": 4, "radius": 6 }` — calm glassy aurora sheen, zero cartoon bubbles (`floaters: 0`), `motion.enabled: false` by default.

---

## 4. Exact ZON Prefs Schema for `StyleOverride` & Active Pack Persistence

Currently `workspace.Prefs` (`src/ui/workspace.zig:133-157`) does not store `StyleOverride` or the selected Style Pack. Add a backward-compatible nested struct `StylePrefs` (with `.emit_default_optional_fields = false` already enabled in `workspace.write` at `workspace.zig:182`, so untouched defaults add **0 bytes** to `workspaces.zon`):

### 4.1 Schema Addition (`src/ui/workspace.zig`)

```zig
/// D204/R36: persisted Zen + Blender live style overrides (all fields default to "keep theme").
/// Stored as compact strings / 0xRRGGBB ints so ZON stays human-readable and resilient to enum reordering.
pub const StylePrefs = struct {
    pack: []const u8 = "",
    pair_panels: bool = true,
    // Widget & chrome overrides ("" = keep theme's own value)
    button: []const u8 = "",      // "flat"|"tinted"|"outline"|"bevel"|"pill"|"chamfer"|"gel"
    knob: []const u8 = "",        // "ring"|"dial"|"wedge"|"disc"|"field"|"slider"
    bar: []const u8 = "",         // "fill"|"outline"|"rule"
    meter: []const u8 = "",       // "bar"|"led"
    tab: []const u8 = "",         // "notch"|"inset"|"pill"|"text"|"tag"
    handle: []const u8 = "",      // "disc"|"ring"|"square"|"diamond"
    corner: []const u8 = "",      // "square"|"round"|"chamfer"
    radius: ?f32 = null,          // 0..12 pt
    frame: []const u8 = "",       // "none"|"line"|"rim"
    brackets: ?bool = null,
    screws: ?bool = null,
    viz: []const u8 = "",         // "line"|"terrain"|"cells"|"dots"
    monochrome: ?bool = null,
    numerals: []const u8 = "",    // "font"|"seg7"|"dots"
    label_case: []const u8 = "",  // "asis"|"upper"
    glow: ?f32 = null,            // 0..1.5
    // Zen color & atmosphere transforms
    hue: f32 = 0,
    saturation: f32 = 1,
    lightness: f32 = 0,
    contrast: f32 = 1,
    tint_rgb: u32 = 0,            // 0xRRGGBB (0 = none)
    tint_strength: f32 = 0,       // 0..0.45
    accent_rgb: u32 = 0,          // 0xRRGGBB (0 = none)
};
```

Add one field to `workspace.Prefs` (`src/ui/workspace.zig:150`):
```zig
    /// D204/R36: active Style Pack and Zen/Blender widget & color overrides.
    style: StylePrefs = .{},
```

### 4.2 Serialization, Hashing & Restore Wiring

1. **`src/ui/panel_looks.zig` helpers:**
   - `pub fn toStylePrefs(s: *const State) wsp.StylePrefs`: maps every non-null optional enum via `@tagName(x)`, converts `tint_color`/`accent_color` via `toRgb(c)` (preserving `0` when unset), and emits `pack = s.active_pack.slice()`.
   - `pub fn fromStylePrefs(p: *const wsp.StylePrefs) StyleOverride`: parses each non-empty string with `std.meta.stringToEnum(...)`, restores `tint_color = if (p.tint_rgb != 0) tk.fromRgb24(p.tint_rgb) else 0` and `accent_color = if (p.accent_rgb != 0) tk.fromRgb24(p.accent_rgb) else 0`.
   - Update `plooks.restore(...)` (`src/ui/panel_looks.zig:533-549`) to accept `style: *const wsp.StylePrefs`: set `s.active_pack = .from(style.pack)`, `s.pair_panels = style.pair_panels`, `s.style = fromStylePrefs(style)`, and call `refreshApp(v)` (or apply `s.style` in `setApp` once `look_next` finishes loading — `refreshApp` at `panel_looks.zig:254` **already** calls `s.style.apply(&s.base)`!).
   - **Important bug fix in `restore` (`panel_looks.zig:543`):** Currently `if (!std.mem.eql(u8, cur, "classic")) return;` aborts restoring `app_palette` AND would abort restoring `style` if the user launched with `--look` or if the default look changed. Always restore `s.style` even when `look` is overridden, or only skip `look_next` when a CLI `--look` flag was explicitly passed.
2. **`src/ui/areas_view.zig`:**
   - In `prefsKey` (`areas_view.zig:993-1013`): hash `v.plook.active_pack.slice()`, `v.plook.pair_panels`, and `std.mem.asBytes(&v.plook.style)` (after canonicalizing float `-0.0` to `0.0` or hashing fields individually to avoid padding-byte jitter!).
   - In `writePrefs` (`areas_view.zig:1039`): pass `.style = plooks.toStylePrefs(&v.plook)`.
   - In `readPrefs` (`areas_view.zig:1074`): pass `&prefs.style` into `plooks.restore(...)`.
3. **Round-Trip Unit Test (`src/ui/panel_looks_test.zig`):**
   - Apply `StylePack` `"elektron-oled"` + tweak `hue = -18`, `tint_color = 0xff2266aa`, `tint_strength = 0.22`, `button = .chamfer`, `radius = 4`, serialize via `areas_view.writePrefs`, parse back into a fresh `View` via `readPrefs`, and assert field-by-field equality of `v.plook.style`, `v.plook.active_pack`, and resolved `v.tok.look.control.button == .chamfer` + `theme.contrast(...) >= 4.5`.
