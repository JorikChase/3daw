# R29: Stand-ins for missing premium plug-ins (phase 1: research and design)

Status: research and design only. Nothing was built, downloaded or installed. The sets were only
read. Sources: the private plug-in check (`docs/plugcheck.md`), a read-only scan of Live's
`ParameterList` and automation XML in the same sets (aggregate counts only, no set or song names),
vendors' public pages, and web research from December 2026.

Binding decisions: D4 (3DAW is AGPL-3.0-or-later), D6 (clean-room; feature sets, not clones), D16,
D61 (EQ and reverb modelled on Pro-Q 3 / Pro-R 2 / Kirchhoff-EQ, close visual match), D62/D63
(ShaperBox-class modules on the node shaper), D67, D100/D130 (kept Live devices, frozen plug-ins),
D139 (open-source code under the GPL, with credit), D155 (track Width), D176 (resonance colouring).

## 0. The headline finding

Live only stores a plug-in's parameters by name and value when there are few enough of them for Live
to list automatically (Live lists them all if the plug-in has at most about 64), or when the user
clicked **Configure** or automated a knob. The big plug-ins have hundreds of parameters, so their
sound is stored **only** in the plug-in's opaque state blob.

| Read-only scan of 228 sets with plug-ins (1,675 uses, 0 sets changed by reading) | Uses | Share |
|---|---:|---:|
| **Full** parameter set stored in Live's XML (Wider, the Ozone *module* plug-ins, soothe2, Graillon 2 and a few others) | 252 | 15 % |
| **Partial**: only the knobs Jorik automated or configured (ShaperBox 3, Pro-Q 3, Pro-R 2, Kirchhoff-EQ, Saturn 2, Surge XT) | 56 | 3 % |
| **None**: the sound is only in the opaque blob (all Pro-Q / Pro-R / Pro-MB / Kirchhoff / Ozone-suite uses except the above, most ShaperBox uses, every Serum 2 use) | 1,367 | 82 % |
| Uses with at least one automation envelope on a plug-in parameter | 80 | 5 % |
| Automation envelopes that target plug-in parameters | 206 | |

So "sit perfectly on the endpoints" from Live's XML alone works for about **one use in six**.
Automation carries over for every automated knob, because Live always lists an automated
parameter. For the other 82 %, a stand-in can only start from a sensible default. Section 4.4
proposes a **one-time harvest** that closes that gap without decoding anything: when the real
plug-in is available once (reinstalled, a trial, or another Mac), 3DAW loads each saved state into it
and reads every parameter back through the plug-in's own public parameter API.

## 1. What each premium plug-in does in Jorik's sets

Counts are uses (devices) and sets (for two versions, set counts are added, so a set with both counts twice); "where" is the track kind; "exposed" is what Live stored.

| # | Plug-in | Uses / sets | Where | Exposed in Live's XML | What it does in the workflow |
|---|---|---|---|---|---|
| 1 | ShaperBox 3 | 617 / 176 (84 off) | audio 525, group 66, MIDI 26 | 39 uses; up to 105 params. Mostly the per-shaper **Mix** knobs: Liquid, Time, Pan, Pitch, Crush, Width. 34 uses automate them (149 envelopes) | Tempo-synced shapers on single tracks: Time (stutter, tape-stop), Liquid (filter/phaser movement), Pan, Pitch, Crush, Width, Volume. Mix is ridden by automation to switch effects in and out in sections. |
| 2 | Pro-Q 3 (+ Pro-Q 2: 7, Pro-Q 4: 3) | 211 / 74 | audio 147, group 39, MIDI 24, main 1 | 3 uses (Band 2/7 Frequency, automated) | The corrective and tonal EQ on almost every channel. |
| 3 | Ozone 11 / 12 (full suite) | 87 + 40 / 70 + 37 | **Main: 110 of 127** | none | The mastering chain on Main: EQ, dynamics, imager, maximizer, and Ozone 11/12's Clarity and Stabilizer. |
| 4 | Pro-R 2 | 176 / 67 | audio 150, group 14, MIDI 12 | 6 uses (Space, Mix; 2 automated) | Insert reverb per track; Space and Mix are the knobs he moves. |
| 5 | Kirchhoff-EQ | 96 / 48 | audio 60, group 34 | 2 uses (Band 1 Freq/Gain/Q/Slope) | The second channel EQ, especially on groups. |
| 6 | Polyverse Wider | 85 / 40 | audio 45, group 35 | **all 85**: Amount, LowBypass, Power, Mono; 35 automate Amount | Mono-compatible stereo widening, often ridden. |
| 7 | Ozone Vintage Limiter (11 + 12) | 67 / 46 | groups and audio, main 3 | **all**: Threshold, Ceiling, Link, Character, Tube Type (12), I/O gain | Coloured bus limiting / loudness on groups. |
| 8 | Pro-MB | 60 / 22 | audio 59 | none | Multiband dynamics on single tracks (taming bands). |
| 9 | Ozone Clarity (11 + 12) | 64 / 39 | audio 41, group 10 | **all**: Amount, Tilt, Attack, Release (Main and Aux) | Spectral "clarity" (adaptive spectral flattening) on tracks. |
| 10 | Saturn 2 (+ Saturn 1: 2) | 15 / 12 | audio 12 | 5 uses (Band 1 Mix, Band 2 Level) | Multiband saturation. |
| 11 | Serum 2 | 36 / 11 | MIDI 36 | none | Wavetable synth patches. |
| 12 | Surge XT | 19 / 9 | MIDI | 1 use, 10 automated params | Synth. Free and GPL-3: just reinstall it. |
| 13 | Ozone module plug-ins (Dynamics 19, Dynamic EQ 4, Imager 3, Spectral Shaper 3, Exciter 3, Master Rebalance 2, Maximizer 1, Stabilizer 1, Vintage Compressor 1, Vintage Tape 1, Equalizer 1) | 39 | mixed | full for the ≤ 64-parameter modules (Imager, Maximizer, Spectral Shaper, Exciter, Rebalance, Stabilizer, Vintage Comp/Tape); none for Dynamics, Dynamic EQ, Equalizer | Single Ozone modules used as inserts. |
| 14 | Others | Auto-Tune Vocal EQ 16, Graillon 2 9 (full), Splice Sounds 8, One 4 (full), Volcano 3 3, Timeless 3 3, Cymatics Deja Vu 2 (full), soothe2 1 (full, 51 params), Melodyne 1 | | | EQ, pitch, sampler instrument, filter, delay, lo-fi, resonance suppression. |

## 2. Best free and open-source stand-ins today

Licence column: what matters is whether code can come into 3DAW (AGPL-3.0-or-later, D4).
GPL-3, AGPL-3, LGPL-3, GPL-2-**or-later**, MIT, BSD and ISC code can, with credit (D139 precedent).
GPL-2-only and proprietary freeware cannot. Items marked *(verify)* were not confirmed from the
project's own LICENSE file during this research and must be checked before any code is used.

| Premium | Best free stand-in | Licence | Formats | Maintenance / quality evidence | Code usable natively? |
|---|---|---|---|---|---|
| Pro-Q 3 / 2 / 4, Kirchhoff-EQ, Auto-Tune Vocal EQ, Ozone EQ | **ZL Equalizer 2** (ZL Audio) | **AGPL-3** (the developer's own page; older mirrors say GPL-3) | VST3, AU, LV2; macOS/Win/Linux | Active (1.1.0 release in 2026), dynamic EQ, Pro-Q-class feature set, well reviewed (KVR, BPB) | Yes (AGPL = our licence). Not needed: 3DAW's D61 EQ already covers it. Useful as a listening reference for dynamic bands. |
| | runner-up: LSP Parametric / Graphic EQ | LGPL-3 | CLAP, VST3, LV2; macOS UI still maturing | Active (1.2.3x, 2026) | Yes |
| | free, not open: TDR Nova | proprietary freeware | | | No |
| Pro-R 2 | **Dragonfly Reverb** (Hall/Room/Plate/Early) | GPL-3+ | VST3, LV2, CLAP; macOS | Mature; Freeverb3-derived algorithms; strong user reviews | Yes. Not needed: native D61 reverb covers it. |
| | runner-up: Cloud Seed (large ambient) | MIT | VST, some ports | Engine stable; macOS builds sparse | Yes |
| | free, not open: Valhalla Supermassive, TAL-Reverb-4 | proprietary freeware | | | No |
| Pro-MB, Ozone Dynamics / Dynamic EQ | **LSP Multiband Compressor / Dynamics Processor** | LGPL-3 | CLAP, VST3, LV2 | Active; up to 8 bands, sidechain, linear/min phase | Yes |
| | runner-up: ZL Equalizer 2's dynamic bands (dynamic-EQ use of Pro-MB) | AGPL-3 | | | Yes |
| ShaperBox 3 | **tiagolr GATE-12 / TIME-12 / FILT-R / REEV-R** | open source, GPL-3 reported *(verify)* | VST3, AU, LV2; macOS native | New (2025), small developer; reviews say less polished than ShaperBox | Probably; but 3DAW's own D62/D63 shaper is further along. No free tool covers ShaperBox's multi-shaper-in-one with per-band Liquid/Pitch/Crush. |
| Ozone (full suite) / Maximizer | **master_me** (automatic mastering chain) | GPL-3 | VST3, CLAP, LV2; macOS | Active; designed for streaming/live, not creative mastering | Yes (parts: its leveler and limiter) |
| | limiter alone: LSP Limiter; x42-dpl | LGPL-3; GPL-2+ | | Mature | Yes |
| | free, not open: LoudMax, Limiter No6, W1 | proprietary freeware | | | No |
| Ozone Vintage Limiter | Airwindows (e.g. ADClip / ClipOnly2 / Console-style saturation) + LSP Limiter | MIT; LGPL-3 | VST/AU (Airwindows Consolidated) | Huge, active catalogue; very small, readable DSP | Yes |
| Ozone Clarity / Spectral Shaper, soothe2 | **Spectral Compressor** (Robbert van der Helm, nih-plug) | plug-in GPL-3 *(verify)*; framework ISC | VST3, CLAP; macOS | Reviewed as "a free alternative to soothe2/Gullfoss" (BPB 2024); framework in maintenance mode | Yes, algorithm ideas (Rust, so a port, not a copy) |
| Saturn 2, Volcano 3 | **Airwindows** saturators + **ChowTape**; for filters, Surge XT's effects | MIT; ChowTape BSD/GPL *(verify)*; GPL-3 | VST3, AU, CLAP | Mature, widely used | Yes |
| Polyverse Wider | Wider itself **is freeware** (proprietary) | proprietary freeware | VST2/3, AU | Stable | No, but the principle is public (see §3) |
| Serum 2 | **Vital** (open-source edition); forks Audial Synth (Dec 2026), Quasar | GPL-3 (do not use the name "Vital" for builds) | VST3, AU, CLAP | Vital stable; open source lags the commercial build; forks young | Possible but a large import; Serum presets cannot be translated anyway (opaque) |
| | **Surge XT** | GPL-3 | VST3, AU, CLAP | Very active (1.3.x) | Yes; already in his sets |
| Timeless 3 | ChowMatrix / Valhalla Freq Echo | BSD *(verify)* / freeware | | | Native delay covers basics |
| Graillon 2, Auto-Tune, Melodyne | Graillon 2 Free Edition (Auburn Sounds) | proprietary freeware | | | No; native Tune covers basics |
| Splice Sounds, One, Cymatics Deja Vu | no stand-in | | | | Render to audio / freeze (D130) |

## 3. Native 3DAW mapping

"Fit" is how close the native device gets to the basic workflow once it has the plug-in's settings.
Without settings (82 % of uses, §0) every stand-in starts from its default, and the fit is
the device's capability, not a reproduction.

| Premium | 3DAW device | Exists? | Fit | Gap to close |
|---|---|---|---|---|
| Pro-Q 3 / 2 / 4 | EQ v2 (D61, `dsp/eq.zig`) | yes | high | Dynamic bands and M/S per band, if not done yet; band-shape table that names Pro-Q's shapes (Bell, Low/High Shelf, Low/High Cut, Notch, Band Pass, Tilt Shelf, Flat Tilt) from the public manual. |
| Kirchhoff-EQ | EQ v2 (D61 principles) | yes | high | Same as above; Kirchhoff's slope list for cut bands. |
| Auto-Tune Vocal EQ, Ozone Equalizer | EQ v2 | yes | medium–high | none for basics |
| Pro-R 2 | Reverb (D61, `dsp/reverb.zig`) | yes | high | Map Space, Distance, Brightness, Character, Decay Rate, Mix, Stereo Width (Pro-R 2's public control names). |
| Polyverse Wider | **new "Wider" mode of track Width** (D155) or a Width device | partly | high | Track Width is M/S gain (0–200 %), which is not mono-safe above 100 %. Wider's published principle is widening that sums back to the original in mono: L = M + k·H(M), R = M − k·H(M), with H a decorrelating filter, so L + R = 2M exactly. Add that mode plus Low Bypass and Mono. Small. |
| Ozone Vintage Limiter / Maximizer | Limiter (`dsp/dyn.zig`) + Saturator | yes | medium | A "character" control (release shape / soft-knee colour) and an optional tube-style pre-stage; true-peak ceiling. |
| Pro-MB, Ozone Dynamics | Multiband (`dsp/xover.zig`, 3 bands) | partly | medium | Pro-MB allows any number of bands at any frequency, with expansion, range and per-band sidechain. Needs a 2–6-band dynamic version, and dynamic-EQ-style bands. |
| Ozone suite on Main | **Mastering chain preset** (EQ → Multiband → Imager → Clarity → Limiter) | partly | medium | Clarity and a multiband imager are missing (§5). |
| Ozone Clarity, Spectral Shaper, soothe2 | **new spectral device** "Resonance" (§5) | no | — | Build. Shares D176's resonance detector. |
| Ozone Imager | **new multiband Width** (Width per crossover band + stereoizer) | no | — | Small once Wider mode exists (xover + Width per band). |
| ShaperBox 3 | Shaper (D17/D62/D63, `dsp/shaper.zig`: volume, pan, filter, time, width, drive, crush, liquid, pitch, noise) | yes | medium | Per-band (low/mid/high) shaping with crossovers, per-shaper Mix (his most automated knobs), envelope-follower mode, and Time's tape-stop/stutter fidelity. The Mix mapping alone carries 149 envelopes. |
| Saturn 2 | Saturator (`dsp/sat.zig`, 4× OS) + multiband | partly | medium | Multiband saturation (Saturator per xover band) and more curve models. |
| Volcano 3 | Shaper filter / EQ | partly | low–medium | Multimode filter device with envelope/LFO modulation. |
| Timeless 3 | Delay (`dsp/delay.zig`) | yes | medium | Filter and modulation in the feedback loop exist; no tape-style mod. |
| Graillon 2, Auto-Tune Artist | Tune (`dsp/tune.zig`) | yes | medium | Graillon's pitch-tracking-bitcrush is out of scope. |
| Serum 2, Surge XT | none native; **host Surge XT** (free, GPL-3) | n/a | — | Reinstall Surge XT; Serum 2 patches need the real Serum or a freeze. |
| Splice Sounds, One, Deja Vu | freeze / render (D130) | n/a | — | — |

## 4. Data carry-over: the `.als` swap layer

### 4.1 What we have already

`src/io/als_plugins.zig` already reads every plug-in's `ParameterList` (`DevX.Param`: Live's
`ParameterId`, name, automation target), keeps the device's raw XML (`DevX.raw`, D100/D130 kept
devices) and writes it back on export. The swap layer builds on this and adds no new XML parsing.

### 4.2 Model

A missing plug-in becomes a **stand-in device** in the same chain slot:

```
Device { kind = <native kind>, stand_in = StandIn {
    original_xml: blob ref   // the untouched Live device element, opaque state included (D130 kept device)
    profile:      ProfileId  // e.g. "fabfilter.proq3", chosen by the VST3 class id / AU code / VST2 id
    bound:        [param_count]?u32  // native param ← Live ParameterId, for values and envelopes
    harvested:    ?blob ref  // §4.4 sidecar, if one exists
    mode:         .stand_in | .original   // which one plays
}}
```

- **Import.** If the plug-in is installed, nothing changes (D130 path). If it is missing and a profile
  exists, build the native device, apply the profile's value map to every stored `ParameterList`
  value (`Manual`) and to the harvest sidecar if one exists, and rebind every automation envelope whose
  `PointeeId` is one of the plug-in's `AutomationTarget`s to the mapped native parameter, converting
  values through the same map. Unmapped envelopes stay attached to the stand-in as **dormant lanes**,
  shown greyed, so they are not lost.
- **Playback.** The native device plays. The device header shows "Stand-in for Pro-Q 3", the
  fidelity grade (full / partial / default) and a "Swap back" button that lights up once the real
  plug-in is found by a scan.
- **Swap back.** Re-instantiate the original from `original_xml` (its state is byte-identical),
  rebind the envelopes to the original ids, and keep the stand-in's edits as a separate undo step,
  so nothing is lost either way.
- **Export `.als`.** Always write `original_xml` back, with envelopes re-pointed at the original's
  `AutomationTarget` ids, so Live opens the set exactly as before. Edits made to the stand-in are
  written back only for parameters that Live stores by value (the bound ones): their `Manual` values
  and envelopes are updated through the inverse map. The opaque state is never touched, so an edit
  to a parameter that exists only inside it cannot go back to Live; the stand-in warns for those
  edits ("this change lives in 3DAW only").
- **Undo / collab.** The swap is one op on the device (`mode`), so it undoes and syncs like any param
  change (R27 op model).

### 4.3 Profiles (the mapping tables)

One small data file per plug-in (`src/io/standins/<vendor>.<plugin>.zon`), written by hand from the
**vendor's public manual** and from the parameter **names** Live stores, never from the state chunk:

```
.{ .ids = .{ "VST3 72C4DB71…", "AU aumf:FQ3p:FabF" },
   .device = .eq,
   .params = .{
     .{ .live = "Band {n} Frequency", .to = "band[{n}].freq", .map = .{ .log = .{ 10, 30000 } } },
     .{ .live = "Band {n} Gain",      .to = "band[{n}].gain", .map = .{ .lin = .{ -30, 30 } } },
     .{ .live = "Band {n} Shape",     .to = "band[{n}].shape", .map = .{ .enum_ = .{ "bell", "low_shelf", … } } },
   } }
```

Normalised 0–1 values are converted to real units by the curve the vendor documents (range and
skew); where the manual does not give the skew, the profile is calibrated later by the harvest
(§4.4) reading `getParamNormalized` and the display string side by side. Calibration data is
measured against the plug-in's public API, not taken from the binary.

### 4.4 The harvest (to cover the other 82 %)

The clean-room limit forbids decoding the state chunk ourselves. The plug-in itself may decode it:
loading a saved state into the real plug-in and asking it for its parameters through the standard
host API (VST3 `IEditController::getParamNormalized` + `getParamStringByValue`, AU parameter tree)
is exactly what every host does when it shows a plug-in's knobs. Nothing is reverse-engineered.

Plan: `zig build plugharvest`, run only where the plug-in is installed (a reinstall, a vendor trial,
or another Mac), offline and silent:

1. For each backed-up device in `~/Documents/3DAW plugin check/state-backup/` (already 1,675 states,
   475 MB), instantiate the plug-in through 3DAW's host (R5 JUCE shim), restore the state, and read
   every parameter's id, name, normalised value and display string.
2. Write one sidecar per device next to the backup (private, outside the repo). No audio, no editor
   window, no network.
3. On `.als` import, the swap layer finds the sidecar by set + track + position and applies it like
   stored `ParameterList` values. Fidelity goes from "default" to "full" for everything the profile
   maps.

**Needs Jorik's OK** (recommendation 2): whether a trial install for the harvest is acceptable under
each vendor's trial terms, and whether an older Mac with the plug-ins still exists.

### 4.5 Coverage per plug-in (from Live's XML alone, before any harvest)

| Plug-in | Uses | Full | Partial | Default only | Automated uses (envelopes) |
|---|---:|---:|---:|---:|---|
| ShaperBox 3 | 617 | 0 | 39 | 578 | 34 (149) |
| Pro-Q 3 | 211 | 0 | 3 | 208 | 3 (3) |
| Pro-R 2 | 176 | 0 | 6 | 170 | 2 (4) |
| Kirchhoff-EQ | 96 | 0 | 2 | 94 | 2 (2) |
| Polyverse Wider | 85 | **85** | 0 | 0 | 35 (35) |
| Ozone 11 + 12 suite | 127 | 0 | 0 | 127 | 0 |
| Ozone Vintage Limiter 11 + 12 | 67 | **67** | 0 | 0 | 0 |
| Ozone Clarity 11 + 12 | 64 | **64** | 0 | 0 | 0 |
| Pro-MB | 60 | 0 | 0 | 60 | 0 |
| Serum 2 | 36 | 0 | 0 | 36 | 0 |
| Saturn 2 / 1 | 17 | 0 | 5 | 12 | 2 (2) |
| Other Ozone modules | 39 | 15 | 0 | 24 | 0 |
| Surge XT | 19 | 0 | 1 | 18 | 1 (10) |
| Rest | 61 | 21 | 0 | 40 | 1 (1) |
| **Total** | **1,675** | **252** | **56** | **1,367** | **80 (206)** |

What is reproducible "roughly" today: Wider (all 85 uses: four parameters, all stored), both
Vintage Limiters and Clarity (131 uses, every control stored), the small Ozone modules, and every
automation move on ShaperBox's Mix knobs. Pro-Q, Pro-R, Kirchhoff, Pro-MB, the Ozone suite and
Serum need the harvest, or they start from defaults.

## 5. What to build ourselves

Ordered by sets helped per effort. "Days" are focused session-days.

| P | Build | Covers | Effort | How it is tested against the original |
|---|---|---|---|---|
| 1 | **Swap layer + profiles for Wider, Vintage Limiter, Clarity, ShaperBox Mix, Pro-Q/Pro-R/Kirchhoff names** (§4) | 1,675 uses keep their slot, state and automation; 252 sound right at once | 4–5 | Round-trip test: import → export gives byte-identical device XML and envelopes (no Live needed). |
| 2 | **Wider mode for Width** (mono-sum-exact decorrelated widening, Low Bypass, Mono) | 85 uses, 40 sets | 1 | Unit test: L+R equals 2M to −120 dB. Later: null against Wider at the stored settings in mono; listening A/B in stereo. |
| 3 | **ShaperBox-class gaps in the shaper** (D62/D63): 3-band split per shaper, per-shaper Mix, envelope-follower input, Time tape-stop/stutter polish | 617 uses, 176 sets | 6–8 | Listening A/B on his own loops once ShaperBox is reinstalled; no null (time-variant effect). |
| 4 | **Resonance device** ("Resonance"): STFT, smoothed spectral envelope, per-bin dynamic cut above the envelope (Depth, Sharpness, Selectivity, Attack, Release, Tilt), M/S; also runs as Clarity-style tilt flattening. Shares the D176 detector. Ideas from Spectral Compressor (GPL-3) may be ported with credit. | Clarity 64, Spectral Shaper 3, soothe2 1; a mastering-chain piece | 5–7 | Listening tests; level-matched null at matched settings when soothe2/Ozone is back (expect only a partial null: adaptive). |
| 5 | **Multiband dynamics v2**: 2–6 free bands, compress/expand, range, per-band sidechain, dynamic-EQ bands; multiband Saturator and multiband Width reuse the split | Pro-MB 60, Saturn 17, Ozone Dynamics/Imager 25 | 5 | Static-gain nulls with dynamics off (crossover must sum flat); listening A/B. |
| 6 | **Mastering chain preset** (EQ → Multiband → Imager → Resonance/Clarity → Limiter with character + true-peak) for Main | Ozone 127 uses on Main | 2 after 4–5 | Loudness and true-peak meter match (D79) at the same LUFS; listening A/B. |
| 7 | **Profiles from the harvest** for Pro-Q 3, Pro-R 2, Kirchhoff, Pro-MB, Ozone | turns 1,367 "default" uses into "full" | 1 + 0.5 per plug-in | Harvest a state, apply it to the native device, null the static EQ curves (an EQ at equal settings should null to −60 dB or better); for the reverb, match RT60 and spectrum, not a null. |

Not worth building: a Serum 2 replacement (host Surge XT or Vital instead; freeze Serum parts while
it is missing) and Graillon/Melodyne/Splice/One/Deja Vu (freeze, D130).

## 6. Downloads that would need Jorik's approval (none done)

Sizes are approximate; read the exact size off the release page before downloading.

| What | Source | Licence | ≈ Size | Why |
|---|---|---|---|---|
| Surge XT 1.3.x (macOS installer) | github.com/surge-synthesizer/releases-xt | GPL-3 | ~ 100 MB | Fixes 19 uses in 9 sets at once; free. |
| Polyverse Wider | polyversemusic.com | freeware | ~ 30 MB | Fixes 85 uses until the native Wider mode exists; the original for A/B. |
| ZL Equalizer 2 | github.com/ZL-Audio/ZLEqualizer | AGPL-3 | ~ 30 MB | Reference for dynamic-EQ behaviour. |
| Dragonfly Reverb | github.com/michaelwillis/dragonfly-reverb | GPL-3 | ~ 20 MB | Reverb reference / interim stand-in. |
| LSP Plugins (VST3/CLAP, macOS) | github.com/lsp-plugins/lsp-plugins | LGPL-3 | ~ 60 MB | Multiband and limiter reference. |
| Spectral Compressor | github.com/robbert-vdh/nih-plug (releases) | GPL-3 *(verify)* | ~ 10 MB | Reference for the Resonance device. |
| tiagolr GATE-12 / TIME-12 | github.com/tiagolr | *(verify)* | ~ 10 MB each | Reference for shaper behaviour. |
| Vendor trials for the harvest (FabFilter, iZotope, Cableguys) | vendors' sites | proprietary trial | 50–1,000 MB | Only if Jorik approves §4.4. |

## 7. Recommendations (top 5, in order)

1. **Build the swap layer on top of the D130 kept-device path, with profiles for the fully stored
   plug-ins first** (Wider, Vintage Limiter, Clarity) and the ShaperBox Mix envelopes. Every missing
   plug-in keeps its slot, state and automation and exports back to Live untouched; 252 uses sound
   right immediately. (≈ 5 days)
2. **Decide on the harvest** (§4.4): if a trial install or an old Mac is acceptable, `plugharvest` turns
   the 82 % "default only" uses into full settings through the plug-ins' own public API, without
   decoding anything. This is the only clean-room way to reach "sit perfectly on the endpoints" for
   Pro-Q, Pro-R, Kirchhoff, Pro-MB and Ozone. Needs Jorik's call.
3. **Add a mono-exact Wider mode to D155's Width** (1 day): 85 uses, 40 sets, fully stored settings.
4. **Close the ShaperBox gaps in the native shaper** (per-band shaping, per-shaper Mix,
   envelope follower): the single biggest plug-in, 176 sets.
5. **Build the Resonance device and multiband dynamics v2, then a mastering-chain preset** for
   Ozone on Main. In the meantime, reinstall Surge XT (free, GPL-3) and Polyverse Wider (free) with
   Jorik's OK: together 104 uses fixed for nothing.
