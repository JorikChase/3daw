# mp3lab: the MP3 encoder's test bench

`src/io/mp3.zig` is our own MPEG-1 Layer III encoder (clean room). This folder holds the tools
used to build and check it. They are not part of `zig build`; build the lab by hand:

```
zig build-exe -O ReleaseFast --dep mp3 --dep wav -Mroot=tools/mp3lab/mp3lab.zig \
  -Mmp3=src/io/mp3.zig -Mwav=src/io/wav.zig -femit-bin=/tmp/mp3lab
```

| command | what it does |
|---|---|
| `mp3lab gen <out.wav> sine\|fullsine\|noise\|sweep\|music <rate> <seconds>` | a 32-bit float stereo test signal (`music`: chords, bass, kick, snare, hats, clicks) |
| `mp3lab enc <in.wav> <out.mp3> <kbps> [long]` | encode (`long`: no block switching); prints speed (× real time) and encoder stats |
| `mp3lab cmp <ref.wav> <decoded.wav> [lowpass Hz]` | delay by cross-correlation, pre-echo before each attack, SNR, segmental SNR, worst segment, SNR per ⅓-octave band |
| `mp3lab probe <list> <out.mp3>` / `fit <decoded.wav> <n> <out>` | Huffman-table probes (below) |

Decode with the system decoder: `afconvert -f WAVE -d LEF32 x.mp3 x.wav` (built into macOS).

## How the Huffman tables were obtained

The 32 Layer III Huffman tables (spec Annex B) cannot be written from memory and nothing was
downloaded, so `huffman_probe.py` recovers them black-box from the macOS decoder (no decompiling,
only decoded output):

1. A probe is one mono 48 kHz frame: granule 0 holds one big-value pair coded with table T (or,
   for count1 table A, no big values), its bits a chosen string followed by `1`s (table B's code
   for a zero quadruple, so the rest decodes as silence); then an empty frame to isolate it.
2. Twelve calibration probes (a single +1 at lines 0–11, coded with count1 table B, which is
   four plain bits) give each line's decoded waveform. Every probe's decode is fitted to them by
   least squares, which reads back the decoded integer values and signs (residual ≤ 3 %).
3. For an unexplored prefix `f`, the probe `f111…` decodes to some leaf; flipping the j-th bit
   after `f` changes that leaf exactly while j is inside the codeword, which gives the codeword
   length k, so the code is `f` + k ones, and `f 1^i 0` (i < k) are new prefixes to explore.
4. Rounds repeat until no prefix is left: 20 rounds, ~38,000 probes, a few minutes.

Every table came out complete: xlen² codes (16 for count1 A), Kraft sum exactly 1, no conflict
between probes. `mp3_tab.zig`'s test checks that each table is a complete prefix code, and the
encoder's round trip through the system decoder (`src/app/audiofile.zig` test, the usertest)
checks the codes in use.

The polyphase prototype filter is our own as well (Kaiser β = 10.8 windowed sinc, cutoff tuned
for reconstruction); `mp3lab cmp` on a sweep through the system decoder was used to pick β
(β 10.8 with cutoff 1.144·π/64 gives 54.6 dB; β 9, 10, 12, 13 give 33–41 dB).
