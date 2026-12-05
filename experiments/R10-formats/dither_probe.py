#!/usr/bin/env python3
"""R10 / D25: black-box probe for exported audio. Tells which dither a 16-bit export used.

Protocol (render these from any DAW, Live included, at 16-bit with each dither setting):
    probe set = one track holding a 24/32-bit clip of a 997 Hz sine at -90 dBFS (well below 1 LSB
    of 16-bit is -96 dBFS, so -90 dBFS is ~2 LSB) followed by 5 s of digital silence.
    Generate that clip with:  python3 -I dither_probe.py --make-probe probe.wav

Then analyse each export:  python3 -I dither_probe.py export_*.wav

What it measures, with no knowledge of the DAW's code:
  * silence part  -> is dither added to digital silence at all (many DAWs mute it)
  * error e = export - ideal (sine part, ideal = probe scaled) -> histogram of e in LSB:
        uniform over 1 LSB       = rectangular (RPDF)
        triangular over 2 LSB    = TPDF
        none (e = rounding only) = no dither
  * spectral tilt of e (high band / low band energy, dB) -> > +6 dB means noise shaping
  * error variance in LSB^2 (RPDF 1/12+1/12 ~ 0.17, TPDF ~0.25, rounding only ~0.083)

Stdlib only (no numpy) so it runs anywhere; the FFT is a small radix-2 implementation.
"""
from __future__ import annotations

import argparse
import cmath
import math
import random
import struct
import sys
import wave

SR = 44100
F0 = 997.0
AMP_DBFS = -90.0
SINE_S = 5.0
SIL_S = 5.0


# ---------------------------------------------------------------- I/O
def read_wav(path):
    with wave.open(path) as w:
        ch, sw, sr, n = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        raw = w.readframes(n)
    if sw == 2:
        vals = struct.unpack(f"<{len(raw) // 2}h", raw)
        scale = 32768.0
    elif sw == 3:
        vals = [int.from_bytes(raw[i:i + 3], "little", signed=True) for i in range(0, len(raw), 3)]
        scale = 8388608.0
    elif sw == 4:
        vals = struct.unpack(f"<{len(raw) // 4}i", raw)
        scale = 2147483648.0
    else:
        raise SystemExit(f"unsupported sample width {sw}")
    left = vals[0::ch]
    return sr, sw * 8, [x / scale for x in left]


def write_wav24(path, xs, sr=SR):
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(3)
        w.setframerate(sr)
        b = bytearray()
        for x in xs:
            b += int(max(-8388608, min(8388607, round(x * 8388608)))).to_bytes(3, "little", signed=True)
        w.writeframes(bytes(b))


PRE = 0.5  # s of silence, then one -6 dBFS sync impulse, then PRE s of silence, then the sine


def probe_signal(sr=SR):
    a = 10 ** (AMP_DBFS / 20)
    pre = [0.0] * int(PRE * sr)
    sync = pre + [0.5] + pre
    sine = [a * math.sin(2 * math.pi * F0 * i / sr) for i in range(int(SINE_S * sr))]
    return sync + sine + [0.0] * int(SIL_S * sr)


# ---------------------------------------------------------------- analysis
def fft(x):
    n = len(x)
    if n == 1:
        return [complex(x[0])]
    ev, od = fft(x[0::2]), fft(x[1::2])
    out = [0j] * n
    for k in range(n // 2):
        t = cmath.exp(-2j * math.pi * k / n) * od[k]
        out[k], out[k + n // 2] = ev[k] + t, ev[k] - t
    return out


def tilt_db(e, sr):
    """Energy above sr/4 vs below sr/8 of the error signal, averaged over 8 frames of 4096."""
    hi = lo = 1e-30
    N = 4096
    for f in range(8):
        seg = e[f * N:(f + 1) * N]
        if len(seg) < N:
            break
        win = [s * (0.5 - 0.5 * math.cos(2 * math.pi * i / (N - 1))) for i, s in enumerate(seg)]
        X = fft(win)
        for k in range(1, N // 2):
            fr = k * sr / N
            p = abs(X[k]) ** 2
            if fr > sr / 4:
                hi += p
            elif fr < sr / 8:
                lo += p
    # normalise per bin count: high band has 2x the bins of low band
    return 10 * math.log10((hi / (N / 4)) / (lo / (N / 8)))


def classify(path):
    sr, bits, x = read_wav(path)
    lsb = 1 / 32768 if bits == 16 else 2 ** -(bits - 1)
    ideal = probe_signal(sr)
    # align on the sync impulse (exports may add latency or encoder delay)
    peak = max(range(min(len(x), 4 * sr)), key=lambda i: abs(x[i]))
    off = peak - int(PRE * sr)
    s0 = int(2 * PRE * sr) + 1
    n = min(len(ideal), len(x) - off)
    e = [(x[off + i] - ideal[i]) / lsb for i in range(s0 + sr // 2, s0 + int((SINE_S - 0.5) * sr))]
    sil = x[off + s0 + int((SINE_S + 0.5) * sr): off + n]
    sil_nonzero = sum(1 for s in sil if s != 0) / max(1, len(sil))
    var = sum(v * v for v in e) / len(e)
    spread = max(e) - min(e)
    tilt = tilt_db(e, sr)
    if tilt >= 6:
        kind = "noise-shaped"
    elif var < 0.12:
        kind = "no dither (rounding only)"
    elif var < 0.21:
        kind = "rectangular (RPDF)"
    else:
        kind = "triangular (TPDF)"
    print(f"{path}: {bits}-bit {sr} Hz offset={off} err_var={var:.3f} LSB^2 span={spread:.2f} LSB "
          f"tilt={tilt:+.1f} dB silence_dithered={sil_nonzero * 100:.0f}%  ->  {kind}")
    return kind


# ---------------------------------------------------------------- self-test
def quantise(xs, mode, seed=1):
    rnd = random.Random(seed)
    q = 32768.0
    out, prev = [], 0.0
    for s in xs:
        if mode == "none":
            d = 0.0
        elif mode == "rect":
            d = rnd.random() - 0.5
        else:
            d = rnd.random() - rnd.random()
        if mode == "shaped":  # 1st-order error feedback, pushes noise up in frequency
            v = s * q - prev
            y = round(v + d)
            prev = y - v
        else:
            y = round(s * q + d)
        out.append(max(-32768, min(32767, y)))
    return out


def self_test(tmp):
    ok = True
    for mode, want in (("none", "no dither"), ("rect", "rectangular"), ("tpdf", "triangular"), ("shaped", "noise-shaped")):
        p = f"{tmp}/selftest_{mode}.wav"
        ys = quantise(probe_signal(), mode)
        with wave.open(p, "wb") as w:
            w.setnchannels(1); w.setsampwidth(2); w.setframerate(SR)
            w.writeframes(struct.pack(f"<{len(ys)}h", *ys))
        got = classify(p)
        ok &= got.startswith(want)
    print("SELF-TEST", "PASS" if ok else "FAIL")
    return ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("paths", nargs="*")
    ap.add_argument("--make-probe", metavar="OUT.wav")
    ap.add_argument("--self-test", metavar="TMPDIR")
    a = ap.parse_args()
    if a.make_probe:
        write_wav24(a.make_probe, probe_signal())
        print("wrote", a.make_probe)
    if a.self_test:
        sys.exit(0 if self_test(a.self_test) else 1)
    for p in a.paths:
        classify(p)


if __name__ == "__main__":
    main()
