# WS-A — engine, dsp, io (M1)

Status 2026-12-05: **done, all tests green** (`test-dsp` 10/10, `test-io` 12/12, `test-engine` 13/13 + 1 opt-in device test). Nothing committed.

## How to run

```
zig build test-dsp                       # EQ (incl. R7 golden), pan law, dB, meters
zig build test-io                        # WAV, MediaStore, project folder round trip (+ WS-D summary tests)
zig build test-engine                    # graph, SRC, render, recording, golden tests (a)–(d)
zig build test-engine -Doptimize=ReleaseFast              # same, realistic bench number
THREEDAW_DEVICE_TEST=1 zig build test-engine -Doptimize=ReleaseFast   # + 4 s on the real device
```
The device test plays the fixture at about −40 dBFS through a −30 dBFS output ceiling. Zig caches test runs, so an env-var change alone may not re-run it: touch `src/engine/tests.zig` first.

## What exists

| File | What |
|---|---|
| `src/dsp/eq.zig` | R7 EQ ported. `EqN(n)`, `Eq` (24 bands, R7 API: `init/setBand/process/responseDb`), `TrackEq` (8 bands, the engine's). `configure(&[8]core.EqBand)`, `fromCore`, `curveDb(bands, fs, freqs, out)` for the UI curve. Cuts are 6–96 dB/oct (R7 stopped at 48; core allows 96). Band frequency is clamped below 0.49·fs. R7 golden test with a 12 000-frame prefix of R7's fixtures in `src/dsp/testdata/` (2 × 94 KB), plus a 1 % detune negative control. |
| `src/dsp/gain.zig` | `dbToLin` (≤ −150 dB → 0), `linToDb` (0 → −150), `panGain(pan) [2]f32` (cos/sin, −3 dB centre, constant power). |
| `src/dsp/meter.zig` | `peak`, `rms`, `Meter` accumulator. Ballistics are left to the UI. |
| `src/io/wav.zig` | Read 8/16/24/32-bit int, 32/64-bit float, EXTENSIBLE, any channels and rate, odd chunks. Write 24-bit (rounded, clipped, no dither) or 32f. `header()`/`encodeFrames()` for streaming writers. |
| `src/io/media.zig` | `MediaStore`: MediaId → immutable deinterleaved f32 `Buffer`. Mutex-guarded put/get (never from the audio thread). Append-only, buffers live until `deinit`, and a replaced id keeps its old buffer alive, so the engine holds plain slices with no refcounts. **Rule: destroy the Engine before the MediaStore.** |
| `src/io/project_file.zig` | `save/load(gpa, io, dir, "Song.3daw", …)` → `project.json` (versioned JSON mirror of core.Project, written atomically via temp+rename) + `media/`. `loadMedia` fills a store. `importWav` copies the file to `media/NNNN-name.wav`, decodes it, calls `Project.addMedia` and fills the store. |
| `src/engine/engine.zig` | `Engine` (API below), IOProc, recording hand-off, offline render. |
| `src/engine/graph.zig` | Immutable `Graph` compiled from Project + MediaStore. Clip positions come from the tempo. Mute/solo resolve to gains. Up to 4 EQ devices per track, 256 tracks. `SlotMap` keeps per-track state stable across swaps. |
| `src/engine/render.zig` | `Renderer.process`: the one process function for realtime and offline. Per-track state (EQ memory, 256-sample gain ramps, peaks) lives here, so graph swaps are glitch-free. Sample-accurate loop wrap. |
| `src/engine/src.zig` | Clip SRC (details below). |
| `src/engine/record.zig` | Audio thread → `Spsc(Chunk, 2048)` → disk thread → 24-bit WAV in `media/` → `Take`. |
| `src/engine/ca.zig` | R3's CoreAudio bindings (aggregate uid renamed). |

### Engine API (vs M1_PLAN)
- `Engine.create(gpa, Config{ .io, .sample_rate = null(device rate), .buffer_frames = 128, .device = .coreaudio|.none, .output_ceiling_db = 0 })`, `destroy()`.
- `start()` opens the default output device. When a published graph has an armed track, it opens a private aggregate device of default input + default output, as in R3. A `publish` that changes arming restarts the device. `stop()`.
- `publish(project, media) !void`, `transport(cmd) !void` with `TransportCmd = play | stop | locate(tick) | record | set_loop(Loop{on,start,end})`. `stop` also ends recording.
- `snapshot() Status`: playhead (tick + sample), playing, recording, running, revision playing, per-track `TrackMeter{id, peak[2]}`, master peak, xruns (HAL overloads + clock discontinuities), dropped record frames, graph swaps.
- `drainRecorded(gpa) ![]Take`. `Take.commit(gpa, *Project, *MediaStore) !core.Command` registers the media, moves the samples into the store and returns the proposed `add_clip`. Apply that command through `History.do`.
- `renderOffline(project, media, Range{start, end=null→last clip end}, out_path)` writes 32f stereo at `project.sample_rate`. It is also available as free functions `renderOfflineTo(gpa, io, …, dir, path)` and `renderToBuffers(…)`, so no engine instance is needed for render (useful for MCP).
- Extras: `setProjectDir(dir, "Song.3daw")` sets where takes go (`media/`). `processCycle(inputs, out_l, out_r)` is the exact IOProc body, used by the tests to inject input. `collect()` frees retired graphs. `deviceBuffer()`.

**Deviations:** `create` needs `cfg.io` (Zig 0.16 file/mutex APIs). Recording needs `setProjectDir`; without it, takes fail and are counted in `Status.rec_errors`. `drainRecorded` returns `Take`s, and committing them is a separate step that mutates the project on the UI thread. `MediaStore` holds no summaries; WS-D's `io.summary.build` is exported from `io` for the UI to call on import.

## Measured

| What | Result |
|---|---|
| (a) offline render, 2 tracks (stereo + mono media, offsets, clip gain, EQ chains, pan, fader) vs independent reference | **bit-exact** (peak diff 0; threshold −120 dBFS). A negative control (pan 0.7→0.6) fails as it should. |
| (b) realtime path (`processCycle`, blocks 1–1024 incl. 61/97) vs offline (4096 blocks), with an EQ/fader graph swap and an identical republish | **bit-exact**, 3/3 swaps taken |
| (c) import → save → load → loadMedia → render | **bit-identical**. The WAV written by `renderOffline` matches too. |
| (d) SRC 44.1→48 kHz, 5 tones 220 Hz–15 kHz, vs analytic | **−120.5 dBFS** peak error (threshold −90) |
| SRC unit tests | 44.1→48 k tones up to 16 kHz < −95 dBFS. 96→48 k: passband < −95, 30 kHz rejected > 80 dB |
| R7 EQ golden (prefix) | < 1e-6 (−120 dBFS). Negative control > 1e-4. |
| Offline render speed (ReleaseFast, M3 Pro) | 60 s, 8 tracks × 2 EQs × 4 bands: 0.49 s = **~120× realtime** (Debug: 16×). Single thread. The EQ is per-sample f64 R7 code, not yet SIMD. |
| CoreAudio, built-in output, 48 kHz / 128 frames, 3 s, republishing every 10 ms | **0 xruns**, 300/300 graph swaps taken. Then arming restarted the device as an aggregate with input: running, 0 xruns (1 s). |

SRC quality: Kaiser-windowed sinc (β = 10), ±32 zero crossings, a 2048-phase f32 table with linear interpolation between phases. The cutoff is 0.92 × the lower Nyquist, so it anti-aliases when downsampling. Cost is about 70 taps per sample per channel at 44.1→48k, and it is stateless, so block-size independent and free to seek. Media at the engine rate skips SRC entirely (direct copy, bit-exact).

## Known gaps / notes for the integrator
- **Real-mic recording is untested.** Processes started by Claude have no mic permission, so recording is tested by injecting input buffers through `processCycle`, the same function the IOProc calls. Jorik: arm a track, `start()`, `.record`, `.stop`, then `drainRecorded` (M1_PLAN step 4).
- **Fixtures are gitignored:** `.gitignore` has `*.wav`, which matches `src/dsp/testdata/eq_{input,golden}.wav`. They are embedded with `@embedFile`, so a clean checkout won't compile `test-dsp`. Integrator: add `!src/dsp/testdata/*.wav` to `.gitignore` (or `git add -f`).
- Recording has no latency compensation yet. Takes start at the playhead when record was pressed. Shifting by input + output latency is still to do, using R3's latency figures. There is no input monitoring through tracks, and a take is always mono (the track's `input` channel). The loop is ignored while recording.
- Clip edges are hard cuts (no fades). Locate while playing can click. EQ coefficient changes jump with no coefficient ramp, while gain/pan/mute/solo ramp over 256 samples.
- When stopped, tracks still run their EQ on silence. That is wasted CPU, not a correctness problem.
- If several snapshots fall within one audio cycle, the meter is up to one snapshot interval late.
- Device loss, default-device switching and sample-rate changes while running are not handled (R3 open question 5). `start()` tries to set the device to the engine rate and otherwise fails with `SampleRateMismatch`.
- Offline render has no tail past `range.end` (no reverb in M1). Tempo is constant per project (core).
- core requests: none blocking. A project-level `master` track or gain would need a core change; for now the master is the plain sum.
