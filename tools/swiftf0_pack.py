"""Pack SwiftF0 0.3.0 (MIT, Lars Nieradzik) weights into src/dsp/models/swiftf0.bin.

Input: the flat float32 file written by experiments/R21-pitch-ml/tools/export_swiftf0.py
(R21 branch claude/r21-pitch-ml-9926e2), layout: win1024, win2048, win512, band1024 [513x128],
band2048 [1025x128], band512 [257x128], then the conv tensors (see src/dsp/swiftf0.zig), logf[95],
freqs[95]. Output (little endian):
    b"SF03"  u32 n_conv_floats  f32 conv[n]
    3 x ( u32 count  (u16 bin, u16 band, f32 w) x count )     band matrices, sparse
    f32 logf[95]
Standard library only:  python3 -I tools/swiftf0_pack.py <swiftf0.f32> src/dsp/models/swiftf0.bin
"""
import sys, struct, array
a = array.array("f"); a.frombytes(open(sys.argv[1], "rb").read())
o = 1024 + 2048 + 512
bands = []
for nb in (513, 1025, 257):
    ent = []
    for k in range(nb):
        for j in range(128):
            w = a[o + k * 128 + j]
            if w != 0.0: ent.append((k, j, w))
    bands.append(ent); o += nb * 128
nconv = len(a) - o - 95 - 95
conv = a[o:o + nconv]; o += nconv
logf = a[o:o + 95]
with open(sys.argv[2], "wb") as f:
    f.write(b"SF03"); f.write(struct.pack("<I", nconv)); f.write(conv.tobytes())
    for ent in bands:
        f.write(struct.pack("<I", len(ent)))
        for k, j, w in ent: f.write(struct.pack("<HHf", k, j, w))
    f.write(logf.tobytes())
print("conv floats", nconv, "band entries", [len(e) for e in bands])
