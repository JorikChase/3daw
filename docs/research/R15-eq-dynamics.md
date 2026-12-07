# R15 — EQ, compressor, limiter, multiband: the best tools vs. ours, and what ours should become

Thread R15 · 2026-12-07 · decisions D6, D16, D19, D26, D28, D36, D45, D49, D51–D60 (D58 base aesthetic, D59 deep theming), A4, A7 · builds on R7 (`docs/research/R7-fx-suite.md`) and M5 (`docs/m5/fx.md`) · aligns with R14 (`docs/research/R14-identity.md`, draft on `claude/r14-identity-a985cd`)

Research only. No product code was changed. Concept boards: `design/concepts/R15-<tool>-<alt>.html` (8 self-contained files, built from `design/concepts/R15-src/` with `python3 design/concepts/R15-src/build.py`).

## 1. Answer in brief

1. **The DSP is the strong part.** Our zero-latency EQ, log-domain compressor, lookahead limiter and LR4 multiband are correct and tested. They are also cheap: comp 0.11 %, limiter 0.11 %, multiband 0.30 % of a core.
2. **The weak part is everything you see and touch.**
   - The compressor, limiter and multiband are rows of bar sliders. Each has one gain-reduction number that the UI samples once per frame, so peaks between frames are lost.
   - The EQ has a curve and handles, but no analyzer and no spectrogram. D16 asks for both.
   - Nothing in 3DAW measures loudness.
3. **The biggest feature gaps vs. the leading tools:**
   - **EQ:** dynamic bands, M/S per band, phase modes, the analyzer, collision view, solo/listen, and 24 bands (we have 8).
   - **Compressor:** sidechain filter + listen, hold, auto-release, two thresholds (upward and downward together), stereo link and M/S, a history display.
   - **Limiter:** strict true peak (we can read up to +1.5 dB over an ideal reconstruction), loudness metering, a soft-clip stage, monitoring aids.
   - **Multiband:** more than 3 bands, upward compression, band solo, a linear-phase or transparent-at-rest crossover, per-band key.
4. **The key piece of new infrastructure is one shared meter/analysis data path:**
   - a lock-free SPSC ring per device, carrying compact per-slice meter records;
   - an analysis thread that does the FFT and loudness work;
   - GPU ring textures for histories and spectrograms;
   - R14's proposed `plot` instance kind for curves.

   Every proposal below sits on it. It is about 4–6 dev-days, and nothing visual should start before it.
5. **Each tool gets two original UI alternatives** (8 boards). All of them share one visual grammar:
   - frequency is coloured with the D28 ramp;
   - reduction is always the same pink-red, and upward gain the same teal;
   - the key signal is violet;
   - thresholds use `accent`.

   Since D58, every board is drawn in the base aesthetic: near-black instrument panels, hairline frames with corner marks, hard edges, mono uppercase labels, and neon only on data. Each board lists what a D59 theme can restyle (§6).

   The pairs are "familiar but better" vs. "only a DAW can do this". Spectrum / Roll, Trace / Spread, Ceiling / Song map, Terrain / Strata.

## 2. Method and D6 posture

- **Sources.** Vendor product pages and online manuals, plus reviews (Sound On Sound, Tape Op, MusicRadar, KVR, Mix). Every claim below carries its source. Nothing was decompiled (D2/D25), and no images were copied into the repo.
- **What is matched.** Feature sets and interaction capabilities are listed as reference points only.
- **What is not matched.** No board copies a product's layout, colours, control shapes, names or style names. Where a board uses an idea that also exists in a product, §9 says so and says how ours differs.
- **One naming change.** Pro-C 3 (Jan 2026) uses Clean, Smooth and Punch as style names. Our compressor styles therefore use behaviour words that no surveyed product uses: Peak, Program, Snap, Synced.
- **Raw fact sheets.** The two research passes are in the shared notes folder (`R15-eq-research.md`, `R15-dyn-research.md`). This doc condenses them.

## 3. Findings: what the leading tools do

### 3.1 EQ

| capability | leaders (source) | notes |
|---|---|---|
| Bands / shapes | Pro-Q 4: 24 bands; bell, notch, shelves, cuts, band-pass, tilt shelf, flat tilt, all-pass; up to 96 dB/oct plus brickwall [fabfilter.com/products/pro-q-4-equalizer-plug-in]. Equilibrium: 32 bands, Butterworth/Chebyshev/Bessel/Elliptic/Legendre designs [dmgaudio.com/products_equilibrium.php]. Neutron: 13 shapes incl. Baxandall and proportional-Q [izotope Neutron 4 docs]. | We have 6 shapes, 8 bands in the UI (DSP supports 24). |
| Phase modes | Pro-Q: Zero Latency, Natural Phase, Linear (latency at 44.1 kHz 3072 … 66560 samples ≈ 70 ms … 1.5 s; doubles when L/R and M/S bands are mixed) [fabfilter.com/help/pro-q/using/processingmode]. Equilibrium: phase choice per band [dmgaudio]. Goodhertz: continuous 0–100 % linear phase (HQ, ≈ 50 ms) [goodhertz.com/tone-ctrl/manual]. | Ours: zero latency only (D45). |
| Dynamic EQ | Pro-Q: ±30 dB range ring, auto threshold, fixed soft knee, no ratio, per-band external key, trigger range Band/Free [fabfilter.com/help/pro-q/using/dynamic-eq]. F6: range, threshold, attack, release, Split/Wide key, linked bands [Waves F6 guide]. Nova: threshold, ratio, attack, release per band [tokyodawn.net/tdr-nova]. | None. |
| Spectral dynamics | Pro-Q 4: per-bin, density + spectral tilt, always linear phase [fabfilter.com/help/pro-q/using/spectral-dynamics]. soothe3: resonance suppression, Detail, linear-phase and zero-latency modes [oeksound.com/plugins/soothe3]. Trackspacer: 32-band ducking by a key spectrum [wavesfactory.com]. | None. |
| Stereo | Per-band St/L/R/M/S (Pro-Q, F6, Slice). | DSP has placement; core band model does not expose it. |
| Interaction | Pro-Q: hover-previews the band type; double-click adds; wheel = Q, Alt+wheel = dyn range; Alt-drag locks an axis; marquee multi-select; typed values like "A4", "C#2+13"; piano display with snap-to-note; EQ Sketch; Spectrum Grab; hold-to-solo with sweep [fabfilter.com/help/pro-q/using/eqdisplay, …/solo, …/pianodisplay, …/eq-sketch]. Bitwig EQ+: the cursor shows which band type will be added; global semitone shift [bitwig.com/userguide/latest/eq]. Neutron: Alt-click anywhere on the spectrum gives an audition filter; Inverse Link across two tracks [izotope Neutron 4 masking-meter docs]. | Ours: drag handles, chips. |
| Analyzer | Pro-Q: 60/90/120 dB, 1k–8k points, tilt 4.5 dB/oct at 1 kHz, Pre/Post/SC/other instance, freeze, collisions [fabfilter.com/help/pro-q/using/analyzer]. F6: Peak/RMS, 1/24–1 oct banding, averaging, MA and MAX lines [F6 guide]. Equilibrium: spectrograph [dmgaudio]. Neutron: per-critical-band collision histogram [Neutron docs]. | None. |
| Cross-track | Pro-Q 4 Instance List; Claro Mix view with masking heat maps [sonnox.com/products/claro]; smart:EQ group hierarchy [sonible.com/smarteq4]. | None. As a DAW we see every track for free. |

### 3.2 Compressor

| capability | leaders (source) | ours |
|---|---|---|
| Styles | Pro-C 3: 14 styles + character saturation pre/post [fabfilter.com/help/pro-c/using/styleandcharacter, SOS review]. Bitwig Compressor+: Standard/Beyond/Dual modes, six characters [bitwig.com/userguide/latest/dynamic]. | one |
| Detector | Kotelnikov: peak/RMS crest balance with separate releases, automatic release behaviour, LEDs show the active path [docs.tokyodawn.net/kotelnikov-manual]. Weiss: Release Fast/Slow + Average + Release Delay [softube.com/manuals/weiss-compressor-limiter]. Ableton: Peak/RMS/Expand, Lin/Log envelope [ableton.com manual]. | peak or RMS |
| Curve | Pro-C 3: knee 0–72 dB, Range, Auto Threshold, Upward style [Pro-C help]. Kilohearts Dynamics: low and high threshold with their own ratios, dragged on the transfer curve [kilohearts.com/products/dynamics]. Bitwig: ratios below 1 and down to 1:−1 [Bitwig guide]. | one threshold, ratio 0.25…∞ (A7) |
| Timing | Lookahead 0–20 ms, hold up to 500 ms, auto release, oversampling to 32× (Pro-C 3). | lookahead, attack, release |
| Sidechain | Pro-C 3: 6-band key EQ with M/S per band, MIDI + tempo-pulse trigger, link + M/S [Pro-C product page]. Kotelnikov: key HP, stereo sensitivity 0–100 %, channel modes [TDR manual]. Ableton: key EQ + listen. | external track post-chain only |
| Display | Pro-C: in/out/GR history, knee display lit at the current input, circular key meter, momentary loudness on meters [fabfilter.com/help/pro-c/using/displays]. Bitwig: draggable threshold line on the history. Ableton: Transfer Curve and Activity views. | one GR bar |
| Monitoring | Delta (Kotelnikov), equal-loudness bypass (TDR), auto gain. | none |

### 3.3 Limiter

| capability | leaders (source) | ours |
|---|---|---|
| Algorithms | Pro-L 2: eight styles, separate transient/release link, true peak, 32× oversampling, dither, Unity Gain, Audition Limiting [fabfilter.com/help/pro-l/using/advancedsettings]. Ozone Maximizer IRC LL–IV (5 in Ozone 12), transient emphasis, upward compress, Learn to a LUFS target [izotope docs, SOS Ozone 11/12]. | one |
| Stages | Limiter 6 GE: Compressor → Peak Limiter → HF Limiter → Clipper, re-orderable by drag (gain staging kept), then output protection [docs.tokyodawn.net/?p=1058]. Glue: soft clip ≈ −0.5 dB. | limiter only |
| True peak | Oxford Limiter: reconstruction metering + AutoComp [tapeop.com reviews/gear/68]. Pro-L 2: TP readout coloured by state [Pro-L metering]. | 4×/48-tap detector; up to +1.5 dB vs ideal on broadband (fx.md) |
| Loudness | Pro-L 2: M/S/I + LRA, targets −9/−14/−23/−24, relative LU scale, auto reset [fabfilter.com/help/pro-l/using/loudnessmetering]. Limiter 6 GE: R128 + loudness histogram + LRA bar [TDR]. | none |
| History | Pro-L 2: Slow Down / Fast / Slow / **Infinite** (whole session) / Off, with peak-GR labels [Pro-L metering]. | none |
| Coloured density | Oxford Inflator: Effect, Curve, Clip 0 dB, 3-band split [sonnox.com/plugin/oxford-inflator]. | saturator exists separately |

### 3.4 Multiband

| capability | leaders (source) | ours |
|---|---|---|
| Bands | Pro-MB: up to 6 floating bands that snap into crossovers, 6–48 dB/oct, compress/expand/upward/gate, Mix 0–200 % [fabfilter.com/products/pro-mb-multiband-compressor-plug-in]. C6: 4 + 2 floating bands [Waves C6 manual]. | 3 fixed |
| Crossover | Pro-MB: Dynamic Phase (zero latency, flat phase until a band acts), Linear, Minimum [fabfilter.com/help/pro-mb/using/processingmode]. Weiss DS1-MK3: linear-phase crossovers. | LR4 + all-pass comp (flat sum, zero latency) |
| Interaction | Pro-MB: click to create a band, wheel for width, drag dot and edges, hover solo/mute (hold = momentary, ⌘ = exclusive), Split/Unsnap [fabfilter.com/help/pro-mb/using/display]. Ableton Multiband Dynamics: drag block edges for the above/below thresholds and the middle for ratio; global Time and Amount [ableton.com manual]. | sliders |
| Upward/downward | Ableton MBD above + below thresholds; OTT (Depth/Time/Up/Down) [kvraudio.com/product/ott-by-xfer-records]. Pro-C 3 TTM. | downward only |

### 3.5 Patterns worth adopting (feature level)

1. Every value on the display can be dragged directly: band dots, Q edges, threshold lines on both the curve and the history, knee width, crossovers.
2. **Listen everywhere:**
   - band solo with sweep;
   - key listen;
   - delta (what was removed);
   - unity-gain / equal-loudness A/B.
3. **Three views of gain reduction:** instantaneous meter, scrolling history, transfer curve with a live dot. R14 §2.3 reaches the same conclusion.
4. **Learn buttons:**
   - auto threshold;
   - learn input to a LUFS target;
   - crossover learn;
   - EQ match.
5. **Musical frequency:**
   - piano display;
   - note entry ("A4 −12 ct");
   - snap to the project key;
   - global semitone shift.
6. **Cross-track awareness:** collision/masking against another track, plus a list of all instances. A DAW can do both natively and without inter-plugin hacks.

## 4. What we have today (code read, main @ 68cead8)

| area | file | state |
|---|---|---|
| EQ DSP | `src/dsp/eq.zig` | RBJ biquads, Butterworth cuts 6–96 dB/oct (odd orders via a one-pole stage), f64 state, `Placement` St/L/R/M/S in DSP, `EqN(24)`. Coefficients jump on change; there is no ramp. "coefficient ramping is a later SPEC item". The engine refreshes automated params on a 32-sample grid and crossfades bypass/structure (`render.zig`, `eq_ramp` ≈ 20 ms). |
| EQ model | `src/core/project.zig` `EqBand` | `on, kind (6), freq, gain, q, slope`; `eq_bands = 8`; param address `band·8 + field` (on/freq/gain/q). No placement, no dynamic fields. |
| EQ UI | `src/ui/devices_ui.zig` `eqBody` | ±18 dB graph, 8 frequency labels, curve from `curveDb`, draggable band handles, band chips. **No analyzer, spectrogram, piano, Q handles, collision or solo.** |
| Dynamics DSP | `src/dsp/dyn.zig` | Comp: Giannoulis log-domain, peak or 10 ms RMS (stereo-linked max/mean), quadratic soft knee, ratio 0.25…∞ (upward capped +24 dB), lookahead ring, smoothed makeup and mix, external key. Limiter: 4× Hann-sinc 48-tap TP detector, sliding min + boxcar over the lookahead, release one-pole. |
| Multiband | `src/dsp/xover.zig` | 3-band LR4 TPT-SVF split with all-pass compensation (sum flat to 2·10⁻⁶ dB), comp per band. |
| Params | `src/core/fx.zig` | Flat `Spec` tables (≤ 32 params per device): comp 9, limiter 4, multiband 19. |
| FX UI | `src/ui/fx_ui.zig` | One generic editor: "name · bar · value" rows, one GR bar per band, "Key: …" chip that cycles tracks. |
| Meter path | `src/engine/fx.zig` `FxBox.gr` | 3 × `atomic u32` holding the **deepest GR of the last `process` call**. The UI reads it once per frame (`app.fxGr`), so everything between two UI frames is lost. No level, key or history data reaches the UI. |
| FFT | `src/dsp/fft.zig` | Radix-2 real FFT up to 8192 points, RT-safe after `ensure`. Usable for the analyzer. |
| Spectral data on GPU | `src/io/summary.zig`, `ui.wgsl` | 64 log bins per waveform slice for D49 clip modes, plus a 256×N ramp texture. The waveform rainbow ramp lives in `tokens.zig`. |

Screenshot of today's compressor: `docs/m5/shots/01-compressor-sidechain.png`. It shows bars, one GR bar and the key chip.

## 5. Gap analysis

Priority: **P1** = core to D16 or to the tool being usable as a "very powerful" tool. **P2** = expected by pros. **P3** = differentiator or later.

### 5.1 EQ

| gap | leaders | prio |
|---|---|---|
| Analyzer (pre/post/key, range, tilt, speed, peak hold, freeze) | all | P1 |
| Built-in spectrogram (D16) | Equilibrium | P1 |
| 24 bands in the model; band-pass, tilt, flat tilt, all-pass shapes | Pro-Q | P1 |
| Per-band placement St/L/R/M/S exposed | Pro-Q, F6, Slice | P1 |
| Dynamic bands (threshold, range, attack, release, ratio or fixed knee, key) | Pro-Q, F6, Nova | P1 |
| Band solo / listen, Q handles, wheel = Q, piano rail + note entry | Pro-Q, Ableton, F6 | P1 |
| Coefficient smoothing for modulated bands (SVF/TPT, R7 recommends) | — | P1 (needed by dynamic) |
| Auto gain (loudness-matched), gain scale | Pro-Q, TDR, Goodhertz | P2 |
| Natural phase, linear phase (+ PDC) | Pro-Q, Ozone, Equilibrium | P2 |
| Collision vs. another track | Pro-Q, Neutron, Claro | P2 |
| Analog-matched top octave (Vicanek) or 2× oversampling of the top band | Pro-Q (claims), Ableton 2× | P2 |
| EQ match, sketch, spectrum grab, instance list, semitone shift | Pro-Q, Bitwig, Slice | P3 |
| Spectral dynamics / resonance suppression | Pro-Q 4, soothe3 | P3 |
| Character saturation | Pro-Q 4, SlickEQ | P3 (we have a saturator) |

### 5.2 Compressor

| gap | leaders | prio |
|---|---|---|
| History display (in / out / GR / key) and transfer curve with live dot, both draggable | Pro-C, Bitwig, Ableton | P1 |
| Meter stream that does not lose peaks | — | P1 |
| Sidechain filter (HP/LP/bell) + key listen; tap point choice (pre-FX / post-FX / post-fader) | Pro-C, Ableton, TDR | P1 |
| Hold, range, auto-release (program-dependent) | Pro-C, Weiss, Glue | P1 |
| Stereo link 0–100 %, M/S detector/processing | Pro-C, TDR | P2 |
| Two thresholds (upward + downward in one curve) | Kilohearts Dynamics, Bitwig Dual, Pro-C Upward | P2 (extends A7) |
| Styles (detector/release laws) | Pro-C, Bitwig, Kotelnikov | P2 |
| Auto makeup by loudness, delta listen, mix > 100 % | Pro-C, TDR | P2 |
| Oversampling for fast attacks | Pro-C, Kotelnikov | P3 |
| MIDI / tempo-pulse key | Pro-C 3 | P3 |

### 5.3 Limiter

| gap | leaders | prio |
|---|---|---|
| Loudness meter (BS.1770-5 / R128: M, S, I, LRA, TP max, PLR) | Pro-L 2, Limiter 6 | P1 (also needed by auto gain and the goodizer) |
| Strict true peak (8× or a better 4× filter) and oversampled gain application | Pro-L 2, Oxford | P1 (known gap in fx.md) |
| Waveform + GR history with peak labels, over markers | Pro-L 2 | P1 |
| Auto release, transient/release link split, M/S | Pro-L 2, Ozone, Ableton | P2 |
| Soft-clip stage before the limiter, stage order | Limiter 6 GE, Glue, Ableton Limiter | P2 |
| Unity / delta / audition monitoring | Pro-L 2, Ozone | P2 |
| Learn input to a LUFS target | Ozone | P2 |
| Characters (release law + transient handling) | Pro-L 2, Ozone IRC | P2 |
| Dither (export option) | Pro-L 2, Limiter 6 | P3 (belongs to export) |

### 5.4 Multiband

| gap | leaders | prio |
|---|---|---|
| 2–6 bands, movable crossovers on a display, solo/mute/bypass per band | Pro-MB, C6, Ableton | P1 |
| Upward + downward per band, global Amount/Time/Up/Down macros (goodizer needs Amount) | Ableton MBD, OTT, Pro-MB | P1 |
| Per-band GR display / live response curve | Pro-MB | P1 |
| Slopes LR2/LR4/LR8; linear-phase crossover (PDC) | Pro-MB, Weiss | P2 |
| "Transparent at rest" crossover (null when idle) | Pro-MB Dynamic Phase | P2 (open question §11) |
| Per-band key (own band, full band, external filtered) | C6, Pro-MB | P2 |
| Oversampling, lookahead | Pro-MB | P3 |

## 6. Shared visual identity: D58 base, D59 theming, and the R15 grammar

### 6.1 Base: data, neon, brutal (D58)

D58 (2026-12-07) sets the default look: minimal and brutal, raw data, hard edges, neon accents on a dark base, panels that read like sci-fi instrument panels. **All eight boards were redrawn in this base.** Both alternatives of every tool live inside it. A and B differ in layout and what they reveal, not in style. The base as the boards draw it:

| element | base treatment | why |
|---|---|---|
| Panels | near-black (`#101114`), 1 px hairline frame, corner registration marks, a header strip with a mono uppercase title, a square status LED and a serrated tick group | instrument-panel read, no ornament |
| Display wells | darker than the panel (`#060708`), hairline frame + corner marks | data sits in a "screen" |
| Corners | 0 radius everywhere: chips, handles, wells, meters | "hard edges" |
| Labels | JetBrains Mono, uppercase, tracked; values in mono; Inter only for longer UI text (D35) | data-first |
| Controls | knob = bare 270° track with scale ticks, neon value arc, hard pointer, no face disc (A4 kept); chips outlined when off, solid neon when on; EQ band handles are squares | brutal minimal |
| Neon | glow only on data and live state: result curves, value arcs, active chips, handles, the analyzer rim, LEDs. Chrome never glows | "neon accents", saturated colour = measured or set (R14) |
| Motion | none (D36). Meters, histories and analyzers update as data | unchanged |

The neon values used (all are tokens, so a theme replaces them):

- `accent` `#ffb21a`;
- `dyn.gr` `#ff2e6e`, `dyn.up` `#00f0c0`, `dyn.key` `#c07bff`;
- `analyzer.other` `#5b7cff`;
- `state.play` `#3dff8a`.

These sit next to the existing Studio Dark tokens. Whether they *replace* Studio Dark's default values is for R14 / the integrator, since D58 changes the default theme.

### 6.2 Deep theming (D59): what a theme can restyle

Every board ends with a card listing what a theme may restyle on that tool, and what stays fixed. The general rule:

- **Shapes (`shape.*`, new):**
  - corner radius, chamfer or notch per element class (panel, well, chip, handle, meter);
  - frame width and style (hairline, double, bevel, none);
  - corner marks and header serration on or off;
  - handle form (square, diamond, ring, crosshair);
  - knob form (arc, wedge, bar, segmented).
- **Colours:**
  - every `color.*`, `dyn.*` and `analyzer.*` value;
  - the frequency ramp and the heat ramp;
  - glow amount (`viz.glow`; 0 gives a flat printed look, like R14 Overprint).
- **Frames and materials:**
  - panel background (flat, scanline, grid, noise, image);
  - header strip, well inset, fonts per role (label, value, readout).
- **Per tool:** each board lists its own restylable parts, for example histogram bar vs stepped vs dot-matrix (Spread), or waveform columns vs outline (Ceiling).
- **Fixed, not themeable:**
  - axis maths (log-Hz, dB);
  - what each element measures;
  - the *roles* of the data colours (reduction, upward, key, other track are always four distinct roles);
  - minimum hit sizes (D57);
  - MCP ids.

  A theme changes how a role looks, never what it means.

Engineering consequence:

- The F4/F5 widgets (§10.1) must take shape and material from tokens, not hard-code them. R14's `plot` and `arc` kinds already take width, dash and colour per instance.
- They need a few more fields: corner style per rect (radius, chamfer, notch: an SDF variant), frame style, and a per-panel background material (pattern texture).
- This adds ≈ 2 dev-days to F4 and is listed there.

### 6.3 R14 alignment

R14's draft has three directions: Lumen (one luminous hue per tool), Prism (colour from the signal) and Overprint (flat printed inks).

- **Before D58** the boards assumed the hybrid "Lumen chrome + Prism data". That still holds: frequency uses the D28 ramp inside spectral displays, and red is reserved for gain reduction.
- **D58** pushes all three directions toward dark + neon + hard edges. Lumen's per-tool glow fits most naturally. Overprint becomes a D59 theme (glow 0, ink fills).
- **Rules kept from R14:**
  - red only for reduction and danger;
  - the hierarchy result curve > band contributions > analyzer > grid;
  - data updates every frame and chrome never tweens.

### 6.4 R15 data grammar

Each rule is used identically in all four tools:

| meaning | drawn as | token (proposed) | base value |
|---|---|---|---|
| frequency | the D28 rainbow ramp, by log-Hz | existing | ramp |
| post / main spectrum | ramp-filled area fading to black, with a neon rim line | `analyzer.post` = ramp | — |
| pre / reference spectrum | thin grey line | `analyzer.pre` | `#4a505c` |
| another track (collision, ghosts) | outline / contour | `analyzer.other` | `#5b7cff` |
| input level | dark body | `dyn.in` | `#2a2e36` |
| output level | bright line | `dyn.out` | `#f4f6f0` |
| gain reduction | area hanging **from the top** | `dyn.gr` | `#ff2e6e` |
| upward gain | area rising **from the bottom** | `dyn.up` | `#00f0c0` |
| key / sidechain | violet line | `dyn.key` | `#c07bff` |
| thresholds, selection | dashed line / frame with corner marks | `accent` | `#ffb21a` |

Notes on the tokens:

- `dyn.key` violet is close to R14 Lumen's multiband hue (`#a08cff`). If Lumen wins, one of the two moves (§11).
- **Band colour = its frequency** (EQ handles, multiband regions). Under a pure per-tool-hue theme the handles take the tool hue instead, and the ramp is kept only inside the analyzer.

## 7. Proposals per tool

Each proposal is a v2 feature set plus two original alternatives. The boards show every interaction rule and the graphics needed in detail. This section gives the summary and the engineering-relevant numbers.

### 7.1 EQ v2

**Feature set:**

- **Bands and shapes:**
  - 24 bands;
  - shapes: bell, low/high shelf (6–24 dB/oct), low/high cut (6–96 dB/oct, brickwall in linear phase only), notch, band-pass, tilt, flat tilt, all-pass;
  - frequency 10 Hz–30 kHz, gain ±30 dB, Q 0.025–40.
- **Placement** St/L/R/M/S per band.
- **Dynamic per band:** threshold (with Learn), range ±24 dB, attack, release, ratio (or "fixed soft knee" as a choice, see §11), internal band-shaped or external key, key listen.
- **Spectral mode per band** (P3): per-bin ducking inside the band.
- **Phase:** zero latency (default, D45), natural, linear (2k/4k/8k/16k taps at 48 kHz, PDC).
- **Gain and output:** auto gain (BS.1770), gain scale 0–200 %, output gain/pan, polarity.
- **Analyzer:** pre/post/key/other-track source, range 60/90/120, tilt, speed, peak hold, freeze.
- **Spectrogram** (D16): pre/post/difference.
- **Collision view.** EQ match (track, clip or file).
- **Editing tools:** sketch, spectrum grab, semitone shift of the whole curve, instance list across the project.

**Alternatives:**

- **A · Spectrum** (`design/concepts/R15-eq-a.html`):
  - the curve sits over a ramp-filled analyzer;
  - handles take their frequency colour;
  - a floating band card;
  - a collision strip and piano rail under the axis;
  - a **waterfall drawer** that is the analyzer's own past, sharing its x axis.

  A is the familiar model, done well.
- **B · Roll** (`design/concepts/R15-eq-b.html`):
  - the spectrogram is the canvas, with frequency vertical like the piano roll (keys on the left) and time scrolling left;
  - the EQ curve stands at the "now" edge;
  - bands are **lanes across time**, and dynamic bands draw their gain history inside the lane;
  - another track appears as **ghost contours** (D30 ghost notes, applied to spectra);
  - paint-a-box creates a band.

  B frames EQ as surgery on events in time. It works best as an area editor (D27), with a strip view in the rack.

**Graphics and simulation** (both alternatives):

- **Analyzer FFT:**
  - 8192-point Hann (5.9 Hz bins) at 50 % overlap, plus a 2048-point frame for the top two octaves, merged at about 1 kHz (multi-resolution);
  - binned to 512 log columns (max over the bins in a column, cubic interpolation below one bin per column);
  - ballistics: instant rise, fall 6/12/20/40 dB/s, optional 1/6-octave smoothing, peak hold 2 s or ∞.
- **Curve:** `responseDb` at 512 points, recomputed only when a band changes (8 bands ≈ 4 k complex evaluations ≈ 20 µs).
- **Spectrogram:**
  - A: 512 × 360 r8 ring, 1 row per analysis frame;
  - B: 4096-point / hop 512 STFT, 384 log rows, 2048-column r16f ring (1.5 MB), one column upload per hop (768 B);
  - drawn by a fragment shader through the ramp, with a difference mode using two textures;
  - ghost contours via a smoothstep threshold band on a second texture.
- **GPU** (R14 `plot` kind for curves and fills): under 0.1 ms per EQ panel at 1440p.
- **CPU:** analysis ≈ 12 µs per 4096-point FFT, so well under 1 % of a core per open EQ. Analysis runs **only while a panel or MCP subscriber is watching** (see §8).

### 7.2 Compressor v2

**Feature set:**

- **Static curve:**
  - threshold;
  - ratio 0.25:1…∞, plus negative "over" ratios down to −1;
  - knee 0–24 dB (consider up to 48);
  - range;
  - optional **second (lower) threshold/ratio** for upward compression or downward expansion.
- **Timing:**
  - attack 0.01–500 ms;
  - hold 0–500 ms;
  - release 1–5000 ms or Auto (dual time constant, program-dependent);
  - lookahead 0–20 ms.
- **Detector:** peak / RMS / blend, window; stereo link 0–100 %; Stereo / Mid / Side.
- **Styles:** Peak, Program, Snap, Synced. These are detector and release laws, not emulations.
- **Output:** makeup manual or auto (loudness), mix 0–200 %, output, oversampling 1/2/4×.
- **Sidechain:**
  - source: own / any track / MIDI notes / tempo pulse;
  - tap: pre-FX, post-FX or post-fader;
  - key filter: HP, LP, bell;
  - key gain;
  - Listen.
- **Monitoring:** Delta, equal-loudness bypass.

**Alternatives:**

- **A · Trace** (`R15-comp-a.html`):
  - the transfer curve and the level history share **one vertical dB scale**, side by side;
  - the threshold line runs from the curve straight across the history;
  - GR hangs from the top, the key is a violet line;
  - hovering a hit shows its **measured** attack/release (time to 63 %);
  - the live dot plus a 300 ms trail on the curve (data, D36).
- **B · Spread** (`R15-comp-b.html`):
  - a **level histogram**: input above the axis, output mirrored below;
  - the two-threshold gain curve lies over the histogram, so the threshold is set where the signal actually lives;
  - crest/LRA in → out readouts;
  - a thin **GR barcode** for time, bar-aligned when the transport runs;
  - a dense column of typed numbers.

**Graphics and simulation:**

- **Meter stream:** per 64-sample slice (750/s at 48 kHz), the DSP writes {in peak, key peak, out peak, min gain, max gain} as f16 into an SPSC ring (§8). That is about 7.5 kB/s per instance.
- **History:** a 2048-slice ring, max-pooled for longer spans. Drawn as 2 strips and 2 polylines.
- **Transfer curve:** 128 points from the DSP's own `gainComputer`.
- **Histogram:**
  - 120 bins of 0.5 dB, exponentially aged (τ = window/3), so no ring of past values is needed;
  - percentiles from a prefix sum each frame.
- **Barcode:** a 1-D r8×2 texture ring.
- **Cost:** under 0.05 ms GPU per instance. On the audio side it adds about 1 % to the comp (ring writes).

### 7.3 Limiter v2

**Feature set:**

- **Core:** input gain, ceiling in dBFS or dBTP, release 1–1000 ms or Auto, lookahead 0.5–10 ms.
- **Characters:** Even, Keep transients, Dense, Safe.
- **Stereo:** link split into transient link and release link; L/R or M/S.
- **Stages:** soft-clip stage (4× oversampled, reuses `sat.zig`) → limiter → TP safety. Clip and Limit can be swapped.
- **True peak:** 4× BS.1770 detection or 8× strict; optional 2/4× oversampled gain application.
- **Loudness meter:** M/S/I, LRA, PLR, TP max, with numeric targets.
- **Monitoring and learn:** Delta / Unity / crossfaded Bypass, and Learn input to a target.

**Alternatives:**

- **A · Ceiling** (`R15-limiter-a.html`):
  - a mirrored peak waveform with the removed input as a **ghost above the output**;
  - the ceiling as a draggable line;
  - GR from the top on a √-stretched scale (0…−1 dB = half the height), with labels per event;
  - over markers (click to locate);
  - stage chips with activity LEDs;
  - a loudness column with an LU scale relative to the target.
- **B · Song map** (`R15-limiter-b.html`):
  - the limiter keeps a **per-beat map of the whole song**: S-loudness, deepest GR, overs;
  - the map is aligned to bars and locator sections;
  - it fills while playing, and **Scan** fills it offline (the engine renders offline bit-exactly);
  - edits upstream mark bars stale;
  - a whole-song S-loudness histogram.

  Only a DAW can key this to musical time. It also gives a free MCP report per section.

**Graphics and simulation:**

- **On the audio thread:** K-weighting (2 biquads) and 100 ms block energies (about 12 flops/sample).
- **On the analysis thread:** gating, S, I, LRA (EBU Tech 3341/3342).
- **Overs:** flagged from the limiter's own detector. The 8× strict check runs on the UI-side tap.
- **Song map storage:** about 8 B per beat (a 10-minute song ≈ 10 kB), kept as project analysis cache and not synced through the CRDT.

### 7.4 Multiband v2

**Feature set:**

- **Bands:** 2–6, crossovers 20 Hz–20 kHz, LR2/LR4/LR8.
- **Per band:**
  - down threshold/ratio and up threshold/ratio, knee;
  - attack, release or auto;
  - range ↓/↑, makeup, mix;
  - S/M/B (solo, mute, bypass);
  - placement St/M/S/L/R;
  - key: own band, own full range, or external filtered to the band.
- **Global:**
  - macros Amount, Time, Down, Up, which the goodizer maps its single knob onto (D19);
  - output, mix, oversampling, lookahead.
- **Crossover modes:**
  - zero latency (today's LR4 + all-pass compensation);
  - linear phase (PDC);
  - optionally **transparent at rest**: bands derived by subtraction, so the idle output equals the input bit-exactly and phase shift appears only while a band acts. This is our own design toward the property Pro-MB calls Dynamic Phase. It needs an experiment (§11).

**Alternatives:**

- **A · Terrain** (`R15-multiband-a.html`):
  - bands are ramp-tinted regions of the spectrum with draggable splitters;
  - the **effective gain curve right now** lies over the spectrum (Σ band gain × crossover magnitude);
  - band cards with a mini two-threshold curve and a GR sparkline.

  It is the EQ A sibling.
- **B · Strata** (`R15-multiband-b.html`):
  - one **lane per band**, stacked by pitch;
  - a vertical crossover ruler on the left, sharing EQ B's axis;
  - each lane is a mini Trace (in, out, GR from the top, upward from the bottom, threshold lines);
  - four big macros.

  It is the compressor A / EQ B sibling.

**Graphics and simulation:**

- **Shared parts:** the same analyzer service as the EQ, and the same history rings as the compressor (per band).
- **Live gain curve:** 6 × 512 MACs per frame, with the crossover magnitudes cached.
- **Meter stream:** 6 bands × {in, out, gain} f16 ≈ 27 kB/s.
- **GPU:** under 0.08 ms at 1440p for 6 lanes.

### 7.5 Pairing

Picking one alternative per tool is not fully independent.

| visual axis | EQ | multiband | compressor |
|---|---|---|---|
| frequency horizontal | **A · Spectrum** | **A · Terrain** | **A · Trace** |
| frequency vertical (piano-roll grammar) | **B · Roll** | **B · Strata** | **B · Spread** |

The limiter's A and B are independent of these. B adds a song-level analysis service that other devices could publish into later. A could also be the default with B one click away: every device can have **two ZON layouts (D53) over the same widgets**, flipped like the rack's chain/node views (D12).

## 8. Engineering: the analysis and meter data path

Today the UI reads 3 atomics per FX device once per frame. Every proposal needs more:

- level histories that never drop a peak;
- spectra at 10–100 frames/s;
- loudness;
- spectrogram columns.

Proposed path (Zig, no locks, no allocation on the audio thread, R3 rules):

```
audio thread (per device, per block)                    analysis thread (1, normal prio)            UI thread (frame)
───────────────────────────────────                     ───────────────────────────────            ─────────────────
dyn/eq/limiter writes MeterSlice{in,key,out,gmin,gmax}  drains MeterRing → history rings,           reads latest snapshot per
  per 64 samples → MeterRing (SPSC, 4096 slices, f16)    histograms, loudness gating, beat map      device (double buffer + seq)
tap: copies post/pre/key audio → TapRing (SPSC, 2^15    drains TapRing → windowed FFT (fft.zig),    uploads: curve/plot buffers,
  frames, f32, only while `watched` flag is set)          512 log columns, ballistics, STFT          r8/r16f ring texture rows
K-weighting + 100 ms block energy → MeterSlice.lufs      columns; marks overs (8× check on tap)     (queue.writeBuffer/Texture)
```

- **Rings.** One SPSC ring per device, fixed capacity, allocated at compile on the control thread (like `FxBox`). The writer never blocks. On overflow it overwrites, the reader detects the lost sequence numbers and counts them, and an MCP debug field exposes the count.
  - A MeterSlice is 16 B. At 48 kHz, 64-sample slices give 750/s. 4096 slices last 5.5 s, a comfortable margin for a stalled UI.
- **Watched flag.** Audio taps for FFT cost memory bandwidth (≈ 384 kB/s stereo), so a device copies audio only while its panel is visible or an MCP client subscribed. Meter slices are always written, because they are cheap and the song map needs them.
- **Decimation.** Histories are stored at slice rate and max/min-pooled per zoom level at draw time, so peak-preserving pooling never misses a transient. Spectra are produced at the analysis rate (≈ 12–94/s, depending on the view) and the UI takes the newest.
- **Thread.** One analysis thread for all devices, fed round-robin. For 20 watched EQs at 12 FFT frames/s of 8192 points, the cost is ≈ 20 × 12 × 2 ch × ~25 µs ≈ 12 ms/s ≈ 1.2 % of a core. The analysis thread can drop to 30 fps when the window is in the background.
- **Snapshots to the UI.** Per device, a double-buffered struct with a sequence number. The UI copies the newest one: no locks, and the reader retries on a torn read.
- **GPU.** Curves and fills use R14's proposed `Kind.plot` (a storage-buffer polyline with analytic AA). Spectrograms use r8/r16f ring textures with one row or column `writeTexture` per frame. Gradients, arcs and knobs are covered in R14 §6.1. No new pipeline is needed beyond R14's.
- **Determinism.** Meter data never feeds back into audio, so offline == realtime stays bit-exact. Song map entries from offline Scan and from playback are produced by the same code.
- **Where it lives.** `src/engine/meter.zig` (ring + slice types), `src/dsp/loudness.zig` (BS.1770 K-filter, gating), `src/app/analysis.zig` (thread, FFT, histograms, beat map), `src/ui/plot.zig` (R14 plot kind).

## 9. Originality notes (D6) per board

| board | element | also exists in | how ours differs / D6 call |
|---|---|---|---|
| EQ A | curve over filled analyzer, band handles | every modern EQ | Generic. Our ramp colouring (D28) and the waterfall drawer sharing the axis as "the analyzer's past" are ours. |
| EQ A | collision strip | Pro-Q collisions (red glow), Neutron masking | Different form: a strip in the other track's colour above the piano rail. It is a feature match. |
| EQ B | vertical frequency, piano keys, time-scrolling spectrogram with band lanes and ghost contours | none seen as an EQ layout (Neutron offers a Piano Roll *frequency scale*) | Original. It is built from our own piano-roll grammar (D30). |
| Comp A | in/out/GR history, transfer curve with live dot, draggable threshold line | Pro-C, Bitwig, Ableton, Kilohearts | Feature match. The shared-axis side-by-side layout with the threshold line running from the curve across the history, and measured attack/release on hover, are ours. |
| Comp B | level histogram in vs out, mirrored; GR barcode | none seen for compressors (Limiter 6 GE has a *loudness* histogram) | Original. |
| Limiter A | waveform + GR + loudness panel | Pro-L 2 | Feature match. The removed-material ghost above the output, the √ GR scale and the stage LED chips are ours. Our stage reorder is a feature that Limiter 6 GE also has. |
| Limiter B | whole-song map | Pro-L 2 "Infinite" history (whole session squeezed, time-based) | Ours is keyed to bars/sections, per beat, offline-scannable, marks stale bars, and reports to MCP. It is a different feature. |
| Multiband A | bands as regions on a spectrum, draggable crossovers | Pro-MB | Feature match. The live effective gain curve as a dynamic-EQ-style line and the band cards are ours. |
| Multiband B | stacked band lanes + vertical crossover ruler | none seen | Original. |
| Styles | names | Pro-C 3 uses Clean, Smooth, Punch, Pumping | We use Peak, Program, Snap, Synced, and for the limiter Even, Keep transients, Dense, Safe. "Safe" also exists in Pro-L 2 and Weiss as a style name. It is a generic word, but §11 Q7 asks whether to avoid it too. |

## 10. Engineering plan

Rough effort is in focused dev-days (one engineer or agent, including tests). The order respects dependencies.

### 10.1 Phase 0: foundations (blocks everything visual)

| item | work | tests | days |
|---|---|---|---|
| F1 Meter ring + slice stream | `engine/meter.zig`, SPSC ring, `MeterSlice`, writers in comp/limiter/multiband/EQ, reader in app, lost-slice counter | no-drop under a 5 s UI stall; RT-safety (no alloc, no lock: existing pattern); a peak between two UI frames is visible | 2 |
| F2 Analysis thread + audio taps + watched flag | `app/analysis.zig`, TapRing, FFT frame scheduling, 512 log columns, ballistics | a sine at f lands in the correct column at ±0.1 dB after window correction; pink noise is flat with 4.5 dB/oct tilt; taps are off when nothing is watched (alloc and CPU counters) | 2 |
| F3 Loudness | `dsp/loudness.zig` (K-filter, 400 ms/3 s windows, gating, LRA) | EBU Tech 3341 / 3342 test signals synthesized in-test (sine bursts, gated) within ±0.1 LU; a BS.2217 table subset | 1.5 |
| F4 Plot renderer + D59 shape tokens | R14 `Kind.plot` (lines, fills, dashes, glow), ring-texture kind for spectrograms; rect SDF corner styles (radius / chamfer / notch), frame styles, corner marks, panel material texture — all from `shape.*` tokens | view_test geometry; screenshot golden per kind and per shape style; perf bench under 0.1 ms per panel | 5 (shared with R14) |
| F5 Meter/analyzer widgets as ZON widget types | `eq_graph`, `spectro`, `history`, `transfer`, `histogram`, `loudness`, `band_table` (D53) | MCP tree values (JSON) per widget; D57 states | 2 |

### 10.2 Phase 1: EQ v2 (P1 + P2)

| item | work | tests | days |
|---|---|---|---|
| E1 Band model to 24 bands + placement + new shapes | `EqBand` gets placement, dynamic fields and new kinds. Param addressing stays `band·8+field` (fields 4–7 used). Project file and collab migration. `.als` EQ Eight import maps 8 bands | round-trip old projects; collab schema; analytic magnitude of each new shape (band-pass peak = 0 dB, all-pass \|H\| = 1, tilt slope) | 2 |
| E2 Smoothed / SVF bands | TPT SVF for moving and dynamic bands, per-sample coefficient interpolation (R7) | sweep automation: no zipper (max step ≤ the signal's own slope, as for the delay), static result equals biquad within −120 dB | 2 |
| E3 Dynamic bands | band-shaped detector (band-pass of the band's own shape) or key, gain computer from `dyn.zig`, range, attack/release, ratio or fixed knee | static: at a steady level the gain equals the formula; range limits hold; external key ducks only the band region (FFT check); offline == realtime | 3 |
| E4 Analyzer + spectrogram in the EQ panel (alt per Jorik) | widgets from F5, waterfall/roll | screenshot goldens; MCP `analyzer_get` | 3 |
| E5 Interactions | wheel Q, Q handles, solo/listen (band-pass audition via a temp band in the engine), piano rail + note entry, multi-select, type-by-position on add, alt-axis lock | UI tests via MCP input injection (D13) per gesture; one gesture = one undo step | 3 |
| E6 Auto gain + gain scale | loudness-matched (F3) with a static curve estimate for silence | auto gain ±0.2 LU on pink noise with a +6 dB bell | 1 |
| E7 Natural phase | min-phase + short FIR phase correction toward the analog prototype (R7) or Vicanek-matched sections | phase error vs analog prototype < N° to 16 kHz; latency reported == measured impulse peak | 3 |
| E8 Linear phase | whole-curve FIR (2k–16k), partitioned FFT convolution (Gardner/Wefers), redesign off the audio thread, 20 ms crossfade, PDC | magnitude ±0.05 dB vs target; symmetric impulse; latency == reported; no click on redesign | 4 |
| E9 Collision view | cross-track tap (the analysis thread already sees all watched taps), masking metric per log column | synthetic: two tracks overlapping in one octave light only that octave | 1.5 |
| E10 P3 set | EQ match, sketch, spectrum grab, semitone shift, instance list, spectral bands | per feature | 6–8 |

### 10.3 Phase 2: dynamics v2

| item | work | tests | days |
|---|---|---|---|
| C1 Two-threshold gain computer, range, hold, auto-release, styles | generalise `gainComputer` (two knees), hold counter, dual-τ release | formula equality to 1e-3 dB; hold time to the sample; auto-release: τ shortens on transients (two-step signal) | 2 |
| C2 Sidechain: tap points, key filter, listen, link, M/S, MIDI/tempo key | `engine/fx.zig` tap options; key filter = 3 SVF sections; link = blend of max and per-channel; M/S matrix | key HP removes kick-driven GR below fc (GR difference); link 0 % = independent channels; MIDI key gates on note-on | 3 |
| C3 Compressor panel (A or B) | widgets from F5 | screenshots, MCP drag of threshold on curve and history | 2.5 |
| L1 Limiter: 8× strict TP, oversampled gain application, auto release, link split, M/S | longer polyphase detector (e.g. 4× / 96 taps or 8×), 2/4× processing path | broadband noise: 32× ideal reconstruction ≤ ceiling + 0.1 dB (strict); sample peak ≤ ceiling always (kept) | 3 |
| L2 Soft-clip stage + stage order + characters | reuse `sat.zig` | stage order changes the sound but keeps gain staging (null vs reference chain) | 1.5 |
| L3 Limiter panel A; song map B (beat-keyed store, offline Scan, stale marking) | widgets; `app/analysis.zig` beat map; Scan via offline render | the map from Scan == the map from playback (same numbers); a tempo change keeps alignment; MCP `loudness_report` per section | 2 (A) + 3 (B) |
| M1 N-band (2–6) split, LR2/4/8, per-band upward + downward, macros | generalise `xover.zig` to a cascade with all-pass compensation per added band | band sum flat (≤ 1e-5 dB) for 2–6 bands and all slopes; Amount = 0 → null < −120 dB | 3 |
| M2 Linear-phase crossover | FIR band filters, PDC | sum == delayed input to −120 dB | 2 |
| M3 Transparent-at-rest crossover (experiment first) | band = x − Σ others approach; measure phase behaviour under gain change | idle null bit-exact; under gain change, phase error vs LR4 compared (listening + metric) | 3 (exp.) |
| M4 Multiband panel (A or B), per-band key, solo/mute | widgets | screenshots; solo = only that band audible (FFT) | 3 |

### 10.4 MCP exposure (D13, D51)

All params stay `device/param` (D51). New tools are generated from `core.Command` where they edit, and added to the host where they read:

- **Edit tools:**
  - `eq_set_band` (existing `set_eq_band`, extended fields);
  - `eq_add_band {device, freq, type?}`;
  - `eq_solo_band`;
  - `eq_learn_threshold {device, band, seconds}`;
  - `eq_match {device, reference: track|clip|file}`;
  - `fx_set_sidechain_tap`;
  - `fx_learn {device, what: threshold|input_to_lufs, target}`;
  - `limiter_scan {device}`.
- **Read tools:**
  - `analyzer_get {device|track, tap: pre|post|key, columns≤512, scale: db}` returns log-Hz columns plus peaks;
  - `meter_history {device, seconds, resolution}` returns pooled in/out/gain;
  - `loudness_get {device|track|master}` returns M/S/I/LRA/TP;
  - `loudness_report {device}` returns per locator section (Limiter B);
  - `collision_get {device, other_track}`.
- **Subscriptions:** a `3daw://meter/{device}` resource with change notifications at ≤ 30 Hz. Subscribing sets the watched flag.
- **UI tree:** each new widget reports a JSON value. Examples: the analyzer reports `{tap, peak_hz, peak_db}` and a history reports `{gr_now, gr_max_1s}`. MCP tests can assert on what the user sees without screenshots (R8).

### 10.5 Totals (rough)

| block | days |
|---|---|
| Phase 0 foundations | ≈ 12.5 (5 of it shared with R14's renderer) |
| EQ v2 to P2 (E1–E9) | ≈ 22.5 |
| EQ P3 (E10) | ≈ 7 |
| Compressor v2 | ≈ 7.5 |
| Limiter v2 (A + B) | ≈ 12.5 |
| Multiband v2 (with experiment) | ≈ 14 |
| **Total** | **≈ 76 dev-days**, or about 52 with P3 and the song map deferred |

Suggested order:

1. F1–F5.
2. E1–E4, then C1–C3. This is the D16 core: the EQ with a spectrogram, and the compressor with a sidechain.
3. L1–L3a, then M1, M4. The goodizer gets better at this point.
4. E5–E9, M2, M3, L3b.
5. E10.

## 11. Open questions for Jorik (grill round)

1. **One alternative per tool, or both as switchable views?** The options:
   - (a) pick A or B per tool;
   - (b) ship one as the default and the other as a view toggle (two ZON layouts, ≈ +30 % UI work per tool);
   - (c) choose by axis family: all "frequency horizontal" (Spectrum/Terrain/Trace) or all "piano-roll vertical" (Roll/Strata/Spread), §7.5.
2. **Base theme values under D58.** The boards use neon values (`accent` `#ffb21a`, `dyn.gr` `#ff2e6e`, `dyn.up` `#00f0c0`, `dyn.key` `#c07bff`) and near-black panels. Should these become the new default Studio Dark values, or a separate default theme next to Studio Dark? Within R14: per-tool hue (Lumen) or frequency colour (Prism) for band handles? `dyn.key` vs Lumen's multiband violet must be resolved.
3. **Dynamic EQ model:** a full ratio per band (Nova/F6-style), or a fixed soft knee with range only (Pro-Q-style, simpler)? Recommendation: range + threshold + attack/release, with ratio hidden in an "advanced" disclosure.
4. **Phase modes beyond zero latency.** D45 made zero latency the M1 mode. Are natural and linear phase P2 (recommended), or P3?
5. **Spectral dynamics / resonance suppression** (soothe-class): part of the EQ (per-band spectral mode), a separate device, or later? Recommendation: a later, separate "Resonance" device sharing the STFT engine.
6. **Multiband "transparent at rest" crossover:** worth an experiment now (M3), or ship zero-latency + linear-phase only?
7. **Naming.** Style names Peak/Program/Snap/Synced and limiter characters Even/Keep transients/Dense/Safe: OK? Should "Safe" be avoided because Pro-L 2 and Weiss use it (it is a generic word)?
8. **Limiter B song map.** Is it a limiter feature, or a general "analysis lane" under the master (or any track) that every device can publish into?
9. **Collision / masking target.** Pick a track each time, or default to "everything else in the same group/bus"?
10. **Default compressor display height.** At 172 px (`tokens.device_h`) only the history fits. Should dynamics devices default taller (≈ 300 px), as the boards assume?
11. **Auto gain default.** On by default for EQ and multiband (honest A/B), off for the compressor (users expect level changes)?
12. **Character saturation in the EQ / compressor** (Pro-Q 4, Pro-C 3 have it): include it, or keep saturation only in the Saturator device and racks (D12)?
13. **Mix above 100 %** (0–200 %) on compressor and multiband: yes or no?
14. **Dither:** a limiter option, or only an export setting (recommended)?

## 12. Sources

Fact sheets with every URL: shared notes folder `R15-eq-research.md`, `R15-dyn-research.md` (they will not be committed: they are working notes). Main sources:

- **FabFilter manuals:**
  - Pro-Q: https://www.fabfilter.com/help/pro-q/using/processingmode, …/dynamic-eq, …/spectral-dynamics, …/eqdisplay, …/solo, …/pianodisplay, …/eq-sketch, …/analyzer, …/instance-list
  - Pro-C: https://www.fabfilter.com/help/pro-c/using/styleandcharacter, …/dynamicscontrols, …/displays
  - Pro-L: https://www.fabfilter.com/help/pro-l/using/advancedsettings, …/metering, …/loudnessmetering
  - Pro-MB: https://www.fabfilter.com/help/pro-mb/using/processingmode, …/display
- **Reviews:**
  - Sound On Sound: Pro-Q 3, Pro-Q 4, Pro-C 3, Claro, soothe 3, Ozone 11 and 12
  - Tape Op: Claro (reviews/gear/155), Oxford Limiter (reviews/gear/68)
- **Tokyo Dawn Labs:** https://docs.tokyodawn.net/kotelnikov-manual, https://docs.tokyodawn.net/?p=1058 (Limiter 6 GE), https://www.tokyodawn.net/tdr-nova/
- **iZotope:**
  - Neutron 4 docs (equalizer, masking-meter, unmask, sculptor, compressor)
  - Ozone 9 docs (equalizer, maximizer, dynamics)
- **Kilohearts:** https://kilohearts.com/docs/slice_eq, https://kilohearts.com/products/dynamics, …/compressor, …/multipass
- **Sonnox:** https://sonnox.com/products/claro, https://sonnox.com/plugin/oxford-dynamics, …/oxford-limiter, …/oxford-inflator
- **Ableton:** https://www.ableton.com/en/manual/live-audio-effect-reference/
- **Bitwig:** https://www.bitwig.com/userguide/latest/eq, https://www.bitwig.com/userguide/latest/dynamic
- **Other vendors:**
  - DMG: https://dmgaudio.com/products_equilibrium.php
  - Weiss: https://weiss.ch/products/plugins/eq1, plus the Softube manuals for the Weiss Compressor/Limiter, DS1-MK3 and MM-1
  - Goodhertz: https://goodhertz.com/tone-ctrl/manual/, https://manuals.goodhertz.com/3.10/faraday-lim
  - oeksound: https://oeksound.com/manuals/soothe2/, https://oeksound.com/plugins/soothe3
  - Wavesfactory: Trackspacer
  - sonible: https://www.sonible.com/smarteq4/
  - Waves: the F6 and C6 user guides
- **Standards and papers:**
  - ITU-R BS.1770-5; EBU R128, Tech 3341/3342
  - Giannoulis, Massberg & Reiss, JAES 2012
  - Zavalishin, *The Art of VA Filter Design*
  - Vicanek, *Matched Second Order Digital Filters* (2016)
  - Gardner 1995 and Wefers 2015 (partitioned convolution)

Unverified items, as the research passes marked them:

- when Pro-Q's collision display first appeared;
- Pro-Q 4 oversampling;
- phase modes of Slice EQ and the Neutron EQ;
- Pro-L 2 latency figures;
- Multipass crossover type.

None of these changes a proposal.
