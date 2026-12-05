# 3DAW — Specification (skeleton)

Status: **skeleton, 2026-12-05.** Each section is filled from the research/experiment thread named
in its header (see `RESEARCH.md`). Decisions it must respect are cited as D#. A section is done when
it has: behaviour, data model, UI, MCP surface, tests, and the experiment that proved it.

Section template:

```
### Behaviour      what the user sees and does, step by step
### Data model     what is stored in the project (CRDT-safe, D14)
### Engine         realtime-thread work, latency, allocation rules
### UI             layout, states, motion tokens used (design/tokens.json)
### MCP            tools/resources exposed (D13)
### Tests          automated MCP tests + golden-audio tests
### Experiment     link to experiments/<R#>/ and its result
### Open           questions left
```

---

## 1. Product overview
Open-source DAW (D1) that starts with Ableton Live's layout (D10), adds live multiplayer (D14),
a built-in FX suite (D16) and is fully drivable over MCP (D13).

## 2. Engine — Zig  ← R3
Audio I/O (CoreAudio, then WASAPI/ASIO), realtime thread model, lock-free graph, plugin delay
compensation, sample-accurate automation, offline render. (D7)

## 3. Audacity fork & replacement map  ← R2
Which Audacity modules we keep for the prototype, the order they get replaced by Zig, license
notes. (D3, D4)

## 4. UI framework — Zig window + WebGPU  ← R4
Window/transparency, renderer, text, widget tree, input, 120 Hz timeline perf budget. (D9)

## 5. Layout & views (Ableton baseline)  ← R1, R9
5.1 Session view · 5.2 Arrangement view · 5.3 Browser · 5.4 Detail/clip view · 5.5 Device chain ·
5.6 Mixer · 5.7 **Piano roll (beyond Live)** · 5.8 **Automation & envelopes (beyond Live)** ·
5.9 **Animations & transitions**. (D10, D24)

## 6. Racks & node view  ← R7
Rack data model, parallel chains, macros, node-graph view of the same model, modulation. (D12)

## 7. Built-in devices  ← R7
7.1 Delay · 7.2 EQ + spectrogram · 7.3 Compressor + sidechain · 7.4 Pitch correction (D18) ·
7.5 Shaper engine: lanes + device (D17) · 7.6 Sound-goodizer preset (D19).

## 8. Plugin hosting  ← R5
JUCE host shim, VST3/AU/CLAP, sandboxing/crash isolation, plugin UI embedding, native 3DAW
plugin API. (D8, D11)

## 9. Multiplayer  ← R6
CRDT project model, presence, conflict rules for realtime params, iroh transport, media sync,
join flow ("share a link"). (D14, D15)

## 10. MCP, SDK & automated testing  ← R8
MCP server placement (never on the audio thread), tool/resource schema, UI-tree schema, input
injection, screenshots, golden-audio tests, UX workflow tests, mod loading. (D13)

## 11. File formats & export  ← R10
Native project format, `.als` read/write, audio/stem/MIDI export matching Live 12. (D20)

## 12. Design system  ← R9
Tokens (`design/tokens.json`), palette page (`design/palette.html`), motion rules. (D23)

## 13. Milestones
- **M1 (D21):** Zig engine + arrangement timeline + record/play audio clips + one built-in FX + MCP control.
- M2+: set after R1–R10 report.
