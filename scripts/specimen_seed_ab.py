#!/usr/bin/env python3
"""D125 A/B: compare the Specimen renders before and after per-note seeding (standard library only).

Both folders come from the engine test's dump, run once on the old code and once on the new:

    TDAW_SPECIMEN_SEED_OUT=<dir> zig build test-engine "-Dtest-filter=A/B dump"

    python3 scripts/specimen_seed_ab.py <before-dir> <after-dir> [<out-audio-dir>]

Prints a Markdown table: level, peak, 20 ms envelope correlation, derivative spectral centroid
and sample-level correlation. With <out-audio-dir>, writes 16-bit copies named before-*/after-*.
"""
import math, os, struct, sys, wave


def read_f32(path):
    """A 32-bit float WAV (format 3) as two lists."""
    with open(path, "rb") as f:
        data = f.read()
    pos, fmt, ch, sr, frames = 12, None, 2, 48000, b""
    while pos + 8 <= len(data):
        cid, size = data[pos:pos + 4], struct.unpack("<I", data[pos + 4:pos + 8])[0]
        body = data[pos + 8:pos + 8 + size]
        if cid == b"fmt ":
            fmt, ch, sr = struct.unpack("<HHI", body[:8])
        elif cid == b"data":
            frames = body
        pos += 8 + size + (size & 1)
    if fmt not in (3, 0xFFFE):
        raise ValueError(f"{path}: not float")
    v = struct.unpack(f"<{len(frames) // 4}f", frames)
    return [list(v[c::ch]) for c in range(ch)], sr


def rms_db(x):
    e = sum(v * v for v in x) / max(1, len(x))
    return 10 * math.log10(e + 1e-30)


def env(x, n):
    return [math.sqrt(sum(v * v for v in x[i:i + n]) / n) for i in range(0, len(x) - n, n)]


def corr(a, b):
    m = min(len(a), len(b))
    a, b = a[:m], b[:m]
    ma, mb = sum(a) / m, sum(b) / m
    sab = sum((x - ma) * (y - mb) for x, y in zip(a, b))
    saa = sum((x - ma) ** 2 for x in a)
    sbb = sum((y - mb) ** 2 for y in b)
    return sab / math.sqrt(saa * sbb + 1e-30)


def centroid(x, sr):
    d = [x[i] - x[i - 1] for i in range(1, len(x))]
    e0 = sum(v * v for v in x)
    e1 = sum(v * v for v in d)
    return sr / (2 * math.pi) * math.sqrt(e1 / (e0 + 1e-30))


def write16(path, chans, sr):
    with wave.open(path, "wb") as w:
        w.setnchannels(len(chans))
        w.setsampwidth(2)
        w.setframerate(sr)
        out = bytearray()
        for i in range(len(chans[0])):
            for c in chans:
                out += struct.pack("<h", max(-32767, min(32767, round(c[i] * 32767))))
        w.writeframes(bytes(out))


def main():
    before, after = sys.argv[1], sys.argv[2]
    out = sys.argv[3] if len(sys.argv) > 3 else None
    print("| Render | Level before / after | Peak before / after | 20 ms envelope corr. | Centroid before / after | Sample corr. |")
    print("|---|---|---|---|---|---|")
    for name in ("alien.wav", "alien2.wav", "mix-offline.wav"):
        (a, sr), (b, _) = read_f32(os.path.join(before, name)), read_f32(os.path.join(after, name))
        ma = [(x + y) / 2 for x, y in zip(a[0], a[1])]
        mb = [(x + y) / 2 for x, y in zip(b[0], b[1])]
        n = sr // 50
        print(f"| {name} | {rms_db(ma):.2f} / {rms_db(mb):.2f} dB | {max(map(abs, ma)):.3f} / {max(map(abs, mb)):.3f} "
              f"| {corr(env(ma, n), env(mb, n)):.4f} | {centroid(ma, sr):.0f} / {centroid(mb, sr):.0f} Hz | {corr(ma, mb):.3f} |")
        if out:
            os.makedirs(out, exist_ok=True)
            write16(os.path.join(out, "before-" + name), a, sr)
            write16(os.path.join(out, "after-" + name), b, sr)


if __name__ == "__main__":
    main()
