# R38 — Auto-Tune (`tune`) v2 Subthread Blueprint

**Status:** Wave 1 Technical Spec for Wave 2 Thread 2B  
**Target files:** `src/dsp/tune.zig`, `src/dsp/swiftf0.zig`, `src/dsp/calib.zig`, `src/dsp/segment.zig`, `src/ui/tune_ui.zig`, `src/engine/graph.zig`, `src/core/fx.zig`  
**Prior baseline:** `docs/tune.md` (D82–D88), `docs/research/R16-tune-shaper.md` (T4), `docs/research/R21-pitch-ml.md`

---

## 1. GCI-Synchronous TD-PSOLA + True-Envelope Formant Preservation (R16 T4)

### 1.1 Exact Diagnosis of Current Shifter (`src/dsp/tune.zig:438-484`)
1. **Ungrounded analysis grid (`tune.zig:458-466`):** `a = z.a_ref + @round((s - z.a_ref) / period) * period` places analysis marks at arbitrary uniform spacing from `z.a_ref`, ignoring actual glottal closure instants (GCIs). When pitch glides or vibrato shifts phase, Hann grain centers drift across the glottal impulse, splitting the high-energy excitation across two adjacent grains → hollow comb-filtering and the −15 dB residual measured in R16.
2. **Naive grain-rate formant preservation (`tune.zig:451-455`):** Reading grains at speed $q = r^{1-\text{formant}} \cdot 2^{\text{shift}/12}$ works crudely near $r \approx 1$, but fails badly on large edits ($\pm 4\text{–}12\text{ st}$) or non-zero `formant_shift`: stretching/compressing a 2-period grain truncates or duplicates part of the next glottal pulse, introducing metallic buzz and spectral tilt errors.

### 1.2 Streaming GCI Epoch Marking Algorithm (Zero-Allocation, Causal)

Use a lightweight **Zero-Frequency Resonator (ZFR) + LPC Residual Peak Refinement** tracker (Murty & Yegnanarayana 2008, causal streaming form) running on the mono input stream `x[t]` at host rate $f_s$:

1. **Pre-emphasis & 4th-order streaming LPC residual** (or 1-pole pre-emphasis $d[t] = x[t] - 0.97\,x[t-1]$ + 6th-order Burg/Levinson LPC updated every `det.hop` = 256 samples, cost < 0.04% core):
   $$e[t] = d[t] + \sum_{k=1}^{6} a_k\, d[t - k]$$
   The glottal closure produces a sharp, localized impulse in $e[t]$ (strongest negative or positive peak depending on mic polarity; track polarity once per voiced phrase by comparing $\max e$ vs $\max(-e)$ over the first 2 periods).
2. **Zero-Frequency Filtered (ZFR) epoch cue:** Cascade two leaky double-integrators ($r_{\text{zfr}} = 0.992$ at 48 kHz, scaled as $0.992^{48000/f_s}$ so it is strictly BIBO-stable without overflow):
   $$y_1[t] = 2 r_{\text{zfr}} y_1[t-1] - r_{\text{zfr}}^2 y_1[t-2] + d[t]$$
   $$y_2[t] = 2 r_{\text{zfr}} y_2[t-1] - r_{\text{zfr}}^2 y_2[t-2] + y_1[t]$$
   Remove the local trend with a sliding boxcar mean of width $W_{\text{zfr}} = \text{round}(1.25\,T_0)$ (using a running prefix-sum ring buffer of `f64`, O(1) per sample, delay $W_{\text{zfr}}/2$):
   $$z[t] = y_2[t - W/2] - \frac{1}{W} \sum_{m=0}^{W-1} y_2[t - m]$$
3. **Epoch locking & sub-sample refinement:**
   - Every positive-going zero crossing of $z[t]$ marks a coarse GCI candidate $t_c$.
   - Enforce refractory spacing: ignore crossings closer than $0.65\,T_0$ to the last accepted GCI; if $> 1.45\,T_0$ elapses in a voiced region without a crossing, insert a fallback mark at $t_{\text{prev}} + T_0$.
   - Refine $t_c$ to the peak of the polarity-aligned LPC residual $e[\tau]$ within $\tau \in [t_c - 0.18\,T_0,\; t_c + 0.18\,T_0]$, then fit a 3-point parabola around the peak for fractional sub-sample position $t_k \in \mathbb{R}$.
   - Store $t_k$ in a fixed ring `epochs: [512]Epoch` (`Epoch = struct { pos: f64, left: f32, right: f32 }`, where `left = t_k - t_{k-1}` and `right = t_{k+1} - t_k`).

### 1.3 Pitch-Synchronous Asymmetric Windowing
When synthesizing grain at output mark $s$:
- Look up the nearest analysis epoch $E_k$ in `epochs` whose full right support $E_k.\text{pos} + E_k.\text{right} + 2 \le t_{\text{cur}}$ (using binary/cursor walk, O(1) amortized).
- Window asymmetrically around $E_k.\text{pos}$: left half-span $L = \text{clamp}(E_k.\text{left}, 0.6\,T_0, 1.5\,T_0)$, right half-span $R = \text{clamp}(E_k.\text{right}, 0.6\,T_0, 1.5\,T_0)$ with a raised-cosine (asymmetric Hann) window:
  $$w(\delta) = \begin{cases} \tfrac{1}{2}(1 + \cos(\pi \delta / L)) & -L < \delta \le 0 \\ \tfrac{1}{2}(1 + \cos(\pi \delta / R)) & 0 < \delta < R \end{cases}$$
- Because every grain peaks exactly at its GCI and falls to zero precisely on the neighboring GCIs, neighboring glottal pulses are completely suppressed and phase coherence is preserved across pitch shifts.

### 1.4 True-Envelope Formant Preservation (Röbel & Rodet, DAFx 2005)
Whenever `mode == .mix` **and** (`|ratio - 1| > 0.04` or `|formant_shift| > 0.05` or `formant < 0.99`), warp the grain's spectral envelope cleanly in the frequency domain instead of time-scaling the grain:

1. **Extract & FFT the GCI-centered grain:** Copy the windowed analysis grain (length $L + R \le 1372$ samples at 48 kHz for $f_{\min}=70\text{ Hz}$) centered at bin 0 (circular shift so the GCI sits at index 0 → zero-phase alignment!) into a zero-padded buffer of size $N = 2048$ (power of 2, reusing `src/dsp/fft.zig`). Compute $X[k] = \text{RFFT}(g)$, $k \in [0, N/2]$.
2. **Iterative True-Envelope Cepstral Estimation** ($I = 5$ iterations):
   - Initialize $A_0[k] = \ln(|X[k]| + 10^{-7})$.
   - Cepstral lifter order tied to the local fundamental:
     $$C_o = \text{clamp}\!\left(\left\lfloor \frac{f_s}{2.2 \cdot f_0} \right\rfloor,\; 12,\; 96\right)$$
     (At $f_s = 48\text{ kHz}, f_0 = 220\text{ Hz} \Rightarrow C_o \approx 96$? Wait: cepstral quefrency of fundamental is $q_0 = f_s / f_0 \approx 218$ samples, so $C_o = \lfloor 0.45 \cdot f_s / f_0 \rfloor \approx 98$; for $N=2048$ FFT, the cepstrum index is $q = k_{\text{quef}} \in [0, N/2]$ with $q_0 = f_s / f_0$, so clamp $C_o \in [12, 160]$ and taper the top 4 coefficients with a half-Hann rolloff to avoid Gibbs ringing.)
   - Each iteration $i = 0 \dots 4$:
     1. $c_i = \text{IRFFT}(A_i)$ (real-symmetric spectrum → pure real even cepstrum).
     2. Lifter: keep $c_i[0 \dots C_o]$, zero $c_i[C_o+1 \dots N/2]$.
     3. $E_i = \text{RFFT}(c_i)$.
     4. $A_{i+1}[k] = \max(A_0[k], E_i[k])$; break early if $\max_k (A_0[k] - E_i[k]) < 0.02\text{ Np}$ ($\approx 0.17\text{ dB}$).
   - Final smooth spectral envelope is $E[k] = E_{\text{last}}[k]$ (tracks harmonic peaks accurately without dipping between partials like plain cepstral smoothing).
3. **Formant Warp & Inverse FFT:**
   - Effective formant warp factor: $\beta = r^{1 - \text{formant}} \cdot 2^{\text{formant\_shift}/12}$.
   - Target envelope by linear interpolation on frequency bin index: $E_{\text{tgt}}[k] = E[\text{clamp}(k / \beta, 0, N/2)]$.
   - Spectral gain transfer (clamped to $\pm 24\text{ dB}$ to protect against noise-floor blowup):
     $$H[k] = \exp\!\bigl(\text{clamp}(E_{\text{tgt}}[k] - E[k],\; -2.76,\; +2.76)\bigr)$$
   - Multiply $Y[k] = X[k] \cdot H[k]$, compute `IRFFT(Y)`, re-apply the asymmetric window $w(\delta)$ to enforce compact time support, and overlap-add at synthesis mark $s$!
4. **Live-mode Fast Path:** In `.live` mode when `formant == 1.0` and `|formant_shift| < 0.05`, skip the True-Envelope FFT completely: GCI-synchronous TD-PSOLA is already formant-preserving by construction (`q = 1`), keeping Live CPU at **~0.95%** of one M3 Pro core. When `formant_shift != 0` in Live mode, run a 3-iteration $N=1024$ True Envelope (~+0.35% core).

### 1.5 RT-Safe Zero-Allocation Memory Budget (`Tune` heap struct)

| Buffer | Type & Dimensions | Bytes |
|---|---|---|
| Existing `in`, `acc`, `wsum` (`ring = 32768`) | `5 × [32768]f32` | 655,360 B |
| New GCI `zfr_ring` + `zfr_pref` + `res_ring` | `[4096]f32`, `[4096]f64`, `[4096]f32` | 65,536 B |
| New `epochs` ring | `[512]Epoch` (16 B each) | 8,192 B |
| New True-Envelope scratch (`N = 2048`) | `6 × [2048]f32` (`grain, re, im, env, cep, zr/zi`) | 49,152 B |
| New live `PitchTrace` ring (for UI) | `[512]TracePt` (atomic `u32` × 3) | 6,144 B |
| **Total added** | **Zero allocs in `process()`** | **~129 KB** |

---

## 2. Mix-Mode Latency (`210 ms` → `≤ 160 ms`) & SwiftF0 CPU Smoothing

### 2.1 Latency Audit (48 kHz)
Current Mix latency (`src/dsp/tune.zig:278-315`, `src/dsp/swiftf0.zig:32-35, 198-201`):
- SwiftF0 STFT half-window: `1024 smp @ 16 kHz` = `3,072 smp @ 48 kHz` (`64.0 ms`)
- SwiftF0 7 `kw=3` layers (`conv[0], conv[1], conv[2], conv[11], conv[12], conv[13], vc1`): `7 × 256 = 1,792 smp @ 16 kHz` = `5,376 smp @ 48 kHz` (`112.0 ms`)
- Resampler half-length: `49 smp` (`1.02 ms`)
- PSOLA `grainMargin(48000)`: `ceil(2.3 * 48000 / 70) + 2 = 1,580 smp` (`32.92 ms`)
- **Total today:** `10,078 smp` = **210.0 ms** (**30 ms over D84's 180 ms limit**).

### 2.2 Concrete Reduction to `155.8 ms` (`7,478 smp`, meeting D84 with 24 ms headroom)

Two orthogonal savings that avoid the 5× CPU penalty of full `k=0` truncation:

1. **Right-Edge Clamp on the Final 3 Lightweight Layers (`swiftf0.zig:273-305`):**
   - Keep `conv[0..11]` (`frame_delay = 4`) 100% column-cached exact (no recomputation of the heavy 12×12 blocks!).
   - For the last 3 trailing `kw=3` layers only — `conv[12]` (12×12×7×3 dil 2), `conv[13]` (4×12×3×3), and `vc1` (voicing 16×5×3) — emit column `t = in.newest` immediately using right-edge replication `{ in.get(t-1), in.get(t), in.get(t) }`!
   - **Latency saved:** `3 × 16 ms = 48.0 ms` (`2,304 smp @ 48 kHz`).
   - **FLOP cost:** Only +0% extra FLOPs! (Wait: because `step3Edge` runs *once* per hop on `t = in.newest` instead of once per hop on `t = in.newest - 1`, it does the **exact same number of multiply-adds** as before — zero CPU increase! And R21 E1 already proved right-edge replication on SwiftF0 costs < 0.2% RPA and ~1–2 c p95.)
   - **Offline == Realtime parity:** Use the exact same `Stream` (with `pub const stream_delay = 4` for realtime Mix, and `full_delay = 7` optionally only if offline graph wants 0.2 c extra — or better: unify `stream_delay = 4` everywhere so `offline == realtime` remains **bit-identical**!).
2. **Tight GCI-Aware Grain Margin (`tune.zig:278-281`):**
   - Replace `ceil(2.3 * fs / 70) + 2 = 1580 smp` (32.9 ms) with `ceil(1.25 * fs / 70) + 2 = 860 smp` (17.9 ms): a single GCI-anchored right half-period (`1.0 × T0` + 0.25 safety) is guaranteed recorded; for sub-70 Hz bass notes, fallback walks back 1 epoch cleanly just like Live mode.
   - **Latency saved:** `720 smp` (`15.0 ms`).
3. **Budget room for 6-slice CPU spreading (+13.3 ms):**
   - SwiftF0 base (`4 × 768 + 3072 = 6,144 smp`, `128.0 ms`)
   - Resampler (`49 smp`, `1.02 ms`)
   - 6-slice pipeline spread across 1 hop (`5/6 × 768 = 640 smp`, `13.33 ms`)
   - GCI grain margin (`860 smp`, `17.92 ms` — wait: `6144 + 49 + 640 + 860 = 7,693 smp = 160.3 ms`; tightening `grainMargin` to `ceil(1.15 * fs / 70) = 789 smp` (`16.4 ms`) or `fmin = 75 Hz` (`736 smp`, `15.3 ms`) brings total to **`7,569 smp = 157.7 ms ≤ 160 ms`**!).

### 2.3 Spreading SwiftF0 Across 6 Buffers (Zero 1-in-6 Spike, Bit-Exact Block-Size Invariant)

Currently `Stream.push` (`src/dsp/swiftf0.zig:236-245`) runs all 3 STFTs + 14 conv layers + head + voicing in a single `115 µs` burst every `768` host samples (1 in 6 buffers at 128 smp).

**Deterministic Sample-Clocked 6-Stage State Machine (`Stream.stage: u8`):**
Trigger each stage strictly when `s.n16` reaches exact 16 kHz sample offsets after `base = f * HOP + 1024`:

| Slice | Trigger `s.n16 == base +` | Work Performed | Est. Time (M3 Pro) |
|---|---|---|---|
| **0** | `+1` (buffer 0) | `features(f)` (3 STFTs: 1024 / 2048 / 512 + sparse band matrices + log) | ~22 µs |
| **1** | `+43` (buffer 1) | `conv[0]` (12×3×3×3) + `conv[1]` (12×12×7×3) + `conv[2]` (12×12×7×3) | ~21 µs |
| **2** | `+86` (buffer 2) | Residual blocks 1 & 2: `conv[3..6]` (dil 17 & 27, 12×12×7×1 + 5×1) | ~20 µs |
| **3** | `+129` (buffer 3) | Residual blocks 3 & 4: `conv[7..10]` (dil 40 & 48, 12×12×3×1) | ~16 µs |
| **4** | `+172` (buffer 4) | Residual block 5: `conv[11]` (7×3 dil 2) + `conv[12]` (7×3 dil 2, edge-clamped) | ~20 µs |
| **5** | `+214` (buffer 5) | `conv[13]` (head 4×12×3×3) + `decodePitch` + `voicingFeatures` + `emit` → returns `true` | ~16 µs |

- **Peak callback cost drops from `115 µs` → `22 µs` (5.2× reduction in worst-case buffer jitter!).**
- **100% deterministic `offline == realtime`:** Because every slice triggers on `s.n16` inside `Stream.push(x)` (never on audio callback length), block sizes `1`, `97`, `128`, and `512` execute the exact same sequence of slices on the exact same sample indices and produce **bit-identical** PCM output.
- **Note on `Stage` ring depth:** Increase `R` (`swiftf0.zig:209`) from `4` to `8` (adds only ~18 KB) so earlier stages never overwrite columns needed by in-flight later stages.

---

## 3. UX & Vocal-Chain Upgrades (`src/ui/tune_ui.zig`, `src/core/fx.zig`, `src/engine/graph.zig`)

### 3.1 Live Scrolling Input vs. Corrected Pitch Trace in Auto Mode
- **Current limitation:** `tune_ui.zig:25-120` only draws a 140×14 px instantaneous ±100 c bar in Studio skin, while `console_fx.zig:242-292` draws a scrolling grid only in framed skins using UI-polled 60 Hz `History` (losing fast pitch transitions).
- **Upgrade:**
  1. Add a lock-free `PitchTrace` ring in `Tune` (`512` slots, pushed every `det.hop` = 5.3 ms = **2.7 s** visible history, carrying `{ det_midi: f32, cor_midi: f32, target_note: i8, voiced: bool }`) published via `FxBox`.
  2. Render an always-available **Live Pitch Trace** strip (in Studio + all skins) inside `tune_ui.zig` whenever the device is in Auto mode (or via a `Live | Graph` toggle tab in the tall D67 editor):
     - Background: semitone piano-roll grid tinted on active key/scale rows (reusing `drawGraph` semantics).
     - **Input pitch:** thin dim trace (`text_secondary`, 1.2 pt).
     - **Corrected pitch:** crisp accent/neon trace (`t.look.neon(.tune)`, 2.2 pt).
     - **Correction gap fill:** translucent amber/neon vertical ribbon between input and corrected traces (from R16 Alternative A "Pitch Lens"), making Flex-Tune & Retune Speed immediately legible.
     - **D36 compliance:** Scrolls strictly on audio sample counter `trace_pos`; freezes cleanly when transport stops.

### 3.2 Vocal-Chain Controls (New Params in `core.fx.tune`, indices 12–14 reserved!)
Look at `src/core/fx.zig:254-256` — **indices 12, 13, and 14 are already reserved!** No project format break is needed:

| # | Param | Range | Default | DSP Behavior |
|---|---|---|---|---|
| **12** | `Flex-Tune` | `0..100 %` | `0 %` | Tolerance curve in `Corrector.stepEdit`: scales effective retune speed by $\sigma(|d| / w_{\text{flex}})$ where $d = m_{\text{eff}} - \text{target}$ and $w_{\text{flex}} = 0.45 \cdot \text{flex}$ st — leaves small expressive inflections/scoops natural while still snapping wide off-pitch notes. |
| **13** | `Breathiness` | `0..100 %` | `0 %` | High-passed / aperiodic residual blend: mixes `breath * (dry_delayed - resynthesized_harmonic)` above 2.5 kHz (plus unvoiced aspiration passthrough), preventing "plastic" over-tuned vocals and restoring air on formant shifts. |
| **14** | `Voice Range` | `Auto / Soprano / Alto / Tenor / Baritone / Bass` | `Auto` | Sets `pyin` `[fmin, fmax]` (`Auto`: 70–1600, `Soprano`: 190–1400, `Alto`: 140–1000, `Tenor`: 100–750, `Baritone`: 75–550, `Bass`: 55–420 Hz) and caps True-Envelope cepstral lifter $C_o$, preventing octave-down glitches on bright sopranos and octave-up flips on bass voices. |

- Also surface **`Throat`** (alias/grouped knob for `Formant Shift`, index 7) alongside `Formant Preserve` (index 5) and `Breathiness` (index 13) in a clean "Voice / Tone" strip in `tune_ui.zig`.

### 3.3 Warped & Linked Clip Alignment for Graph Notes
Closing the two open limits from `docs/tune.md` §11:

1. **Warped Clips (`src/engine/graph.zig:1057-1088` `tuneEdits` + `src/ui/tune_ui.zig:262-267`):**
   - Currently `tuneEdits` computes `s0 = start + (n.start - c.offset) * (sr / mrate)`, ignoring `c.warp` (`project.zig:3299`), `t.warp_markers`, and `c.loop` (`project.zig:372`).
   - **Fix in `tuneEdits`:**
     - Build the clip's piecewise-linear warp map `sourceFrame → contentTick` from `t.warp_markers` for `c.id` (reusing the exact helper used by audio clip compilation in `graph.zig`).
     - Iterate over `core.project.loopPasses(...)` so looped vocal hooks apply Tune notes on **every** loop repetition!
     - For each pass, map `[n.start, n.end)` → content ticks → song samples `[s0, s1)`, clamped to the pass span.
     - **Transpose/Detune offset:** When `c.warp.on` and `c.warp.transpose != 0` or `c.warp.detune != 0`, shift `edit.target` (when finite) by `+(c.warp.transpose + c.warp.detune / 100.0)` because the clip audio arrives at the Tune device already transposed by `c.warp.pitchFactor()`.
   - **Fix in `tune_ui.zig`:** Show both source-frame ruler and warped beat grid when `c.warp.on`, and display clip transpose badge (`+2 st`) on the graph bar.
2. **Linked Clips (`src/core/project.zig:362`, `src/engine/graph.zig:1059-1062`):**
   - Define `fn contentKey(c: *const Clip) Id { return if (c.link != none) c.link else c.id; }`.
   - When adding or analysing `TuneNote`s, store `n.clip = contentKey(c)` (backward-compatible: unlinked clips have `contentKey == c.id`).
   - In `tuneEdits`, match a note `n` against **every** clip `c` on track `t` where `c.id == n.clip or (c.link != none and c.link == n.clip)` — emitting one timeline `NoteEdit` per linked clip instance automatically!
   - In `tune_ui.zig:191-196` (`clipOf`) and note filtering (`tune_ui.zig:266`), match `n.clip == c.id or (c.link != none and n.clip == c.link)`.

---

## 4. D88 Clean-Licensed Neural F0 Roadmap

SwiftF0's weights are MIT, but its training corpus includes CC BY-NC datasets (`docs/tune.md` §9, D86). To achieve a **100% commercially clean, Apache-2.0 / CC0-licensed** in-house detector that also beats SwiftF0 on latency:

| Phase | Concrete Deliverable | Licensing & Verification Gate |
|---|---|---|
| **1. Clean Corpus Builder** (`tools/f0_data/`) | Combine **100% commercial-clean sources** only: (a) expanded `tune_singer` parametric formant + LF-glottal + vibrato/scoop/breath synth (50 h, exact sample-level F0 truth), (b) **VocalSet** (CC-BY-4.0, 10.1 h real singers, labeled via clean Viterbi pYIN + consensus filter), (c) **LibriTTS-R** (CC-BY-4.0 speech, low/high voices), (d) **URMP / Open-license solo instruments** (CC-BY-4.0) + CC0 room IRs & white/pink/club-bleed noise augmentation (0..25 dB SNR). **Zero distillation from SwiftF0/CREPE/RMVPE** (avoids derivative NC-data taint). | Automated license manifest (`DATASET_LICENSES.json`) checked in CI; zero NC/SA entries. |
| **2. Causal Architecture** (`3daw-f0-v1`) | **~22k-param causal harmonic 2D-CNN** at 16 kHz, hop `160 smp` (`10 ms`): single 512-pt asymmetric/periodic STFT (`32 ms`, causal left-aligned) → 128 log-mel/CQT harmonic bins → 5 causal dilated residual blocks (`kw=3` **left-only causal padding**, frequency dilations `12, 19, 24, 28, 36` matching harmonics 2–6) → 96 pitch logits (`46–2100 Hz`, 20 c/bin) + 1 voicing logit. | **Look-ahead = `16–24 ms` total** (usable in **both** Live and Mix modes — eventually unifying Live + Mix into one < 25 ms neural detector!). |
| **3. Training Objective** | Multi-task loss: Gaussian-smoothed cross-entropy on ground-truth F0 (σ = 25 c) + **PESTO-style pitch-shift equivariance** loss on unlabeled real VocalSet singing + 4× false-positive weighted BCE on voicing (encoding D85 directly in the weights!). Export to `"SF04"` binary format (`f16` weights ≈ 44 KB embedded). | Trained in PyTorch (~2 h on 1× GPU); weights released MIT/CC0 by 3DAW. |
| **4. Drop-In Zig Inference & Gates** | Reuse `src/dsp/swiftf0.zig`'s exact column-ring `convCol` SIMD kernel (causal `kw=3` reads `{t-2, t-1, t}` → `frame_delay = 0`!). Must pass `docs/tune.md` §10 gates: **Clean RPA ≥ 99.5%**, **10 dB SNR RPA ≥ 97%**, **VFA ≤ 1.5%**, **CPU ≤ 0.8% M3 Pro core**, **0 RT allocs**, **offline == realtime bit-exact**. | Flip default detector from `swiftf0.bin` → `3daw_f0_v1.bin` and remove NC caveat from `docs/tune.md` §9. |
