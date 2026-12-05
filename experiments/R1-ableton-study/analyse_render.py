#!/usr/bin/env python3
"""R1 black-box analysis of audio rendered by Ableton Live 12 (allowed by D25).

Stdlib only. Reads a PCM WAV (16/24/32-bit int or 32-bit float), and:
  envelope <wav> [--block N]          gain envelope (block RMS, dB and linear) as CSV on stdout
  smoothing <wav> [--block N]         10-90 % rise time of each step in the envelope (zipper/smoothing time)
  onset <wav> [--thresh DB]           first sample above threshold (latency / PDC tests)
  fit <wav> --start S --end S         compare the envelope between two seconds against
                                      linear-amplitude, linear-dB and S-curve models (RMS error)

Test renders are made by hand in Live (see README "Black-box audio tests"); nothing
here touches Live's binary.
"""
import argparse, math, struct, sys, wave


def read_wav(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"RIFF" or data[8:12] != b"WAVE":
        sys.exit("not a RIFF/WAVE file")
    pos, fmt, frames = 12, None, None
    while pos + 8 <= len(data):
        cid, size = data[pos:pos + 4], struct.unpack("<I", data[pos + 4:pos + 8])[0]
        body = data[pos + 8:pos + 8 + size]
        if cid == b"fmt ":
            tag, ch, sr, _, _, bits = struct.unpack("<HHIIHH", body[:16])
            if tag == 0xFFFE:  # WAVE_FORMAT_EXTENSIBLE: real tag in sub-format GUID
                tag = struct.unpack("<H", body[24:26])[0]
            fmt = (tag, ch, sr, bits)
        elif cid == b"data":
            frames = body
        pos += 8 + size + (size & 1)
    if not fmt or frames is None:
        sys.exit("missing fmt or data chunk")
    tag, ch, sr, bits = fmt
    n = len(frames) // (bits // 8)
    if tag == 3 and bits == 32:
        vals = struct.unpack("<%df" % n, frames[:n * 4])
    elif tag == 1 and bits == 16:
        vals = [v / 32768.0 for v in struct.unpack("<%dh" % n, frames[:n * 2])]
    elif tag == 1 and bits == 32:
        vals = [v / 2147483648.0 for v in struct.unpack("<%di" % n, frames[:n * 4])]
    elif tag == 1 and bits == 24:
        vals = []
        for i in range(0, n * 3, 3):
            v = frames[i] | frames[i + 1] << 8 | frames[i + 2] << 16
            vals.append((v - (1 << 24) if v & 0x800000 else v) / 8388608.0)
    else:
        sys.exit(f"unsupported format tag={tag} bits={bits}")
    mono = [sum(vals[i:i + ch]) / ch for i in range(0, len(vals) - ch + 1, ch)]
    return sr, mono


def envelope(x, block):
    out = []
    for i in range(0, len(x) - block + 1, block):
        s = sum(v * v for v in x[i:i + block]) / block
        out.append(math.sqrt(s) * math.sqrt(2))  # sine RMS -> peak amplitude
    return out


def db(a):
    return 20 * math.log10(a) if a > 1e-9 else -180.0


def cmd_envelope(sr, x, a):
    print("time_s,linear,db")
    for i, e in enumerate(envelope(x, a.block)):
        print(f"{(i + 0.5) * a.block / sr:.6f},{e:.6f},{db(e):.2f}")


def cmd_smoothing(sr, x, a):
    env = envelope(x, a.block)
    i = 1
    while i < len(env):
        if abs(db(env[i]) - db(env[i - 1])) > 1.0:
            j = i
            while j + 1 < len(env) and abs(db(env[j + 1]) - db(env[j])) > 0.05:
                j += 1
            lo, hi = env[i - 1], env[j]
            t10 = next(k for k in range(i - 1, j + 1) if abs(env[k] - lo) >= 0.1 * abs(hi - lo))
            t90 = next(k for k in range(i - 1, j + 1) if abs(env[k] - lo) >= 0.9 * abs(hi - lo))
            print(f"step at {i * a.block / sr:.4f}s {db(lo):.1f}->{db(hi):.1f} dB, "
                  f"10-90% {(t90 - t10) * a.block / sr * 1000:.2f} ms")
            i = j + 1
        else:
            i += 1


def cmd_onset(sr, x, a):
    thr = 10 ** (a.thresh / 20)
    for i, v in enumerate(x):
        if abs(v) >= thr:
            print(f"onset sample {i}  ({i / sr * 1000:.3f} ms at {sr} Hz)")
            return
    print("no onset above threshold")


def cmd_fit(sr, x, a):
    env = envelope(x, a.block)
    i0, i1 = int(a.start * sr / a.block), int(a.end * sr / a.block)
    seg = env[i0:i1]
    if len(seg) < 3:
        sys.exit("segment too short")
    g0, g1, n = seg[0], seg[-1], len(seg) - 1
    models = {
        "linear-amplitude": lambda t: g0 + (g1 - g0) * t,
        "linear-dB": lambda t: 10 ** ((db(g0) + (db(g1) - db(g0)) * t) / 20),
        "s-curve(cos)": lambda t: g0 + (g1 - g0) * (1 - math.cos(math.pi * t)) / 2,
    }
    for name, f in models.items():
        err = math.sqrt(sum((db(seg[k]) - db(f(k / n))) ** 2 for k in range(len(seg))) / len(seg))
        print(f"{name:18s} rms error {err:6.2f} dB")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("cmd", choices=["envelope", "smoothing", "onset", "fit"])
    p.add_argument("wav")
    p.add_argument("--block", type=int, default=48, help="samples per block; use whole periods of the test tone (48 = 1 kHz at 48 kHz)")
    p.add_argument("--thresh", type=float, default=-60.0)
    p.add_argument("--start", type=float, default=0.0)
    p.add_argument("--end", type=float, default=1.0)
    a = p.parse_args()
    sr, x = read_wav(a.wav)
    {"envelope": cmd_envelope, "smoothing": cmd_smoothing, "onset": cmd_onset, "fit": cmd_fit}[a.cmd](sr, x, a)


if __name__ == "__main__":
    main()
