# Sampler Rack: screenshots

The Sampler Rack (the `drums` device, see [docs/sampler-rack.md](../../sampler-rack.md)) in the
Classic look at 1440 × 900. Taken over MCP with `--no-audio --no-plugin-scan`. The test audio is
the repo's own synthesised kit (the factory samples from `io.inst_preset`), written to files and
loaded with `rack_load`, which takes the same path as a Finder drop.

| Shot | What it shows |
|---|---|
| `1-empty.png` | A new rack: the bank strip (bank 3 = C1–D#2 selected), Keys, Pick files…, 16 empty pads from C1 at the bottom left, and the editor for C1. |
| `2-eight-files.png` | Eight files dropped: they fill C1–G1 in name order. Each pad shows its name, its note and a mini waveform; the bank dot marks a bank with samples. The editor shows the whole sample. |
| `3-swap-in-progress.png` | C1 is dragged onto D1 with the button still held (`ui_drag` with `hold`). The source is dimmed ("moving…"); the target is outlined with "Swap" (⌥ shows "+ Copy"). |
| `4-pad-editor.png` | The D1 pad after `rack_pad_set`: transpose −3, fine +15 ct, start 5 %, end 60 % (the markers on the waveform), gate mode, A/D/R 2/400/120 ms, choke group 1. The pad shows the tags "G C1". |
| `5-pad-menu.png` | Right-click on a pad: Rename, Clear, Duplicate, Reverse, Gate, Choke group ▸. Shown here as a radial menu, the default style. |
