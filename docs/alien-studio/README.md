# Alien Studio — Frutiger Aero × alien terminal spaceship (D65, D78)

Status: **phase 1 (research + design) done** 2026-12-07; **phase 2 (first build in the app)
done** 2026-12-08 on branch `claude/alien-studio-3eaeef` (theme system merged from `origin/main`
089e5ca) — see §9. Nothing here is decided by Jorik yet; calls made in the spirit of D78 are
listed as proposals, questions are in §8.

Binding: D6 (principles only, never another product's art, layouts-as-trade-dress or names),
D27 (area model), D29/D59 (everything is a token, deep theming), D36 (instant everywhere else),
D51/D52 (every plug-in parameter is a target; modulators on top of automation), D57 (reactive
states), D65 (Alien Studio may animate), D67/D68 (tool editors as areas; floating/detached
areas), D72 (Tune's algorithm comes later), A42/A44/A45.

## Boards

Self-contained HTML in `design/concepts/alien-studio/`, PNG renders in `renders/`
(build: `python3 -I design/concepts/alien-studio/src/build.py --render`; sources in `src/`:
`as.css`, `as.js`, `pages/*.html`).

| board | render | what |
|---|---|---|
| `overview.html` | `renders/overview.png` | concept, the fusion, research principles, sources, index |
| `workspace.html` | `renders/workspace.png` | full workspace (Lagoon), area tree, Daylight + Abyss moods, arrangement/rack/mixer with the theme on |
| `organism.html` | `renders/organism.png` | synth organism editor: lineage, breeding controls, genome + modulation veins, parameter space, morph, model + MCP |
| `autotune.html` | `renders/autotune.png` | Voice lane (Tune editor area): pitch droplets, droplet anatomy, scale ring, voice → mod / MIDI / seed, rack pod |
| `elements.html` | `renders/elements.png` | palette, materials, controls in every state, shapes, icons, type + licences, panel anatomy, theme file sketch |
| `motion.html` | `renders/motion.png` | spring tokens, growth frames, motion table, switches, clock, budget |
| `orbs.html` | `renders/orbs.png` | liquid-filled glass orbs (Jorik: "maybe like diablo orbs for the synths and sample details"): voice orb, A/B twin morph, sample orb, orb as control, orb garden, Aero / alien / flat variants, motion + shader cost |

All drawing is procedural (canvas/CSS). Render fonts are stand-ins (Avenir Next, SF Pro
Rounded, Menlo — system fonts, not shipped).

## 1. Research (summary; cited notes in [`research.md`](research.md))

**Frutiger Aero.** Retrospective name (Sofi Xian, CARI) for ≈2004–2013 interfaces: skeuomorphic,
glossy/glassy, aurora, bokeh, macro grass, sky and water, aqua/green/blue, humanist sans
(Frutiger → Segoe UI). Examples: Vista/7 Aero glass, Mac OS X Aqua, early iPhone, Wii. Fan
sub-styles: Frutiger Eco (sustainability; green/teal/white), Frutiger Metro (Aero meets flat),
**Dark Aero** (glossy black, neon accents, glass — the closest to the alien half), Technozen
(calm white, wood, green). Revived 2023–24 as Gen-Z nostalgia and a reaction to flat design;
critiqued as naïve techno-optimism and for not adapting across devices. Aqua's lasting rule:
*material signals state* (the pulsing default button, shadow = focus). Aero glass recipe: blur
what is behind → tint (multiply) → top specular → rim + shadow, with a solid fallback.

**Alien terminal (R17/D59, R14 Console).** Data drawn raw (phosphor mono, grids, scanlines,
counters), chamfered instrument screens, neon not found in nature, specimen labels, a status
line; Jorik's "alien workdesk on a spaceship".

**Sound-design tools (principles).** Synplant: listen-first, one distance gesture for "how much
change" (drag back = undo), replant a branch as the new seed, genes scaled to stay musical,
atonality control, raw DNA only on request, audio → patch. Microtonic: one morph slider over
every parameter. Patternarium: evolution by votes. Playbeat: lock, then re-roll the rest.
Phase Plant / Vital / Serum / Bitwig / Pigments: drag-to-modulate, modulation shown where it
lands, 3D wavetable views, modulators everywhere. Omnisphere's Orb: spatial timbre control
with inertia. Kaivo: cables never cover controls. Research: interactive evolution (MutaSynth,
Picbreeder, Evosynth) — the ear is the fitness function; GA sound matching; latent morphing
(NSynth, RAVE).

## 2. Identity

> **A greenhouse aboard a spaceship.** Bright shell, dark wells. Sounds are organisms.

- **Two materials.** *Aero glass* — round (16 pt), blur-behind, white rim, top sheen, sky inner
  glow, soft deep-blue shadow — is everything you touch. The *terminal well* — chamfered 10 pt,
  near-black teal, scanlines + grid, phosphor mono, inside a 2 pt gel frame — is everything
  you read. Their pairing (round shell, chamfered inlay) is the fusion in one shape.
- **Palette (Lagoon, default):** sky `#f4fcff #c9efff #7fd3fb`, aero `#1f93e6`, deep `#0b5aa6`,
  abyss `#06223f`; nature aqua `#2fe6d6`, leaf `#86e05a`, lime `#c9f75f`, grass `#2fb050`;
  alien bio `#b4ff39`, xeno `#ff4fd8`, uv `#8a6bff`; data phosphor `#7dffd4`, well `#03161f`;
  ink `#0b2a40`; warn amber `#ffb23a`, record coral `#ff6b7a`. Tool neons: EQ aqua, comp amber,
  limiter coral, shaper lime, reverb uv, delay `#4fb8ff`, Tune xeno, organism bio.
  Roles: nature colours = play and positive actions; alien neons = the "other" (B, morph,
  modulation, Tune); phosphor = all data. Focus ring = xeno outside a white gap (D57).
- **Moods** (variants of one theme, same layout): **Lagoon** (sky-to-sea gradient, default),
  **Daylight** (clouds over grass, whitest glass — classic/Eco Aero), **Abyss** (Dark Aero:
  navy, aurora, bioluminescent neon, smoked glass — night sessions).
- **Shapes:** gel capsule (buttons), bubble (knobs, specimens, icons, meters), droplet (handles,
  Tune notes), jelly (modulators), tapered vein (modulation links), seed pod, ripple (growth),
  liquid tube (faders, sliders, rate bars).
- **Controls:** bubble knob = glass sphere + LED-dot value ring (alien) + glowing pointer;
  modulation depth as an outer arc in the modulator's colour. Gel states: hover brightens +
  aqua halo, pressed sinks 1 pt and squashes to 97 %, focus = xeno ring, off = frosted grey.
- **Type:** UI **Nunito Sans**, display **Nunito**, data **JetBrains Mono** — all OFL 1.1
  (alternates Source Sans 3, Fira Sans, Selawik, Varela Round, M PLUS Rounded 1c, IBM Plex
  Mono). Frutiger, Segoe UI and Myriad are proprietary and must not ship. Until theme fonts
  load into the atlas, the theme uses Inter + the existing mono.
- **Icons:** original 24 pt line glyphs (1.8 pt, round caps) inside glossy bubbles: seed,
  grow, mutate, lock, cross, morph, keep, prune, voice, space, probe, jelly.

### 2.1 Orbs (board 7)

A glass sphere filled with glowing liquid whose level and motion show a value — the generic
game-UI orb, drawn originally (no game art, shapes or names, D6). The liquid *is* the sound:

- **Voice orb:** colour = spectral centroid (data ramp), level = output RMS or an envelope,
  surface = live waveform + LFO swell, rising bubbles = note-ons/transients (size = velocity),
  swirl = summed modulation depth, core glow = pitch class (A42).
- **Twin orbs:** osc 1/2, or specimens A/B; morph pours B into A through a tendril, colours
  marble, then settle; the result orb is what you hear (same morph macro as the organism).
- **Sample orb:** spectral strata (band energies bottom-up), fill = LUFS, bubbles =
  transients, tick ring = length in beats (lit arc = loop), core = key; hover unrolls the
  liquid into the waveform. Uses import-time analysis (D49), so a browser of orbs is cheap.
- **Orb as control:** drag ↑/↓ fill (macro), tilt = slosh (pan / 2nd macro), shake or ⌘-click =
  mutate (droplets land as new specimens), pour onto another orb = blend/morph; keys ↑↓←→ M.
- **Orb garden:** an alternative organism view for small colonies — orbs linked by tendrils,
  the selected one grows.
- **Variants:** Aero gel (clear glass, caustics), alien specimen jar (octagonal riveted socket,
  neon plasma, scanlines; Abyss), flat (performance / Motion Off).
- **Renderer:** one `Kind.orb` instance per orb: circle SDF, fake sphere normal → specular, rim
  and fake refraction; liquid = half-plane under a surface built from level, tilt, a 64-sample
  waveform row from the plot buffer and 2 octaves of noise; up to 8 strata in the instance;
  hashed bubble field; swirl as a domain warp. ≈ 60–80 ALU ops/px: a 96 pt orb at 2× ≈ 0.01 ms,
  40 small browser orbs ≈ 0.04 ms, a 30-orb garden ≈ 0.1 ms (inside the 1 ms allowance).
  Reduced motion: no slosh, swirl, caustics or idle bubbles; the surface waveform stays (data).

## 3. Layout (preset `design/presets/alien-studio.zon`, D27)

```
control_bar 52 (tabs, transport, mood, motion, CPU/UI time)
left 250:   seed_bank (sound bank of grown sounds) / specimen (info 180)
centre:     top row  .62: organism (grow) | genome 418
            bottom   .38: space .41 | voice (tune_lane)        collapse → strip
status_bar 38 (terminal counters)
floating:   perform 300×190 (morph pad + keys), D68 — dock / float / own window
```

- **Organism** (new editor): the lineage of specimens rising from a seed pod; height =
  generation, horizontal drift = distance from the parent; veins carry colour; NOW (white) /
  B (magenta) and the morph thread; Grow N, Spread, Tonal ⇄ Wild, Cross-breed, Morph, Lock,
  Keep ★, Prune, ↶ generation; drag up = more mutation, down = back to the parent;
  double-click = replant. Original metaphor, not a radial plant (D6).
- **Genome** (new editor): every parameter as a bead on a strand; strands from the
  instrument's ZON declaration or name heuristics; per-strand lock + rate tube; modulators as
  jellies, links as veins (pulses at the modulator rate).
- **Space** (new editor): 2.5D view of the colony on three axes (default audio descriptors:
  brightness, motion, grit; or any gene/macro); orbit with parallax; a probe blends nearest
  specimens (inverse distance); morph path A → B.
- **Voice lane** = the Tune editor area (A49, R16's `PitchEdit`) scoped to a vocal, plus
  Voice → mod (pitch, note, energy, breath as modulators), Notes → MIDI (the grown sound sings
  the melody), Voice → seed (later).
- **Seed Bank**: colonies (lineages), seeds, voices, favourites; search "grow from…".
- **Ordinary panels** with the theme on keep their layout: tracks = glass strips, clips = gel
  capsules with the waveform in a well, devices = glass pods, faders = liquid tubes, meters =
  bubble columns.

## 4. Motion (D65) and budget

Springs as (duration, bounce) → k = (2π/d)², ζ = 1 − bounce, c = 2ζ√k (m = 1; matches
SwiftUI's conversions), evaluated in closed form (frame-rate independent, retarget keeps
velocity): `snappy` 0.28 s/0.18 (controls), `bouncy` 0.45 s/0.35 (births, snaps), `smooth`
0.35 s/0 (panels, probe), `jelly` 0.7 s/0.45 (modulators), `fade.reduced` 0.12 s.

- **Moves:** feedback (press, glide, dock), growth (births staggered 40 ms, ≤ 600 ms for 12;
  prune pops, replant sinks), life (vein pulses ≤ 3 Hz, 4 s breathing glow on NOW/seed/Grow,
  backdrop floaters/caustics/aurora at 30 fps).
- **Never moves:** meters, playhead, waveforms, numbers, pitch traces, rulers, status bar
  (real-time data, drawn at display rate per A45, not decoration).
- **Switch:** Motion On / Calm (no idle life) / Off (instant, like the rest of 3DAW), default
  from macOS Reduce motion (`accessibilityDisplayShouldReduceMotion`, re-read on
  `accessibilityDisplayOptionsDidChangeNotification`) → Off with 120 ms fades; `ui_motion_set`
  over MCP; ⌘K. WCAG 2.3.1 (≤ 3 flashes/s), 2.2.2 (idle life pausable), 2.3.3 (motion from
  interaction can be disabled).
- **Clock:** one animation list in the UI loop; frames requested only while non-empty; idle
  life only when On, visible and focused; screenshots and golden tests pin t = 0.
- **Budget** (inside R4's 4 ms/frame): GPU ≤ 1.0 ms at 2× full screen (backdrop 0.35, glass
  blur 0.3 when added, plots/glows 0.3), CPU ≤ 0.3 ms; Low Power → idle 15 fps; audio CPU
  > 70 % → idle life paused.

## 5. Theme format and renderer additions (for phase 2)

On top of the merged format (`docs/theme/README.md` on the theme branch):

| addition | key | renderer | note |
|---|---|---|---|
| glass material | `shape.<cls>.material: "glass"`, `mat`, `sheen` | v1 **without** blur: vertical 4-stop gradient + sheen band + rim, procedural in the shape kind; v2 blur-behind (dual Kawase of the frame below panels) | solid fallback when "reduce transparency" |
| gel material | `material: "gel"` | 2-colour vertical gradient + top highlight capsule + bottom inner light | buttons, chips, clips |
| bubble shape/material | `control.knob: "bubble"`, `material: "bubble"` | radial SDF shading: rim band, off-centre specular, bottom caustic — one instance | knobs, specimens, icons |
| soft shadow | `shape.<cls>.shadow: [x, y, blur, alpha]` | SDF outside distance with Gaussian falloff, alpha ≠ 0 (unlike the additive glow) | panels, floats |
| gel frame around wells | `frame: "gel"` | 2 pt gradient rim | |
| tube / bubble-column meters, droplet handles | `control.bar: "tube"`, `meter: "bubbles"`, `handle: "droplet"` | shapes + clipped bubbles | |
| backdrop | `backdrop: {kind: "shader:lagoon"\|"shader:daylight"\|"shader:abyss", floaters, caustics}` (reserved in R14 §5.3) | one full-screen pass before the UI, built-in shader ids only | |
| motion | `motion: {enabled, springs, idle}` | animation clock + spring solver; honoured only where the workspace allows animation (D65) | reduced-motion switch |
| per-workspace theme | workspace preset `theme = "alien-studio"` | the theme switches with the workspace tab (already in the R18 schema as optional `theme`) | other tabs keep their look |

Layout invariance (`theme_test.zig`) still holds: the new editors (organism, genome, space,
perform) are editors with their own layout; the theme only restyles.

## 6. Phase 2 plan (when the theme system is on main)

1. `design/themes/alien-studio.json` (+ moods `alien-studio-daylight`, `alien-studio-abyss`
   extending it) — colours, tools, shapes, controls, viz.
2. Renderer: glass/gel/bubble materials and soft shadow in the shape SDF (`ui.wgsl`,
   `prim.zig`), `skin.zig` styles `bubble`/`tube`/`droplet`; backdrop pass (Lagoon shader);
   golden-ui checks.
3. Animation clock (`src/ui/anim.zig`): spring solver, idle loops, reduced-motion from
   NSWorkspace, Motion On/Calm/Off, MCP `ui_motion_set`/`ui_motion_get`, t = 0 pinning for tests.
4. Workspace preset `design/presets/alien-studio.zon` (tree in §3, `theme = "alien-studio"`).
5. Organism editor v1: drives a **hosted plug-in instrument's parameters** (D51 batch),
   lineage/grow/spread/lock/keep/prune/replant/morph A→B, genome view, MCP tools
   (`organism_*`); fingerprints and the Space view after; a native synth later.
6. `Kind.orb` (board 7) and orbs in the sample browser / Seed Bank rows and as macro
   controls; the orb-garden view of the organism.
7. Screenshots over MCP (`ui_screenshot`) into `docs/alien-studio/shots/`.

## 7. Proposals (made in the spirit of D78, not yet decided)

- P1 Default mood **Lagoon** (bright shell, dark wells); Daylight and Abyss ship as moods.
- P2 The theme travels **with the workspace tab** (switching to Alien Studio turns it on);
  it can also be picked globally like any theme.
- P3 Animation only in the Alien Studio workspace/theme, default from macOS Reduce motion.
- P4 Lineage as rising bubbles (vertical generations), not a radial plant.
- P5 Organism v1 works on **any hosted instrument** via its parameter vector + state chunk.
- P6 Fonts: Nunito Sans / Nunito / JetBrains Mono (OFL) once theme fonts load.
- P7 Glass v1 without real blur (gradient glass over the backdrop); blur-behind as v2.

## 8. Open questions for Jorik

1. Default mood: Lagoon (bright), Daylight (classic Aero) or Abyss (Dark Aero)?
2. Should the Alien Studio theme switch on automatically with its workspace tab, or stay a
   separate theme choice?
3. Animation outside the workspace: may the Alien Studio *theme* animate when used in other
   workspaces (e.g. Arrange + Session), or only inside the Alien Studio tab (D65 reads as the
   latter)?
4. The lineage metaphor (rising bubbles, generations as rows) — right, or would you rather a
   radial/branching one (closer to Synplant's workflow, must still look original, D6)?
5. Organism v1 on hosted plug-ins: which synths do you two use most (to tune the gene
   heuristics and musical ranges first)? Is a native 3DAW synth designed for mutation wanted
   soon, or later?
6. "Grow from sample" / "Voice → seed" (audio → patch search): worth a research thread now?
7. Real blur-behind glass (≈ 0.3 ms GPU) in v1, or gradient glass first?
8. Live backdrop shader on by default in Alien Studio (D65 says colourful), and the cap
   (30 fps idle, paused under audio load) — OK?
9. Fonts: OK to bundle Nunito Sans, Nunito and JetBrains Mono (OFL) for this theme?
10. Should 3die assets (D73) or the 3die yellow appear anywhere here, or keep Alien Studio
    its own family?
11. Perform pad inertia changes the sound after you let go — keep it opt-in?
12. Orbs: where should they be on by default — sample browser rows, the organism (garden
    view vs rising-bubble lineage), macro knobs — or only as an opt-in view?
13. Name: keep "Alien Studio" for the workspace and the theme, or name the theme separately
    (e.g. "Lagoon")?

## 9. Phase 2: what is built (2026-12-08)

Screenshots (over MCP, `ui_screenshot`, 1440 × 900 pt at 2×; `python3 -I scripts/alien_shots.py
--port <port>` against `HOME=<scratch> zig-out/bin/3daw --no-audio --no-plugin-scan`) in [`shots/`](shots/):

| file | what |
|---|---|
| `01-alien-studio-lagoon.png` | the Alien Studio workspace tab, Lagoon mood: backdrop, glass areas, organism seeded from **Surge XT** (CLAP, open source), sample orbs, Tune area |
| `02-organism-grown.png` | after Grow 6 → pick a child → Grow 6 → Set B: two generations, lineage colours, genome strip (real Surge XT parameters) |
| `03-organism-morph.png` | morph slider dragged to 45 % (A → B blend sent to the plug-in) |
| `04-voice-tune-and-orbs.png` | vocal selected: Tune as the voice (tool) area, sample orbs |
| `05-mood-abyss.png`, `06-mood-daylight.png` | the two other moods (alien specimen-jar orbs in Abyss) |
| `07-motion-off.png` | Motion chip → Off (life frozen, springs instant) |
| `08-left-workspace-theme-restored.png` | switching to 3DAW Default restores the theme that was on before (Classic) |
| `09-theme-on-default-workspace.png` | the Alien Studio theme on an ordinary workspace (layout unchanged) |

Renderer board + checks: `docs/alien-studio/orb-primitives.png` (`zig build golden-ui`: 13 new
pixel checks, all 47 pass; cost: 40 sample orbs 0.17 ms, 30 garden orbs at 60 pt 0.29 ms per
frame at 1800 × 1200 px).

| piece | where |
|---|---|
| `Kind.orb` (liquid orb: level, tilt, swell, live waveform on the surface, ≤ 8 spectral strata, hashed rising bubbles, swirl, two-liquid marbling, core glow; aero / alien / flat looks) | `src/ui/ui.wgsl` `orbFrag`, `src/ui/prim.zig` `orb` (aux floats in the plot buffer) |
| Shape materials `glass`, `gel`, `bubble`, `shadow` (soft drop shadow) | `ui.wgsl` `aeroMaterial`, `prim.Material` |
| Animation clock, closed-form springs (snappy / bouncy / smooth / jelly), Motion On / Calm / Off following macOS Reduce motion (re-read every 2 s); headless t = 0 | `src/ui/anim.zig`, `window.zig`, `objc.reduceMotion` |
| Theme keys `backdrop`, `glass`, `orb`, `motion` (`Look.aero`) | `src/ui/look.zig`, `theme.zig`; themes `design/themes/alien-studio{,-abyss,-daylight}.json` |
| Backdrop (sky gradient, shafts / aurora, rising floaters), glass panels under every area, gel keys | `src/ui/aero_ui.zig` |
| **Organism** editor: seeds from the instrument plug-in (selected device, else the selected track's, else the project's first); ≤ 64 genes, sound-shaping first, levels/routing/structure locked (`geneClass`); Grow 6, Keep, Set B, Prune, Replant (double-click), morph slider, Motion chip; only changed genes are sent (one `plugin_param` each); demo colony when no plug-in | `aero_ui.zig`, editor `organism` |
| **Sample orbs** editor: one orb per project audio file — fill = loudness, strata = 8 log bands, bubbles = transients, tick ring = seconds, core = centroid colour | `aero_ui.zig` `drawOrbs`, stats from summaries in `window.syncMedia` |
| Workspace preset **Alien Studio** with `look = "alien-studio"` (theme follows the tab, restores on leave) | `design/presets/alien-studio.zon`, `Workspace.look`, `Request.set_look`, `aero.syncLook` |
| MCP ids | `organism` (value: device, specimens, genes, NOW, B, morph, motion), `organism.specimen.NN`, `organism.act.0–6`, `orbs.sample.N` |

Tests: `zig build test-ui` 118/118 (organism grow/prune/replant/morph, gene classes, specimen
colours, media stats, springs, clock); `zig build golden-ui` 47/47.

### Gaps (next)

- The colony lives in the view (per user, per session), not in the project yet (README §3 says
  project + CRDT); specimens do not store the plug-in state chunk yet (hidden state is not bred).
- No fingerprints yet, so the **Space** (2.5D) and **Genome** editors of board 3 are not built;
  the genome is a strip inside the organism. Orb garden view (board 7) not built; the organism
  uses the rising-bubble lineage with orbs.
- Voice → mod / Notes → MIDI / Voice → seed (board 4) not built.
- Orbs do not yet react to hover with a slosh, nor drag-to-fill / tilt / shake-to-mutate / pour
  (board 7 §3); the selected orb's level follows the track meter, bubbles follow its activity.
- No real blur-behind (glass is gradient glass over the backdrop, P7); theme fonts (Nunito /
  JetBrains Mono) wait for runtime atlas faces.
- Shipped presets are only opened when there are no saved workspace prefs: users with an
  existing `workspaces.zon` will not see the Alien Studio tab until they reset or add it.
- `ui_motion_set` MCP tool not added (the Motion chip is clickable: `organism.act.6`).
- With `--no-audio` the plug-in parameter queue is never drained, so many genome sends end in
  "plugin parameter: QueueFull"; with audio running it drains every block.
