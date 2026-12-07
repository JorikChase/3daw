# R19 — FL Studio: layout architecture, design palette, document model (clean-room)

Thread R19 · feeds D60/D64 (FL Studio workspace + palette) and D66 (speak every DAW's format) ·
status: **report v1, 2026-12-07** · sibling threads: R18 (Ableton), R20 (Pro Tools, later).

Deliverables:
- this report;
- board [`design/concepts/R19-fl-workspace.html`](../../design/concepts/R19-fl-workspace.html);
- preset + palette proposal [`design/presets/fl-studio.json`](../../design/presets/fl-studio.json);
- read-only `.flp` dumper [`experiments/R19-flp/`](../../experiments/R19-flp/README.md).

**Method (D2, D25, D66).** Public sources only:
- Image-Line's online manual, which now documents **FL Studio 2026.2** (1 Dec 2026) — `MAN/` below = `https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/`;
- Image-Line news and knowledge-base pages;
- public open-source format documentation: PyFLP (GPL-3.0), Monad FLParser (GPL-3), node-flp (GPL-3), flpdiff (MIT);
- two community theme tools.

No FL Studio binary was opened, decompiled or traced. Format ids and struct layouts are facts read from those projects' docs and source, written up here in our own words and tables. **No code from them was copied** (PyFLP is GPL-3.0-or-later; our tree is AGPL-3.0-or-later, so even copying would be legal, but we keep the clean-room habit).

One real `.flp` was available: Jorik's own FL 20.0.5 file (`~/Desktop/sound/jjjj.flp`). It was read only; nothing of it is committed except counts.

**Trademarks (D6/D60).** "FL Studio", "Channel Rack", "Playlist" and the rest are named here to describe what we study. In the 3DAW UI the preset is called **"Pattern Studio (FL-style)"** — the name is open, see §9.

---

## 1. Answer in 8 lines

1. FL's layout is a **desktop of overlapping windows**, not a tiled panel set: toolbar band on top, Browser docked left, and Playlist / Channel Rack / Piano roll / Mixer / plug-in windows floating over a workspace. Any of them can be detached to another monitor. Our D27 area model reproduces it with **areas + floating areas**; floating areas are missing today.
2. FL's document model has **three separate objects** where 3DAW has one `Track`:
   - **Channel** — the sound source;
   - **Playlist track** — a free lane holding any clip;
   - **Mixer insert** — the strip.

   **Patterns** are shared, multi-channel note containers, placed as **pattern clips** (instances). This is the biggest model gap.
3. An `.flp` is a flat **TLV event stream** (`FLhd` + `FLdt`) and is well documented publicly. The dumper read the sample cleanly: 5 channels, 1 pattern (31 notes, 19 step notes), 1 playlist item, 127 inserts × 10 slots, 4 697 mixer-param records.
4. **Import is feasible** for:
   - tempo / time signature, channels, patterns, notes, playlist items, arrangements;
   - mixer levels, pan, routing, sends and built-in EQ;
   - automation clips, audio clips with sample paths, time markers;
   - VST/CLAP plug-ins with their opaque state, through FL's documented wrapper sub-events.
5. **Opaque**: FL-native generators and effects (Sytrus, 3x Osc, FLEX, Fruity DrumSynth, Parametric EQ 2, …) store private blobs. Only ~12 small natives are publicly decoded. A real FL project usually leans on natives, so **imports will often play silent channels** until they are replaced or audio is bounced.
6. **Round-trip** is realistic only as **patch-in-place** writing: keep the original event stream and rewrite only the events we understand. PyFLP and flpdiff prove this approach. Writing a fresh `.flp` FL accepts across FL 20 → 2026 is a moving target: record sizes changed in FL 21, 25 and 26.
7. For collaboration, the reliable hand-back to an FL user today is **stems per mixer insert + MIDI per channel/pattern + a manifest**. A patched `.flp` (notes, arrangement, mix moves) is phase 2.
8. Palette: FL exposes **themable roles**, not a free token set: Hue/Sat/Brightness/Contrast/Text globals plus Selection, Highlight, Mute, Option, Steps odd/even, Meters ×6, Waves ×6 and Note colours ×16. We map these onto our tokens. Default hex values are **estimates** until measured from a running FL (§3.4).

---

## 2. Layout architecture

### 2.1 Window inventory (FL 2024 → 2026.2)

| Window | Key | What it is | Version notes | Source |
|---|---|---|---|---|
| **Toolbar band** | Ctrl+F11 hides | See the list below this table | 2026.2: toolbar shortcuts can be rebound | MAN/toolbar_panels.htm |
| **Browser** | Alt+F8 | See the list below this table | 2026.1: wider by default, inline waveforms | MAN/browser.htm, MAN/basics_new.htm |
| **Channel Rack** | F6 | See §2.1a | 2025.1 Loop Starter; 2026.1 Sort by type | MAN/channelrack.htm |
| **Playlist** | F5 | See §2.1b | 2024 Make unique; 2024.2 ghost notes from overlapping patterns; 2025.1 per-clip stretch/pitch/reverse; 2026.1 clip pan, collapse groups | MAN/playlist.htm |
| **Piano roll** | F7 | See §2.1c | 2024 AI chord progression, note repeat | MAN/pianoroll.htm |
| **Mixer** | F9 | See §2.1d | 2025.1: 125 → 500 dynamic inserts; 2026.2: 10 → 25 slots, EQ minimised by default | MAN/mixer.htm, MAN/basics_new_25.htm |
| **Plug-in picker** | F8 | Grid of plug-ins, effects left and instruments right; drag onto a channel or slot. 2026.2 adds the "Nebula" preset map | | MAN/menu_view.htm |
| **Plug-in database** | Shift+F8 | | | MAN/basics_shortcuts.htm |
| **Plug-in windows** | | Wrapper with preset arrows, detachable; Alt+F12 closes all | | MAN/basics_interface.htm |
| **Touch controller** | Alt+F7 | | | MAN/basics_shortcuts.htm |
| **Gopher** (AI help) | Alt+F1 | | 2025.1 | MAN/basics_new_25.htm |

**Toolbar band** contents:
- main menu;
- transport (Space play, R record; tempo 10–522 BPM);
- **pattern selector** (up to 999 patterns);
- **PAT/SONG** switch;
- shortcut-icon panel (user-editable);
- CPU/RAM readout;
- **Title & Hint bar**: a status line that explains whatever is under the cursor, plus an optional floating "Extended hint panel".

**Browser** contents:
- tabs All / Current project / Plugin database / Online content / Starred (user-editable);
- tags, boolean search;
- docks left or right, can be detached, has an auto-hide fly-out.

#### 2.1a Channel Rack (F6)
- **Rows are channels**: Mute/Solo LED · pan · volume · target-mixer-insert box (Alt+M; "---" = Master) · channel button (name) · selector + activity LED · step buttons *or* a piano-roll preview.
- **Step sequencer**: 16th-note steps, default 16, up to 512. Graph editor (Ctrl+K) has per-step lanes: note, velocity, release, fine pitch, pan, mod X/Y, shift, repeat.
- **Channel types**: layer, generator, sampler, **audio clip**, **automation clip** — audio and automation clips are rack channels.
- **Filter groups** show one group at a time (PgUp/PgDn).
- Swing and pattern length controls.
- The window can be detached.

#### 2.1b Playlist (F5)
- Up to 500 **clip tracks** that are *not* bound to an instrument or mixer insert. Any clip type goes on any track, and clips may overlap.
- **Clip types**: pattern, audio, automation.
- **Track Mode** can bind 1:1 channel ↔ track ↔ insert ("Instrument / Audio track").
- **Clip Source** selector and **Picker panel** (Alt+P).
- **Arrangements** dropdown: several per project, sharing rack and mixer.
- **Time markers** (Alt+T), including loop, skip, pause and time-signature markers.
- **Performance mode** (Ctrl+P).
- Tools: P draw, B paint, D delete, T mute, S slip, C slice, E select, Z zoom, Y play.

#### 2.1c Piano roll (F7)
- **One channel at a time**, with **ghost notes** from other channels, tracks and pattern clips (Alt+V; Ctrl+Alt+V makes ghosts editable).
- Tools: P, B, N drum paint, D, T, I interpolate, C, E, Z, Y.
- Chord stamp and chord-progression tool, scale snap/highlight, slide and portamento notes, **16 colour groups**.
- Event-editor lane below (Shift+F cycles the target).
- Tool windows: arp, strum, riff machine, randomize, chop, LFO.

#### 2.1d Mixer (F9)
- **500 inserts** (FL 2025.1+, dynamic), plus Master and "Current".
- **25 FX slots** per insert (FL 2026.2; 10 before).
- Built-in 3-band EQ, phase, swap L/R, stereo separation, pan, fader.
- Sends by switch (post-fader) or sidechain-only.
- Track inspector with FX panel on the right or left.
- Docks Left / Middle / Right (left and right are fixed, middle scrolls); 8 view sizes.

### 2.2 Window management

FL treats its main window as a **desktop**: windows overlap, move, resize and zoom (MAN/main_windows.htm).

- **Detached** (window menu) frees a window from that desktop, so it can sit on another monitor. Playlist, Piano roll, Mixer and Channel Rack all support it, and plug-ins open detached on FL's screen since 21.0.3 (MAN/toolbar_panels.htm).
- **Maximize for all monitors** stretches the main window across screens.
- **Enter** toggles the Playlist between maximised and restored.
- **Tab** cycles through windows; **Esc** closes the focused one.
- **F12** closes all windows; Ctrl+F12 closes the unfocused ones; Alt+F12 closes all plug-in windows.
- **View ▸ Arrange windows** offers stored layouts: Realign (Ctrl+Shift+H = default install layout), Desktop (default), Alternate, Tablet (default/alternate), and Custom + "Save custom layout" (MAN/menu_view.htm).
  - Whether layouts are stored per project or globally is not documented. A forum request to auto-load the custom layout at startup suggests it is global and not automatic. UNVERIFIED.
- **Docking**: the manual documents docking only for the Browser (left/right) and for mixer tracks (left/middle/right). The main editors are floating windows, not docked panels.

**Default layout at 1920×1080** — no official measurement exists; this is the commonly seen layout, **UNVERIFIED**:

| Region | Placement and size |
|---|---|
| Toolbar band | Top, full width, ~60–70 px: menu row + panels row + hint bar |
| Browser | Docked left, ~15–18 % of width; wider since 2026.1 |
| Playlist | Fills the rest of the workspace |
| Channel Rack | Floats over the Playlist's upper left, ~640 × 300–400 px for 4–8 channels |
| Mixer | Closed at first; opens as a large floating window over the lower ~45 % |
| Piano roll | Closed at first; opens floating, about Playlist-sized, when a channel is edited |

Plan to **measure** these from a running FL (Realign, 1920×1080, 100 % scaling) before the preset ships (§3.4).

### 2.3 Shortcut table (official, MAN/basics_shortcuts.htm)

| Key | FL action | 3DAW mapping in the FL preset |
|---|---|---|
| F5 / F6 / F7 / F9 | Playlist / Channel Rack / Piano roll / Mixer | Focus or toggle the area with that editor; open it floating if absent |
| F8 / Shift+F8 | Plug-in picker / database | ⌘K scoped to `#` devices & plug-ins (D50) |
| Alt+F8 | Browser | Toggle the Browser area |
| F12 / Ctrl+F12 | Close all / unfocused windows | Close all floating areas / all but the focused one |
| Ctrl+Shift+H | Arrange windows (Realign) | Reset workspace to preset |
| Tab / Esc | Cycle / close window | Cycle area focus / close floating area |
| Enter | Max/restore Playlist | Toggle area maximise (Blender's Ctrl+Space) |
| Space / R / L | Play / record / PAT-SONG toggle | Transport + new `pattern_mode` flag |
| P B D T S C E Z Y | Playlist & Piano roll tools | Tool keys in arrangement / piano areas, active only in the FL preset keymap |
| Alt+V / Ctrl+Alt+V | Ghost notes / editable ghosts | Existing `pr_ghosts` / `pr_others` toggles (D30) |
| Ctrl+P / Alt+P / Alt+T | Performance mode / Picker / time marker | Missing editors (§2.4) |
| Ctrl+L (rack) | Route selected channels to free inserts | `route_to_free_insert` command (new) |
| F10 | **MIDI settings** (not general settings) | Preferences ▸ MIDI |

Keymaps are per preset. FL's letter tools clash with Live's defaults, so the FL preset must ship its own keymap. D32/⌘K stays the same in every preset.

### 2.4 Map onto D27 areas: what 3DAW has, what is missing

Today: `src/ui/view.zig` has an arrangement area plus one **bottom area** switching between `devices` and `piano` (A17: no split/join yet). Mixer is `mixer_ui.zig`, browser is in place, ⌘K (D50).

| FL window | 3DAW editor today | Status | Needed for a faithful FL preset |
|---|---|---|---|
| Toolbar band + hint bar | Control bar | **partial** | PAT/SONG switch, pattern selector, hint line (status text of hovered node — our UI tree already has labels for MCP, D13) |
| Browser (left) | Browser / sounds | **have** | Tabs, starred, "Current project" tree (channels, patterns, automation, samples) |
| Playlist | Arrangement | **partial** | Free lanes not bound to a track; pattern clips (instances); automation clips; clip-source picker; multiple arrangements; time-marker actions; FL tool set |
| Channel Rack | — | **missing** | New editor `channel_rack`: rows = channels (§5); step grid ↔ notes of the current pattern; graph-editor lanes; filter groups; target-insert box |
| Piano roll | Piano roll (D30 ghosts, scale, chords, expression lanes) | **have, closest** | Edits "channel X in pattern Y"; ghost sources = other channels in this pattern + other pattern clips; colour groups (16); slide/porta flags; FL tool keys |
| Mixer | Mixer | **partial** | Insert grid decoupled from tracks (§6.3); N→1 channel→insert; insert→insert routes with levels; per-insert 3-band EQ (our EQ device can stand in); inspector + FX slots on the side; left/middle/right docks; up to 500 inserts |
| Plug-in picker | ⌘K `#` scope (D50) | **have (differs)** | Optional grid view of ⌘K results |
| Plug-in windows | D54 docked/floating editors | **have** | Detached windows ↔ D54 floating |
| Performance mode | — | **missing** | Grid of playlist tracks × "zone" bars. Overlaps the Live Session view (R1 §2.2); one launch engine for both |
| Floating / detached windows | — | **missing** | **Floating areas** (an area not in the split tree, z-ordered, movable, can leave the main window) and **multi-window** (an area in its own OS window) |
| Arrange-window presets | Workspace tabs (D27) | **partial** | "Realign" = reset workspace; per-user custom layouts (layout state is user-local, SPEC §5.0) |

**Proposal for D27 (open, §9 Q1).** Add two area kinds next to the split tree:
- **floating** — child of the main window, z-ordered, snaps to edges;
- **detached** — its own OS window, reusing the D54 floating-window code.

A workspace preset then lists split areas *and* floating ones. That is how FL's "desktop" maps without giving up the Blender model: the FL preset is a split tree (browser | playlist) plus floating areas (channel rack, mixer, piano roll). Users who prefer tiling can dock any floating area into the tree.

### 2.5 Pattern workflow vs linear arrangement

FL's core loop, from MAN/basics_workflow.htm and MAN/playlist.htm:

1. Pick a pattern number.
2. Program steps or piano-roll notes for *any* channels in it.
3. Paint pattern clips on any playlist track.
4. Reuse them everywhere — editing the pattern updates every instance.

**Split by channel** turns one multi-channel pattern into one pattern per channel; 2026.2 asks where to place them. **Make unique** detaches one instance. **PAT** mode loops the current pattern in place of the song. **Track Mode** gives an optional Live/Pro-Tools-like binding of channel = playlist track = mixer insert.

3DAW (Live model) instead has clips owned by one track, unique content, and track = source = strip. §6 discusses how to carry FL's model without breaking the Live mode.

---

## 3. Design palette (roles → tokens)

### 3.1 How FL theming works (FL 21+)

Source: MAN/envsettings_themes.htm, MAN/basics_new_21.htm, image-line.com/blog/fl-studio-2024-is-here.

- **Global sliders**: Hue, Saturation, Brightness, Contrast (spread between UI elements), Text brightness. They are applied **on top of one built-in base palette** — FL themes are transforms of the default, not free palettes.
- **Role pickers**:
  - Selection — selected mixer and playlist tracks;
  - Highlight — toolbar buttons;
  - Mute LEDs;
  - Option LEDs;
  - Steps odd / even;
  - Meters (6 dB bands);
  - Waves (6 frequency → colour stops, when "colourful waveforms" is on);
  - Text.
- **Switches**: "Light mode" and "Audio and automation clips use note colours".
- **Saved with a theme**: the 16 note colours and the background image/settings.
- **Set per editor** (View ▸ Grid color): grid colour.
- **File**: `.flstheme` is a plain `Key=Value` text file with colours as signed 32-bit ARGB, per two community tools (github.com/AshutoshIWNL/fl-studio-theme-skill, github.com/AUstnnnnnn/themer). Image-Line does not document the format.
- **Renderer**: FL 2024 moved its GUI renderer to Blend2D. Tool buttons no longer change colour on hover — relevant for D57: our FL preset keeps our hover states.

### 3.2 Role map (FL role → 3DAW token)

Our token names come from `design/tokens.json` and the R14 §5.2 theme format.

| FL role | 3DAW token(s) | Notes |
|---|---|---|
| base palette + Hue/Sat/Brightness/Contrast | all `surface.*`, `bg.app`, `line.*` | Add **`$theme.transform {hue, sat, light, contrast, text}`** to the theme format: applied to every non-data colour at load time. Generic and useful beyond FL (§9 Q4) |
| Selection | `accent`, `accent.soft`, `selection.inactive` | FL's selection is green (selected mixer fader turns green: MAN/mixer.htm) |
| Highlight | `state.hover` tint, `workspace.tab.active` | Toolbar-button highlight |
| Mute LED | new `led.on` / `led.off` | FL LEDs read "lit = playing" — inverse of our mute-button convention |
| Option LED | new `led.option` | |
| Steps odd / even | new `step.odd`, `step.even`, `step.on` | Groups of 4 steps alternate |
| Meters ×6 | `meter.stops` (6 stops) | Ours has 4; theme may give more |
| Waves ×6 + stops | `waveform.presets.<fl>` ramp | Fits D28/D49 ramps exactly |
| Note colours ×16 | `clipColors` (16) + new `noteGroups[16]` | FL's 16 note colour groups ≈ our 16 clip colours |
| Grid colour per editor | `line.grid`, `line.grid.bar` with `area[playlist]` / `area[piano]` qualifiers | R14 qualifiers already allow this |
| Text | `text.primary/secondary/dim` | |
| State colours | `state.record` (arm red), `state.warn`, new `state.missing` (red channel button), `state.locked` (orange), `pdc.auto` (orange), `pdc.manual` (blue) | From the manual's control descriptions |

### 3.3 Character, type, density, control vocabulary

- **Character** (ESTIMATE, see §3.4):
  - mid-dark, desaturated **slate grey with a slight blue cast**;
  - panels a few steps lighter than the workspace;
  - green selection, orange/amber highlight;
  - LCD-style digits in the toolbar;
  - pattern clips in muted note-group colours (the colour picker's "lock to safe colours" keeps them mid-saturation, MAN/basics_interface.htm).
- **Type**:
  - Segoe UI on Windows, Arial fallback (UNVERIFIED, Wine bug threads);
  - no in-app font choice; ~11–13 px at 100 %;
  - for us: Inter 11 px stays (D35); the preset only changes the value font to an LCD-ish mono for the transport.
- **Density and scaling**:
  - very dense;
  - scaling knobs: main GUI scaling, pop-up and toolbar scaling separately, "thick lines", "high visibility" (MAN/envsettings_general.htm).
  - These map onto our `scale.ui.zoom`, `area.zoom` and `density.compact`.
- **Control vocabulary** (MAN/basics_interface.htm, channelrack.htm, mixer.htm, playlist.htm):
  - small round knobs with indicator line/arc;
  - right-click → type value / link to controller;
  - middle- or Alt-click resets; Ctrl-drag for fine adjustment;
  - LCD number boxes (drag, or click their edges to step);
  - step buttons;
  - LED toggles (mute / option);
  - window-menu icon top-left of each window;
  - mixer strip, top to bottom: peak meter → name → icons (phase, swap, FX, PDC, arm, send) → mute LED → pan → stereo separation → fader → I/O → send switches;
  - channel row, left to right: LED → pan → vol → insert box → name button → selector → steps;
  - playlist track header: selector, name + colour, icon, mute, track mode, arm, group.

  Our knob ring / bar / meter styles (R14 `control.*`) cover these. New are **step button**, **LED toggle**, **LCD readout** and **send switch** (§3.5).

### 3.4 Values

**No public source gives the default theme's hex values**; community generators ship their own palettes. Every hex in `design/presets/fl-studio.json` is therefore our own **ESTIMATE**, marked `"measured": false`.

To measure (D25 black-box, allowed):
1. Install FL (trial is fine), apply Theme ▸ Reset, 1920×1080 at 100 %.
2. Screenshot each window and sample role colours: workspace, panel, header, step odd/even/on, LEDs, meter bands, selection, text levels.
3. Measure the layout proportions of §2.2.
4. Record into the preset with `"measured": true` and the FL version.

Needs Jorik or a machine with FL (§9 Q6).

### 3.5 New widget types the preset needs (D53: widget types are Zig code)

| Widget | Behaviour |
|---|---|
| `step` | Toggle; drag paints; right-drag clears; groups of 4 use `step.odd` / `step.even`; lit = `step.on` |
| `led` | Small round/square toggle; lit = active |
| `lcd` | Numeric readout in an LCD style; drag to change, click edges to step |
| `insert_box` | Small numeric field that drags through insert numbers ("---" = main) |
| `send_switch` | Arrow toggle at the strip foot that turns into a level knob on the destination strip |

---

## 4. The `.flp` document model ("DOM")

Sources:
- `PY/` = github.com/demberto/PyFLP/blob/master/ (`pyflp/_events.py`, `project.py`, `channel.py`, `pattern.py`, `arrangement.py`, `mixer.py`, `plugin.py`, `timemarker.py`, `controller.py`, `docs/architecture/flp-format.rst`);
- `MON/` = github.com/monadgroup/FLParser (`Enums.cs`, `ProjectParser.cs`);
- `FD/` = github.com/dawhubapp/flpdiff/blob/main/docs/fl-format/ (`flp-format-spec.md`, `fl25-event-format.md`; MIT, covers FL 21–26).

Struct offsets below are **start** offsets. PyFLP comments give end offsets.

### 4.1 Container

```
"FLhd" u32 6 | i16 format | u16 channel_count | u16 PPQ
"FLdt" u32 size | events...
event = u8 id + payload
   id   0..63  → 1 byte      id 128..191 → 4 bytes (LE)
   id  64..127 → 2 bytes     id 192..255 → varint length (LEB128) + bytes
```

- **format**: 0 = project; other values are `.fst`, `.fsc` and similar states.
- **PPQ**: one of 24…960; our sample has **96**.
- **Strings**: UTF-16LE since FL 11.5. The version event (199) stays ASCII and must come before any string.
- **FL 25 exception** (FD): id 0xAC carries 3 bytes, and the first 192 is a UTF-16 banner. An importer needs an override table — our dumper has one.
- **3DAW time conversion**: `tick_3daw = tick_flp × 705 600 / PPQ`. 705 600 = 2⁶·3²·5²·7², so this is an exact integer for PPQ 24, 48, 72, 96, 120, 144, 168, 192 and 960. PPQ 384 and 768 (2⁷, 2⁸) leave a half/quarter tick on odd positions: round, and count it in the report.

### 4.2 Object model (scopes are opened by "New" events)

```
Project ─ version, build, tempo (156: BPM×1000), time sig (17/18), pitch (80), pan law (23),
│         title/artists/genre/comments/url/data path (194–207), created + time spent (237)
├─ Channel[]        opened by 64 New(iid)  ── type (21): 0 sampler, 2 native (incl. audio clip),
│   │                                          3 layer, 4 instrument, 5 automation
│   ├─ routed to insert (22: −1 current, 0 master, n)    display group (145 → 231 names)
│   ├─ levels (219: vol 0..12800 (10000 dflt), pan, pitch, filter)  delay (209)  env/LFO ×5 (218)
│   ├─ sampler params (215), tracking ×2 (228), polyphony (221), sample path (196)
│   ├─ layer children (94 ×n)          automation points (234) + target link (227)
│   └─ Plugin: internal name (201) · display name (203) · colour (128) · icon (155)
│               · wrapper (212: window flags, page, size) · state (213, opaque or decoded)
├─ Pattern[]        opened by 65 New(iid, 1-based; appears twice)
│   ├─ notes (224: 24-byte records, any channel)   controllers (223: 12-byte records)
│   └─ name (193), colour (150), length (164), channel iid (160, FL 20.1+)
├─ Arrangement[]    opened by 99 New (FL 12.9.1/20+)
│   ├─ name (241), time markers (148 pos [+0x08000000 = time-sig marker], 205 name, 33/34)
│   ├─ Track ×500 (238 data: colour, icon, height, perf-mode motion/press/sync, grouped flag; 239 name)
│   └─ playlist (233: records 32 B ≤FL 20 · 60 B FL 21–24 · 80 B FL 25 · 88 B FL 26)
└─ Mixer
    ├─ Insert ×127 (≤FL 2024) / up to 500 dynamic (2025.1+)
    │   ├─ flags (236: polarity, swap, fx on, enabled, solo, locked, audio track, dock L/M/R …)
    │   ├─ routing (235: one bool per destination insert), input (154), output (147, ends insert)
    │   ├─ name (204), colour (149), icon (95)
    │   └─ Slot ×10 (≤FL 2026.1) / 25 (2026.2): opened by 98 Index → Plugin (as above)
    └─ params (225: one project-wide array of 12-byte records
                {?, u8 id, ?, u16 insert<<6|slot, i32 value}; id 0 slot on, 1 slot mix,
                 64+n send level to insert n, 192 vol (12800 = 0 dB), 193 pan, 194 stereo sep,
                 208–210/216–218/224–226 EQ gain/freq/Q)
```

**Note record (224), 24 bytes:**

| Field | Type | Notes |
|---|---|---|
| position | u32 | |
| flags | u16 | 0x08 = slide |
| channel | u16 | |
| length | u32 | **0 = step** |
| key | u16 | 60 = C5 |
| colour group | u16 | |
| fine pitch | u8 | 120 = 0 ct |
| ? | u8 | |
| release | u8 | |
| MIDI ch / note colour | u8 | |
| pan | u8 | 64 = centre |
| velocity | u8 | 0–128 |
| mod X | u8 | |
| mod Y | u8 | |

**Playlist record (233)**:

| Field | Type | Notes |
|---|---|---|
| position | u32 | |
| base | u16 | 0x5000 = 20480 |
| item | u16 | > base → pattern (item − base); ≤ base → channel iid (audio or automation clip) |
| length | u32 | |
| track | u16 | 499 − index |
| group | u16 | |
| … flags | u16 | 0x2000 = muted (MON) |
| … start / end offset | f32 ×2 | at 24 / 28 |
| FL 21+ tail | | clip id (FL 25), f64 scale … |

**VST wrapper state (213 when internal name = "Fruity Wrapper")**: `u32 version-marker` + repeated `{u32 id, u64 len, bytes}`. Sub-ids:

| Sub-id | Content |
|---|---|
| 1 | MIDI |
| 2 | flags |
| 50 | info |
| 51 | fourcc |
| 52 | GUID |
| 53 | **plug-in chunk** |
| 54 | name |
| 55 | path |
| 56 | vendor |

The version marker tells which FL saved the file: 6 = FL 9 … 12 = FL 25.2 (FD).

### 4.3 What the sample file showed (experiments/R19-flp)

Confirmed on FL 20.0.5.91:
- container, PPQ 96, UTF-16 strings;
- 24-byte notes;
- **32-byte playlist records**, `base 0x5000`, `499 − track`, offsets −1.0 = untrimmed;
- 127 inserts × 10 slot records;
- insert 0 = master: inserts 1…n route only to index 0;
- one bool per destination in 235;
- 12-byte mixer params (2 541 slot, 632 send, 381 vol/pan/sep, 1 143 EQ records);
- **33 track records, not 500**, each 62 bytes (PyFLP documents 500 × 66 bytes for 20.9.1). Why FL 20.0.5 wrote 33 is unknown (perhaps only tracks up to the last non-default one). Importers must not assume a fixed count or size.
- **step notes**: the step sequencer is not a separate structure; steps are notes of length 0 in the pattern (19 of 31 here).

All five channels were FL-native generators: a kick synth, two pad/drum generators, a drum synth (19.9 KB state) and a drum sampler. All are **opaque** to us: a faithful import of this project would have no sound without FL.

### 4.4 FL DOM ↔ 3DAW core model (`src/core/project.zig` @ 8ff0eeb)

| FL object | 3DAW today | Fit | Gap |
|---|---|---|---|
| Project tempo / time sig / PPQ | `tempo_bpm`, `beats_per_bar`, ticks 705 600/q | ✔ | Tempo automation (FL: automation clip on tempo); FL time-sig markers in arrangements |
| Channel (generator) | `Track{kind=midi}` + `Device{plugin, instrument=true}` | ◐ | Source is fused with lane and strip; no native sampler; no layer channel; channel → insert N:1 |
| Sampler / audio-clip channel | `Clip{media}` on an audio `Track` | ◐ | FL audio clip = channel (settings shared by every instance) + playlist instances; we have per-clip only |
| Pattern (multi-channel notes, shared) | `MidiClip` + `Note{clip}` on one track | ✖ | **No shared content** (linked instances); no multi-channel container; no step flag (`length 0`) |
| Pattern clip | `MidiClip` | ◐ | Needs to reference shared content + offset/length |
| Playlist track (free lane, 500) | `Track` lane | ✖ | Lanes are bound to tracks in 3DAW |
| Automation clip (channel + points + target) | `AutoLane{addr}` + `AutoPoint{bend}` per track | ◐ | Ours is bound to a track and not movable/instanced; FL tension ≈ our `bend` (needs a curve-mapping study, D31) |
| Pattern controllers (223) | `AutoLane` points | ◐ | Clip-relative automation lives in the clip (D31 wants it) |
| Arrangement ×n | one per project | ✖ | Multiple arrangements sharing sources + mixer |
| Time markers (loop / skip / pause / time sig) | — | ✖ | Markers + actions |
| Mixer insert ×127/500 | `Track` (role normal/group/ret/main) | ◐ | Strips exist only as tracks; FL has strips without clips. Every insert → a track is fine for import |
| Insert routing (DAG + level per link) | `parent` (tree) + `sends[12]{gain, pre}` | ◐ | FL allows any insert → many inserts. Map first route → output (`parent`), extra routes → sends; >12 sends or cycles need warnings |
| Insert built-in EQ (3 band) | EQ device (8 bands) | ✔ | Map onto an EQ device at the head of the chain |
| FX slot plug-in (VST/CLAP/AU) | `Device{plugin: PluginRef + state_path}` | ✔ | State from wrapper sub-event 53; format/GUID from 51/52 |
| FX slot native effect | built-in devices (EQ, comp, delay, sat, limiter, Soundgoodizer-like D19) | ◐ | ~12 decoded natives map to ours (Fruity Balance → utility, Soft Clipper → saturator, Soundgoodizer → D19 macro …); the rest opaque |
| Note fields: slide, porta, fine pitch, pan, release, mod X/Y, colour group | `Note{key, vel, bend, pressure, timbre, pan}` | ◐ | fine pitch → `bend`; pan → `pan`; mod X/Y → `timbre`/`pressure`? (FL-specific, keep as raw); slide → needs a glide note flag; release velocity missing |
| Channel/step swing, graph editor | — | ✖ | Groove/swing per channel |
| Performance-mode track settings | — | ✖ | Shared launch engine with Session view (R1/R18) |
| Display groups / filter groups | — | ✖ | View-level grouping of channels |

---

## 5. Model change options (for decision, not decided)

The pattern / channel-rack concept vs our track/clip model is the main question. Four options:

**A. Flatten on import.**

How it maps:
- each pattern clip → one `MidiClip` per used channel, on that channel's track;
- audio clips → `Clip`;
- automation clips → points on `AutoLane`s (overlapping instances: last one wins);
- inserts → tracks with roles;
- playlist lane placement and arrangements 2…n are dropped or reported.

Cost: small — about the size of `als.zig`. **Loses** "edit once, play everywhere", lane layout and multiple arrangements. One-way.

**B. Shared clip content (linked clips / patterns).**

New objects:
- `Pattern { id, name, color, length }`, which owns `Note`s that carry `channel: Id`;
- `PatternClip { pattern, lane, start, length, offset }`.

A Live-style MIDI clip is then the special case "pattern with one channel, used once". Benefits:
- Live users get linked clips;
- step notes are `length 0` notes plus a step-view flag;
- CRDT-friendly (D38): instances are small, content is shared.

Cost: medium — engine scheduling per instance, piano roll edits pattern + channel.

**C. Decouple lanes, sources and strips (three objects).**

- `Channel` (source + target strip);
- `Lane` (free playlist track);
- `Strip` (insert).

`Track` becomes a "bound lane" preset (FL's Track Mode does exactly this binding). This is the most faithful option, and it also carries Pro Tools-style models (R20). Cost: large — it touches engine, mixer UI, MCP and the Live importer.

**D. Recommendation to discuss: B now, C as the D66 target.**
- B unlocks FL patterns, linked clips and lossless pattern import.
- Represent FL playlist lanes as **lane groups inside the arrangement view** (a lane = a row that may hold clips whose source is another track), first as a view-level property.
- Graduate to C when R20 shows what Pro Tools needs.

Each is a new decision (§9 Q2).

---

## 6. Importer and round-trip

### 6.1 Importer v1 (`src/io/flp.zig`, same shape as `als.zig`)

Readable now from public docs plus one sample:
- **Header and project**: tempo, time sig, PPQ conversion, title/artist/genre/comments → project info.
- **Channels**: name, colour, type, target insert, sampler sample path (`%FLStudioFactoryData%` → report as a missing factory sample).
- **Generator plug-ins**: VST3/VST2 identity and state through the wrapper sub-events. VST2 is not hosted (D11) → report. CLAP/AU — **check how FL 2024+ stores CLAP** (no sample yet).
- **Patterns**: notes → option A or B; controllers → automation.
- **Arrangements**: playlist items for pattern, audio and automation clips, with track index, mute and offsets. Lane names and colours from TrackData.
- **Mixer**: inserts → tracks; volume/pan/stereo sep; routing → parent + sends; 3-band EQ → EQ device; slot plug-ins; enabled/mix.
- **Automation clips**: points (delta in beats, value, tension) → `AutoPoint` with `bend`. Target from 227 — PyFLP and flpdiff disagree on its layout: **needs samples**.
- **`Report`** (like `als.zig`) counting what was skipped: native generators/effects (opaque), layer channels, performance-mode settings, time-marker actions, arrangements 2…n (under option A), 3x Osc …

Feasibility: **high for structure, low for sound**, because of FL natives.

Version spread to handle:
- playlist record size by `0x5000` sniffing (32/60/80/88);
- TrackData size varies (62/66/70);
- insert count (127 → dynamic 500);
- slot count (10 → 25);
- FL 25 fixed-size opcode table;
- mixer-param index packing changes (FL 25).

Test corpus: **we need ~10 projects across FL 20, 21, 2024, 2025, 2026** (§9 Q6).

### 6.2 Round-trip / writing

| Approach | What it gives | Risk |
|---|---|---|
| **Patch-in-place** | Keep the original `.flp` byte stream as a blob in the project. Edit only events we decode (notes, playlist items, tempo, names/colours, mixer vol/pan/sends/EQ, VST state). Re-serialise; untouched events stay byte-identical. PyFLP's save is byte-identical when nothing changes; flpdiff round-tripped note/controller inserts that FL accepted. | Adding *new* channels, inserts, patterns or arrangements is unproven: PyFLP refuses it "because of version compatibility". Must not write a newer-format file to an older FL — FL cannot open projects from newer versions (support.image-line.com ans=516). |
| **Fresh writer** | Write a new `.flp` from our model. | Many undocumented defaults per version; FL-version targeting needed. Not before a corpus + FL to test against. |
| **No `.flp`** (stems + MIDI + manifest) | Always works; FL users import with drag-and-drop. | Loses arrangement structure, automation and mix. |

**Opaque parts**: FL-native plug-in states (`213` for anything but the decoded few and the VST wrapper). Also unknown bytes inside TrackData, playlist tails and parameter structs. Patch-in-place keeps all of them verbatim, which is why it is the only safe round-trip.

---

## 7. Collaboration: co-editing an FL-origin project

Scenario (D66): an FL user sends `.flp` + samples (FL's **Zipped loop package** or **Project data files** export, MAN/menu_file.htm). A 3DAW user opens it, both work on it, and something useful goes back.

**Ingest.**
1. Import as in §6.1.
2. Keep the original `.flp` as an attached blob for patching.
3. Every opaque native → a **placeholder device** that says so (as "missing plug-ins say so" does today), with an **audio stand-in**: the FL user renders that channel or insert (Split mixer tracks), and the stand-in plays it in sync until replaced.

**Co-edit.** Inside 3DAW, everything is the normal Loro document (D38). FL users do not edit live — FL has no such API.

**Hand back**, in three tiers:

| Tier | What goes back | Status |
|---|---|---|
| 1 — always works | Stems per strip, same start, 24/32-bit WAV — the same split FL's export makes, so they line up. MIDI per channel and pattern (SMF type 1 with tempo map, `smf.zig`). A **manifest** (tempo, time sig, key, channel → stem map, plug-in list, sample credits D34). | Can ship soon: exporters exist (R10) |
| 2 — patched `.flp` | The original file with our note, arrangement, tempo and mix changes written back. Each new 3DAW-only track arrives as an **audio clip channel** that plays its rendered stem — FL can open audio clips — plus the notes as a pattern. | Needs §6.2 patch-in-place and a test corpus with FL to verify |
| 3 — live | An FL-side bridge (FL's MIDI scripting API is Python, documented, and could sync transport and notes) | Research only, likely out of scope |

**Diff and merge for humans.** flpdiff (MIT) shows that a semantic `.flp` diff is useful on its own: "what did my collaborator change". Our dumper could grow into a 3DAW MCP tool, `flp.diff`.

---

## 8. Workspace preset proposal (summary of `design/presets/fl-studio.json`)

**Split tree:**
- top bar: the control bar in FL mode — PAT/SONG, pattern selector, hint line;
- left: browser, 17 %;
- right: arrangement editor in *playlist mode* — free lanes, pattern clips, FL tool keymap.

**Floating areas** (need the D27 extension in §2.4):

| Area | Size | Default |
|---|---|---|
| Channel rack | 640 × 360 | Over the playlist, upper left |
| Mixer | full width × 45 % | Hidden |
| Piano roll | 75 % × 60 % | Hidden; opens on a channel or pattern-clip double-click |
| Plug-in editors | | Floating (D54) |

**Keymap**: FL letter tools in playlist/piano, F5–F9 toggles, Enter maximise, Tab cycles areas, Esc closes floating.

**Palette**: theme "Pattern Studio Slate" (ESTIMATE values) extending the 3DAW base via R14 `extends`, plus FL roles (steps, LEDs, note groups, meter ×6, wave ×6) and the global HSL transform.

**Fallback until floating areas exist**: browser | playlist over [channel rack | mixer] tiled. The board shows both variants.

---

## 9. Open questions (Jorik)

1. **D27 extension**: floating + detached areas as first-class area kinds (FL's desktop and Pro Tools' floating windows both need them)? Or a tiled-only approximation of FL?
2. **Pattern model**: A (flatten), B (shared patterns / linked clips), C (channel / lane / strip split), or B → C (§5)?
3. **Preset name and trademark line (D6/D60)**: "Pattern Studio (FL-style)", or just "FL-style"? FL's tool letters and F-keys are workflow, not trade dress — keep them?
4. **Theme transform**: add FL-style global Hue/Sat/Lightness/Contrast transforms to the R14 theme format (useful for every theme)?
5. **Round-trip ambition**: is tier 1 (stems + MIDI + manifest) enough for now, or should patch-in-place `.flp` writing be planned? Writing touches FL-version targeting and a test corpus.
6. **Test corpus and measurements**: can Jorik or his collaborator provide 5–10 throwaway projects saved from FL 20/21/2024/2025/2026 (audio clips, automation clips, layers, sends, several arrangements, VST + CLAP), and run one measurement session for the default theme and window layout (FL trial allowed under D25)?
7. **Native FL generators**: accept "silent placeholder + rendered stand-in", or invest in decoding the simplest natives (3x Osc, Fruity DrumSynth)? Decoding private native states of files we save ourselves is format study, not binary RE, but it sits closer to the D25 line than reading XML: flag it as a decision.
8. **Mixer scale**: support 500 inserts and 25 slots, and insert → insert DAG routing with per-link levels, as first-class mixer features (also Pro Tools-like), beyond 12 sends?
9. **Step sequencer**: a native step-sequencer view on any MIDI clip — useful in the Live preset too — or only in the FL preset?

## 10. Sources

- **Image-Line manual** (FL 2026.2 online), MAN/:
  - main_windows · toolbar_panels · menu_view · menu_file · basics_shortcuts · basics_workflow · basics_interface
  - channelrack · chansettings_layer · playlist · playlist_patterns · playlist_audioclip · playlist_performance · menu_patterns
  - pianoroll · mixer · mixer_trackprops · browser · generator_plugins
  - envsettings_themes · envsettings_general · fformats_save_export · app_oldfl
  - basics_new_21 / _24 / _25 · basics_new
- **Image-Line other**:
  - image-line.com/blog/fl-studio-2024-is-here (Blend2D renderer, tool buttons);
  - image-line.com/fl-studio-news/history/fl-studio-20-9-2-2;
  - support.image-line.com/action/knowledgebase/?ans=516 (newer projects cannot open in older FL);
  - forum.image-line.com viewtopic p=1781695, 1784825, 1802090, 2082526 (themes, layouts; forum, not official).
- **Format**:
  - PyFLP github.com/demberto/PyFLP (GPL-3.0-or-later; v2.2.1, 2023; byte-identical save; no add/remove);
  - Monad FLParser github.com/monadgroup/FLParser (GPL-3);
  - node-flp github.com/andrewrk/node-flp (GPL-3);
  - flpdiff github.com/dawhubapp/flpdiff (MIT; FL 21–26 notes).
  - Not read: codecat/libflp (MIT), SatyrDiamond/flp-parser, jdstmporter/FLPFiles.
- **Themes (community)**: github.com/AshutoshIWNL/fl-studio-theme-skill, github.com/AUstnnnnnn/themer, draculatheme.com/fl-studio-21.
- **Reviews**: musicradar.com (FL 12 review), slant.co (qualitative look only).
