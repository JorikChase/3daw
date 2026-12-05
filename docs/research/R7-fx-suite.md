# R7 — FX suite DSP, shapers and racks

Thread R7 · fills SPEC §6 and §7 · decisions D12, D16–D19 (and D4, D6, D7, D13, D14) · 2026-12-05

## 1. Answer in 5 lines

1. Every built-in device is a Zig DSP node with a **flat, typed parameter list**. Racks, macros, modulation, automation, shaper lanes, MCP and the CRDT all address that one list, so one rack data model can feed both views (chain and node graph, D12).
2. A rack is a **graph stored as nodes and edges in maps keyed by ID**. The Ableton-style chain view is a *projection* of that graph. Only graphs that are "series/parallel with a mixer" can show as chains; any other graph opens in node view only. That keeps one model with no lossy conversion.
3. The EQ targets the public Pro-Q feature set: 24 bands, 6–96 dB/oct cuts, per-band stereo/L/R/M/S, dynamic per band, zero-latency/natural/linear phase, auto-gain, and a built-in analyser plus spectrogram. The shaper is **one curve engine** (volume/pan/filter/time-remap) with two clocks: clip/track lanes and a rack device (D17).
4. Pitch correction v1 = pYIN (detection, GPL) + Rubber Band (shifting, GPL-2-or-later, so it can be used under GPL-3 and is AGPL-3-compatible) behind our own correction curve and a hard-tune retune speed. Goodizer = a rack preset with one macro (D19).
5. Experiment: Zig EQ and shaper DSP, rendered offline and compared with an **independent Python reference**. Both match **bit-exact** (tolerance −120 dBFS). A 1 % detune is caught at −61 dBFS. 7-band EQ runs at **1422× realtime** on one core. 9/9 tests pass.

## 2. Findings with sources

Public documentation, reviews and papers only (D2). No binaries were inspected. Names of commercial products below are only reference points for the feature level (D6), not product or UI names we use.

**EQ (target feature set)**
- Pro-Q 4 (Dec 2024) feature level: up to 24 bands; bell and shelf bands can be dynamic at any slope, also in linear phase; v4 adds per-band attack/release, side-chain filtering, a per-band *spectral dynamics* mode, "Character" saturation modes, sketch-to-EQ, and an instance list. Phase modes: Zero Latency, Natural Phase, Linear Phase. — [FabFilter news](https://www.fabfilter.com/news/1733994000/fabfilter-releases-pro-q-4-equalizer-plug-in), [Sound On Sound review](https://www.soundonsound.com/reviews/fabfilter-pro-q-4?amp), [Mix review](https://www.mixonline.com/technology/reviews/plug-ins/fabfilter-pro-q-4-a-mix-real-world-review), [Tape Op](https://tapeop.com/reviews/gear/166/fabfilter-pro-q-4-plug-in).
- Earlier public feature set we also match: per-band stereo placement (L/R/M/S), EQ match, auto-gain, spectrum analyser with collision display, solo band, gain-Q interaction, "brickwall" cut slopes (Pro-Q 3 product page / manual; not re-fetched in this session — R1/R9 may confirm).
- Coefficients: RBJ "Audio EQ Cookbook" (public; W3C Audio-EQ note). These cramp near Nyquist. Our "analog-matched" zero-latency mode uses Vicanek, *Matched Second Order Digital Filters* (2016, public PDF), or 2× oversampling for the top octave.
- Natural phase: we approximate the analog prototype's phase with a short linear-phase FIR correction (Zavalishin, *The Art of VA Filter Design*, public PDF, for TPT/SVF filters). Linear phase: FFT design of the magnitude response plus uniformly partitioned convolution (Gardner 1995; Wefers 2015).

**Dynamics**
- Compressor topology, detector, knee and smoothing: Giannoulis, Massberg & Reiss, *Digital Dynamic Range Compressor Design — A Tutorial and Analysis*, JAES 60(6) 2012.
- Loudness for auto-gain and the goodizer target: ITU-R BS.1770-5 (K-weighting, gating) and EBU R128. True peak: 4× oversampled peak (BS.1770 Annex 2).

**Shapers**
- ShaperBox 3 is a set of curve-driven modules: Time, Drive, Noise, Filter, Liquid (phaser/flanger), Crush, Volume, Pan, Width, Pitch, Reverb. It has audio and MIDI triggering, and lookahead pre-smoothing on Volume for click-free side-chaining. — [Cableguys support/manual](https://www.cableguys.com/support/shaperbox), [Sound On Sound](https://www.soundonsound.com/reviews/cableguys-shaperbox-3), [KVR news](https://www.kvraudio.com/news/cableguys-release-shaperbox-3-new-audio-triggering-liquidshaper-and-more-56153).
- Gross Beat (Image-Line) has time-position and volume envelopes in preset slots, switched live by MIDI notes, with smoothing ("FL Studio online manual, Gross Beat" — not re-fetched in this session).
- What the two share, and what we build: a **looping, tempo-synced breakpoint curve** with curved segments, maps to one target, and switches between patterns by trigger. Time remapping reads the recent past from a buffer. A curve cannot read the future when running live.

**Pitch correction**
- pYIN: Mauch & Dixon, *pYIN: a fundamental frequency estimator using probabilistic threshold distributions*, ICASSP 2014 ([paper](https://core.ac.uk/download/30696897.pdf)). C++ Vamp implementation, GPL ([c4dm/pyin](https://github.com/c4dm/pyin)). Sources disagree on GPL-2+ vs GPL-3; both are AGPL-3-compatible, but check `COPYING` when we vendor it. Ardour ships a copy ([vamp-pyin in Ardour](https://git.ardour.org/ardour/ardour/src/branch/master/libs/vamp-pyin/PYinVamp.cpp)).
- Rubber Band Library: GPL v2 or later, with a commercial licence available ([license page](https://breakfastquay.com/rubberband/license.html)). GPL-2-or-later can be used under GPL-3, which is compatible with AGPL-3 (GPL-3 §13) ✔. Build it with its bundled FFT (KissFFT, BSD) or vDSP. **Never Intel IPP** (proprietary, needs the commercial licence). FFTW is GPL, so it is allowed but adds nothing on Apple.
- The classic hard-tune sound: retune speed ≈ 0 snaps the pitch instantly to the scale note, which gives stepped glides between notes. Formants are preserved by Rubber Band's formant option.

**Racks**
- Ableton's public manual (Instrument, Drum and Effect Racks chapter): chains in parallel, chain selector zones, up to 16 macros (Live 11+), each macro mapped to many parameters with min/max ranges, randomise, and macro variations. This is the default view we match (D10, D12). The R1 thread owns the layout details.

## 3. Options compared + recommendation

| Question | Options | Recommendation |
|---|---|---|
| EQ filter structure | RBJ biquads (DF-I/TDF-II) · SVF/TPT (Zavalishin/Simper) · matched-Z | **SVF/TPT for modulated/dynamic bands** (stays stable while parameters change quickly). **Biquad TDF-II f64 for static bands** (cheapest; used in the experiment). Use Vicanek matching for the analog-matched top octave. |
| Linear phase | FIR per band · one FFT-designed FIR for the whole curve | **One FIR for the whole curve**, redesigned off the audio thread on edit and crossfaded in. Latency: 2048/4096/8192 at 48 kHz (selectable) and reported to PDC (R3). |
| Dynamic EQ | Gain-computer per band (a compressor driving band gain) | Detector = band-pass of the band's own shape (or an external side-chain). Use the compressor's gain computer. Range ±30 dB. Use SVF for that band. |
| Spectrogram | GPU-side FFT · CPU FFT + GPU texture | **Run a CPU FFT on a non-RT analysis thread fed by a lock-free tap.** Upload rows to a WebGPU ring texture (R4). The same tap feeds the EQ analyser. |
| Shaper filter | biquad · SVF | **SVF** (sweeps at audio rate). |
| Time-remap | granular · linear-interp buffer read · Rubber Band | **Buffer read with interpolation (cubic in product, linear in experiment) plus 1–5 ms crossfade at jumps.** Use the "pitch-preserving" option via Rubber Band offline for lanes only. |
| Pitch shift v1 | Rubber Band (GPL) · own PSOLA · own phase vocoder | **Rubber Band** (D18). Our own Zig PSOLA (formant-safe for monophonic voice) replaces it later. |
| Rack storage | nested tree (chains in chains) · graph | **Graph** (nodes + edges + chain-view hints). A tree cannot hold node-view edits. A graph holds both views. |

## 4. Experiment

**Built** — `experiments/R7-fx-suite/` (Zig 0.16, no dependencies):
- `src/eq.zig`: the zero-latency mode of the EQ. Bell, low/high shelf, notch, low/high cut 6–48 dB/oct (Butterworth cascades, odd orders via a one-pole stage), per-band placement stereo/L/R/M/S, f64 state, `responseDb()` for the UI curve. No allocation and no locks in `process`.
- `src/curve.zig` + `src/shaper.zig`: looping breakpoint curve in beats with per-segment tension. The shaper drives volume, constant-power pan and **causal time-remap** (ring buffer, read position clamped to ≤ "now" inside the window), sample-accurate from the transport sample position.
- `ref/reference.py`: an independent pure-Python (float64, stdlib only) implementation from the same public formulas. It writes `fixtures/input.wav` (2 s stereo: log sweep 20 Hz–20 kHz + tones + noise), `eq_golden.wav` and `shaper_golden.wav`.
- `src/golden_test.zig`: renders the input in 512-frame blocks (the engine's block size), compares peak and RMS difference, runs a negative control, and measures throughput. Output goes to `zig-out/render/*.wav` for listening.

**Run**
```
cd experiments/R7-fx-suite
zig build test -Doptimize=ReleaseFast --summary all
```

**Measured** (MacBook, Apple Silicon, macOS 26.6, Zig 0.16.0)
| Test | Result |
|---|---|
| EQ golden (7 bands, 12 sections, all placements) | peak diff **0.0** (bit-exact); tolerance 1e-6 (−120 dBFS); golden differs from dry by 0.57 peak, so the test is not trivial |
| EQ negative control (one band +1 % in frequency) | peak diff 8.5e-4 (−61 dBFS) → **detected** (> 100× tolerance) |
| Shaper golden (volume + pan + time-remap, 120 BPM, 2 s) | peak diff **0.0** (bit-exact) |
| Unit: bell gain at f0, Butterworth −3.01 dB at the corner for 6/12/18/24/36/48 dB/oct | pass |
| Throughput, 7-band EQ stereo, ReleaseFast | 10.67 s of audio in 7.5 ms → **1422× realtime** (≈0.07 % of one core) |

The unit test found a real bug while it was being built. Odd-order Butterworth cuts (18/30/42 dB/oct) had used the even-order pole angles, giving −7.8 dB at the corner instead of −3 dB. Both implementations had the same bug, so a reference-only golden would not have caught it. **Lesson for SPEC §10: golden tests need analytic invariants next to reference renders.** Bit-exactness holds because both sides use the system libm. Across platforms, expect about 1e-7, which is why the tolerance is 1e-6.

## 5. Proposed SPEC text

### §6 Racks & node view (D12)

#### Behaviour
- Every device slot holds either a device or a **rack**. A rack contains **chains** (parallel paths) of devices and racks, nesting without limit. It has up to **16 macros**, plus a chain selector (zones for key, velocity, chain-select value) for instrument and drum racks.
- **One click (and a key command) flips a rack between Chain view and Node view.** Both views edit the same object. The flip animates node positions from their chain-layout positions (motion tokens from R9).
- Node view adds what chains can't express: arbitrary audio edges (feedback only through an explicit delay node with ≥ 1 block of latency), side-chain edges into any device's side-chain input, **modulation edges** (LFO, envelope follower, shaper curve, MIDI, macro → any parameter), and utility nodes (split by band/M-S/L-R/transient, mixer, gain, delay).
- A graph that is a pure series/parallel structure (every split/mixer pair is well-nested) shows in both views. If an edit in node view breaks that, the rack is marked **graph-only**. Chain view then shows it as one collapsed "graph" block and asks before flattening (we never convert silently).
- Macros: each macro has a name, a 0–1 value, and a list of mappings `{param, min, max, curve}`. It also has stored **variations** (snapshots of all macro values) and randomise with per-macro excludes.
- Rack presets save the whole subtree. The goodizer (§7.6) is one.

#### Data model (CRDT-ready for R6, D14)
Everything is maps keyed by stable IDs (ULID). No arrays with positional meaning except fractional-index sort keys, so concurrent inserts merge.
```
Rack {
  id, kind: audio_fx|instrument|drum|midi_fx, name, color
  nodes:   Map<NodeId, Node>
  edges:   Map<EdgeId, Edge>
  macros:  Map<MacroId, Macro>          // ≤ 16, order by `sort: FracIndex`
  variations: Map<VarId, {name, values: Map<MacroId, f32>}>
  io:      { in: NodeId, out: NodeId, sidechain_in?: NodeId }
  view:    { mode: chain|node (per-user, presence, NOT synced), graph_only: bool (derived) }
}
Node {
  id, type: device|rack|split|mixer|gain|delay|mod_source|io
  device?: DeviceInstance               // for type=device
  rack?: RackId                         // nested
  chain?: { chain_id, sort: FracIndex } // chain-view placement hint
  pos: {x, y}                           // node-view placement (LWW register)
  bypass: bool, mute: bool, solo: bool
}
DeviceInstance { kind: builtin|vst3|au|clap|native3daw, uid, version,
                 params: Map<ParamId, ParamValue>, state_blob?: BlobRef }
ParamValue = f64 (normalised 0..1, LWW register) | enum index | bool
Edge  { id, from: {node, port}, to: {node, port}, kind: audio|sidechain|mod|midi,
        amount?: f32 (mod depth, bipolar), polarity? }
Chain { id, name, color, sort: FracIndex, selector_zone?: {lo, hi, fade_lo, fade_hi},
        volume, pan, mute, solo }      // a chain = split→…→mixer path, metadata on the split port
Macro { id, name, sort, value: f32, mappings: Map<MapId, {param: ParamRef, min, max, curve}> }
ParamRef = { node: NodeId, param: ParamId }   // stable across views and moves
```
Conflict rules (proposed to R6): parameter values and positions are LWW registers. During a gesture, a user's drag holds a **soft lock** (presence) so that others see it move rather than fight it. Deleting a node deletes its edges (a tombstone on the node hides dangling edges on merge). Two concurrent edges that create a cycle without a delay node are both kept but **flagged invalid**. The engine ignores the later one (by Lamport time) until someone resolves it.

#### Engine
- The rack compiles to a flat, topologically sorted processing list off the audio thread and swaps in lock-free (R3). Parallel chains sum in a mixer node with per-chain gain. Each chain gets PDC compensation for latency (the linear-phase EQ, look-ahead limiter).
- Modulation is evaluated per block, with **sample-accurate** segments where a source asks for it (shaper, envelope). It is applied in the normalised domain and clamped. Parameter smoothing: 5–20 ms one-pole per param, set per parameter by the device.
- Feedback edges need a delay node of ≥ 1 block (cycles are otherwise rejected at compile time).

#### UI
Chain view = Ableton-like device chain with a chain list and macro strip (R1 layout, our own art, D6). Node view = canvas with ports, pan and zoom, auto-layout on first flip. Mod edges are drawn as animated dashed wires whose phase shows the modulation value. The bypass state is the same widget in both views.

#### MCP (D13)
`rack.get(id)` → full graph JSON (same schema as above). `rack.add_node`, `rack.connect`, `rack.disconnect`, `rack.set_param`, `rack.map_macro`, `rack.set_view`, `rack.flatten`, `rack.save_preset`. Resource `3daw://rack/{id}` with change notifications.

#### Tests
Round-trip chain→node→chain is identity for series/parallel racks (property test, 10k random racks). Compile rejects cycles without a delay. Golden: the goodizer preset renders the same in chain and node view. CRDT: two replicas doing concurrent add/move/delete reach the same graph (with R6).

### §7 Built-in devices (D16)

All devices: Zig, no allocation or locks in `process`, f64 state where it matters, parameter list with normalised values plus display units. Each has its own **golden test** (reference render + analytic invariants, as in §4) and an MCP description of its parameters. Built-in art is ours (D6).

#### 7.1 Delay
- Modes: stereo (independent L/R), ping-pong, mid/side. Time is synced (1/64–8 bars, dotted and triplet) or free (1 ms–5 s).
- Feedback 0–110 % with a soft clip in the loop. Filter in the loop (HP + LP, SVF, resonant). Optional modulation (rate/depth, chorus-like). Optional "tape" mode: changing the time changes pitch (variable read speed) rather than causing a crossfade jump.
- Ducking (the delay's own input as side-chain, threshold/amount/release), freeze (infinite feedback, input muted), width, dry/wet with an equal-power option.
- Engine: fractional delay line, cubic interpolation, max 5 s per channel at 192 kHz, allocated at prepare.

#### 7.2 EQ + spectrogram
- **Bands:** up to 24. Types: bell, low/high shelf, low/high cut, notch, band-pass, tilt shelf, flat tilt, all-pass. Cut slopes 6–96 dB/oct plus brickwall (linear phase only). Shelf slopes 6–24 dB/oct. Frequency 10 Hz–30 kHz, gain ±30 dB, Q 0.025–40.
- **Placement per band:** stereo, left, right, mid, side.
- **Dynamic per band** (bell, shelves, tilt; any phase mode): range ±30 dB, threshold (with auto-threshold "learn"), attack, release, ratio, internal (band-shaped detector) or external side-chain, side-chain listen. A **spectral dynamics** option per band (STFT-domain ducking of only the resonant bins inside the band) is v2.
- **Phase modes:** *zero latency* (min-phase, analog-matched top octave); *natural phase* (min-phase plus short FIR phase correction toward the analog prototype, low latency); *linear phase* (single FIR of the whole curve, resolution low/medium/high/max = 2k/4k/8k/16k taps at 48 kHz, latency reported to PDC).
- **Auto-gain:** keeps the integrated BS.1770 loudness of output equal to input (slow, measured on the program, with a static fallback estimate from the curve for silent passages). Output gain ±36 dB, output pan, polarity.
- **Analyser:** pre/post/side-chain spectrum, range 60/90/120 dB, tilt 0–4.5 dB/oct (default 4.5), speed, freeze, peak hold. **Collision view**: where this EQ's spectrum masks another track's spectrum (that track picked from a list; needs a cross-track analysis tap).
- **Built-in spectrogram:** a toggle turns the analyser area into a scrolling spectrogram (time × frequency, log frequency axis, dB colour ramp from design tokens). Pre/post/difference. Click a hot spot to create a band there. The same view is available on audio clips in the timeline (R4 renders it).
- **EQ match:** capture a reference spectrum (track, file or clip region), fit up to N bands to the difference with a smoothing amount.
- **Extras:** solo band (band-pass audition), gain-Q interaction, sketch-to-bands, piano-key frequency readout, 2× oversampling option, and optional per-band saturation "character" (v2).
- **Engine:** static bands = TDF-II biquads (f64). Moving or dynamic bands = SVF/TPT. Coefficient changes are smoothed per sample or crossfaded. Linear-phase FIR is redesigned off the audio thread on edit and crossfaded in over 20 ms.

#### 7.3 Compressor + side-chain
- Feed-forward, log-domain gain computer (Giannoulis et al. 2012). Threshold, ratio 1:1–∞ and negative ratios (≤ −1 for "over-compression" effects), soft knee 0–24 dB, attack 0.01–500 ms, release 1–5000 ms plus **auto-release** (program-dependent dual time constant). Hold, look-ahead 0–20 ms (reported to PDC). Detector: peak, RMS (window), or blend. Stereo link 0–100 % and M/S mode.
- **Side-chain:** internal or external (any track/bus/rack edge), side-chain EQ (HP, LP, bell with listen), side-chain gain, **listen**. MIDI trigger option (gate from notes) for pumping.
- Character styles are different detector/release curves, not emulations of named hardware (D6). Upward expansion range. Parallel mix. Output with auto make-up (BS.1770 estimate). Displays gain-reduction meter and a scrolling waveform with GR overlay.
- A multiband variant (3–4 bands, Linkwitz-Riley crossovers, linear-phase crossover option) shares the core. The goodizer needs it.

#### 7.4 Pitch correction (D18)
- **v1 engine:** pYIN detection (frame 2048 at 48 kHz, hop 256; voiced probability + HMM-smoothed f0) → correction curve → Rubber Band realtime shifter (formant preserve on, "crisp" options per material). Both are GPL (AGPL-compatible) and vendored as source behind a C ABI shim. Rubber Band builds with KissFFT/vDSP, **never IPP**.
- **Controls:** key + scale (incl. chromatic and custom note mask), **retune speed** 0–400 ms (0 = hard-tune), humanise (slows retune on sustained notes), flex-tune (only correct when near the target), formant shift ±12 st, transpose, MIDI input (target notes from a MIDI track or live keyboard), vibrato add/remove, note bypass per scale degree. Reports its latency (≈ pYIN look-ahead + shifter) to PDC. A **low-latency tracking** mode (YIN only, no HMM) is for live input.
- **Graphical mode (lanes):** offline pYIN over the clip → editable note blobs on the timeline (pitch, drift, vibrato, formant per note), rendered by Rubber Band offline in its highest quality. This is the "beyond Live" piano-roll-style editing from §5.7.
- **v2:** our own Zig detector/shifter (PSOLA for monophonic, phase-vocoder fallback), tuned for the classic hard-tune step sound. Same parameters, so presets carry over. Golden tests compare v1 and v2 within a pitch-error tolerance (cents) rather than per sample.

#### 7.5 Shaper engine: lanes + device (D17)
- **One curve type** (experiment `curve.zig`): looping breakpoints `{x beats, y 0..1, tension}`, segment shapes (curve via tension, hold/step, sine, triangle, saw, plus random/S&H generator segments). Loop length 1/64 bar–16 bars, or free in ms. Grid snap, swing, per-curve phase offset, and **smoothing/declick** (0–20 ms, plus lookahead pre-smoothing for steps).
- **Targets (modules):** volume (linear/dB scale), pan (constant power), width (M/S), **filter** (SVF LP/HP/BP/notch/peak, curve drives cutoff on a log scale, resonance), **time-remap** (read position within a window), drive (wave-shaping amount), crush (bit/rate), noise (gated noise layer), pitch (via the pitch engine), and *any device parameter* (the curve becomes a mod source in the rack graph).
- **Bands:** each module can run on low/mid/high bands (Linkwitz-Riley split) or on M/S. This matches the ShaperBox-class feature level, not its look.
- **Triggering:** free-running (transport sync), retrigger on MIDI note, on audio transients (side-chain), or by **pattern slots**: 12+ stored curves per module, switched live by MIDI notes or automation. This is the Gross Beat-class performance model (D6: own UI).
- **Time-remap rules:** the device runs live, so the read position must be ≤ "now" (clamped; experiment-verified). Window up to 4 bars, with a ring buffer allocated at prepare. Reverse/scratch needs the window to fill first. Jumps crossfade over 1–5 ms; cubic interpolation. *Lanes* render from the clip source on disk, so any curve is allowed (reverse, look-ahead stutter), and there is optional pitch-preserving remap via Rubber Band offline.
- **As a timeline lane:** a shaper lane attaches to a clip (moves with it) or a track (follows the arrangement). It is drawn and edited like automation (same pen tools as §5.8), shows the loop as repeated ghosts, and can be "unrolled" into ordinary automation. Internally a lane = a shaper device instance pinned to the track/clip, clocked by the clip or track beat position.
- **Data model:** `ShaperCurve {id, length_beats | length_ms, points: Map<PtId, {x, y, tension, shape}>, smoothing, phase}` (points are a map; ordering comes from x, so concurrent point inserts merge cleanly). `ShaperModule {target, curves: Map<SlotId, ShaperCurveId>, active_slot, mix, band}`.
- **Golden:** volume + pan + time-remap is bit-exact against the reference (§4). Filter and pattern switching are next.

#### 7.6 Sound-goodizer (D19)
- A **rack preset** built only from our devices: input gain → 3-band multiband compressor (crossovers 120 Hz / 2.5 kHz, ratios 2–4:1, auto-release) → soft saturation (tanh-ish waveshaper, 2× oversampled, mix) → tilt/air shelf → true-peak limiter (−1 dBTP ceiling, 1.5 ms look-ahead) → auto-gain to input loudness.
- **One macro "Amount" 0–100 %** maps to: multiband thresholds (−0 → −24 dB), saturation drive/mix, air shelf +0 → +3 dB, limiter input +0 → +8 dB, all via curves tuned so that 0 % is transparent (null test < −90 dBFS) and 100 % is loud and dense. A small "Mode" selector (A/B/C = different crossover/ratio sets) is the only other control. Auto-gain is on by default so "louder" never wins an A/B on its own.
- Users can open it into the normal rack (chain or node view, D12) and edit anything. It is then a normal rack.
- **Tests:** 0 % null test; 100 % true-peak never above the ceiling on the golden input; monotonic loudness increase over macro sweep (before auto-gain).

## 6. Open questions / new decisions needed

1. **Compressor ratios below 1 (upward expansion) and negative ratios.** Include them in v1? Recommendation: yes. They are cheap and share the gain computer.
2. **Rubber Band commercial licence.** Not needed under AGPL. But **Mac App Store distribution is not possible with GPL code** (per the Rubber Band README). Flag for whoever decides distribution channels. This applies to all of 3DAW anyway (AGPL).
3. **pYIN licence version** (GPL-2+ vs GPL-3 wording differs between copies). Both are fine for AGPL-3. Verify `COPYING` at vendoring time.
4. **Graph-only racks in Ableton `.als` export (R10).** Live cannot represent arbitrary graphs. Proposal: export the series/parallel projection plus a warning, and keep the full graph in our native file.
5. **Per-user view mode.** Proposed: chain/node view is presence-only (not synced), so two collaborators can each see their own view. R6 to confirm.
6. **Spectral dynamics and EQ "character" saturation.** v1 or v2? Recommendation: v2. Ship the dynamic EQ first.
7. **M1 (D21) built-in FX device choice.** Recommend **the EQ (zero-latency mode)**: it is proven here, has no latency or PDC dependency, and its spectrogram exercises the R4 renderer.
