#!/usr/bin/env python3
"""R7 golden-audio reference (pure Python stdlib, float64).

An *independent* implementation of the two experiment devices, written from the same
public formulas as the Zig code (RBJ Audio-EQ-Cookbook biquads, Butterworth cascades,
power-curve shaper). It writes:

  fixtures/input.wav          stereo test signal (float32, 48 kHz, 2 s)
  fixtures/eq_golden.wav      input through the EQ preset below
  fixtures/shaper_golden.wav  input through the shaper preset below

The Zig test (`zig build test`) reads input.wav, runs its own DSP and compares to the
goldens within a tolerance. Re-run this only when the preset or algorithm changes on purpose:

  python3 -I ref/reference.py
"""
import math
import os
import struct
import sys

FS = 48000
SECONDS = 2
N = FS * SECONDS
HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.join(HERE, "..", "fixtures")


# ---------------------------------------------------------------- wav (IEEE float32)
def write_wav(path, chans):
    n = len(chans[0])
    nc = len(chans)
    data = bytearray()
    for i in range(n):
        for c in range(nc):
            data += struct.pack("<f", chans[c][i])
    fmt = struct.pack("<HHIIHH", 3, nc, FS, FS * nc * 4, nc * 4, 32)
    riff = b"WAVE" + b"fmt " + struct.pack("<I", len(fmt)) + fmt
    riff += b"data" + struct.pack("<I", len(data)) + bytes(data)
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", len(riff)) + riff)


def f32(x):
    return struct.unpack("<f", struct.pack("<f", x))[0]


# ---------------------------------------------------------------- test signal
def make_input():
    seed = 0x3DA0
    def rnd():
        nonlocal seed
        seed = (seed * 1664525 + 1013904223) & 0xFFFFFFFF
        return seed / 4294967296.0 * 2.0 - 1.0
    L, R = [], []
    f0, f1 = 20.0, 20000.0
    k = math.log(f1 / f0)
    for n in range(N):
        t = n / FS
        # log sine sweep 20 Hz -> 20 kHz over the 2 s (exponential chirp phase)
        sweep = math.sin(2 * math.pi * f0 * SECONDS / k * (math.exp(t / SECONDS * k) - 1.0))
        l = 0.25 * math.sin(2 * math.pi * 110.0 * t) + 0.2 * sweep + 0.08 * rnd()
        r = 0.25 * math.sin(2 * math.pi * 440.0 * t) - 0.2 * sweep + 0.08 * rnd()
        L.append(f32(l)); R.append(f32(r))
    return L, R


# ---------------------------------------------------------------- EQ
def rbj(kind, f, gain_db, q):
    A = 10 ** (gain_db / 40.0)
    w = 2 * math.pi * f / FS
    cw, sw = math.cos(w), math.sin(w)
    al = sw / (2 * q)
    if kind == "bell":
        b = (1 + al * A, -2 * cw, 1 - al * A); a = (1 + al / A, -2 * cw, 1 - al / A)
    elif kind == "notch":
        b = (1, -2 * cw, 1); a = (1 + al, -2 * cw, 1 - al)
    elif kind == "lp2":
        b = ((1 - cw) / 2, 1 - cw, (1 - cw) / 2); a = (1 + al, -2 * cw, 1 - al)
    elif kind == "hp2":
        b = ((1 + cw) / 2, -(1 + cw), (1 + cw) / 2); a = (1 + al, -2 * cw, 1 - al)
    elif kind in ("ls", "hs"):
        sA = 2 * math.sqrt(A) * al
        if kind == "ls":
            b = (A * ((A + 1) - (A - 1) * cw + sA), 2 * A * ((A - 1) - (A + 1) * cw),
                 A * ((A + 1) - (A - 1) * cw - sA))
            a = ((A + 1) + (A - 1) * cw + sA, -2 * ((A - 1) + (A + 1) * cw),
                 (A + 1) + (A - 1) * cw - sA)
        else:
            b = (A * ((A + 1) + (A - 1) * cw + sA), -2 * A * ((A - 1) + (A + 1) * cw),
                 A * ((A + 1) + (A - 1) * cw - sA))
            a = ((A + 1) - (A - 1) * cw + sA, 2 * ((A - 1) - (A + 1) * cw),
                 (A + 1) - (A - 1) * cw - sA)
    else:
        raise ValueError(kind)
    return (b[0] / a[0], b[1] / a[0], b[2] / a[0], a[1] / a[0], a[2] / a[0])


def one_pole(kind, f):
    K = math.tan(math.pi * f / FS)
    a1 = (K - 1) / (K + 1)
    if kind == "lp1":
        b0 = K / (1 + K); return (b0, b0, 0.0, a1, 0.0)
    b0 = 1 / (1 + K); return (b0, -b0, 0.0, a1, 0.0)


def cut_sections(kind, f, slope):
    """Butterworth cascade. slope in dB/oct: 6, 12, 24, 48."""
    order = slope // 6
    secs = []
    if order % 2 == 1:
        secs.append(one_pole("lp1" if kind == "high_cut" else "hp1", f))
    for k in range(1, order // 2 + 1):
        num = (2 * k - 1) if order % 2 == 0 else 2 * k  # odd N: angles k*pi/N
        q = 1.0 / (2.0 * math.cos(num * math.pi / (2 * order)))
        secs.append(rbj("lp2" if kind == "high_cut" else "hp2", f, 0.0, q))
    return secs


def band_sections(b):
    kind = b["type"]
    if kind in ("low_cut", "high_cut"):
        return cut_sections(kind, b["freq"], b["slope"])
    m = {"bell": "bell", "notch": "notch", "low_shelf": "ls", "high_shelf": "hs"}[kind]
    return [rbj(m, b["freq"], b.get("gain", 0.0), b["q"])]


class Biquad:  # transposed direct form II, float64
    def __init__(self, c):
        self.c = c; self.z1 = 0.0; self.z2 = 0.0
    def tick(self, x):
        b0, b1, b2, a1, a2 = self.c
        y = b0 * x + self.z1
        self.z1 = b1 * x - a1 * y + self.z2
        self.z2 = b2 * x - a2 * y
        return y


# Golden preset (keep identical to golden_test.zig)
EQ_PRESET = [
    dict(type="low_cut", freq=30.0, slope=24, place="stereo"),
    dict(type="bell", freq=250.0, gain=-4.0, q=1.2, place="stereo"),
    dict(type="bell", freq=3000.0, gain=5.0, q=0.8, place="mid"),
    dict(type="high_shelf", freq=10000.0, gain=3.0, q=0.707, place="side"),
    dict(type="notch", freq=1000.0, q=8.0, place="left"),
    dict(type="low_shelf", freq=120.0, gain=2.5, q=0.6, place="right"),
    dict(type="high_cut", freq=18000.0, slope=6, place="stereo"),
]


def run_eq(L, R):
    bands = []
    for b in EQ_PRESET:
        secs = band_sections(b)
        bands.append((b["place"], [Biquad(c) for c in secs], [Biquad(c) for c in secs]))
    oL, oR = [], []
    for i in range(len(L)):
        l, r = float(L[i]), float(R[i])
        for place, fa, fb in bands:
            if place == "stereo":
                for s in fa: l = s.tick(l)
                for s in fb: r = s.tick(r)
            elif place == "left":
                for s in fa: l = s.tick(l)
            elif place == "right":
                for s in fb: r = s.tick(r)
            else:
                m, sd = 0.5 * (l + r), 0.5 * (l - r)
                if place == "mid":
                    for s in fa: m = s.tick(m)
                else:
                    for s in fa: sd = s.tick(sd)
                l, r = m + sd, m - sd
        oL.append(l); oR.append(r)
    return oL, oR


# ---------------------------------------------------------------- shaper
BPM = 120.0
SPB = FS * 60.0 / BPM  # samples per beat = 24000 (integer on purpose)


def shape(t, tension):
    if abs(tension) < 1e-6:
        return t
    k = tension * 6.0
    return (math.exp(k * t) - 1.0) / (math.exp(k) - 1.0)


def curve_eval(pts, length, x):
    """pts: list of (x_beats, y, tension_of_segment_starting_here), sorted, x in [0,length)."""
    x = x % length
    n = len(pts)
    for i in range(n):
        x0, y0, c = pts[i]
        if i + 1 < n:
            x1, y1, _ = pts[i + 1]
        else:
            x1, y1 = pts[0][0] + length, pts[0][1]
        if x < x0:  # before first point: wrap segment from last
            xl, yl, cl = pts[-1]
            xl -= length
            return yl + (pts[0][1] - yl) * shape((x - xl) / (pts[0][0] - xl), cl)
        if x < x1:
            return y0 + (y1 - y0) * shape((x - x0) / (x1 - x0), c)
    raise AssertionError


VOL = dict(length=1.0, pts=[(0.0, 1.0, -0.8), (0.5, 0.1, 0.5), (0.75, 0.6, 0.0)])  # pump
PAN = dict(length=4.0, pts=[(0.0, 0.5, 0.0), (1.0, 0.0, 0.3), (2.0, 0.5, 0.0), (3.0, 1.0, -0.3)])
TIME_WINDOW_BEATS = 1.0
# time curve: y = fraction of the window to read from (must stay <= x/len for realtime)
TIME = dict(length=1.0, pts=[(0.0, 0.0, 0.0), (0.5, 0.25, 0.0), (0.75, 0.25, 0.0)])
# 0..0.5: half speed; 0.5..0.75: freeze; 0.75..1: catch up towards 0.25->0 wrap (y back to 0)


def run_shaper(L, R):
    W = TIME_WINDOW_BEATS * SPB
    oL, oR = [], []
    for n in range(len(L)):
        beat = n / SPB
        # time remap: read position inside current window, causal clamp
        ws = math.floor(n / W) * W
        p = (n - ws) / W
        y = curve_eval(TIME["pts"], TIME["length"], p * TIME["length"])
        r = min(y, p) * W
        d = (n - ws) - r  # lookback in samples, 0 <= d <= W
        pos = n - d
        i0 = math.floor(pos); fr = pos - i0
        i1 = min(i0 + 1, n)
        l = L[i0] + (L[i1] - L[i0]) * fr
        rr = R[i0] + (R[i1] - R[i0]) * fr
        # volume
        g = curve_eval(VOL["pts"], VOL["length"], beat)
        l *= g; rr *= g
        # pan (balance, constant power, unity at centre)
        pv = curve_eval(PAN["pts"], PAN["length"], beat) * 2.0 - 1.0
        th = (pv + 1.0) * math.pi / 4.0
        l *= math.cos(th) * math.sqrt(2.0); rr *= math.sin(th) * math.sqrt(2.0)
        oL.append(l); oR.append(rr)
    return oL, oR


def main():
    os.makedirs(FIX, exist_ok=True)
    L, R = make_input()
    write_wav(os.path.join(FIX, "input.wav"), [L, R])
    write_wav(os.path.join(FIX, "eq_golden.wav"), list(run_eq(L, R)))
    write_wav(os.path.join(FIX, "shaper_golden.wav"), list(run_shaper(L, R)))
    print("wrote fixtures to", os.path.normpath(FIX), file=sys.stderr)


if __name__ == "__main__":
    main()
