# M5 — built-in FX suite (D16, D19)

Status: all five devices + the goodizer are green and committed on `claude/m5-fx-suite-868b30`.

## Shape of the change

One table-driven device family instead of a struct per effect, so automation, modulation,
the project file, collab, MCP and the panels all come from one place:

- `src/core/fx.zig` — `Spec` table per kind (name, unit, min, max, default, curve: lin / log /
  dB / enum / bool, automatable). A device stores real values in `Device.fx: [32]f32`
  (`ParamAddr.param` = index into its kind's table), plus `Device.sidechain` (track id, or none).
  Normalised ↔ real is `fx.toNorm` / `fx.fromNorm` (lin, log, enum steps) — the same functions
  the engine, the UI knobs and MCP use (D51).
- New `DeviceKind`s: `compressor`, `delay`, `saturator`, `limiter`, `multiband`.
- Commands (in the `// ---- M5 FX` block of `project.zig`): `set_fx_param {device, param, value}`
  (real units, clamped to the spec), `set_sidechain {device, track}` (`none` = internal),
  `add_goodizer {track}` (one undo step: the D19 preset).
- Collab: `fx#` and `sidechain` are reflected like every other field (schema reflects core
  structs); `sidechain` is a nullable track ref in the limits table.
- Project file: `DeviceJ.fx` (only the kind's own params) and `sidechain`; older files load with
  defaults.
- MCP: generated from `core.Command` as `fx_set_param`, `fx_set_sidechain`, `goodizer_add`;
  `fx_set_param.param`'s schema description carries every kind's param list (index, name, range,
  unit, choices), so an agent can address `device/param` without another tool.

## DSP (`src/dsp/`)

| file | what | latency |
|---|---|---|
| `dyn.zig` | feed-forward log-domain compressor (Giannoulis/Massberg/Reiss 2012): peak or RMS detector, soft knee, ratio 0.25…∞ (below 1 = upward expansion, A7), smooth-branching attack/release on the gain, optional lookahead, makeup, mix, external key; brickwall limiter (min-hold + boxcar over the lookahead so the gain is down *before* the peak arrives, 4× interpolated true-peak-ish detector) | comp: lookahead; limiter: lookahead + 6 |
| `delay.zig` | stereo / ping-pong delay, synced (1/64…2 bars, dotted, triplet) or ms, feedback 0…110 % with soft clip, HP + LP (TPT SVF) in the loop, mix. Time changes crossfade between two read taps (no zipper, no pitch) | 0 |
| `sat.zig` | waveshaper (soft tanh, hard clip, asymmetric tube-ish, sine fold), drive, output, mix; 4× oversampled with linear-phase polyphase FIR (Kaiser) | 32 |
| `xover.zig` | Linkwitz-Riley 4th-order 3-band split with all-pass phase compensation of the low band, so the band sum is all-pass (flat magnitude) | 0 |

Engine (`src/engine/`): an `FxBox` pool keyed by device id (like `ShaperBox`): DSP state and
buffers are allocated on the control thread at compile, the audio thread only processes. Graph
chain links get `.fx`. Automated / modulated FX params are refreshed on the 32-sample grid (same
rule as EQ), so offline == realtime bit-exact for any block size.

### Sidechain and PDC

- The key is tapped **post-chain, pre-fader** of the key track, into a per-renderer key buffer.
- Processing order: compile adds key → consumer edges to the mixer order (children before
  groups, sends before returns) with a stable topological sort. An edge that would make a cycle
  (e.g. a group keyed from its own child's output when the child is processed after… or a
  consumer that feeds the key) is dropped and counted in `Graph.sc_dropped`; that compressor
  falls back to its own input.
- Latency: the key arrives with the key track's output latency `K`; the compressor sits at the
  consumer's latency `C` (bus input + devices before it). If `K < C` the key is delayed by
  `C − K`; if `K > C` the consumer's chain input is delayed by the difference (`Track.pre`),
  which then flows through the normal PDC of buses and the master. So a sidechain never breaks
  alignment, it only adds latency where it must.

## Devices and their params

See `src/core/fx.zig` for the authoritative table. ⌘K names: **Compressor**, **Delay**,
**Saturator**, **Limiter**, **Multiband**, **Sound-goodizer**.

## Sound-goodizer (D19)

No rack container exists yet (D12 node view is future work). The goodizer is built from what M3
already has: `add_goodizer` inserts Multiband → Saturator → Limiter on the track and one **macro
modulator "Amount"** with routes to the multiband thresholds (down), saturator drive and mix, and
limiter input gain. Routes are offsets on the normalised value, so Amount = 0 leaves every
device at its transparent base settings. Users can open each device and edit anything.

## Tests

Analytic / measured: static compressor curve vs formula, attack time constant (63 % at τ),
upward expansion, sidechain ducking through the engine with PDC, delay echo position and
feedback decay, no zipper on time change, saturator alias rejection vs 1× (FFT), limiter ceiling
and true-peak, LR4 band sum flat, goodizer null at 0 %. Offline == realtime for each device.

## Measured

| what | result |
|---|---|
| compressor static curve / knee / ∞:1 / 0.5:1 expansion | equals the formula to 1e-3 dB |
| attack time constant | −20·(1−e⁻¹) dB at exactly τ (0.01 dB) |
| sidechain through the engine | duck starts on the key sample (24000) with a 78-sample key latency compensated; depth = T − key level to 0.01 dB |
| limiter | sample peak ≤ ceiling always; 48-tap 4× true peak −0.997 dBTP at −1 ceiling; an ideal (127-tap) reconstruction reads +1.5 dB higher on broadband noise (true-peak-*ish*) |
| delay | echoes on the sample (synced 1/4 @ 120 BPM = 24000), feedback ratio 0.50, time automation max step = the sine's own slope (no zipper), 110 % feedback bounded |
| saturator alias rejection (+12 dB drive, 4986 Hz, aliases below 20 kHz) | soft: 40.9 dB (1×) → 130.5 dB (4×); hard clip: 30.5 → 55.7 dB |
| LR4 3-band sum | flat to 2·10⁻⁶ dB |
| goodizer | Amount 0: magnitude flat to < 0.0001 dB; RMS −24.5 / −22.0 / −18.3 / −14.2 / −11.5 dBFS at 0/25/50/75/100 %, peak never above the ceiling |
| realtime == offline | bit-exact with all five devices, a lane on a compressor threshold and an LFO on delay params, odd block sizes |
| CPU per stereo instance, 48 kHz, ReleaseFast (M-series) | compressor 0.11 %, delay 0.07 %, saturator 1.73 %, limiter 0.11 %, multiband 0.30 % of one core |

Screenshots: `docs/m5/shots/` (from `zig build test-app-ui`).

## Try it

Select a track, ⌘K, type **Compressor**, **Delay**, **Saturator**, **Limiter**, **Multiband** or
**Sound-goodizer**. Click a bar to set, drag to adjust (Shift fine), wheel nudges, double-click
resets; choices and toggles cycle on click. Compressor: "Key: …" cycles the sidechain through the
other tracks. Goodizer: turn the "Goodizer Amount" macro in the track's modulator strip.

## Gaps (planned v2)

- No rack container / node view yet (D12): the goodizer is a flat chain + macro; no auto-gain,
  no A/B/C mode selector.
- Compressor: no sidechain EQ/listen, no hold, no auto-release, no M/S or link amount, no
  scrolling GR waveform; key tap is post-chain pre-fader only (no pre-FX / post-mixer choice).
- Delay: no mid/side mode, modulation, tape mode, ducking, freeze; resonance fixed (Butterworth).
- Limiter detection is 4× / 48 taps: broadband material can overshoot an ideal reconstruction.
- Saturator: fixed 4× oversampling (no quality switch); hard clip still aliases ~56 dB down.
- Bypass switches instantly (EQ crossfades its bypass; FX don't yet). Lookahead params are not
  automatable (they change PDC).
- Project-file `format_version` not bumped (fields are optional; the integrator can bump).
