# R3 — Zig realtime audio engine

Thread R3 · fills SPEC §2 · decisions D7, D21 (M1), A1, A3 · 2026-12-05 · status: **experiment done; acoustic round-trip still to measure (needs mic permission)**

## 1. Answer in 5 lines

1. Zig 0.16 drives CoreAudio directly: one HAL IOProc on a private aggregate device (mic + speakers), hand-written bindings, no C/C++ glue, no third-party dependency.
2. Measured on an M3 Pro with built-in audio: **0 xruns** at 64, 128 and 256 frames up to 80% callback load, while the control thread swapped the engine graph every 10 ms (about 1,500 lock-free swaps per 15 s run).
3. The HAL reports overloads once a callback takes more than **about 87% of the period**, at every buffer size. The engine's per-cycle budget is therefore about 0.85 × period.
4. On built-in hardware, round-trip latency is dominated by Apple's mic/speaker DSP: 2,199 of the 2,451 frames (51 ms) at 64. Our software part is 2 × buffer + 124 frames (5.2 ms at 64). Low latency needs an external interface.
5. One `process()` serves realtime and offline. Realtime output at 64/128/256 frames matched the offline render **bit-for-bit**, including during graph swaps and sample-accurate automation. Offline runs at about 230–330× realtime.

## 2. Findings with sources

**CoreAudio I/O**
- The HAL API (`AudioDeviceCreateIOProcID`) is the lowest layer user-space can reach on macOS. AUHAL (`kAudioUnitSubType_HALOutput`) wraps it and adds format conversion. A DAW wants the raw IOProc: no extra buffering, and it gets the device's native Float32 format directly. Measured: the built-in mic delivers 1 ch, interleaved float32; the speakers take 2 ch, interleaved float32, at 48 kHz. Buffer range is 15–4096 frames.
- On Apple Silicon Macs, the built-in mic and speakers are **separate devices**. A single callback that covers both input and output needs an aggregate device. We create a *private* one (`"private": 1`, gone when the process exits) with the output as clock master and drift compensation on the input. The aggregate adds 33 frames of input "device latency" (2,483 vs 2,451 frames reported).
- Reported latency per direction = device latency + stream latency + safety offset + buffer. Built-in values: input 0 + **1,439** + 50, output 70 + **690** + 74. The 1,439-frame (30 ms) mic stream latency is Apple's input DSP. It does not depend on buffer size, so 64-frame buffers buy little on built-in hardware.
- Measured HAL I/O offset (`inOutputTime.mSampleTime − inInputTime.mSampleTime` within one cycle) = **2N + 123** frames (251, 379, 635), exactly 2 × buffer + the two safety offsets. Adding the device and stream latencies gives the predicted round trip (2,450 / 2,578 / 2,834 frames), within 1 frame of the reported sum.
- Xrun detection: two independent detectors agreed exactly in every run: the HAL's `kAudioDeviceProcessorOverload` listener, and a skip in `inOutputTime.mSampleTime`. The overload count equalled the discontinuity count every time.
- Extra worker threads (parallel track processing) must join the device's **audio workgroup** (`kAudioDevicePropertyIOThreadOSWorkgroup` → `os_workgroup_join`). Then the scheduler on Apple Silicon treats them as part of the same deadline and does not place them on efficiency cores. Only realtime threads can join. Developers report sparse docs and occasional `EINVAL` from `os_workgroup_join`. Sources: [Apple: Adding parallel real-time threads to audio workgroups](https://developer.apple.com/documentation/audiotoolbox/adding-parallel-real-time-threads-to-audio-workgroups), [Apple: porting audio code to Apple silicon](https://developer.apple.com/documentation/apple-silicon/porting-your-audio-code-to-apple-silicon), [WWDC20 10224](https://developer.apple.com/videos/play/wwdc2020/10224/), [forum: join returns EINVAL](https://developer.apple.com/forums/thread/697874).

**Windows (second platform, A1)**
- WASAPI exclusive mode gives the lowest latency without a driver, but it locks the device. Shared mode was historically held to about 10 ms. `IAudioClient3::InitializeSharedAudioStream` (Windows 10+) allows shorter periods that are multiples of the engine's fundamental period, queried at runtime with `GetSharedModeEnginePeriod`. Another app opening a normal shared stream can push the period back up. Sources: [MS docs InitializeSharedAudioStream](https://learn.microsoft.com/en-us/windows/win32/api/audioclient/nf-audioclient-iaudioclient3-initializesharedaudiostream), [MS low-latency audio](https://learn.microsoft.com/en-us/windows-hardware/drivers/audio/low-latency-audio), [PortAudio #385](https://github.com/PortAudio/portaudio/issues/385), [JUCE #560](https://github.com/juce-framework/JUCE/issues/560).
- **ASIO**: since 2025-10-15, the Steinberg ASIO SDK is dual-licensed, proprietary or **GPLv3**. GPLv3 code can be combined with AGPLv3 code (GPLv3 §13 / AGPLv3 §13), so ASIO can ship inside 3DAW (D4). The "ASIO" name and logo are optional under GPLv3, and if used must follow Steinberg's trademark rules (D6). Sources: [heise](https://heise.de/-10963451), [Libre Arts](https://librearts.org/2025/11/steinberg-relicenses-vst3-and-asio/), [Steinberg ASIO licensing FAQ](https://forums.steinberg.net/t/asio-sdk-proprietary-licensing-faq/1044024), [CDM](https://cdm.link/open-steinberg-vst3-and-asio/). (VST3 3.8 moved to MIT, which matters for R5.)

**Realtime thread rules** (standard practice; R. Bencina, "Real-time audio programming 101: time waits for nothing", and the CoreAudio API list)
- The audio thread must not allocate or free, take a mutex or wait on a condition variable, do file or network I/O, log, call Objective-C or Swift runtimes, or call anything with unbounded time. The HAL IOProc thread is already a time-constraint (realtime) thread, so the engine must not change its priority.
- Zig helps here: allocators are explicit parameters, so a function without an `Allocator` cannot allocate. The engine's `process()` takes none. There are no hidden exceptions, destructors or GC.

## 3. Options compared + recommendation

| Question | Options | Recommendation |
|---|---|---|
| macOS I/O layer | HAL IOProc · AUHAL · AVAudioEngine | **HAL IOProc**, with a private aggregate device when input and output devices differ. AUHAL only if we later need its converters. AVAudioEngine is too high level, and it is Obj-C/Swift. |
| Bindings | `@cImport` · translate-c in build.zig · hand-written externs | **Hand-written** (`ca.zig`, about 250 lines). They stay small, are stable across Zig releases and need no SDK header quirks. Revisit if the surface grows past about 1k lines. |
| Cross-platform I/O | miniaudio (MIT/unlicense, C) · PortAudio (MIT) · RtAudio (MIT) · own backends | **Own Zig backends** (CoreAudio now, then WASAPI + ASIO). A DAW needs aggregate devices, workgroups, exclusive mode and ASIO buffer switching, and these libraries hide them. Keep miniaudio as an emergency fallback (license-compatible). |
| Control→audio updates | mutex + try-lock · message queue only · **immutable graph swap + SPSC event queue** | **Graph swap + SPSC.** Topology changes compile a new immutable graph on the control thread, published with one atomic pointer. The audio thread retires the old one to the control thread through an SPSC ring, so freeing never happens on the audio thread. Parameter changes travel as timestamped events through an SPSC ring. Node *state* (delay lines, ramps, filter memory) lives outside the graph and is keyed by stable node ID, so a swap keeps it. |
| Automation | per-block value · per-sample curve · **event-split blocks + per-sample ramps** | **Split the block at each event and ramp per sample.** Events land on their exact sample, independent of buffer size (tested). Automation curves become ramp events, or are evaluated per sample inside a node. |
| PDC | per-track only · **graph-wide longest-path compensation** | **Graph-wide.** Each node reports its latency. When compiling the graph, the control thread computes each path's total latency and inserts compensation delays so all paths meet at the max. The total is reported to transport and recording for alignment. The toy version (per-track) is tested. A graph-wide longest-path version is needed for sends and sidechains (R5/R7). |
| Offline render | separate code path · **same `process()` driven by a loop** | **Same `process()`.** Proven bit-identical to realtime. Offline can use larger blocks and multiple threads. Plugins get `isOffline` through the R5 shim. |

## 4. Experiment

**Built:** `experiments/R3-zig-engine/` (Zig 0.16, about 1,350 lines including tests, no dependencies). See its README for every command.
- `ca.zig`: CoreAudio/CF bindings, private aggregate device builder. `rt.zig`: wait-free SPSC ring and graph publish/retire slot. `engine.zig`: immutable graph, persistent node state, sample-accurate events, PDC, offline render, -30 dBFS hard cap. `wav.zig`: WAV read (PCM 16/24/32, float, extensible) and write. `main.zig`: IOProc, two xrun detectors, callback timing histogram, synthetic load, acoustic chirp loop test.
- Sources played: 440 Hz sine, a WAV clip (generated at 44.1 kHz and read back through the loader, which exercises resampling to 48 kHz; any WAV via `--wav`), mic→speaker passthrough at -30 dB. A simulated 512-sample plugin latency on the clip track exercises PDC. Scripted gain automation runs every 250 ms.
- Run: `cd experiments/R3-zig-engine && zig build test --summary all && scripts/bench.sh`. Raw output is written to `out/bench.txt` and `out/edge.txt` (gitignored).

**Unit tests: 9/9 pass.** SPSC order and capacity, SPSC across threads (200k items), slot publish/acquire/retire, an event landing on its exact sample (step and ramp), PDC alignment (an impulse through 0-latency and 300-latency paths sums at one sample), render identical at block 64 vs 4096, output never above -30 dBFS, WAV round trip.

**Measured** (M3 Pro, macOS 26.6.2, built-in mic + speakers via private aggregate, 48 kHz, ReleaseFast, 15 s runs, graph swap every 10 ms, mode `all` = sine + clip(PDC 512) + passthrough):

| Buffer | Period | Load 0% xruns | 50% | 80% | Steady callback p99 @0% | Max callback @0% | HAL I/O offset | Reported RTL | Of which device+stream |
|---|---|---|---|---|---|---|---|---|---|
| 64 | 1.33 ms | **0** | **0** | **0** | ≤ 20 µs | 728 µs ¹ | 251 fr (5.2 ms) | 2,451 fr = **51.1 ms** | 2,199 fr (45.8 ms) |
| 128 | 2.67 ms | **0** | **0** | **0** | ≤ 70 µs | 214 µs | 379 fr (7.9 ms) | 2,579 fr = **53.7 ms** | 2,199 fr |
| 256 | 5.33 ms | **0** | **0** | **0** | ≤ 40 µs | 479 µs | 635 fr (13.2 ms) | 2,835 fr = **59.1 ms** | 2,199 fr |

xruns = HAL `ProcessorOverload` events, equal to sample-clock discontinuities in every run. About 1,530 graph swaps were taken by the audio thread per 15 s run, with 0 late automation events and 0 safety-clamp hits.
¹ A single outlier, probably OS preemption. It is still inside the period. Warm-up (the first 16 cycles) is measured separately: 21–42 µs on later runs.

**Where it breaks** (8 s runs, synthetic load = busy-wait for a fraction of the period):

| Buffer | 85% | 90% | 95% |
|---|---|---|---|
| 64 | 1 overload | 1,281 / 5,301 cycles | every cycle |
| 128 | 0 | 77 / 3,202 | every cycle |
| 256 | 0 | 1 / 1,645 | every cycle |

The HAL needs about 13% of every period for itself on this aggregate device (safety margin plus drift compensation). Our own deadline check (callback > period) never fired: the HAL declares the overload first.

**Realtime == offline:** realtime capture versus offline render (block 4096) of the same graph and automation was **bit-exact** at 64, 128 and 256 frames (sine) and at 128 (WAV clip, 859 swaps), with about 530 graph swaps during each sine run. (An early run showed `NO` at 256. Cause: a comparison bug, where 240,000 frames is not a multiple of 256 and the last partial buffer was never captured. It was fixed by comparing only captured frames, then re-run.)

**Offline speed:** 60 s of sine + clip with PDC rendered in 180–258 ms = **233–333× realtime** on one thread. This is unoptimised: a per-sample f64 `sin` and a switch per sample per track.

**Not measured: acoustic round trip.** `r3 latency` plays six 50 ms chirps at -30 dBFS and finds them in the mic recording with a matched filter. Under Claude Code, the process has no microphone permission, so the input is all zeros (both from the agent shell and from the app's terminal panel). To get the number, run this in Terminal.app and approve the mic prompt:
`cd experiments/R3-zig-engine && for b in 64 128 256; do ./zig-out/bin/r3 latency --buffer $b 2>&1 | grep -E "measured RTL|RESULT"; done`
Expected: about 2,450 / 2,580 / 2,835 frames plus 15–30 frames of air path (speaker to mic, about 10–20 cm). The same command on an external interface with a loopback cable gives the real low-latency figure.

## 5. Proposed SPEC text — §2 Engine (Zig)

> ### Behaviour
> The engine plays and records audio with a constant, reported latency. It never glitches while the user edits (adding or removing tracks and devices, moving clips, turning knobs), whether the edit comes from the UI, MCP or a collaborator. Buffer size is a user setting (default 128 at 48 kHz; 32–2048 allowed). Rendering to a file produces the same samples as playback, faster than realtime.
>
> ### Engine
> - **I/O backends** (own Zig code, no I/O library): macOS = CoreAudio HAL IOProc. When input and output devices differ, the engine creates a private aggregate device (output device is clock master, drift compensation on the others). Windows = WASAPI (shared via `IAudioClient3` low-latency period, plus exclusive mode) and ASIO (Steinberg SDK under GPLv3, compatible with AGPL-3). Linux later (A1).
> - **Threads:** (1) the *audio thread*, owned by the OS driver callback. (2) *Audio workers* for parallel graph processing: realtime threads joined to the device's audio workgroup (`os_workgroup` on macOS, MMCSS "Pro Audio" on Windows). (3) The *control thread*, which owns the project model and is the only writer to the engine. UI, MCP (D13) and CRDT merges (D14) all go through it. (4) *Disk threads* for streaming and recording, connected by SPSC rings.
> - **Realtime rules** (enforced in review and by an `rt` lint): code reachable from `process()` takes no `Allocator`, never locks, never makes a syscall, never logs, and never waits. All buffers are sized when the graph is compiled. Debug builds check this with an allocation tripwire on the audio thread.
> - **Graph updates:** the control thread compiles an immutable `Graph` (topology, node order, buffer assignment, PDC delays) and publishes it with one atomic pointer swap. The audio thread picks it up at the next cycle start and returns the old one through an SPSC retire ring. Only the control thread frees memory. Node state lives in a stable pool keyed by node ID, so swaps never lose delay lines, envelopes or filter memory.
> - **Parameters and automation:** every change is a timestamped event `{sample_time, node, param, value, ramp}` on a wait-free SPSC ring. The audio thread splits the block at each event's exact sample, and parameters ramp per sample. Results do not depend on buffer size. Events that arrive late apply at sample 0 of the current block and are counted.
> - **Plugin delay compensation:** every node reports its latency, and plugins report theirs through the R5 shim. When compiling the graph, the engine computes each path's latency and inserts compensation delays so all paths, sends and sidechains included, meet at the same sample. Total latency is reported to transport (recording is shifted by input + output + graph latency). A latency change recompiles the graph.
> - **Offline render:** the same `process()` driven by a loop with large blocks (4096). It must be bit-identical to realtime for deterministic content (CI test). Plugins are told they are offline.
> - **Budget:** the engine must finish within 0.85 × buffer period (measured: the macOS HAL declares overload at about 87%). The load meter shows engine time against that budget, not against the full period.
> - **xrun accounting:** the backend counts overloads (CoreAudio `kAudioDeviceProcessorOverload`) and device sample-clock discontinuities, and exposes both to the UI and MCP.
> - **Safety:** an output safety limiter (on by default, configurable) catches NaN/Inf and anything above 0 dBFS.
>
> ### MCP (D13)
> `engine.status` (sample rate, buffer, reported latency in/out/graph, xruns, load), `engine.set_buffer`, `engine.render_offline(range, path)`. Parameter writes go through the control thread, never directly to the audio thread.
>
> ### Tests
> Unit: SPSC/slot, sample-accurate events, PDC alignment, block-size independence, offline == realtime. Device test (manual or CI on hardware): 15 s runs at 64/128/256 with 80% synthetic load and 10 ms graph swaps → 0 xruns. Golden audio: offline render hashes.
>
> ### Experiment
> `experiments/R3-zig-engine/`, results in `docs/research/R3-zig-engine.md` §4.

## 6. Open questions / new decisions needed

1. **Measure the acoustic round trip in Terminal.app** (one command, §4) and, better, on an external USB interface with a loopback cable. Built-in hardware is not a meaningful latency target (2,199 frames of fixed DSP latency). *Proposal:* M1's latency target is "software adds ≤ 2 × buffer + safety offsets", which is met today.
2. **Should we ship ASIO under its GPLv3 option?** It is legally compatible with AGPL-3 as far as this research can tell, but legal should confirm. Trademark use of the "ASIO" name follows Steinberg's rules (D6).
3. **Aggregate device policy:** create a private aggregate automatically when the user picks different in/out devices (as tested), or require the user to build one in Audio MIDI Setup? *Proposal:* automatic and private, rebuilt when devices change.
4. **Multi-core graph scheduling** (worker threads plus audio workgroup) is not built yet. It is the next R3 experiment, together with a graph-wide PDC longest-path test using sends and sidechains (needs the R7 rack model).
5. **Clock drift and device loss:** handle device unplug, sample-rate change and default-device switch (property listeners → control thread → rebuild). Not yet tested.
6. **Sample-rate conversion quality** for clips at other rates: the experiment uses linear interpolation at load time. A real SRC (for example libsamplerate, BSD-2, or our own) is needed and overlaps with R2/R10.
7. Cross-thread handover with R5: the plugin shim must expose latency changes and `isOffline` to this engine. With R8: MCP calls land on the control thread (§5 Threads).
