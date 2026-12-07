"""Export SwiftF0 (MIT, Lars Nieradzik, pip `swift-f0` 0.3.0) from its ONNX graph into a flat
little-endian float32 file our Zig inference reads, plus a reference run through ONNX Runtime
for bit-level validation and a timing baseline.

    uv run --with onnx --with onnxruntime --with numpy python -I tools/export_swiftf0.py \
        models/dl_swiftf0/x/swift_f0/model.onnx models/dl_swiftf0

Writes  <out>/swiftf0.f32   tensors in the order of NAMES below, each flattened C-order
        <out>/ref_in.f32    a 16 kHz test signal (glide + vibrato + noise)
        <out>/ref_out.f32   ORT pitch[T] then confidence[T]
        <out>/ort_timing.txt per-call ORT times (batch 10 s; streaming one call per hop)
"""
import sys, time, numpy as np, onnx
from onnx import numpy_helper

src, out = sys.argv[1], sys.argv[2]
m = onnx.load(src)
init = {t.name: numpy_helper.to_array(t) for t in m.graph.initializer}

def band(vals, idx, shape):
    a = np.zeros(int(np.prod(shape)), np.float32)
    a[idx] = vals
    return a.reshape(shape)

tensors = [
    ("win1024", init["v41"]), ("win2048", init["v161"]), ("win512", init["v262"]),
    ("band1024", band(init["v124"], init["v123"], init["v126"])),   # [513,128]
    ("band2048", band(init["v242"], init["v241"], init["v244"])),   # [1025,128]
    ("band512", band(init["v343"], init["v342"], init["v345"])),    # [257,128]
]
convs = ["v353", "v354", "v357", "v358", "v361", "v362", "v366", "v367", "v370", "v371",
         "v375", "v376", "v379", "v380", "v384", "v385", "v388", "v389", "v393", "v394",
         "v397", "v398", "v402", "v403", "v406", "v407", "v413", "v414", "v425", "v426",
         "v417", "v418", "v430", "v431", "v434", "v435"]
tensors += [(n, init[n]) for n in convs]
tensors += [("logf", init["v455"].astype(np.float32)), ("freqs", init["v438"])]
with open(f"{out}/swiftf0.f32", "wb") as f:
    for name, a in tensors:
        a = np.ascontiguousarray(a, dtype=np.float32)
        f.write(a.tobytes())
        print(name, a.shape, a.size)
print("total floats", sum(a.size for _, a in tensors))

# Reference signal at 16 kHz: harmonic glide 110->440 Hz with vibrato, silence, noise burst.
fs = 16000
t = np.arange(fs * 3) / fs
f0 = 110 * 2 ** (2 * t / 3) * 2 ** (0.4 / 12 * np.sin(2 * np.pi * 5.5 * t))
ph = 2 * np.pi * np.cumsum(f0) / fs
x = sum((0.8 / k) * np.sin(k * ph) for k in range(1, 12)) * 0.3
x = np.concatenate([np.zeros(4000), x, np.zeros(3000), 0.05 * np.random.default_rng(1).standard_normal(6000)])
x = x.astype(np.float32)
x.tofile(f"{out}/ref_in.f32")

import onnxruntime as ort
so = ort.SessionOptions(); so.intra_op_num_threads = 1
s = ort.InferenceSession(src, so, providers=["CPUExecutionProvider"])
feed = lambda a: {"audio": a[None, :], "fmin": np.array(46.875, np.float32), "fmax": np.array(2093.75, np.float32)}
p, c = s.run(["pitch", "confidence"], feed(x))
np.concatenate([p[0], c[0]]).astype(np.float32).tofile(f"{out}/ref_out.f32")
print("frames", p.shape)

# Timing: 10 s batch, and streaming (one call per 256-sample hop on a 23-frame window, which
# is what a streamed frame needs: 11 left + itself + 10 right + window).
xb = np.tile(x, 3)[: fs * 10].astype(np.float32)
for _ in range(3): s.run(None, feed(xb))
t0 = time.perf_counter(); n = 20
for _ in range(n): s.run(None, feed(xb))
batch = (time.perf_counter() - t0) / n
win = np.ascontiguousarray(xb[: 256 * 23])
for _ in range(50): s.run(None, feed(win))
t0 = time.perf_counter(); n = 2000
for _ in range(n): s.run(None, feed(win))
per = (time.perf_counter() - t0) / n
with open(f"{out}/ort_timing.txt", "w") as f:
    f.write(f"ort {ort.__version__} 1 thread\n")
    f.write(f"batch 10 s: {batch*1e3:.2f} ms -> {batch/10*100:.3f} % of one core\n")
    f.write(f"stream call (23-frame window) {per*1e6:.1f} us per 16 ms hop -> {per/0.016*100:.2f} % of one core\n")
print(open(f"{out}/ort_timing.txt").read())
