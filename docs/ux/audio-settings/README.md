# Settings ▸ Audio, the Audio panel and the Layouts menu (R25)

Shots from the windowed app at 1440×900 (2×), classic look, started with `TDAW_FAKE_INPUT=1` so that the
input meters show signal without a microphone. The machine that took them had no microphone permission, so
the panel shows the "Microphone access is off" line. That is the message Jorik sees in the same situation.

- `settings-audio-buffer.png`: the gear opens Settings, which has Audio, Record, MIDI inputs, Right-click
  menus and Metronome. The shot shows Audio ▸ Buffer size: the running size is marked, and each size shows
  its length in ms.
- `audio-panel-input-meter.png`: Settings ▸ Audio ▸ Audio panel. It shows the driver, the devices, the
  rate and the buffer, the input, output and overall latency (the overall latency is how far recorded takes
  move), microphone access, one meter per input channel with a peak hold, the input problem with its fix,
  and the Test tone and Change… buttons.
- `layouts-presets.png`: the grid button beside the gear opens Layouts, which has Workspaces, Presets,
  Looks, Window and Right-click menus. The shot shows the Presets submenu.

The research and the phased plan are in [docs/research/R25-live-preferences.md](../../research/R25-live-preferences.md).

## Recording: live waveform, latency, performance

- `live-recording-waveform.png`: four armed tracks, 10 s into a recording (fake input, buffer 128). Each
  take shows as a growing "Recording" clip with its waveform (peak, RMS inside), redrawn every frame. It
  starts where the take will land (latency-compensated) and reaches the playhead. The waveform for the
  last round trip (59 ms here) fills in as the audio arrives. The finished clip replaces it at stop.
- `console-window-buttons-clear.png`: the Console look in a macOS window. Nothing is drawn in the 78 pt
  under the window buttons: the transport already starts at 84 pt in every look, and the "3DAW / CONSOLE"
  ident now gives way there. It comes back in fullscreen, where the buttons are hidden.

Measured on this MacBook Pro (macOS 26.6) on 2026-12-10, with other 3DAW sessions running. Settings:
CoreAudio aggregate (mic + speakers), 48 kHz, buffer 128 (2.7 ms), four armed tracks, 20 s per run,
`--stats`, xruns from `status_get.audio`.

| Run | xruns | recorded frames dropped | UI fps | frame interval p50 / p99 |
|---|---|---|---|---|
| play, no recording (×2) | 0 / 0 | n/a | 116.4 / 114.7 | 8.33–8.56 ms / 24.6–24.9 ms |
| record 4 tracks (×4) | 0 in all | 0 in all | 113.6–116.0 | 8.33–8.47 ms / 14.7–24.2 ms |
| record + one 2880×1800 screenshot mid-take, before the fix | 2 | 11,776 | 103.7 | 8.33 / 35.5 ms |
| same after the fix (×3) | 0 | 0 | 114.4–116.4 | 8.35–8.49 ms / 9.4–22.5 ms |

The display runs at 120 Hz, so the p50 of 8.3 ms is one refresh. The p99 interval is the same with and
without recording. The fix for the screenshot run is a record ring of 8192 chunks (about 11 s for four
tracks, before 2.7 s) and a disk thread at user-interactive QoS.

The audio callback only copies into preallocated, wait-free rings: the take ring to the disk thread and
the live-peak ring to the UI. `zig build test-rt` runs every engine test, including recording, loopback
and the settings tests, under the realtime tripwire, with 0 allocations, locks or syscalls in the cycle.
The loopback test plays the metronome, feeds the output back as input after 480 samples, and sets driver
error compensation to the same 10 ms. The recorded take then equals the played output sample for sample
(within 24-bit rounding), so every click lands on the metronome.
