# M5 — built-in FX suite (D16, D19)

Status: in progress on branch `claude/m5-fx-suite-868b30`. Kept current as devices land.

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
- MCP: the commands are generated from `core.Command`; a hand tool `fx_params {kind}` lists the
  spec table (names, units, ranges, defaults) so an agent can address `device/param`.

## DSP (`src/dsp/`)

| file | what | latency |
|---|---|---|
| `dyn.zig` | feed-forward log-domain compressor (Giannoulis/Massberg/Reiss 2012): peak or RMS detector, soft knee, ratio 0.25…∞ (below 1 = upward expansion, A7), smooth-branching attack/release on the gain, optional lookahead, makeup, mix, external key; brickwall limiter (min-hold + boxcar over the lookahead so the gain is down *before* the peak arrives, 4× interpolated true-peak-ish detector) | comp: lookahead; limiter: lookahead + 4 |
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

## Gaps (planned v2)

Listed in the final report and kept here once known.
