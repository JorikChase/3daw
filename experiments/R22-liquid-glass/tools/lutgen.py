#!/usr/bin/env python3
"""lutgen.py <measurement dir> <out .zig>

Builds src/ui/glass_measured.zig from the R22 measurements (docs/research/R22-liquid-glass.md):
per profile `rows` × `n` vec4f, layout as in src/ui/glass_lut.zig:
  row 0  (d_r, d_g, d_b, sigma)   displacement along the outward normal (pt, negative = sampled
                                   from further inside) per channel, frost sigma (pt); by depth
  row 1  (rim_r, rim_g, rim_b, a) the rim: mix toward rim colour by a; by depth
  row 2  [0] (ref_half pt (0 = absolute points), shadow alpha, shadow tau pt, shadow dy pt)
         [1] (blur sigma for the backdrop pass pt, 0, 0, 0)   [3..127] 5x5x5 colour cube (sRGB)
Inputs in <dir>: P_<name>.csv (tools/profile), flats_<name>_f.csv (tools/flats, 0.25 pt bins),
cubeflat_<appearance>_<name>.csv (tools/flats on a --cube run). Pure Python (no numpy here).
"""
import csv, math, sys

N, STEP, ROWS = 128, 0.25, 3
d = sys.argv[1]
out = sys.argv[2]

def smooth_profile(t, keep=4, win=2):
    """One displacement for all channels (the large-shape glass shows no dispersion: R, G, B agree
    within the ±0.5 pt measurement noise, which the ~5:1 compression near the edge would turn into
    smear) and a moving average over ±win bins past the outer `keep` bins."""
    g = [(v[0] + v[1] + v[2]) / 3 for v in t]
    out = []
    for i, v in enumerate(t):
        if i < keep: m = g[i]
        else:
            lo, hi = max(0, i - win), min(len(g), i + win + 1)
            m = sum(g[lo:hi]) / (hi - lo)
        out.append((m, m, m, v[3]))
    return out

def profile(name, sigma_const=None):
    rows = {round(float(r['depth_pt']), 3): r for r in csv.DictReader(open(f"{d}/P_{name}.csv"))}
    # the plateau's frost: median σ between 15 and 40 pt deep (the band and its edge excluded)
    deep = sorted(float(r['sigma']) for k, r in rows.items() if 15 <= k <= 40)
    plateau_sigma = sigma_const if sigma_const is not None else (deep[len(deep) // 2] if deep else 0.0)
    t = []
    for i in range(N):
        depth = round((i + 0.5) * STEP, 3)
        r = rows.get(depth)
        if r is None or depth > 22.0:
            t.append((0.0, 0.0, 0.0, plateau_sigma)); continue
        sig = sigma_const if sigma_const is not None else float(r['sigma'])
        t.append((float(r['dn_r']), float(r['dn_g']), float(r['dn_b']), sig))
    return t

def rim(flats):
    """mix-toward-white alpha per depth bin from black and mid-grey flats, all sides averaged"""
    rows = list(csv.DictReader(open(f"{d}/{flats}")))
    def plateau(g):
        v = [float(r['out_g']) for r in rows if float(r['in_g']) == g and float(r['in_r']) == g and float(r['in_b']) == g and -26 < float(r['depth']) < -22]
        return sorted(v)[len(v) // 2]
    al = {}
    for g in (0.0, 0.5):
        p = plateau(g)
        for r in rows:
            if not (float(r['in_r']) == g and float(r['in_g']) == g and float(r['in_b']) == g): continue
            dep = float(r['depth'])
            if -2.0 < dep < 0:
                al.setdefault(int(-dep / STEP), []).append(max(0.0, (float(r['out_g']) - p) / max(1e-3, 1 - p)))
    t = []
    for i in range(N):
        v = al.get(i)
        a = sum(v) / len(v) if v else 0.0
        t.append((1.0, 1.0, 1.0, a))
    return t

def cube(fname):
    rows = [r for r in csv.DictReader(open(f"{d}/{fname}")) if r['side'] == 'up' and abs(float(r['depth']) + 24.75) < 0.01]
    m = {}
    for r in rows:
        k = tuple(round(float(r['in_' + c]) * 4) for c in 'rgb')
        m[k] = (float(r['out_r']), float(r['out_g']), float(r['out_b']))
    t = []
    for ri in range(5):
        for gi in range(5):
            for bi in range(5):
                t.append(m.get((ri, gi, bi), (ri / 4, gi / 4, bi / 4)) + (0.0,))
    return t

def scaled(prof, k, disp):
    """the clear profile scaled by k (smaller shapes), with relative dispersion `disp`"""
    t = []
    for i in range(N):
        src = (i + 0.5) * STEP / k
        j = min(N - 1, max(0, int(src / STEP - 0.5)))
        dr, dg, db, s = prof[j]
        dg *= k
        t.append((dg * (1 - disp), dg, dg * (1 + disp), s * k))
    return t

def table(row0, row1, hdr, cub):
    r2 = [hdr[0], hdr[1], (0.0, 0.0, 0.0, 0.0)] + cub
    assert len(r2) == N
    return row0 + row1 + r2

clear = smooth_profile(profile("cap", sigma_const=0.9))
regular = smooth_profile(profile("capRegular", sigma_const=float(__import__("os").environ.get("R22_REG_SIGMA", "4.8"))))
rim_c = rim("flats_cap_f.csv")
rim_r = rim("flats_reg_f.csv")
tables = [
    ("clear", table(clear, rim_c, [(0, 0, 0, 0), (0.9, float(__import__("os").environ.get("R22_TAIL", "0.15")), 0, 0)], cube("cubeflat_light_capClear.csv"))),
    ("regular_light", table(regular, rim_r, [(0, 0.031, 11.0, 0), (4.8, 0, 0, 0)], cube("cubeflat_light_capRegular.csv"))),
    ("regular_dark", table(regular, rim_r, [(0, 0.031, 11.0, 0), (4.8, 0, 0, 0)], cube("cubeflat_dark_capRegular.csv"))),
    # provisional (R22 §Open): the slider bubble / toggle knob were not phase-measured; the clear
    # profile scaled to their size, with the dispersion seen in the drag captures
    ("bubble", table(scaled(clear, 12.5 / 60, 0.12), rim_c, [(12.5, 0.18, 3.0, 1.0), (1.5, 0, 0, 0)], cube("cubeflat_light_capClear.csv"))),
    ("knob", table(scaled(clear, 12.0 / 60, 0.10), rim_c, [(12.0, 0.18, 3.0, 1.0), (1.5, 0, 0, 0)], cube("cubeflat_light_capClear.csv"))),
]

def fmt(x):
    if x != x: return "0.0"
    t = f"{x:.5g}"
    if t in ("-0", "0"): return "0.0"
    return t if ("." in t or "e" in t) else t + ".0"

with open(out, "w") as f:
    f.write("//! R22: measured Liquid Glass profiles (generated by experiments/R22-liquid-glass/tools/lutgen.py\n")
    f.write("//! from captures of Apple's own glass on macOS 26; layout: glass_lut.zig). Do not edit by hand.\n")
    f.write(f"pub const count = {len(tables)};\n")
    f.write("pub const names = [_][]const u8{ " + ", ".join(f'"{n}"' for n, _ in tables) + " };\n")
    f.write(f"pub const table = [{len(tables)}][{ROWS * N}][4]f32{{\n")
    for name, t in tables:
        assert len(t) == ROWS * N, (name, len(t))
        f.write(f"    // {name}\n    .{{\n")
        for v in t:
            f.write("        .{ " + ", ".join(fmt(x) for x in v) + " },\n")
        f.write("    },\n")
    f.write("};\n")
print(f"lutgen: {len(tables)} profiles -> {out}")
