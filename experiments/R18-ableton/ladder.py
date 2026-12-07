"""R18: build the Live-12-style workspace palette from a lightness ladder (CIELAB L*) and 3DAW's own hues.

Clean-room note: the L* targets below are *measurements* (rounded to whole L*) of the role ladder in
Live 12's default dark/light themes (see docs/research/R18-ableton.md §2). No hex value from Live
is stored here; greys get 3DAW's own cool tint (hue 262°, chroma 2.0), accents keep 3DAW's own
token values from design/tokens.json. Run: python3 -I ladder.py  (prints JSON for live12.zon).
"""
import json, math, sys

def lab_to_hex(L, C=0.0, h=0.0):
    a = C * math.cos(math.radians(h)); b = C * math.sin(math.radians(h))
    fy = (L + 16) / 116; fx = fy + a / 500; fz = fy - b / 200
    inv = lambda t: t ** 3 if t ** 3 > 0.008856 else (t - 16 / 116) / 7.787
    X, Y, Z = 0.95047 * inv(fx), inv(fy), 1.08883 * inv(fz)
    r = 3.2406 * X - 1.5372 * Y - 0.4986 * Z
    g = -0.9689 * X + 1.8758 * Y + 0.0415 * Z
    bl = 0.0557 * X - 0.2040 * Y + 1.0570 * Z
    enc = lambda c: 12.92 * c if c <= 0.0031308 else 1.055 * c ** (1 / 2.4) - 0.055
    return "#" + "".join(f"{max(0, min(255, round(enc(c) * 255))):02x}" for c in (r, g, bl))

def hex_to_L(hx):
    hx = hx.lstrip("#"); c = [int(hx[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    f = lambda c: c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
    Y = 0.2126 * f(c[0]) + 0.7152 * f(c[1]) + 0.0722 * f(c[2])
    return round(116 * (Y ** (1 / 3) if Y > 0.008856 else 7.787 * Y + 16 / 116) - 16, 1)

TINT = (262, 2.0)
# 3DAW token -> (role in Live's theme vocabulary, measured L* dark-medium, dark-high, light-medium)
LADDER = {
    "surface.inset":   ("DisplayBackground / MeterBackground", 8, 4, 39),
    "control.well":    ("ControlBackground",                   11, 7, 83),
    "bg.app":          ("SurfaceArea (gaps between panels)",   14, 11, 46),
    "bg.desktop":      ("Desktop (behind floating views)",     17, 14, 54),
    "surface.panel":   ("SurfaceBackground",                   23, 22, 68),
    "surface.detail":  ("DetailViewBackground",                26, 27, 80),
    "surface.raised":  ("SurfaceHighlight",                    30, 32, 76),
    "control.fill":    ("ControlFillHandle",                   40, 47, 83),
    "text.dim":        ("TextDisabled / SelectionFrame",       49, 61, 46),
    "loop.bar":        ("LoopColor",                           60, 74, 26),
    "text.primary":    ("ControlForeground",                   74, 86, 6),
}

def build(col):
    return {k: lab_to_hex(v[col], TINT[1], TINT[0]) for k, v in LADDER.items()}

if __name__ == "__main__":
    out = {"dark": build(1), "dark.high": build(2), "light": build(3)}
    if "--check" in sys.argv:
        for name, pal in out.items():
            for k, hx in pal.items():
                col = {"dark": 1, "dark.high": 2, "light": 3}[name]
                assert abs(hex_to_L(hx) - LADDER[k][col]) <= 0.6, (name, k, hx, hex_to_L(hx))
        print("ladder ok")
    print(json.dumps(out, indent=1))
