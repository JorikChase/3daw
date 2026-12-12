# D100 render parity: Live vs 3DAW — first run

2026-12-11 · branch `claude/render-parity-df32a0` · Live 12.2.7 Suite (48 kHz engine) driven through
LiveBridge (D126) · tool: [`tools/render-parity/`](../../../tools/render-parity/README.md)

**Verdict: the D100 gate does not pass yet** (still true after rounds 2–6, the device round and round 5's Live pass, §3b–§3h; the controlled tests now match Live bit-exactly for MP3 at 48 kHz and for Beats). Plain audio now matches Live closely: unwarped
audio nulls at −62 dB, and stems at the engine rate are bit-exact. Warped audio at natural speed
matches to −21…−33 dB. Four things still fail, and they fail for known reasons: Beats-mode
warping, Live's own devices and instruments (3DAW does not import them), automation, and
compressed media (m4a, MP3). This
run found and fixed three 3DAW bugs (pan law, clip-edge timing, warp-slope import). Before the
fixes, every panned or centred track was 3 dB off and warped clips drifted.

No audio, project files or project/track names are in the repo. The projects are P1–P5, and
their stems are T01… (tracks, groups), RA/RB (returns) and Main.

## 1. Projects

I scanned 330 of Jorik's `.als` sets (read-only), then chose five whose media was present and
small enough to copy. Each was copied with only its referenced media into a scratch folder.
Media outside the project folder was read in place, read-only. Every render used the scratch
copy; no original was opened or saved.

| | why | content | 3DAW import |
|---|---|---|---|
| **P1** | unwarped audio, no devices: the bit-exact baseline | 5 audio tracks, 1 playing (4 muted), 44.1 kHz media, Main at +6 dB | everything imported |
| **P2** | heavy warping | 19 audio tracks, 754 clips, 530 warped (Beats mode, bent markers), 40 AIFF | Reverb and Delay on the returns skipped (sends are off, so silent anyway) |
| **P3** | groups, natural-speed warping | 6 audio + 3 groups (nested), 48 warped clips (Complex/Beats, straight), 19 take lanes, Glue Compressor on a group | Glue skipped; 1 m4a file can't be read |
| **P4** | MIDI with Live instruments | 5 MIDI tracks (Grand Piano/Operator/Collision racks), 2838 notes, 18 take lanes | Live instruments are not imported, so those tracks are silent |
| **P5** | effects-heavy plus automation | 17 audio + 5 groups, 2327 clips (1823 warped, 1693 bent), 42 devices (Amp, Cabinet, Compressor, Glue, Corpus, Echo, Multiband, Max devices…), 18 automated parameters | 5 EQ Eight imported; 37 devices, 18 automations and 84 clip fades skipped; 7 files in unsupported formats |

## 2. Method

- **Live side.** Live's API cannot export, so each set gets one real-time pass. One new audio
  track per source records every track, group and return at *Post Mixer* (fader and pan
  applied, sends not). One more track records *Resampling* (Main). All are armed for
  arrangement recording with punch in/out on the range, and the transport plays from 0. Every
  stem lands sample-aligned in one pass, as 24-bit files.
  - **Recorder check:** a single-sample click at 48 kHz came back bit-exact at the right sample.
  - **Range:** P1 was rendered whole (268 beats); P2–P5 were rendered over beats 0–192 (96 s).
- **3DAW side.** A private headless instance (`--headless --no-audio --no-plugin-scan`, its own
  prefs) ran `project_open_als` on the same scratch copy. Then `render_export` (mode `all`,
  f32, no dither) rendered the same tick range.
- **Comparison.** `parity cmp` reports the integer and sub-sample lag, the null
  (residual ÷ reference, dB), Pearson correlation, gain-matched null, BS.1770 loudness and the
  worst 1-second window.
  - **Main is clamped to the 24-bit range first** (`clip`). Live's recorder clips at 0 dBFS:
    P1's Main peaks at +5.5 dBFS in a float render.
  - `parity lagmap` shows where timing drifts.

### Tolerances (proposed gate)

| category | expected | gate |
|---|---|---|
| A. unwarped audio at the engine rate, no devices | bit-exact | every sample within ½ LSB of 24-bit |
| B. unwarped audio, other sample rate (SRC) | the two resampling kernels differ (Live's has smaller side lobes), and 3DAW's tick grid moves the clip start ≤ 0.02 samples | null ≤ −55 dB |
| C. warped audio at natural speed (straight warp at the set tempo) | Live runs its warp engine anyway: ≈ 0.8-sample offset, small level ripple | null ≤ −20 dB, corr ≥ 0.995, \|lag\| ≤ 1 |
| D. stretched audio (any warp mode, ratio ≠ 1) | different algorithms | ΔLUFS ≤ 0.5, corr ≥ 0.9, no segment > 5 ms off |
| E. Live devices / instruments / automation / fades | not imported yet | fails until implemented; not toleranced |

## 3. Results (after the fixes)

| | stems compared | pass | fail, and why |
|---|---|---|---|
| P1 | 1 sounding + Main | **2/2** (B: −61.8 dB, corr 1.0000, ΔLUFS 0.00) | – |
| P2 | 19 + Main | **10/19** at C/B level (−38…−68 dB, corr ≥ 0.9999) | 9 tracks: Beats-mode warped clips. 3DAW starts each one 80 samples early; slices that start mid-sample land up to 1536 samples (32 ms) off. Loudness still within 0.5 LU. |
| P3 | 6 sounding + Main | **6/6** at C (−21…−33 dB, corr ≥ 0.996) | T01 silent in 3DAW: its media is .m4a (AAC), which 3DAW can't decode; so Main fails (corr 0.78) |
| P4 | 4 sounding + Main | 0 | all instruments are Live instruments, which aren't imported (silent) |
| P5 | 22 + Main | 0 | 7 source files are MP3, which 3DAW can't decode: their tracks and the 2 groups above them are silent (8 stems; T20 is silent in 3DAW too, cause not traced). 4 tracks are silent in Live but sound in 3DAW, most likely through the 18 skipped automations. The rest differ by the skipped Live devices (Amp, Cabinet, Glue, Corpus…) and stretched warps. Main: corr 0.01, +10.5 LU in 3DAW (gated loudness; rms +1.9 dB) |

Per-stem numbers (null and worst window in dB relative to the reference; lag in samples, test
vs reference, with the sub-sample estimate):

#### P1

| stem | kind | ref rms | 3DAW rms | null dB | corr | lag (frac) | ΔLUFS | worst 1 s |
|---|---|---|---|---|---|---|---|---|
| T01 | track | -17.6 | -17.6 | -61.8 | 1.0000 | 0 (+0.01) | +0.00 | -52.6 @ 96 s |
| T02–T05 | track (muted) | silent | silent | – | – | – | – | – |
| Main | master | -12.1 | -12.1 | -61.8 | 1.0000 | 0 (+0.01) | +0.00 | -52.6 @ 96 s |

#### P2

| stem | kind | ref rms | 3DAW rms | null dB | corr | lag (frac) | ΔLUFS | worst 1 s |
|---|---|---|---|---|---|---|---|---|
| T01 | track | -26.3 | -26.3 | -38.5 | 0.9999 | 0 (-0.00) | +0.01 | -26.2 @ 28 s |
| T02 | track | -33.9 | -33.9 | -43.9 | 1.0000 | 0 (-0.00) | +0.00 | -43.9 @ 1 s |
| T03 | track | -27.1 | -27.1 | -66.6 | 1.0000 | 0 (-0.01) | +0.00 | -64.6 @ 30 s |
| T04 | track | -33.4 | -33.4 | -67.8 | 1.0000 | 0 (-0.00) | +0.01 | -51.7 @ 3 s |
| T05 | track | -26.9 | -26.9 | -50.7 | 1.0000 | 0 (-0.00) | +0.01 | -49.3 @ 30 s |
| T06 | track | -32.8 | -32.8 | -66.6 | 1.0000 | 0 (-0.00) | +0.00 | -53.2 @ 4 s |
| T07 | track | -30.4 | -30.4 | -42.5 | 1.0000 | 0 (-0.00) | +0.01 | -42.4 @ 31 s |
| T08 | track | -26.7 | -26.7 | -56.5 | 1.0000 | 0 (-0.01) | +0.00 | -52.9 @ 32 s |
| T09 | track | -23.8 | -23.8 | -17.5 | 0.9911 | 735 | +0.02 | -10.3 @ 23 s |
| T10 | track | -25.8 | -25.8 | -56.2 | 1.0000 | 0 (-0.01) | +0.00 | -51.0 @ 10 s |
| T11 | track | -20.8 | -20.8 | -14.9 | 0.9837 | 0 (-0.01) | -0.01 | +4.4 @ 87 s |
| T12 | track | -18.2 | -18.1 | -0.8 | 0.5827 | 0 | +0.34 | +3.9 @ 81 s |
| T13 | track | -23.6 | -23.4 | +0.6 | 0.4391 | -78 | +0.47 | +3.7 @ 85 s |
| T14 | track | -21.2 | -21.0 | +3.0 | 0.0239 | -82 | +0.16 | +4.4 @ 6 s |
| T15 | track | -24.1 | -24.1 | +2.3 | 0.1576 | -78 | +0.36 | +4.0 @ 31 s |
| T16 | track | -21.8 | -21.8 | -5.6 | 0.8638 | 0 | +0.01 | +3.6 @ 91 s |
| T17 | track | -28.0 | -27.9 | +0.6 | 0.4397 | 349 | -0.22 | +22.0 @ 34 s |
| T18 | track | -25.4 | -25.3 | -3.1 | 0.7587 | 93 | +0.05 | +5.2 @ 25 s |
| T19 | track | -23.1 | -23.0 | +0.4 | 0.4495 | 0 | +0.08 | +4.8 @ 39 s |
| RA, RB | return (sends off) | silent | silent | – | – | – | – | – |
| Main | master | -11.1 | -11.0 | +2.1 | 0.2095 | -77 | +0.18 | +6.1 @ 54 s |

The lag map of T14: lag 0 and corr 1.000 for the first minute (unwarped clips and Beats clips
starting at the sample start), then −80 samples on every Beats clip, and +1536 samples on clips
whose loop starts 1 beat into the sample.

#### P3

| stem | kind | ref rms | 3DAW rms | null dB | corr | lag (frac) | ΔLUFS | worst 1 s |
|---|---|---|---|---|---|---|---|---|
| T01 | track (m4a media) | -22.3 | silent | – | – | – | – | – |
| T02 | group | -20.3 | -20.3 | -25.7 | 0.9987 | 1 (+0.84) | +0.01 | -15.8 @ 4 s |
| T03 | group (nested in T02) | -20.3 | -20.3 | -25.7 | 0.9987 | 1 (+0.84) | +0.01 | -15.8 @ 4 s |
| T04 | track | -22.3 | -22.3 | -33.2 | 0.9998 | 1 (+0.84) | +0.00 | -13.5 @ 95 s |
| T05 | track | -24.4 | -24.4 | -25.5 | 0.9986 | 0 (+0.39) | +0.01 | -19.6 @ 4 s |
| T06 | group (muted) | silent | silent | – | – | – | – | – |
| T07 | track | -23.1 | -23.1 | -29.1 | 0.9994 | 0 (-0.24) | +0.01 | -21.9 @ 71 s |
| T08 | track | -24.6 | -24.5 | -21.2 | 0.9963 | -1 (-0.71) | +0.00 | -8.7 @ 36 s |
| T09 | track (muted) | silent | silent | – | – | – | – | – |
| RA, RB | return (sends off) | silent | silent | – | – | – | – | – |
| Main | master | -18.1 | -20.3 | -4.1 | 0.7831 | 1 (+0.84) | -0.59 | 0.0 @ 18 s |

Before the warp-slope fix, P3's stems had corr 0.25–0.33 and nulls of +1 dB (drifting by about
1.5 samples per second).

#### P4

| stem | kind | ref rms | 3DAW rms | result |
|---|---|---|---|---|
| T01–T03 | MIDI, Live instrument racks | -39.3 / -36.2 / -30.3 | silent | instrument not imported |
| T04 | MIDI, Live instrument | -85.5 (nearly silent in this range) | silent | instrument not imported |
| T05 | MIDI, no instrument | – | silent | – |
| T06, T07, RA, RB | audio / returns, empty in range | silent | silent | – |
| Main | master | -28.9 | silent | – |

#### P5

| stem | kind | ref rms | 3DAW rms | null dB | corr | lag | ΔLUFS | worst 1 s |
|---|---|---|---|---|---|---|---|---|
| T01 | track | -32.3 | silent | – | – | – | – | – |
| T02 | track | -47.1 | silent | – | – | – | – | – |
| T03 | track | -46.5 | silent | – | – | – | – | – |
| T04 | track | -38.9 | silent | – | – | – | – | – |
| T05 | track | -34.0 | silent | – | – | – | – | – |
| T06 | track | -21.8 | silent | – | – | – | – | – |
| T07 | track | -26.9 | silent | – | – | – | – | – |
| T08 | track | -46.6 | silent | – | – | – | – | – |
| T09 | track | silent | silent | – | – | – | – | – |
| T10 | track | silent | -45.7 | – | – | – | – | – |
| T11 | track | silent | silent | – | – | – | – | – |
| T12 | track | silent | -48.8 | – | – | – | – | – |
| T13 | track | silent | -48.6 | – | – | – | – | – |
| T14 | track | silent | silent | – | – | – | – | – |
| T15 | track | -51.9 | -51.8 | +3.0 | 0.0136 | -1741 | -0.10 | +4.3 @ 93 s |
| T16 | track | silent | -55.8 | – | – | – | – | – |
| T17 | track | -49.5 | -50.7 | -4.8 | 0.8191 | -1 | -1.32 | -4.8 @ 95 s |
| T18 | track | -17.1 | -16.7 | +3.3 | -0.0075 | -4800 | -0.25 | +7.0 @ 92 s |
| T19 | track | -17.2 | -16.7 | +3.3 | 0.0041 | -11 | -0.29 | +7.1 @ 92 s |
| T20 | track | -35.2 | silent | – | – | – | – | – |
| T21 | track | silent | silent | – | – | – | – | – |
| T22 | track | silent | silent | – | – | – | – | – |
| RA | return | silent | silent | – | – | – | – | – |
| RB | return | silent | silent | – | – | – | – | – |
| Main | master | -18.6 | -16.7 | +4.1 | 0.0076 | -9 | +10.48 | +6.6 @ 92 s |

For the P5 rows where Live is silent and 3DAW is not (T10, T12, T13, T16), the most likely cause is skipped automation (mixer or device). Not traced per track.

## 3b. Round 2 (branch `claude/render-parity-2`): what still failed, steps (a)–(d)

Same Live renders as round 1 (nothing in the sets changed). Only the 3DAW side was rebuilt and
re-rendered after each step.

| step | change | effect on the parity numbers |
|---|---|---|
| (a) compressed media | `.als` import decodes MP3 / AAC (m4a) / FLAC / ALAC… to WAV through the app's AudioToolbox decoder (`Options.decode`) | P3: the m4a track plays (lag 0, corr 0.97 before its Glue); P3 Main corr 0.78 → 0.97. P5: all 7 MP3s play. |
| (b) automation | Live Volume / Pan envelopes become 3DAW track-gain / track-pan lanes | P5: 1 of 18 automations imported (the only mixer one); the other 17 target devices and are still skipped |
| (c) Beats | a sped-up Beats clip whose loop starts past the sample start opens a slice at its own first frame | P2 T11 null −14.9 → −38.1 dB (corr 0.9837 → 0.9999); T14's mid-sample clip lag +1536 → 0; no stem got worse |
| (d) Live devices | Compressor, Glue, Delay, Reverb, Limiter, Saturator → 3DAW devices with Live's main settings | P3: Glue imported, but ours compresses ~10 dB harder than Live's on that track (T01 −8.1 LU vs Live; Main corr 0.97 → 0.92). P5: 16 devices mapped, 21 still skipped. |

New findings, not fixed (they need controlled tests in Live, which was not available after
round 1):

- **MP3 start offset.** Decoded MP3 tracks sit ~575 samples (at 48 kHz) early against Live:
  P5 T05–T07, lags −570…−579. A test MP3 encoded with 3DAW's own encoder puts its click 528
  samples late through AudioToolbox, at both 44.1 and 48 kHz (encoder plus decoder delay). Live's
  placement of the same file is the missing number.
- **24 kHz MP3s are 6–13 dB louder** in 3DAW than in Live (P5 T02, T03), with large lags. A
  rate or length mismatch for MPEG-2 files is suspected.
- **Glue calibration.** Live's Glue reduces P3 T01 by ~2 dB at threshold −17 dB, ratio 4,
  attack 1 ms; our compressor with the same numbers reduces ~10 dB. Glue's threshold, knee and
  detector need measuring with a test signal.
- **Beats.** Clips that start at the sample start still lead Live by 56–80 samples. Slowed-down
  clips keep the running slice; that rule is provisional until a Beats click test.
- **Placeholders.** Live devices with no 3DAW counterpart are still dropped. Keeping them as
  placeholder devices that carry Live's state (for export back to Live) needs a new device kind
  across core, engine, file format, collab and UI.

Net change on Main: P3 null −4.1 → −7.8 dB, corr 0.78 → 0.92. P5 Main is still uncorrelated
(0.04): its tracks run through Corpus, Erosion, Max devices and other effects that aren't mapped.

## 3c. Round 3 (branch `claude/render-parity-3`): controlled tests in Live

Live was free again (Jorik's set closed), so each open question got a small test set of our own
signals: our own MP3 clicks, a 24 kHz MP3, a 1 kHz level staircase through Glue, and decaying
2 kHz clicks warped in Beats. It ran on the P1 scratch copy in Live, launched in the background,
and the same set was built as a hand-written `.als` for 3DAW, so the importer is exercised too.
Before / after are against Live's recording of that set:

| test | before | after | what it showed, what changed |
|---|---|---|---|
| MP3 48 kHz clicks | 529 frames early | **bit-exact** (−304 dB) | Live keeps the MP3 decoder delay (click 1057 frames late); AudioToolbox trims it (528). The import now pads decoded MP3s by 529 frames. AAC needs no offset. |
| MP3 44.1 kHz clicks | 576 samples early | lag 0, −22 dB | same; the rest is the two resamplers on a broadband click |
| MP3 24 kHz | "6–13 dB loud" | −45 dB, corr 0.99998, same LUFS | no level bug: the P5 difference came from its devices and automation. The apparent misalignment was the comparison tool picking its window past the end of the 3DAW render (fixed in the tool). |
| Glue (thr −17.1, ratio 4, attack 1 ms, release .6) | GR up to 0.75 dB too much, release 2.7× too slow | −33 dB, corr 0.9998, +0.07 LU | Glue = soft knee ~10 dB, threshold ~1.1 dB over the knob (peak terms), release τ ≈ 0.375 × the knob. Calibrated: RMS detection, threshold +1.1 − 3 dB, knee 10, release × 0.375. Within 0.4 dB of Live's static curve and 0.1 dB on release. |
| Beats, natural speed | – | **bit-exact** (−326 dB) | – |
| Beats 1.33×, clip starting mid-slice | 6 samples late | **bit-exact** (−327 dB) | Live puts each detected transient on its warped time and plays the detector's 0.5 ms pre-roll before it; 3DAW anchored the pre-roll start. Also confirms round 2's clip-start rule. |

On the five projects:

- **MP3 (P5):** T06 −3.8 → −17.6 dB (corr 0.79 → 0.99), T07 −7.4 → −12.3 dB, MP3 lags ~575 → ~0.
- **Glue (P3):** T01 −8.1 → −5.6 LU against Live, Main corr 0.92 → 0.94. On this dense mastered
  track ours still compresses harder; the sine staircase can't tell more (a crest-factor test can).
- **Beats (P2):** the remaining ~80-sample lead on T12–T15 is not the anchoring:
  the click tests match bit-exactly. At 1.31× it means Live's onsets on those samples sit ~340
  source frames (~7.7 ms) later than our detector's, a detection difference on soft attacks.
  Live's API doesn't expose its transient positions, so the next test needs soft-attack samples.
- **Placeholders:** Live devices 3DAW has no version of are now kept as `live` plug-in placeholders
  (P5: 21, P4: 4). They pass audio through, keep the device's own `.als` XML, and `.als` export
  writes them back with their automation ids renumbered. Live instruments go in the instrument
  slot (silent); MIDI effects are still skipped. The missing-plug-ins dialog ignores them.

## 3d. Round 4 (branch `claude/render-parity-4-c04f17`): automation, MIDI effects, Glue, soft onsets

Live was free for about 25 minutes. All tests ran in my own scratch set (a copy of P1's `.als`, P1's tracks
muted), with my own signals and MIDI, launched in the background. On quitting, the save prompt for
that set was answered with Don't Save; the file is unchanged.

| step | what changed | effect |
|---|---|---|
| 1. device-parameter automation | Envelopes on EQ Eight, Compressor, Glue, Delay, Reverb, Limiter and Saturator parameters become lanes on their 3DAW devices. Each event goes through the same per-parameter mapping as the device's static settings (`als_devices.paramReal`). Utility Gain/Balance envelopes and the track's own Volume/Pan merge into one gain/pan lane (summed at every breakpoint). Devices kept as placeholders keep their envelopes in their state file. Export writes gain/pan and device lanes as Live envelopes, and writes placeholders' envelopes back with renumbered targets. | P5: 8 EQ Eight envelopes imported, 9 (Corpus, Erosion) kept, 0 skipped (was 17). They all start at beat ~380, past the 0–192 range we compare, so P5's numbers don't move. Bug fixed on the way: a static Utility on a track with Volume automation used to lose its gain. |
| 2. MIDI effects | Live's MIDI effects are now kept as placeholders (with their automation) instead of dropped. Export puts them back in front of the instrument. The engine plays **Pitch** and **Note Length** as captured from Live (below). The others pass notes through. | None of P1–P5 has a top-level MIDI effect. P4's two Velocity devices sit inside instrument racks, which are kept whole. Across Jorik's 330 sets, MIDI effects appear in 6. |
| 3. Glue | The model was re-fitted on dense signals (below), and **Compressor/Glue sidechains now import**. | **P3 T01: −5.6 LU → +0.14 LU, null −31.5 dB, corr 0.9998. P3 Main: corr 0.94 → 0.9911, null −17.5 dB.** P3's Glue is keyed from the vocal track's Post FX in Live: it ducks. The round-3 "dense music" gap was this missing sidechain, not the compressor model. |
| 4. P2 soft onsets | Measured, not matched yet (below) | – |

**MIDI capture (step 2).** Each effect ran on its own MIDI track, recorded at Post FX into another MIDI
track. The source was 21 notes at keys 20 + 5i, with 7 velocities and 5 lengths.

- **Pitch:** Lowest…Lowest+Range filters the *input* key. In Block mode, inputs outside it are
  dropped: +7 with 50…+30 passed inputs 50–80 as 57–87. The output is clamped to 127, not
  dropped. A note that then runs into a later note of the same key is cut where that note starts.
- **Note Length:** at its defaults (trigger Off = note-on, unsynced, 100 ms, gate 100 %), every
  note lasts Time × Gate.
- **Velocity:** at its defaults it is the identity, except velocity 1 → 1.99. With Drive 0.5 and
  Out 20…100 its curve is between x^0.37 and x^0.41. It isn't modelled, and the device passes
  notes through.

The engine applies Pitch and Note Length to the compiled notes
(`engine/midi.zig liveMidiFx`), with their settings on the placeholder (`core.fx.liveMidiSpecs`).
Unsupported modes are switched off and the device passes notes through: Fold/Limit, scale
degrees, a note-off trigger, a synced length. The unit test replays this capture.

**Glue on dense signals (step 3).** The input was pink noise at five levels, sines from 40 Hz to
5 kHz at one RMS, loud bursts of 50 ms to 3 s each followed by a quiet probe, and kicks over noise.
It ran through P3's settings (threshold −17.1, ratio 4, attack 1 ms, release .6), then through
attack 10 ms, release .2.

| GR (dB), attack 1 ms / release .6 | pink −24 | −18 | −12 | −6 | sine −12 rms | kicks+pink |
|---|---|---|---|---|---|---|
| Live | −0.77 | −3.85 | −7.69 | −11.91 | −5.49 (all four frequencies) | −6.90 |
| round-3 model (RMS 10 ms) | −0.31 | −2.70 | −6.98 | −11.48 | −5.26 … −5.79 | −6.90 |
| round-4 model (peak) | −0.91 | −3.77 | −7.75 | −12.02 | −5.39 (flat) | −6.81 |

- **No sidechain filter:** the same GR at 40 Hz and at 5 kHz.
- **The release isn't program-dependent:** the recovery after a 50 ms burst equals the recovery
  after a 3 s burst.
- **The detector follows peaks:** noise gets 2.2 dB more GR than a sine of the same RMS.
- **New mapping:** peak detection, threshold = knob + 0.64 dB, attack ≈ 2.25 × the knob,
  release τ = 225 ms × (knob / 0.6 s)^0.586. That gives τ = 226 ms at .6 and 118 ms at .2, so
  round 3's "0.375 × the knob" held at .6 only.
- **The second run** (attack 10 ms, release .2) agrees within 0.3 dB, except kicks (−4.43 Live
  vs about −3.7).
- **3DAW's render of the test set against Live's:** null −26.6 dB, corr 0.9989, ΔLUFS +0.02.

**Soft onsets in Beats (step 4).**

- **Test set:** tone bursts (220 Hz + 1 kHz) and noise bursts, with linear attacks from 0 to
  60 ms, at −6 and −26 dBFS. They were warped in Beats at 1.31× (P2's ratio), at 48 and 44.1 kHz.
- **How the onset is read:** Beats copies each slice sample for sample, so the output position
  of each burst's peak gives where Live put the transient.
- **Hard attacks (≤ 5–8 ms):** Live's transient is at the burst start, as the click tests showed.
  Ours lands 40–113 frames (0.8–2.4 ms) late on 1–5 ms ramps.
- **Soft attacks:** Live's transients come from a small set of times, identical in ms at 44.1 and
  48 kHz: 4.4, 7.2, 13.4, 16.0, 22.3, 27.7, 36.5 and 40.9 ms into the burst.
  - They depend on the ramp and on level. A 10–25 ms ramp at −6 dB gives 7.2 ms. 35 ms gives
    27.7, and 40–60 ms gives 36.5. At −26 dB the same ramps land later: 8 ms → 7.2, 20–30 ms → 16.0.
  - Every one of those times is a *quiet region* of the tone, where the two partials cancel:
    two or three near-zero samples close together. Isolated zero crossings in loud surroundings
    are never picked.
- **What that says:** Live starts a slice at the quietest short-window point before the transient
  it detected. Its coarse detection on slow attacks lands well inside the attack (7–40 ms).
- **Our detector:** it fires earlier (2–8 ms) and refines to the first steep sample, so on P2's
  soft attacks Live is ~340 frames later than us.
- **Why it isn't changed:** moving our refinement to "quietest point before" would fix the short
  ramps but make P2 worse. The coarse rule has to be found first.

**Not changed in the other sets.** P2 (no Beats change). P5 (its automation starts after the
compared range). P4 (Live instruments).

## 3e. Live's own devices, device by device (branch `claude/live-devices-cffcda`)

Goal: Live's instruments and effects should sound like Live in 3DAW. Each device was modelled from
Live's manual and from measurements of Live's output on our own test signals (sweeps, impulses,
1 kHz steps, noise, MIDI notes), rendered in Live 12.2.7 on a scratch copy of P4. Nothing was
decompiled; only the `.als` XML values of the sets were read. Tools: `tools/live-devices/`
(`lab` measurements, `fmrender` offline FM renders, `eqfit` EQ fitting).

### Which devices matter (P1–P5, active instances)

| device | instances (on) | on which stems | sounding in Live? | status after this round |
|---|---|---|---|---|
| Simpler (multisample, in racks) | 16 (2 Grand Piano racks × 8) | P4 T01, T02 | yes (−39 / −36 dBFS) | **mapped**: rack → 3DAW sampler, calibrated |
| Instrument Rack (+ macros) | 4 | P4 T01, T02 | yes | **mapped**: flattened, macros evaluated |
| MIDI Velocity (in rack) | 2 | P4 T01, T02 | – | **mapped**: measured curve applied to notes |
| Operator | 1 | P4 T03 | yes (−30 dBFS, loudest P4 stem) | **mapped**: new FM synth, calibrated |
| Reverb | 7 | P2–P5 returns, P4 racks, P5 T03 | P4 racks (7.7 % wet), P5 T03 | mapped in round 2 (3DAW's reverb) |
| Glue Compressor | 7 | P3 T01, P4 racks, P5 ×4 | P3, P5 | calibrated in round 3 (P4 racks: macro sets it off) |
| EQ Eight | 7 | P4 racks, P5 ×5 | yes | mapped (M4); rack macros now evaluated |
| Cabinet | 4 | P5 T02, T05, T09, T10 | T02, T05 | **mapped**: fitted 3DAW EQ per setting |
| Compressor | 3 | P5 T04, T05, T09 | yes | mapped (round 2) |
| Corpus | 3 | P5 T02, T04, T09 | T02, T04 | measured, not modelled yet |
| Utility | 2 (in racks) | P4 T01, T02 | – | gain/balance folded; width/mono/bass mono/phase **measured** (exact laws below) |
| Dynamic Tube | 1 | P5 T04 | yes (quiet) | measured: linear below −8 dBFS peak at P5's setting; placeholder |
| Auto Filter | 1 | P5 T08 | yes | not measured; the biggest P5 gap (+18.7 LU) |
| Grain Delay, Erosion, Overdrive, Shifter, Echo, Multiband Dynamics | 1 each | P5 T09–T22 | silent in the rendered range | placeholders |
| Max devices (Shaper, LFO) | 3 | P5 T02, T15 | yes | out of scope (Max for Live) |
| Collision | 1 | P4 T04 | −85 dBFS (nearly silent) | placeholder |

Echo, Amp and Multiband Dynamics, guessed as top effects, turned out to be off or on silent tracks
in P1–P5; Corpus, Cabinet and Auto Filter matter more there.

### Method

- **Live side:** one background session on a scratch copy of P4 (`P4lab`: P4 with our own test
  notes, written into the `.als`), plus test tracks built through LiveBridge. 20 effect tracks
  play our probe file (impulse, 6 s log sweep at −12 dBFS, 1 kHz staircase −36…0 dBFS, 3 s
  decorrelated noise). 18 Operator tracks and 3 Grand Piano variants play our note pattern (a
  velocity sweep on C3, a key sweep at velocity 100, a chord, low and high keys at four
  velocities). One MIDI track records a MIDI Velocity device's output. Every stem was recorded
  at Post Mixer in one pass. A second short pass recorded finer velocity sweeps.
- **3DAW side:** `project_open_als` + `render_export` of the same `.als` (headless), or the DSP
  driven directly with the same values (`fmrender`, `eqfit apply`).
- **Measurements:** `parity cmp`, plus per-note RMS, 1/6-octave transfer functions, partial
  frequencies and levels (Goertzel), and L/R correlation.
- **Clipping:** some Operator test stems peaked over 0 dBFS. Live's recorder clips at 0 dBFS, so
  only unclipped notes were used for fitting.
- **Incident:** the test pass played through the studio speakers at full level, because the
  Main fader of the scratch set was left at 0 dB. Live was stopped and suspended. From now on,
  Main goes to −inf before any playback, and masters are summed offline from stems.

### Devices: what was measured, what 3DAW now does, tolerance

| device | Live behaviour measured (own signals) | 3DAW | tolerance reached |
|---|---|---|---|
| **Operator** | Ratio = coarse × (1 + fine/1000), coarse 0 = 0.5. A full-level modulator = 4π rad of phase modulation (8 harmonics within 0.1 dB at −12 and 0 dB). Osc < Vel = level × (1 + a(2v−1))², within 0.05 dB at 12–100 %. Feedback 2.5 rad at 100 %. Spread: two voices ±9.9 ct, each × 1/√2. Retrigger mode: the key's voice fades for 1 ms, then restarts with Retrig oscillators at phase 0. Routing of algorithms 1, 4, 5, 7, 8, 9 confirmed. | new device kind `fm` (dsp/fm.zig, 62 params) | P4 T03 vs Live: **corr 0.989, null −16.0 dB, ΔLUFS +0.33** (was silent). Most 2 s windows null at −20…−28 dB. Gate: corr ≥ 0.98, \|ΔLUFS\| ≤ 0.5. |
| **Instrument Rack** | Macro mappings (`KeyMidi` channel 16) are linear in stored units, geometric for times (Release 50…8000 ms at 60/127 → 550 ms, as Live shows), and follow the fader for mixer volumes (0.85 = 0 dB). Switches: Min ≤ Max → on inside [Min, Max]; otherwise off inside [Max, Min]. Confirmed by sweeping macros in Live. | flattened on import, macros evaluated | exact against Live's values for every mapped control in P4 |
| **Simpler** (multisample) | Vol < Vel is straight in dB: 0 dB at velocity 70, 50.8 dB per unit of the amount (13 notes, residual ≤ 0.02 dB). Velocity layers are chosen by the whole part of the float velocity. Zone detune, volume and chain volumes as stored. | 3DAW sampler with the hidden "Live laws" params, one zone per sample part | Grand Piano rack, effects off, Vel 0: **corr 0.95, null −10 dB, ΔLUFS −0.1**. Vel 0.8: ΔLUFS −0.1 (corr limited by the key slope below). Gate: \|ΔLUFS\| ≤ 0.5, corr ≥ 0.9. |
| **MIDI Velocity** | the Grand Piano preset's curve (Drive = Compand = −0.165) recorded note by note | applied to the track's note velocities on import | exact at the measured setting; other settings reported |
| **Cabinet** | linear (the 1 kHz steps come out in exact 4 dB steps); no latency; outside Dual mode the output is mono | 3DAW EQ: bands fitted to each measured setting (8 settings, fit error 0.5–1.2 dB RMS at 1/6 octave) plus a side-channel cut | near mics **corr 0.95–0.99, null −10…−18 dB**; far mic (room) corr 0.64–0.86 (magnitude only); P5 T05 ΔLU +9.96 → **+1.03**; T02 +6.65 → **+0.28** |
| **Utility** | width is mid/side (`StereoWidth` 2.0 = 400 % = side × 4); balance uses Live's pan law (0.5 → 0.5412 / 1.3066); phase invert; Bass Mono = 3rd-order Butterworth high-pass on the side at the set frequency (−3 dB at 120 Hz). Residual −125 dB for all but Bass Mono. | gain/balance folded into the track (as before) | laws exact; width, mono and bass mono need a device (plan) |
| **Dynamic Tube** | at P5's setting: linear (±0.01 dB) below −8 dBFS peak, 1 dB of compression and H2 −19.5 dB at 0 dBFS. Drive +12: compression from −11 dBFS RMS up. | placeholder (pass-through) | P5 T04 is quiet: effectively exact there |
| **Corpus** | 3 settings recorded (P5's) | placeholder | – |

### Effect on the parity sets

| | stem | before (round 3) | after |
|---|---|---|---|
| P4 | T01 Grand Piano rack | silent | corr 0.907, null −6.2 dB, ΔLUFS +1.12 |
| P4 | T02 Grand Piano rack | silent | corr 0.911, null −7.3 dB, ΔLUFS +0.42 |
| P4 | T03 Operator | silent | **corr 0.989, null −16.0 dB, ΔLUFS +0.33** |
| P4 | Main | silent | **corr 0.963, null −11.0 dB, ΔLUFS +0.36** |
| P5 | T02 (Corpus → Cabinet → Max) | ΔLUFS +6.65, corr 0.24 | ΔLUFS +0.28, corr 0.40 |
| P5 | T05 group (Cabinet, Compressor) | ΔLUFS +9.96, corr 0.72, null +7.4 dB | ΔLUFS +1.03, **corr 0.91, null −6.7 dB** |
| P5 | Main | ΔLUFS +2.67 | ΔLUFS +1.72 (corr still ~0: Max devices, Auto Filter, Corpus, automation) |

P1–P3 have none of these devices and are unchanged. The P4 piano stems include the rack's Live
Reverb at 7.7 % wet (our reverb stands in) and the rack's EQ Eight band gains from the macros.

### Open (needs Live again, with Main at −inf)

- **Simpler:** a smooth key-dependent level slope (Live +1.7 dB at A0, −2.8 dB at key 106,
  against 3DAW, identical spectra). Also Vol < Vel at amounts other than 0.8, the filter laws (only
  Morph at X 0 measured: near transparent), and the envelope slopes.
- **Operator:** routing of algorithms 0, 2, 3, 6, 10, the Tone control (at 0 it lowers the
  modulation index; ≥ 0.7 is transparent at C3), the Time control, and the LFO.
- **Grand Piano racks:** the "Upper" Simplers map Release over a longer range (50…60000 ms) than
  the "Lower" ones; one sampler can't hold two release times (reported).
- **Auto Filter** (P5 T08, +18.7 LU): measure cutoff units, types and the LFO.
- **Corpus:** fit a resonator model to the 3 recorded settings plus more.
- **Utility as a device** (width/mono/bass mono): the laws above are exact.
- **Export:** mapped devices are written back as neutral Utility placeholders, as 3DAW devices
  were before. Keeping the source Live XML for a round trip is the next step.

## 3f. Round 5 (branch `claude/render-parity-5-dfd2f3`): Simpler envelopes; the Live pass is prepared but did not run

**No new Live renders this round.** Nothing played in Live, and Live was only ever read:
- When the round started, Live had one of Jorik's own sets open (not a scratch copy). I didn't touch it.
- Once Live was released, it showed its empty default set. I opened the scratch test set (R5lab, Main stored at −inf) in the background. Live then stopped answering LiveBridge while the disk was full.
- After space was freed, LiveBridge answered again, but Live had one of Jorik's sets open again. I made read-only checks only (path, transport stopped, no dialog) and stayed offline.

Everything below comes from the device round's recordings on disk (§3e: the Grand Piano rack with its effects off and Vol < Vel 0, a key sweep at velocity 100) and from fresh 3DAW renders.

### What the recordings showed

Live minus 3DAW was compared in 10 ms windows after each note-off, at 18 keys (21–106), with the
sample's own decay cancelled through 3DAW's render of the same zone.

| finding | measured | 3DAW now |
|---|---|---|
| **Release, slope 1** (the 24-zone "Lower" Simplers) | a straight line in dB down to Live's −70 dB envelope floor (rms deviation 0.01 dB down to −55 dB). The old bent-linear curve (k = 5) released too slowly: at key 61, 9.5 dB too loud 150 ms into the release. | Live's segment shape keeps its form but bends with k = 70·ln 10/20 = 8.06. Slope 1 becomes the exponential that reaches −70 dB at the segment's end; slope 0 stays a straight line in amplitude. |
| **Release, slope 0** (the 6-zone "Upper" Simplers, keys 91–108) | a straight line in amplitude over 1424.6 ms (the Upper macro range 50…60000 ms at 60/127); −2.9 dB at 0.4 s | as measured |
| **Upper vs Lower** (open item from §3e) | the rack's Simplers differ only in their envelopes (Lower: decay 6000 ms slope 0.3, release 549.9 ms slope 1, Time < Key 30 %; Upper: decay 8000 ms slope −1, release 1424.6 ms slope 0, Time < Key 0) | zones carry their own Live envelope (`core.project.ZoneEnv`) when a rack's Simplers differ in it; one sampler still holds the whole rack |
| **Time < Key** (`Globals/EnvScale/EnvTimeKeyScale`, 30 % on the Lower Simplers) | release time × 1.0505 per 5 keys down, constant across the range: T = T_knob · 2^(−0.1706 · (key − 51.3)/12) at 30 % (742 / 501 / 392 ms to −70 dB at keys 21 / 61 / 86) | new hidden sampler parameter, applied to every envelope time per note. **Fitted at one amount**: whether it is linear in the amount, and the reference key 51.3, still need Live (R5lab S07–S09). |
| **Key-level slope** (§3e) | a constant gain over each note (not an envelope): +1.69 dB at key 21 falling smoothly to −2.90 dB at 106, zero near key 59, continuous across the Lower/Upper boundary. So it is tied neither to Time < Key nor to the envelopes. | not modelled: whether every Simpler does this or only this rack is what R5lab S01 (one sine sample, keys 24–108) answers |

Release error, Live minus 3DAW, dB, 50 / 150 / 250 ms after note-off:

| key | before (main) | after |
|---|---|---|
| 21 (Lower) | −0.9 / −2.3 / −3.4 | 0.0 / 0.0 / +0.1 |
| 61 (Lower) | −3.5 / −9.5 / −15.2 | 0.0 / +0.1 / +0.2 |
| 86 (Lower) | −5.8 / −15.6 / −25.2 | 0.0 / +0.2 / +0.7 |
| 91–106 (Upper) | +4.4 / +11.9 / +19.4 | 0.0 / 0.0 / +0.1 |

The remaining error grows only below about −55 dB, near Live's floor: there Live's line stays straight
and ours curves down to silence.

### Effect on the parity sets

Before = main (1f383a0) and after = this branch, both rendered now from the same scratch copies, against the
same Live stems:

| | stem | before | after |
|---|---|---|---|
| P4 | T01 Grand Piano rack | corr 0.907, null −6.19 dB, ΔLUFS +1.12 | corr 0.910, null −6.44 dB, ΔLUFS +1.08 |
| P4 | T02 Grand Piano rack | corr 0.911, null −7.31 dB, ΔLUFS +0.42 | corr 0.913, null −7.47 dB, ΔLUFS +0.33 |
| P4 | T03 Operator | corr 0.989, null −16.0 dB, ΔLUFS +0.33 | unchanged |
| P4 | Main | corr 0.963, null −10.98 dB, ΔLUFS +0.36 | corr 0.964, null −11.12 dB, ΔLUFS +0.36 |

The gain is small because P4's piano notes are mostly long and the release is a small part of their
energy. The stems' remaining error is the key-level slope and the rack's reverb (§3e).

P1, P2, P3 and P5 have no Simplers; their stems render as in §3d/§3e (checked: before and after give the same numbers to the printed digit: P1 Main null −61.8 dB,
P2 Main corr 0.239, P3 Main corr 0.991, P5 Main corr 0.037 / ΔLUFS +1.72).

### Prepared for the next Live pass: R5lab

`tools/live-devices/r5lab.py` builds one `.als` with 87 test tracks, 35 beats at 120 BPM, Main stored at
−inf, every signal peaking at −12 dBFS. Its devices are cloned from the P4/P5 scratch copies, so Live
and 3DAW's importer read the same values (3DAW imports it cleanly). `tools/live-devices/r5live.py` has
the Live side as guarded `live_eval_python` steps: the set path is checked and Main is set to −inf and
read back before every step, the metronome is off, stems are recorded Post Mixer, and recorders are not
monitored.

| tracks | answers |
|---|---|
| S01 | Simpler key-level law (one sine sample, keys 24–108) |
| S02–S06 | attack/decay/release shape at slopes −1, −0.5, 0, 0.5, 1 |
| S07–S09 | Time < Key at −50, 30, 100 % (keys 36–84): linearity and reference key |
| S10–S12 | Vol < Vel at 0.2, 0.5, 1.0 (only 0.8 is measured) |
| S13–S26 | Simpler filter: LP/HP/BP 12 and 24, notch, Morph, cutoffs 250 Hz–4 kHz, resonance 0–0.9, Freq < Key, Freq < Vel |
| O00–O10 | Operator algorithms 0, 1, 2, 3, 6, 10 with all four operators at −40 dB. At that level the modulation is weak, so each direct link shows as first-order sidebands and each modulator-of-a-modulator as second-order ones. Fitting against every legal routing then has a single answer. (The device round's renders used −6 dB levels. Refitted this round, their best routings still miss by 5–9 dB rms and are ambiguous, so those algorithms stay "approximate".) |
| O20–O24 | Tone 0…1 at keys 36/60/84 |
| O30–O34 | Time −50/0/+50 % (not imported yet: P4's Operator has Time 4 %) and Operator's envelope slopes |
| A01–A14 | Auto Filter: P5's setting, five types at 24 dB, BP/LP 12, Cutoff 50/75.35/100/120 (units), resonance, a sine LFO |
| C01–C37 | Corpus: P5's three settings on clean impulses, then one control at a time (decay, damping, excitation, listening points, dry/wet, drive, amp/freq, radius, ratio, inharmonics, frequency, quality, the six other resonator types) |

### Measured offline, not modelled

- **Corpus** (the two Beam settings without an LFO, from §3e's probe impulse):
  - The partials sit exactly on free-free beam modes: 1, 2.756, 5.404, 8.933, 13.34, 18.64, 24.81, 31.87, 39.81, 48.64 × f1.
  - Frequency 0.444 gives f1 = 196.2 Hz, and 0.198 gives 50.1 Hz (about 8 octaves per unit). The third setting, 0.508, predicts 279 Hz; its recording (with an LFO) wobbles around 240–325 Hz.
  - T60: 1.17 s at f1, falling to 0.92 s at 13.5 kHz (Decay 0.5, damping 0). With Decay 0.48 and damping −0.11 it falls from 1.0 s to 0.54 s at 3.5 kHz.
  - The dry path is 0.84× at Dry/Wet 0.5 and 0.67× at 0.67.
  - Two settings can't separate the decay, damping, excitation/listening and dry/wet laws, so Corpus stays a placeholder until C10–C37 are recorded.
- **Auto Filter (P5 T08)**:
  - Live's stem over 3DAW's pass-through stem (magnitude only) peaks at 600–700 Hz. That fits Cutoff 75.35 being a MIDI-note value (634 Hz).
  - But the peak sits 14.6 dB down and the skirts fall only 6–8 dB/oct. The two stems' coherence is under 0.15 (its LFO is sample-and-hold).
  - That isn't enough to model, so A01–A14 come first.
- **Utility**: every P1–P5 instance has width 1, no mono and no bass mono, so a Utility device can't change the gate. Not built.

### Open after round 5 (all need the R5lab pass in Live, Main at −inf)

- Simpler: the key-level law (S01), slopes other than 0 and 1 (S02–S06), Time < Key at other amounts (S07–S09), Vol < Vel at other amounts (S10–S12), the filter laws (S13–S26).
- Operator: routing of algorithms 0, 2, 3, 6, 10 (O00–O10); Tone (O20–O24); Time (O30–O32), which isn't imported or reported yet; envelope slopes (O33–O34); the LFO (P4's Operator has it on, but no oscillator uses it).
- Auto Filter: cutoff units, the five types, resonance, LFO (A01–A14).
- Corpus: one control at a time (C10–C37), then a modal Beam model (the mode ratios are exact already).
- Utility as a device (laws exact, §3e; not needed for P1–P5).
- `.als` export of mapped devices with their source XML: not started.
- Recordings of Live's own test signals (the device round's, on disk) are not in the repo.

## 3g. Round 5, Live pass (branch `claude/render-parity-5-live-9c42e0`): fresh Live stems, clip declick, Simpler laws

Live 12.2.7 was free on 2026-12-12 (16:12–18:00). All five sets and the R5lab test set were rendered
in Live from new scratch copies, and 3DAW was rendered from the same copies before and after the fixes.

**How (safeguards).** One thread drove Live, in the background (`open -g`). Every LiveBridge call
first checked `song.file_path` against the scratch copy. Main was set to −inf and read back
before any playback. Stems were recorded at Post Mixer, monitoring Off, and the master was
summed offline: the sum of the top-level stems × Main's stored gain, the same way for both
sides. So P5's Limiter on Main is in neither "Main" row below. Every save prompt for a scratch
copy was answered Don't Save. No Preferences, system volume or TCC settings were touched.

- **Incident.** When P4 was opened, Live's transport was still running from P3, and P4 loads
  with its Main at 0 dB. About 7 s of P4 (quiet piano, ≈ −29 dBFS rms) probably reached the
  speakers before it was stopped. From then on the transport was read back as stopped before
  any set was opened.
- **R5lab was malformed.** `r5lab.py` removed the template's return tracks but kept every
  track's sends. Live rejected the set as corrupt ("more send knobs than set has returns"), and
  its modal error box blocked the main thread until Jorik dismissed it. This was also round 5's
  "Live stopped answering". Fixed: returns are kept, and the test tracks go before them.
- **Armed tracks.** P3 T09, P4 T04 and P5 T22 were saved armed. They were disarmed, or given
  No Input, before recording.
  - Round 1's "P4 T04 nearly silent (−85.5 dBFS)" was most likely that armed track recording
    over its own clip.
  - Rendered properly, P4 T04 (Collision) plays at −41.4 dBFS rms in Live, and it is a silent
    placeholder in 3DAW.

### What the comparison showed, and the fixes

| finding | measured in Live | 3DAW now |
|---|---|---|
| **Clip-edge declick** (P2: 100 % of T01's and T02's residual sat at clip starts) | Live fades every arrangement clip with its `Fade` switch on. It is a smoothstep 3u² − 2u³ over the first and last 192 samples (4 ms at 48 kHz), evaluated every 32 samples from the edge and linear in between (fit within 0.0007 rms). An edge that another clip on the track abuts is not faded: 64/64 starts and 58/58 ends in P2's unwarped clips, against 26/26 free edges faded. The 32-sample grid runs from the clip's first sample at any song position. | `Clip.declick` (from the `.als` `Fade` element, saved in the project), applied by the engine on each free outer edge (`graph.liveDeclick`). A looped clip's passes share the clip's outer edges. Only arrangement clips get it; 3DAW's own clips are unchanged. |
| **Simpler key law** (R5lab S01: one 250 Hz sine, keys 24–108) | The level falls linearly in amplitude with the played key: gain 1 at key 58.24, −0.5776 % per semitone (+1.57 dB at 24, −2.94 dB at 108). The residual is 0.003 dB. It is independent of sample, root and settings: it is the same law as the Grand Piano key slope in §3e. | `inst.liveKeyGain` on every Live-mode voice |
| **Envelope floor** (S06) | A slope-1 segment moves its distance to the target geometrically, from where it starts down to a fixed −84 dB floor at the end of the knob time. A release from sustain 0.1 (−20 dB) falls 0.2134 dB/ms with a 300 ms knob, i.e. 64 dB per knob time. Decay toward sustain 0.1 fits within 0.1 dB. The voice is cut at ≈ −61 dB below full level. | bend = ln(d0 / floor) per segment (was a fixed −70 dB relative to the start). The cut at −61 dB is not modelled (energy below −60 dB). |
| **Time < Key** (S07–S09: −50, 30, 100 %, keys 36–84) | Linear in the amount: −0.567 octave of time per octave of key at 100 % (×1.218, ×0.889, ×0.675 per 12 keys). Times are unchanged at key **70** for every amount. Round 5's reference key 51.3 came from fitting this together with the old −70 dB floor. With the −84 dB floor and key 70, round 5's Grand Piano release times (742/501/392 ms) come out exactly. | `live_tk_ref` = 70 |
| **Vol < Vel** (S10–S12: 0.2, 0.5, 1.0) | Exact as modelled in §3e (straight in dB, 0 dB at velocity 70, 50.8 dB per unit). The two loudest notes at 1.0 were clipped by Live's recorder (+5 dBFS). | unchanged |

R5lab, Live vs 3DAW stem null (dB), before → after: S01 key −15.8 → **−57.5**; S04 slope 0 −24.5 →
**−71.5**; S06 slope 1 −23.7 → **−70.7**; S07/S08/S09 Time < Key −8.5/−16.4/−7.3 → **−58.8/−60.0/−51.8**;
S10/S11 velocity −36.8 → **−68.0**; S02 slope −1 −24.3 → −37.2. Still off: S03/S05 (slopes ±0.5,
−15.3 → −14.7: Live's intermediate curves are not in this family yet).

### Effect on the parity sets (fresh Live stems; before = main at 2ab316c, after = this branch)

| | stem | before | after |
|---|---|---|---|
| P1 | T01, Main | null −61.82 dB, corr 1.0000 | unchanged (no device, clips start in silence) |
| P2 | T01 | null −38.49 dB, worst 1 s −26.2 | **−68.32 dB**, worst −67.0 |
| P2 | T02 | −43.87, worst −43.9 | **−68.36**, worst −64.7 |
| P2 | T04 / T06 | −67.8 / −66.6, worst −51.7 / −53.2 | −67.9 / −66.6, worst **−64.3 / −64.0** |
| P2 | T11 (Beats, looped) | −38.06, worst −16.0 | **−46.09**, worst −22.5 |
| P2 | T12–T15, T17–T19 (Beats on soft onsets, §3d) | corr 0.11–0.81 | unchanged |
| P2 | Main | corr 0.2466, null +1.82 | corr 0.2467 (Beats stems dominate) |
| P3 | T01 (m4a, Glue) | −31.49, corr 0.9998 | −31.70 |
| P3 | Main | −17.47, corr 0.9911 | unchanged |
| P4 | T01 Grand Piano rack | null −6.44, corr 0.9101, ΔLUFS +1.08 | null **−7.20**, corr 0.9095, ΔLUFS **+0.28** |
| P4 | T02 Grand Piano rack | −7.47, 0.9128, +0.33 | −7.53, 0.9127, **+0.14** |
| P4 | T03 Operator | −16.29, 0.9894, +0.33 | unchanged |
| P4 | T04 Collision | Live −41.4 dBFS rms, 3DAW silent | unchanged (placeholder) |
| P4 | Main | −9.00, 0.9383, +0.31 | **−9.14**, 0.9394, **+0.24** |
| P5 | T05 group / T06 / T07 | −6.71 / −17.62 / −12.28 | −6.86 / **−18.25** / **−13.35** |
| P5 | T17 (Eq8, 72 ms claps) | −4.79, corr 0.819, ΔLUFS −1.32 | **−6.53, corr 0.902**, ΔLUFS −3.38 (the gated loudness of 72 ms hits is dominated by their first milliseconds) |
| P5 | Main | +3.56, corr 0.0205, ΔLUFS +1.45 | +3.55, 0.0204, +1.44 |

The P4 Main numbers differ from §3f (corr 0.964), because T04 now sounds in Live (see above),
so Main includes a stem 3DAW does not play. P5's T-numbers count groups in Live's track order.

**P5 T10, T12, T13, T16 (silent in Live, audible in 3DAW): explained.** In Live, those clips
(AIFFs in the set's own Samples/Processed/Consolidate folder) have an empty `file_path`. Live
has not resolved their media and plays them as silence, while 3DAW reads the files. The files
are present and their sizes match `OriginalFileSize`. Why Live does not resolve them is not
known. It is not a 3DAW engine difference.

### Measured in R5lab, not fixed yet

- **Simpler filter:** with resonance 0, LP12 nulls at −70.1 dB, so the cutoff mapping is right.
  With resonance > 0, Live passes more: +2.8 dB at 0.3 (LP/BP 12/24) and +5.7 dB at 0.9. The
  resonance → Q law differs (S13–S24). HP/notch/morph are within 0.4 dB.
- **Operator:** levels match (±0.02 dB). The weak-modulation routing tests null at −12…−15 dB
  (O02/O03/O06: routings still approximate), and Tone is off (O20–O24). Time is not imported:
  O30/O32 are −3.7/−8.2 dB from Live, and P4's Operator has Time 4 %.
- **Auto Filter** (A01–A14) and **Corpus** (C01–C37): recorded (stems in the scratchpad), not
  modelled. Both are still pass-through placeholders: A04 (P5's BP24) is 26 dB louder than Live.
- **Lag:** P4 T01 −4.1 samples, P3 T01/P4 Main −1.0 sample (3DAW early). Not traced yet. The
  Simpler and Operator tests line up within 0.3 samples, so it is not the MIDI note onset.

## 3h. Round 6 (branch `claude/render-parity-6-0c9f15`): Beats, Auto Filter, Simpler filter and slopes, Operator Time

Most of this round was offline: round 5's Live stems for P1–P5 and R5lab (§3g) were compared again,
and the laws were fitted on them. Live was driven once, for Beats. Before = main at `2be719c`,
after = this branch. All numbers are `parity cmp` (aligned, clipped to 24 bit); "lag 0" means the
null without alignment (the aligner picks a whole period off on pure sines).

**Live pass (2026-12-12, 22:55–22:57).** One thread, Live in the background (`open -g`). Live
had round 5's own P5 scratch copy open, stopped, nothing to undo. Opening the probe set raised
"Save changes to "P5"?"; it was answered Don't Save (button 0). The probe set was then read back
as loaded, and Main was set to −inf and read back before anything else. Then 14 stems were
recorded at Post Mixer, monitoring Off, metronome off (18 beats). The set keeps its two return
tracks and every track's two sends. The recordings went into the scratch project's own
`Samples/Recorded`, so no Live Recordings temp folder was created. Live was left stopped on the
scratch set, Main −inf, no dialog.

- **R6beats** (`tools/live-devices/r6beats.py`): one warped Beats clip per track (Transients),
  tempo 120.
  - **Noise bursts** (attacks at exactly 0, 0.7 and 1.5 s, τ = 0.25 s), at ×0.5 in all three
    loop modes, ×0.85, ×1.4, and with Envelope 50. Noise makes the played source position
    trackable sample by sample (forward and reversed reads, crossfade gains by least squares).
  - **"HF-marked" notes**: P2's slowed piano notes and P5's 808, with a quiet 18.5–21 kHz noise
    band added. The band carries no transients and makes sustained tones trackable. It does not
    change Live's slicing: the marked D#5 note matches P2's own Live render to −56…−70 dB for
    the first 6 s.

### What the measurements showed, and the fixes (in order of impact)

| finding | measured in Live | 3DAW now |
|---|---|---|
| **Beats: no slices in sustained tones** (P5 T19, P2) | Live puts no transient inside an 808's sustain or a piano's beating decay. Our first-difference detector fired on every 808 cycle (every ~2 000 samples) and on piano decays (E0 p at 6 s). | `stretch.detectOnsetsLive` (Beats only): a candidate also needs a ≥ 3 dB broadband level rise (10 ms after vs 30 ms before). The pv/hq modes keep `detectOnsets`. |
| **Beats: slice placement and joins** | A slice's onset plays at its own warped time. The onset sits 35–48 samples before the attack on the noise bursts. The next slice fades in **linearly over the 12 ms before** that time, reading the source just ahead of its onset, while the current slice fades out (equal gain). | Placement = warped time of the onset (the round 3 transient anchoring is gone); join 12 ms before. The detector's pre-roll is 1 ms, or 0 when the attack rises out of digital silence: round 3's clicks still land exactly on their warped time (`tests.zig` D100 Beats test, updated). |
| **Beats: loop turns** | Back-and-forth and Loop Forward share two turn points per slice. The upper one sits ~23 ms before the slice end (838–1 374 samples on the bursts, 3 645 on a piano note). The lower one sits ~15 ms below the slice midpoint (−3…−1 131 samples). Each turn is a **16 ms linear crossfade that starts at the turn**: the outgoing read runs on past it. Loop Forward jumps from the upper to the lower point. Reversed reads are not a clean sample reversal (−9 dB on noise at the best sub-sample offset). | Ping-pong/jump between `turn_hi` 23 ms and `turn_lo` 15 ms, 16 ms linear turn fades. The exact turn points are not content-symmetric and not energy minima, so their rule is still open (±30 %). |
| **Auto Filter** (P5 T08, R5lab A02–A13) | Live 12's Auto Filter (Clean) is a prewarped 2-pole state-variable filter. Cutoff = 440·2^((c − 69)/12) Hz; Q = 0.5 at Resonance 0 and 1.45 at 0.5 (Q = 0.5·e^(2.128·Res)). 24 dB/oct is two identical stages; band pass peaks at Q (−6.02 dB per stage at Res 0). Fits within 0.3 dB at Res 0 (median 0.005 dB); 1.3 dB off at the Res 0.5 peak. | Imported as a 3DAW EQ: high/low cut at 12 dB/oct, notch or band pass per stage, with that Q, plus 20·log10(Q) dB per band-pass stage as output gain (`als_devices.autoFilterFit`). Morph and the legacy device stay placeholders. Drive, other circuits, the LFO and the envelope follower are reported, not modelled. |
| **Simpler filter resonance** (R5lab S13–S25) | TPT SVF with k = 1/Q = 2 − 2.03·Res^0.393: Q 0.5 / 1.357 / ≈18 at Res 0 / 0.3 / 0.9. The 24 dB modes are two identical stages, k = 2 − 1.605·Res^0.393 (Q 1.0 at 0.3), not a ladder. | `inst.liveSvfK` on Live-mode voices. New sampler filter types LP/HP/BP 24 (two SVF stages); Simpler imports use them. |
| **Simpler slopes ±0.5** (S03/S05) | An intermediate slope s is the mix (1 − \|s\|)·straight + \|s\|·the full ±1 curve, within 0.02 at every point of attack, decay and release. | `Adsr.bend` |
| **Operator Time** (O30–O32; P4's Operator has 4 %) | Every envelope time × 2^(0.03·Time %): ×0.352 at −50 %, ×2.83 at +50 % (attack and decay alike, both keys). | imported into the FM synth's Time |

R5lab, Live vs 3DAW null (dB), before → after:
- S03 / S05 (slopes ∓0.5): −15.7 / −15.7 → **−42.3 / −42.5**.
- S13 LP12 −8.2 → **−55.9**; S14 LP24 −10.2 → −28.6; S15 HP12 −16.1 → −50.0; S16 HP24 −12.3 →
  −34.6; S17 BP12 −8.0 → −53.9; S18 BP24 −1.8 → −28.6.
- S21 / S22 (LP12 at 250 Hz / 4 kHz) −8.3 → −56.1 / −54.3; S24 (Res 0.9) −3.1 → −32.7; S25
  (key tracking) −8.2 → −52.6.
- O30 / O32 (Time −50 / +50 %, lag 0): +3.9 / −0.7 → **−29.6 / −29.9**.
- Auto Filter:
  - A02 LP24 +18.9 → **−35.4**; A03 HP24 −6.3 → −48.9; A04 BP24 (P5's type) +25.7 → −23.5;
    A05 notch −6.9 → −45.1.
  - A07 BP12 +16.6 → −14.7; A08 LP12 +16.8 → −32.8; A09 BP24 at cutoff 50 +32.5 → −33.4;
    A10 at 100 +19.7 → −12.2; A11 at 120 +16.3 → −2.6 (near Nyquist our EQ's matched design
    leaves the bilinear curve).
  - A12 / A13 (Res 0.5) +12.6 / +10.9 → −17.9 / −18.8.
  - A01 / A14 (LFO on) +25 → −2.9 / −1.2; their level is right now (ΔLUFS +27 → −1.1).

R6beats, null (corr), before → after:
- Noise bursts: ×0.85 +1.0 (0.36) → −2.0 (**0.68**); ×1.4 +1.1 (0.34) → −1.5 (**0.64**).
- At ×0.5 (all loop modes) no change (corr 0.31–0.34). On noise, the turn points, the reversed
  read and the joins all have to be sample-exact.
- Marked notes: unchanged (−21…−35 dB) except the 808 (−20.5 → −22.3). Their residual is the
  attack onset, below.

### Effect on the parity sets (round 5's Live stems; before = `2be719c`, after = this branch)

| | stem | before | after |
|---|---|---|---|
| P1 | Main | −61.82 dB, corr 1.0000 | unchanged |
| P2 | T11 (Beats, looped) | −46.09 | −46.90 |
| P2 | T12 / T13 / T15 | corr 0.657 / 0.399 / 0.107 | corr 0.687 / 0.495 / 0.174 |
| P2 | T17 / T18 | corr 0.507 / 0.806 | corr **0.376 / 0.767** (worse, see below) |
| P2 | Main | null +1.82, corr 0.2467, ΔLUFS +0.14 | null +1.88, corr 0.2350, ΔLUFS +0.00 |
| P3 | Main | −17.47, corr 0.9911 | unchanged |
| P4 | T03 Operator | −16.29, corr 0.9894 | **−18.64**, corr 0.9946 |
| P4 | Main | −9.14, corr 0.9394, ΔLUFS +0.24 | **−9.39**, corr 0.9432, ΔLUFS +0.31 |
| P5 | T19 (808, Beats) | null +3.27, corr 0.0036 | null **−12.34**, corr **0.9709** |
| P5 | T08 (Auto Filter, LFO on) | +18.07, ΔLUFS +18.59 | +2.81, ΔLUFS **−0.33** |
| P5 | T01 group | +8.42, ΔLUFS +9.27 | +6.65, ΔLUFS +6.85 |
| P5 | Main | null +3.55, **corr 0.0204**, ΔLUFS +1.44 | null **−7.08**, **corr 0.9093**, ΔLUFS +1.08 |

**P2 is about flat, and the reason is now clear.** Of P2's Beats residual, 75–100 % per track sits
in a few low piano notes (E0, F#1, F#4) played off natural speed. Each of those clips nulls at
+2…+5 dB: a single misplaced attack onset shifts the whole rest of the note. Live's onsets, read
from the d offsets of its forward-playing slices:

| note (44.1 kHz frames) | E0 p | F#1 f | F#1 ff | E0 f | C2 p |
|---|---|---|---|---|---|
| Live | 446 | 480 | 1 028 | 870 | 596 |
| 3DAW | 746 | 750 | none | none | none |

Live also finds a few onsets inside the decays of the higher notes (F#4 p, D6, G#5 ff) that we
don't. No simple rule fits Live's positions from these points: not "quietest point before the
transient", not the largest level jump in 32-sample blocks. T17 got worse because the new joins
expose our wrong F#4 p onset more than the old 0.4 ms join did.

### Not done (in order of impact)

1. **Beats attack onsets on piano notes** (P2 Main).
   - Next: a Live probe with all ~60 Core Library piano samples at ×1.5 (no loops, so every
     slice start reads off directly), to fit a detector on many points.
   - Then the exact turn-point rule, and Live's reversed-read interpolation.
2. **Operator Tone** (O20–O24 still +1.4…+3 dB).
   - Not an output filter: at low Tone the carrier keeps its level while the sidebands fall
     with the key.
   - Not a one-pole on the modulation either: tried and reverted, because it brightened key
     36 and cost O31 6 dB.
3. **Reverb wet level**: P5 T03 (Reverb only, 93 % wet) is 16–19 dB louder in 3DAW all the way
   through. This drives P5 T01's +6.9 LU. It is outside this round's list, but it is the next
   biggest P5 term.
4. **Auto Filter LFO** (P5 T08 now has the right level, but its LFO is Type 5 with sync; the
   static cutoff gives corr 0.04). Morph is not measured.
5. **Corpus and Collision**: not modelled. P4 T04 (Collision, −41 dBFS rms) is ~5 % of P4 Main's
   energy, and P5's Corpus tracks are 15–30 dB under P5 Main. Both are physical models that need
   their own probe set (C01–C37 are recorded for Corpus).
6. **Operator routings** 0, 2, 3, 6 and 10: O00–O06 null at −17…−19 dB, about the same as the
   known routings (O01), so the routing is not the main residual there.
7. **The 1–4 sample lead.** `parity cmp` aligns before it nulls, so it costs the stems nothing;
   it only matters in sums.
   - P2's plain audio is at lag 0. The lead shows on MP3/M4A media (P5 T06 −1.3, P3 T01 −1.0)
     and on P4's device chains (T01 −4.1).
   - That points at the MP3/AAC decoder padding and at a device in P4's rack (EQ Eight / Glue
     / Reverb), not at the note onset. Not traced further.
8. **Simpler**: notch (imported open), Morph and the velocity → cutoff law (S26 still +0.2 dB,
   ΔLUFS −11).

## 4. What was fixed (all measured black-box on Live's own renders; no decompiling)

1. **Pan law** (`src/dsp/gain.zig`, `src/engine/graph.zig`). Live's law is constant power with
   **unity at centre**: L = √2·cos θ, R = √2·sin θ, θ = (pan+1)·π/4. That means 0 dB on both sides
   at centre, and +3.01 dB on the near side at hard pan.
   - **Measurement:** recordings of one stereo clip at pans ±0.25, ±0.5 and ±1, on audio tracks
     and on return tracks. The values matched the formula to 4 decimals (e.g. pan −0.5:
     1.30656 / 0.54120).
   - **Before:** 3DAW put tracks at −3 dB at centre, and groups and returns used a balance
     control. Every centred track in an imported set was 3.00 dB quiet (P1 T01 null −10.7 dB).
   - **After:** −61.8 dB. All track kinds now use Live's law.
   - **Behaviour change:** existing 3DAW projects play **+3.01 dB louder per centred track**, the
     same as Live.
2. **Clip edges and sub-sample timing** (`src/engine/graph.zig`, `src/engine/render.zig`).
   Live plays a clip from the **first whole sample at or after** its exact start; it does not
   round to the nearest sample.
   - **Engine-rate media** is copied bit-exact from there: a click at song sample 39479.097
     came out at 39480.
   - **Resampled media keeps the fractional phase:** a 44.1 kHz click landed centred on
     87479.097.
   - **What 3DAW did:** it rounded, and dropped the phase. That left P1, whose clips start at
     beat 3.102107, 0.38 samples early.
   - **The fix:** `clipEdge` uses ceil, tolerant of half a tick so that clips placed on whole
     samples (recordings, freeze, bounce) stay put. `Clip.phase` carries the fraction into the
     SRC read position.
3. **Warp slope on import** (`src/io/als.zig`). Live writes a straight warp as two markers 1/32
   beat apart; the last pair only sets the slope beyond.
   - **The bug:** rounded to whole frames, 0.015625 s at 44.1 kHz = 689.0625 frames became 689.
     That changed the clip's speed by 9e-5, so every long warped clip drifted.
   - **The fix:** the importer now moves the last marker along the same line to the end of the
     media before rounding.
   - **Related change:** the engine's natural-speed check now allows the 1e-6 that whole-frame
     markers leave. Such clips take the plain, bit-exact path instead of the phase vocoder at
     1:1.

**Tests:**
- `gain.test.pan law: constant power, unity at centre (Live's law)`, with Live's measured values.
- `tests.test.D100 Live clip edges: …`: engine-rate ceil and SRC phase.
- `als.test.D100: Live's 1/32-beat slope marker …`.
- The synthetic-import expectation now has the moved marker.

## 5. What's left before the D100 gate passes

**After round 4**, in order of how much of P1–P5 each item blocks:

1. **Live's instruments and the effects 3DAW has no version of** (P4, P5): Simpler/Sampler,
   Operator, racks, Corpus, Erosion, Amp/Cabinet, Multiband, Max devices. These are still the
   largest gap. P5 Main stays uncorrelated until they sound.
2. **Beats on soft attacks** (P2 T12–T15, Main), §3d.
   - Find Live's coarse onset rule. Next test: ramps on single sines (one zero-crossing pattern)
     and on noise with a fixed seed, at three levels, with the ramp start shifted against the
     clip start.
   - Then move our refinement to "quietest short-window point before the transient".
   - Live's onsets on 1–5 ms attacks sit at the attack start; ours sit 0.8–2.4 ms late.
3. **Automation inside the compared range.** Device and mixer envelopes import, play and export
   now, but none of P1–P5 automates a mapped device inside beats 0–192.
   - Two things to measure against Live: the 2 ms parameter smoothing (R1 §4.1), and what plays
     before the first breakpoint when the default event differs. We hold the default value until
     tick 0, then ramp.
   - Clip fades (P5: 84) and Live's 4 ms clip-edge declick are not done yet.
4. **MIDI effects beyond Pitch and Note Length.** Velocity's Drive/Compand curve, Arpeggiator,
   Chord, Scale and Random are placeholders that pass notes through. Random cannot null anyway:
   Live's dice are not reproducible. MIDI effects inside racks are kept whole with the rack.
5. **Glue/Compressor details.**
   - The attack scale is measured at 1 and 10 ms only, and the release at .6 and .2 only.
   - Kicks at attack 10 ms are ~0.7 dB short.
   - Sidechain gain/mix, the S/C EQ, and sidechain export are not done. The `.als` export
     writes our compressor without its key.

The round 1–3 list follows; items 3 (compressed media) and the Glue part of 1 are done.

In order of how much of Jorik's material each item blocks:

1. **Live's own devices and instruments.**
   - **Instruments:** P4 and P5 can't pass without Simpler/Sampler, Drum Rack, Operator and the
     racks.
   - **Effects:** Compressor/Glue, Reverb, Delay/Echo, Saturator, Amp/Cabinet, Auto Filter,
     Limiter and Multiband Dynamics. 2 720 of the 4 557 devices in Jorik's sets are built-ins
     (R18).
   - **The plan:** map each one to a 3DAW device where one exists (EQ Eight already is), with a
     per-device tolerance measured the same way (a test signal through the device in Live vs
     ours).
2. **Beats warp mode timing** (P2). 3DAW starts each Beats slice ~80 samples early, and
   misplaces slices that begin mid-sample (loop start ≠ sample start) by up to 32 ms. The next
   step is a click/transient test set through Live's Beats mode (a single-transient sample,
   loop start offsets of 0, ½ and 1 beat, Preserve settings) to pin the segmentation rule.
3. **Compressed media (P3, P5).** Done: decoded (round 2), MP3 timing matches Live (round 3).
4. **Automation and clip fades** (P5: 18 automated parameters, 84 fades). Mixer Volume/Pan
   automation now imports (round 2, b); device-parameter automation does not yet. Live's measured
   smoothing (R1 §4.1: ~2 ms ramps, 4 ms clip-edge declick) needs to be matched as well. Unfaded
   clip edges also differ by Live's 4 ms default declick, which was not visible in P1–P3.
5. **A 48 kHz-media project** for category A on real material. The click test proves A on
   synthetic material only.
6. **Sub-sample residue on warped natural-speed clips** (P3: ≈ 0.8 samples, −21…−33 dB). This
   is acceptable under C. If it turns out to be a fixed latency of Live's warp engine, matching
   it would buy ~10 dB.
7. **Group pan.** Groups are assumed to use the measured track/return law. None of the five
   sets has a panned group.

## 6. Notes on the run

- **The suite (capped, `zig build test`):** 918/939 passed, 19 skipped. The one failure and one
  crash are plug-in-hosting flow tests (`installed: .als plug-ins …` reads Jorik's installed
  plug-in states; `app plugins: plugin_add …` hit a BADF in the plug-in host). Neither touches
  the changed code, and another session was running the suite at the same time.
- **Round 2 suite (capped, `zig build test`):** 931/951 passed, 19 skipped, 1 failed. The
  failure is the same `installed: .als plug-ins …` flow test as in round 1.
- **Round 3 suite (capped, `zig build test`, deps symlinked):** 101/101 steps, 939/954 passed,
  15 skipped, 0 failed.
- **Device round suite (capped, `zig build test`, deps symlinked):** 101/101 steps, 959/974
  passed, 15 skipped, 0 failed. After merging round 4: 979/997 passed, 15 skipped; the 3
  failures were collab network joins (`ConnectFailed`) under load, and `test-collab` alone
  passes 21/21.
- **Round 3, Live:** the tests ran on my P1 scratch copy loaded into the Live instance that was
  already running (no set open). At the end, quitting Live raised the save prompt for that
  scratch copy. LiveBridge doesn't expose button labels; by trying, index 1 is Cancel and index 2
  is Save, which led to Live's project-folder panel. Nothing was saved (the scratch file is
  unchanged); that panel was left for a manual Cancel.
- **Re-checked after the last commit:** `test-dsp`, `test-engine` and `test-io` binaries all
  pass (143/147, 104/108, 70/72; the rest skipped).
- **Save prompts:** switching sets made Live ask to save the previous scratch copy. I didn't
  answer those prompts myself (LiveBridge asks for the user's choice). They were answered
  outside this session (once with Save, which then asked for a project folder; Live was then
  quit). I relaunched Live directly on each next set: a fresh launch needs no prompt. All five
  sets were rendered.
- **Live's recordings:** for the unsaved sets, Live wrote its recordings to its own temp
  projects in `~/Music/Ableton/Live Recordings/2026-12-11 …`. Those three folders held only
  this run's stems and were moved to the Trash (recoverable). Live was quit at the end.
- **One stray input route:** on P4, one recorder fell back to "Ext. In" (a MIDI track without
  an instrument has no audio to tap). It was disarmed within ~3 s, and no file was written for
  it.

- **Round 4, Live (2026-12-11, ~14:40–14:52):** Live was handed over by the coordinating thread,
  with an untitled empty default set open (4 empty tracks, Live's default returns, never saved).
  I opened my own scratch copy in its place, which raised no prompt. Every LiveBridge change
  first checked that `song.file_path` was inside my scratchpad. Quitting raised
  "Save changes to R4?", answered with button 0 (Don't Save); the scratch file is byte-identical
  to the copied original. Earlier in the round, Live had another set open (on Jorik's external
  drive); I did not touch it and worked 3DAW-side until Live was released.
  - **Live's recordings** of my test signals (stems only) are in
    `~/Music/Ableton/Live Recordings/2026-12-11 144230 Temp Project`. A folder from an earlier
    thread, `2026-12-11 132301 Temp Project`, is there too. Neither was moved or deleted: Jorik
    decides about files in his Music folder.
- **Round 4 suite (capped, `zig build test`, deps symlinked):** 101/101 steps, 947/962 passed, 15 skipped, 0 failed.
- **Round 5 suite (capped, `zig build test`, deps symlinked):** 101/101 steps, 996/1011 passed, 15 skipped, 0 failed.
- **Round 5 Live pass suite (capped, `zig build test`, deps symlinked, main a0d124a merged):** 107/107 steps, 1047/1063 passed, 16 skipped, 0 failed.
- **Round 5 Live pass (§3g):** Live's own recordings of this pass are in `~/Music/Ableton/Live Recordings/2026-12-12 …` (temp projects of the scratch sets). They were not moved or deleted: Jorik decides about his Music folder. Live was left on the P5 scratch copy, stopped, with nothing to undo (unmodified).
- **Round 6 suite (capped, `zig build test`, `src/ui/deps` symlinked):** 103/105 steps, 1040/1065 passed, 24 skipped, 1 failed: `installed: .als plug-ins load with the settings saved in Live` (the JUCE host returns `FormatUnavailable` loading Jorik's installed VST3/AU, as in rounds 1–2; no changed code involved). The Beats onset test (`tests.zig`) was updated to round 6's placement and passes.
- **Round 5, Live:** nothing played or recorded. Every contact was a read (set path, transport, dialog, Main) except opening the scratch R5lab set in the background; Live then stopped answering while the disk was full. Later Jorik's own set was open again and was left alone.

## 7. Reproduce

1. Build the tool (README), copy a set with its media to a scratch folder, and open it in Live.
2. In Live, through `live_eval_python`, create one audio track per source with input = that
   track at *Post Mixer* (plus one on *Resampling*), monitoring Off, all armed. Set punch
   in/out on the range, turn record on, and play from 0. Collect `clip.file_path` of each
   recorded clip.
3. In 3DAW: `project_open_als` on the same copy, then `render_export` (mode `all`, depth `f32`,
   dither `none`, same ticks).
4. Run `parity cmp <live stem> <3daw stem> 0 4800 clip`, and `parity lagmap` where a stem fails.
