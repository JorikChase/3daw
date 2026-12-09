# 3DAW devices as plugins (VST3 / AU / CLAP)

Decision D71: our native devices also ship as VST3/AU, built through a CLAP wrapper, so a
project handed back to Live or FL keeps them editable and sounding the same. This page covers
what is built, how it maps to 3DAW, how to build and validate it, and what is still open.
Code: [`src/fxplug/`](../../src/fxplug/).

## Status (2026-12-09)

| | |
|---|---|
| Devices | 17. **Effects (14):** EQ, Reverb, Shaper, Compressor, the analysis devices Scope, Correlation, Spectrum, Loudness, Width, plus Delay, Saturator, Limiter, Multiband and **Tune** (Mix latency 210 ms reported for PDC, D92). **Instruments (3):** **Sampler, Drum Rack** (16 extra outputs), **Specimen** (§5b). |
| Formats | `.clap`, `.vst3`, `.component` (AUv2) for every device. arm64, macOS 13+, ad-hoc signed |
| DSP | The engine's own code. Plugin output nulls against the 3DAW engine rendering the same device (≤ −120 dBFS, A8). |
| Params / automation / presets | Param ids = 3DAW param addresses. Automation values = 3DAW's normalised values. Effect presets are the same `3daw-device` JSON a project stores; instrument presets are the `3daw-instrument` JSON 3DAW saves as a user preset (samples referenced, never embedded). Both work in both directions. |
| Editor | **Generic for now**: no plugin GUI, so each host shows its own parameter UI. The path to our real UI is in §7. |
| Validation | `zig build test-fxplug`: 13/13 pass, incl. the instruments nulling against the 3DAW engine with the same notes. **Steinberg VST3 validator: 17 × 537/537 (extensive mode)**. Round trip of the shipped bundles through 3DAW's own host: all 17 devices load in all three formats, and VST3 and AU are bit-identical to CLAP. **auval and pluginval have not run yet** (§8). |
| Live | Static checks done (§9). Loading them in Live happens with Jorik (D74). |

## 1. Architecture

```
src/dsp + src/engine (graph.fx, graph.eq2, dsp.shaper)     ← the same DSP 3DAW runs
        │
src/fxplug/plugin.zig   Fx(kind): one CLAP plugin per device (Zig, no C++)
src/fxplug/params.zig   param table: CLAP id/value ↔ core.Device fields
src/fxplug/entry.zig    zig build fxplug → zig-out/fxplug/libtdaw_fx_<kind>.a
        │                (exports tdaw_fx_init / _deinit / _get_factory)
src/fxplug/CMakeLists.txt + entry.cpp
        │   clap-wrapper make_clapfirst_plugins (free-audio, MIT)
        ▼
build/bundles/3DAW <Device>.clap / .vst3 / .component
```

- **One binary per device.** That gives one AU component and one VST3 class per bundle, which
  is the most predictable layout for hosts (Live lists AUs per component).
- **The DSP is not re-implemented.** The plugin calls the same code the renderer calls:
  - `graph.fx.process` with an `FxBox`, for every `core.fx` kind (compressor, reverb, delay,
    saturator, limiter, multiband, tune, the five analysis taps);
  - `graph.eq2.EqBox.run` with the renderer's glide/crossfade lengths, for the EQ;
  - `dsp.shaper.Shaper.processAtSample` for the device's first module and each hosted module
    (D62), for the shaper.

  It works in chunks of at most 32 samples (`automation.grid`), and parameter events apply at
  chunk starts, as in the renderer. The DSP is block-split invariant, so any host block size
  gives the same audio.
- **Threads follow the CLAP rules.**
  - The audio thread owns a working `core.Device`.
  - The main thread sees param values through an atomic mirror.
  - A loaded state is handed to the audio thread lock-free (`load_buf` + flag).
  - `process()` never allocates.
  - EQ linear phase: kernels are designed on the main thread (`on_main_thread`), swapped in
    atomically, and the old one is freed back on the main thread.
- **Why CLAP first:** D41 already made CLAP the native plugin ABI, and D71 says "via a CLAP
  wrapper". JUCE (D8) stays our *hosting* layer. Building plugins with JUCE would mean a C++
  `AudioProcessor` per device and a second parameter model.

## 2. Identity

| Device | CLAP id | AU (type / subtype / manufacturer) | VST3 class id (derived by clap-wrapper from the CLAP id, stable) |
|---|---|---|---|
| 3DAW EQ | `org.3daw.eq` | `aufx tEQ2 TDaw` | `94DADA19437D56EF874A47E496A81C4D` |
| 3DAW Shaper | `org.3daw.shaper` | `aufx tShp TDaw` | `4F0D2872ADAE535B9473DC24AEFCECE3` |
| 3DAW Compressor | `org.3daw.compressor` | `aufx tCmp TDaw` | `727C3E02836555B8BD3D4DE13EE610BA` |
| 3DAW Delay | `org.3daw.delay` | `aufx tDly TDaw` | `8F378C3D3DF15552B0D251BF4C29F81A` |
| 3DAW Saturator | `org.3daw.saturator` | `aufx tSat TDaw` | `05B2A37AE1745826AAD73F036254DD02` |
| 3DAW Limiter | `org.3daw.limiter` | `aufx tLim TDaw` | `3C4841FA976C523ABC66FFAD6326EF92` |
| 3DAW Multiband | `org.3daw.multiband` | `aufx tMbc TDaw` | `DB5D054C8A6354A6A60C05C602934002` |
| 3DAW Tune | `org.3daw.tune` | `aufx tTun TDaw` | `A1B7BC1C4D4F5346B6EA676B7B399175` |
| 3DAW Reverb | `org.3daw.reverb` | `aufx tRvb TDaw` | `A261D394C47C5907A36B590E076C89A9` |
| 3DAW Scope | `org.3daw.scope` | `aufx tScp TDaw` | `CCCDB494FAC65E62B3EF134E2D9F7AF5` |
| 3DAW Correlation | `org.3daw.correlation` | `aufx tCor TDaw` | `783B0F53DFDF5E5486C72EB0D2693435` |
| 3DAW Spectrum | `org.3daw.spectrum` | `aufx tSpc TDaw` | `BF0528336B8153A8B17F1DB09AB5F411` |
| 3DAW Loudness | `org.3daw.loudness` | `aufx tLuf TDaw` | `A50509930F8D5A12AF810CFE52091241` |
| 3DAW Width | `org.3daw.width` | `aufx tWid TDaw` | `739694322AF25C2685FE290F447CF7BC` |
| 3DAW Sampler | `org.3daw.sampler` | `aumu tSmp TDaw` | `AE1ED2F943865B829A3765E5106ECE84` |
| 3DAW Drum Rack | `org.3daw.drums` | `aumu tDrm TDaw` | `4485A144B74C5E0BBC7AA0BA7630509E` |
| 3DAW Specimen | `org.3daw.specimen` | `aumu tSpm TDaw` | `30446E1989695D9ABFAB3E6BC37B0D5A` |

These ids are what the `.als` writer (D71, R18) puts in `PluginDesc`: `Vst3PluginInfo/Uid`, or
the `AuPluginInfo` FourCCs. Changing any of them orphans every saved set, so treat them as
frozen.

## 3. Parameters and automation

Rules (in `params.zig`):

- **Param id = 3DAW `ParamAddr.param`** wherever 3DAW has one:
  - FX kinds: the `core.fx` index;
  - EQ band on/freq/gain/q: `band·8 + field`;
  - shaper: 0 depth, 1 phase, `2+i` module param.

  Fields that 3DAW keeps only in state get plugin-only ranges:
  - EQ band shape/slope/placement/bypass/dynamics: `1000 + band·16 + n`;
  - EQ device settings (phase mode, linear quality, auto gain, output gain/pan, gain scale): `2000+`;
  - bypass: `9000`;
  - compressor sidechain switch: `9001`.
- **A continuous param's value is 3DAW's normalised value** (0..1): `core.fx.toNorm` for FX, and
  the same curves as `engine/automation.zig` for EQ (10·3000^v Hz, −30 + 60v dB, 0.1·400^v Q).
  VST3 and AU normalise linearly, so an automation point drawn in Live holds the same number as
  the matching 3DAW automation point. This is what makes automation convertible in `.als`
  exchange.
- **Stepped params** (choices, toggles) use integer values. Their VST3-normalised value i/(n−1)
  is also 3DAW's `toNorm` for a choice.
- **Not automatable** (as in 3DAW): lookahead, latency-changing settings, loudness reset, and
  structural EQ band fields. Changing one of these asks the host to restart the plugin, which
  re-reports latency for PDC.
- **Display text** is 3DAW's own formatting (`core.fx.formatSpec`: "−18.0 dB", "1/8D", "∞:1",
  "2.50 kHz"). Typing a value parses units, k-suffix and choice names.
- Counts: EQ 343 params (24 bands × 14 fields + 6 device settings + bypass); others 5–31.

## 4. State and presets

- **State is a `3daw-device` JSON preset** (`io.project_file.deviceToJson`). Its `device` object is
  exactly what a 3DAW project stores for that device, and shaper presets carry their hosted
  modules. A preset saved by the plugin in Live can be dropped into 3DAW, and the other way.
- Where the bytes end up in each format:
  - **CLAP**: raw.
  - **VST3**: raw as the component (processor) state. clap-wrapper's `getState` streams the CLAP
    state, and the effect is a SingleComponentEffect, so ControllerState is empty. For `.als`
    write-back this means `Vst3Preset/ProcessorState` = the hex of our JSON.
  - **AU**: the ClassInfo plist, with our JSON under `data` (next to version/type/subtype/manufacturer).
- Loading a preset of another device kind is refused (`StateFailed`), as is a newer format version.

## 5. Behaviour details

- **Latency / PDC.** The plugin reports latency at activate:
  - compressor/limiter: their lookahead;
  - saturator, reverb: fixed;
  - **Tune**: by its Mode. *Mix* is about 210 ms (D92; 10 080 samples at 48 kHz) and *Live*
    is about 12 ms. *Auto*, the default, means Live on an armed 3DAW track; a plugin has no track
    arm, so it reports Mix. Mode is not automatable: changing it asks the host to restart the
    plugin, which then reports the new latency;
  - EQ: 0, natural or the linear-phase kernel's latency.

  It is the same number `graph.fx.latencyOf` / `EqBox.latencyOf` gives the engine. The test
  measures that the host-visible latency matches.
- **Bypass** is a host bypass param (CLAP `IS_BYPASS` → VST3 bypass → Live's device on/off). The
  wet path keeps running, and the output crossfades (256 samples) to the input delayed by the
  reported latency, so bypassing never shifts timing.
- **Sidechain.** Compressor and EQ have a second stereo input port, which shows up in Live as the
  sidechain bus. The *Sidechain* switch (id 9001) selects it; EQ dynamic bands use it when their
  *External Key* is on. In a preset that reaches 3DAW, the key track has to be picked again
  (3DAW keys by track id).
- **Shaper** follows the host transport (tempo, meter, song position in beats, rounded to whole
  samples like the renderer) and runs only while the host plays, as in 3DAW. Curves, rates and
  module targets live in state. Hosted modules (D62) process, but only the first module's params
  are automatable from the host.
- **Tail**: reverb ≈ 3 × space × decay rate; delay 10 s, or infinite at feedback ≥ 100 %.
- **Analysis devices** pass audio through unchanged. Without our editor they show no readout
  (§7).

## 5b. Instruments: Sampler, Drum Rack, Specimen

Code: `src/fxplug/instplug.zig` (`Inst(kind)`). The instruments are CLAP instrument plugins,
VST3 instruments and AU `aumu`, built from the same binary as the effects.

- **DSP:** the engine's own `graph.fx.processInst` on an `FxBox` (`dsp.inst` Sampler / Drums /
  Specimen). The test plays notes through the plugin and through a 3DAW MIDI track: ≤ −120 dBFS.
- **Notes:** one note input, CLAP or MIDI dialect: note on, off and choke, note expressions
  (tuning, pressure, brightness, pan), raw MIDI incl. CC 64 sustain. No audio input.
- **Clock:** the host's song position while it plays, rounded to whole samples like the renderer.
  Otherwise a free-running sample counter. The instruments' coefficient grid, the specimen LFO
  and the round-robin and noise seeds are all functions of that position, so a render is
  deterministic.
  - **Specimen note ids:** the specimen also seeds unison phases and noise from the note id.
    3DAW sends its note ids; VST3/AU hosts usually send none. The same patch then starts its
    unison voices at other (still deterministic) phases.
- **State = a `3daw-instrument` preset** (`io.inst_preset`), the same JSON 3DAW writes as a user
  preset (`~/Library/Application Support/3DAW/instrument-presets/<kind>/`). A preset saved in 3DAW
  loads into the plugin, a plugin state saved as `.json` loads into 3DAW, and factory presets
  (Alien Kit, Glass Keys, …) load in both.
  - **Params** are stored by name.
  - **Zones** keep key/velocity ranges, root, round robin, gain, tune, start/end, loop and
    crossfade.
  - **Pads** keep note, name, choke group, mute, solo and their params.
  - **Plugin-only fields** are `outputs` (the drum pad routing) and a `Bypass` entry. 3DAW
    ignores both.
  - **Added to the format (backwards compatible):** zone `start`/`end` and pad `mute`/`solo`.
    3DAW's own presets now carry them too.
- **Samples are referenced, never embedded:** by absolute path, or `factory:<name>` for factory
  sounds, which are generated rather than shipped. Files are decoded on the main thread with the
  app's ExtAudioFile decoder (any format macOS reads), at the file's own rate. A file that cannot
  be read:
  - keeps its zone in the state, path included, so restoring the file restores the sound;
  - is logged through the host (`clap.log`): "3DAW Sampler: sample not found: /path. The zone is
    kept in the plug-in state; restore the file at that path (or relink it in 3DAW) and reload
    the preset.";
  - is counted in the read-only **Missing Samples** param (id 9002), whose text in the host's
    generic editor reads "1 missing: lost-kick.wav".
- **Params:**
  - every `core.fx` param of the kind, with the same ids as 3DAW;
  - Drum Rack: **pad params for the first 16 pads** at `3000 + 32·slot + i`. 3DAW addresses pad
    params by pad id; the plugin addresses them by pad index. Pads beyond 16 still play and keep
    their params in state, but aren't host-automatable;
  - per-pad **Output** at `4000 + slot`.
- **Drum Rack multi-out:** the main stereo output plus **16 stereo outputs ("Pad Out 1..16")**.
  Each of the first 16 pads has an *Output* param (Main or Pad Out n); a pad routed to an output
  plays only there. This is plugin-only: in 3DAW, pads use their sends A/B. It's done through an
  opt-in routing table in `dsp.inst.Drums`, which the engine leaves unset.
- **Bypass** silences the instrument (256-sample ramp) and is saved in the state (VST3's
  "bypass persistence" test needs that).
- **Bug found and fixed on the way (`dsp.inst`):** a note-off without note ids released *every*
  held voice. That covered MIDI input, VST3/AU hosts and 3DAW's own live MIDI. Note expressions
  were applied to every voice the same way. Ids now match only when both events carry one (test
  in `dsp/inst.zig`).

## 6. Build and run

```bash
src/fxplug/build-plugins.sh
```

That script runs:
1. `fetch-deps.sh` on first run, pinning the SDK versions clap-wrapper itself pins: CLAP 1.2.10,
   VST3 SDK v3.8.0_build_66, AudioUnitSDK 1.1.0, clap-wrapper c3a2531.
2. `zig build fxplug -Dcpu=apple_m1`: baseline CPU, so nothing from this Mac's newer chip gets in.
3. CMake + clap-wrapper.
4. An ad-hoc `codesign` of every bundle.

Output: `src/fxplug/build/bundles/` (51 bundles; the whole `build/` folder is ~410 MB).

Build quirks, handled in the scripts:
- Zig's static archives have unaligned members that Apple `ld` rejects, so they are repacked
  with Apple `libtool` at configure time.
- Each bundle **exports only its format's entry points** (`clap_entry`; `GetPluginFactory` /
  `bundleEntry` / `bundleExit`; `wrapAsAUV2_inst0Factory`). Before that, every 3DAW bundle
  exported the same weak C++ symbols (e.g. `APFactory<…, wrapAsAUV2_inst0>::Construct`).
  dyld coalesces those across images, so **a host that loaded two 3DAW AUs built the first one
  twice**. `tests_bundles` caught this (it asked for the compressor and got the EQ).

Tests:

```bash
perl -e 'alarm 1500; exec @ARGV' zig build test-fxplug
```

```bash
src/fxplug/validate.sh
```

- `test-fxplug` runs the dylib builds plus the shipped bundles when they exist.
- `validate.sh` runs the VST3 validator on every bundle, and auval on installed components only.

## 7. Editor: generic now, path to the real UI

v1 has no `clap.gui`. Live, Logic and FL show their own parameter panels: Live's device view
lists the params, and Logic shows its generic AU view. Every param, including EQ bands and the
shaper's depth/phase/module params, is reachable and automatable. The analysis devices show
nothing useful this way, so they need the real editor first.

Path to the real UI (our panels, Dawn/WebGPU), in order:

1. **`clap.gui` with `CLAP_WINDOW_API_COCOA`, embedded.** clap-wrapper already maps it to
   VST3 `IPlugView` (NSView) and AUv2 `kAudioUnitProperty_CocoaUI`, so one implementation covers
   all three formats.
2. **A plugin-side view.** In `set_parent`, add our own `NSView` subclass as a child of the
   host's view. Give it a `CAMetalLayer` (layer-backed and *not* layer-hosting, so the host can
   still add siblings; R5 §2.4). Create a Dawn surface from that layer, as `src/ui/gpu.zig` does
   for the app window. Drive frames from a `CADisplayLink` / `CVDisplayLink` on the main thread,
   capped at 60 fps (A45).
3. **A one-device View.** The panels (`eq_ui.zig`, `reverb_ui.zig`, `shaper_ui.zig`,
   `analysis_ui.zig`, `console_*`) draw from `ui.view.View`, which reads a `core.Project` and the
   engine's live boxes. The plugin builds a tiny project holding just this device and points the
   View's box lookups at the plugin's own `FxBox` / `EqBox` / `Shaper` / analysis `Tap` (all live
   in the plugin already, so meters and spectra come for free). The UI layout kit (D55) and the
   tokens/themes load as in the app. Fonts and the theme JSON go into the bundle's `Resources/`.
4. **Edits go back as param changes.** The UI applies project commands today. In the plugin,
   each command that touches a device field becomes the matching param id (§3) and is sent to the
   host as CLAP gesture-begin / value / gesture-end output events, so Live records automation
   (touch/latch) like any plugin. Curve and module edits (not params) mark the state dirty
   (`clap.state` `mark_dirty`).
5. **Input.** The NSView forwards mouse, scroll and keys into the same input queue the app uses.
   The MCP id tree (D13) can be exposed later through `com.3daw.mcp` (D41).

Cost: steps 1–2 are small. Steps 3–4 are the real work, a View that does not assume an app,
engine or MCP server. They are worth doing as their own task, starting with the analysis devices
(read-only panels, no step 4).

## 8. Validation not yet done

- **auval.** It only sees AU components registered with macOS, i.e. installed in
  `~/Library/Audio/Plug-Ins/Components`. Per the brief nothing is installed without Jorik's OK,
  so `validate.sh` skips it. The AU code path *is* exercised: `tests_bundles` registers each
  `.component` inside the test process (`AudioComponentRegister`) and runs it through JUCE's AU
  hosting. Once Jorik agrees:

  ```bash
  cp -R "src/fxplug/build/bundles/"*.component ~/Library/Audio/Plug-Ins/Components/
  ```

  ```bash
  killall -9 AudioComponentRegistrar
  ```

  ```bash
  src/fxplug/validate.sh
  ```
- **pluginval** is not installed on this Mac. Building it from source (Tracktion, GPL-3, a test
  tool that is never shipped) was refused by this session's permission classifier. Steinberg's
  VST3 validator ran instead and passed. pluginval needs either Jorik installing it (the
  Tracktion release, or `brew install --cask pluginval`) or an OK to build it from source. Then:

  ```bash
  pluginval --strictness-level 5 --validate "src/fxplug/build/bundles/3DAW EQ.vst3"
  ```

## 9. Will they load in Live? (static checks; the Live test is with Jorik, D74)

Checked:
- **VST3 bundle layout:** `Contents/{Info.plist, MacOS/, PkgInfo}`, `CFBundlePackageType BNDL`.
  It exports `GetPluginFactory`, `bundleEntry` and `bundleExit`, and passes Steinberg's validator.
- **AU:** `AudioComponents` in the Info.plist (`aufx`, manufacturer `TDaw`, factory
  `wrapAsAUV2_inst0Factory`, sandbox-safe), and it loads through JUCE's AU host.
- **arm64, `LC_BUILD_VERSION minos 13.0`, ad-hoc signed** (`codesign --verify` ok).
- **One bundle per device**, so no class-id collisions.

Live-specific caveats:
- **arm64 only.** Live running under Rosetta will not see them. A universal build is a later step.
- **Ad-hoc signature.** Live loads ad-hoc signed plugins built on the same Mac. A copy downloaded
  from the web gets quarantined, and needs Developer ID signing + notarisation, which is a
  release step and outward-facing.
- **Live never calls AU/VST3 on the audio thread for state.** Our state hand-over is lock-free
  either way.
- **Testing without installing:** Live 12 can scan a *VST3 custom folder* (Settings → Plug-Ins →
  "Use VST3 Plug-in Custom Folder") pointed at `src/fxplug/build/bundles`. AU has no such option:
  AU needs the install above.

Suggested Live session (D74): load each device as VST3 and AU, check the param list and display
text, automate EQ band 1 gain and the compressor threshold, save and reopen the set, then let
3DAW's `.als` reader confirm that the stored ProcessorState is our JSON. For the instruments: play the Sampler and the Specimen from a MIDI clip; on a Drum Rack, set a
pad's *Output* to Pad Out 1, enable the plugin's extra outputs on a second track, and check that
the pad moves there. Then save a 3DAW user preset, load it as plugin state, and check the
*Missing Samples* text with one file renamed.

## 10. Licences (D4, D42)

| Component | Licence | Use |
|---|---|---|
| clap-wrapper | MIT | statically linked into every bundle |
| CLAP SDK 1.2.10 | MIT | headers |
| VST3 SDK 3.8.0 | MIT (since 3.8) | statically linked into the .vst3. "VST" is a Steinberg trademark: name used factually, no logo (D6) |
| AudioUnitSDK 1.1.0 | Apache-2.0 | statically linked into the .component (Apache-2.0 is AGPL-3 compatible) |
| Our DSP | AGPL-3.0-or-later | the plugins are AGPL like the app. They do **not** link JUCE, so they are not forced to AGPL-3.0-only (D42) |
| VST3 validator | MIT | test tool, not shipped |
| pluginval | GPL-3 | test tool, not shipped (not built yet) |

## 11. Open questions / decisions for Jorik

1. **Install for auval / Live:** may a session copy the bundles into `~/Library/Audio/Plug-Ins`
   (`Components`, and `VST3` unless Live uses the custom folder)?
2. **pluginval:** install it, or allow building it from source?
3. **Real editor (§7):** its own task, analysis devices first?
4. **Universal (x86_64) build and Developer ID signing / notarisation:** needed before anyone
   else uses these. Signing and publishing builds are outward-facing.
5. **Plugin names:** AU hosts show "3DAW: 3DAW EQ" (manufacturer prefix + name). Rename the
   descriptors to "EQ", "Reverb", … so AU shows "3DAW: EQ"? VST3/CLAP would then list "EQ" with
   vendor 3DAW.
6. **Drum Rack pad slots:** host automation covers the first 16 pads (of up to 128). More slots
   cost 17 params each; 32 would be ~550 params, which Live handles but lists awkwardly.
7. **Instrument presets in the plugin's own browser:** with the generic editor there is no
   preset picker. The 3DAW factory presets reach a host only as saved plugin states. The real
   editor (§7) should list factory and user presets.
