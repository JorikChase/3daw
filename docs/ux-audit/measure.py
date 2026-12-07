#!/usr/bin/env python3
"""UX audit measurements (docs/ux-audit/README.md §3): contrast and lightness of the token pairs
the UI actually draws, today (Studio Dark, design/tokens.json) and in the Classic proposal
(design/themes/classic-tuning.json, generated here from R18's measured lightness ladder).

    python3 docs/ux-audit/measure.py            # prints the tables
    python3 docs/ux-audit/measure.py --write    # also rewrites design/themes/classic-tuning.json

No Live colour value is used: only the CIELAB lightness (L*) targets R18 §3.2 published for
Live's default dark theme. Greys are built from those L* with 3DAW's own cool tint (h 262°,
C* 2, R18 §3.4), and every accent stays an existing 3DAW token (D44, D74).
"""
import json, math, os, sys

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")

# ---------------------------------------------------------------- colour maths


def hex2rgb(h):
    h = h.lstrip("#")
    return tuple(int(h[i:i + 2], 16) / 255 for i in (0, 2, 4))


def lin(c):
    return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4


def delin(c):
    c = max(0.0, min(1.0, c))
    return 12.92 * c if c <= 0.0031308 else 1.055 * c ** (1 / 2.4) - 0.055


def lum(h):
    r, g, b = (lin(c) for c in hex2rgb(h))
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def contrast(a, b):
    la, lb = sorted((lum(a), lum(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)


def over(fg, a, bg):
    """fg with alpha a (0..1) composited on bg."""
    f, b = hex2rgb(fg), hex2rgb(bg)
    return "#" + "".join(f"{round((x * a + y * (1 - a)) * 255):02x}" for x, y in zip(f, b))


def lstar(h):
    y = lum(h)
    return 116 * (y ** (1 / 3) if y > 216 / 24389 else (24389 / 27 * y + 16) / 116) - 16


def lab2hex(L, C=2.0, hdeg=262.0):
    a, b = C * math.cos(math.radians(hdeg)), C * math.sin(math.radians(hdeg))
    fy = (L + 16) / 116
    fx, fz = fy + a / 500, fy - b / 200
    e = 216 / 24389

    def finv(t):
        return t ** 3 if t ** 3 > e else (116 * t - 16) / (24389 / 27)
    X, Y, Z = 0.95047 * finv(fx), finv(fy), 1.08883 * finv(fz)
    r = 3.2404542 * X - 1.5371385 * Y - 0.4985314 * Z
    g = -0.9692660 * X + 1.8760108 * Y + 0.0415560 * Z
    bb = 0.0556434 * X - 0.2040259 * Y + 1.0572252 * Z
    return "#" + "".join(f"{round(delin(c) * 255):02x}" for c in (r, g, bb))


# ---------------------------------------------------------------- data

def studio_dark():
    t = json.load(open(os.path.join(ROOT, "design", "tokens.json")))
    return {k: v["value"] for k, v in t["themes"]["dark"]["color"].items()}


# R18 §3.2, Live 12 Default Dark Neutral Medium, L* only (rounded), mapped to 3DAW roles.
LIVE_L = {
    "surface.inset": 8,        # DisplayBackground / MeterBackground
    "control.well": 11,        # ControlBackground (slider/number wells)
    "bg.app": 14,              # SurfaceArea: the gaps between panels
    "bg.desktop": 17,          # Desktop
    "surface.panel": 23,       # SurfaceBackground
    "surface.detail": 26,      # DetailViewBackground
    "surface.raised": 30,      # SurfaceHighlight
    "control.fill": 40,        # ControlFillHandle
    "text.dim": 49,            # TextDisabled
    "loop.bar": 60,            # LoopColor
    "text.primary": 74,        # ControlForeground
}

# Classic: Live's ladder where it exists; our own steps (marked) where 3DAW needs a role Live
# has no single name for. text.secondary sits where it still reads 4.5:1 on raised.
CLASSIC_L = dict(LIVE_L)
CLASSIC_L.update({
    "surface.hover": 35,          # ours: one step above raised, below the fill
    # better than Live: Live's own text (74) is 4.6:1 on its headers; these pass AA everywhere
    "text.primary": 80,
    "text.dim": 54,
    "line.divider": 14,           # = bg.app: panels part by the darker gap, not a line
    "line.grid": 21,              # ours: lanes 18, beat lines 3 L* lighter
    "line.grid.bar": 26,          # ours: bar lines 8 L* lighter, quieter than today's 15
    "arrangement.lane": 18,       # ours: lane background between Desktop and panel
    "area.header": 26,            # = surface.detail
    "text.secondary": 68,         # ours: 4.5:1 on panel
    "waveform.body": 12,          # ours
})


def classic_colors():
    c = {k: lab2hex(L) for k, L in CLASSIC_L.items()}
    c["text.on.accent"] = lab2hex(4, 0)  # Live: near-black text on lit controls (L* 2-6)
    return c


# What the UI draws: (foreground, background, what, minimum ratio). Backgrounds are token keys.
PAIRS = [
    ("text.primary", "surface.raised", "track name on header", 4.5),
    ("text.primary", "surface.panel", "device title, panel text", 4.5),
    ("text.secondary", "surface.panel", "param names", 4.5),
    ("text.primary", "surface.hover", "button label (off, proposed: text.primary)", 4.5),
    ("text.secondary", "surface.hover", "button label (off, today: text.secondary)", 4.5),
    ("text.dim", "surface.panel", "values, hints (dim)", 3.0),
    ("text.dim", "surface.inset", "placeholder in a field", 3.0),
    ("text.primary", "surface.inset", "gain value in a well", 4.5),
    ("line.grid.bar", "arrangement.lane", "bar line on lane", 1.3),
    ("line.grid", "arrangement.lane", "beat line on lane", 1.1),
    ("surface.raised", "arrangement.lane", "header vs lane edge", 1.2),
    ("surface.hover", "surface.raised", "selected header vs header", 1.2),
]


def table(colors, title):
    out = [f"### {title}", "", "| fg on bg | use | fg | bg | L* fg / bg | ratio | min | ok |", "|---|---|---|---|---|---|---|---|"]
    for fg, bg, use, mn in PAIRS:
        f = colors.get(fg)
        b = colors.get(bg) or (colors.get("surface.inset") if bg == "arrangement.lane" else None)
        if not f or not b:
            continue
        f, b = f[:7], b[:7]
        r = contrast(f, b)
        out.append(f"| `{fg}` on `{bg}` | {use} | `{f}` | `{b}` | {lstar(f):.0f} / {lstar(b):.0f} | {r:.2f} | {mn} | {'yes' if r >= mn else '**no**'} |")
    acc = colors.get("accent", "#f2a33a")
    blk = colors.get("text.on.accent", "#000000")
    out.append(f"| `text.on.accent` on `accent` | lit button label | `{blk}` | `{acc}` | {lstar(blk):.0f} / {lstar(acc):.0f} | {contrast(blk, acc):.2f} | 4.5 | {'yes' if contrast(blk, acc) >= 4.5 else '**no**'} |")
    return "\n".join(out)


def ladder(colors):
    rows = ["| token | Studio Dark L* | Live L* (R18) | Classic L* | Classic hex |", "|---|---|---|---|---|"]
    sd = studio_dark()
    for k in CLASSIC_L:
        s = sd.get(k)
        rows.append(f"| `{k}` | {lstar(s[:7]):.0f} | {LIVE_L.get(k, '—')} | {CLASSIC_L[k]} | `{colors[k]}` |" if s else
                    f"| `{k}` | — | {LIVE_L.get(k, '—')} | {CLASSIC_L[k]} | `{colors[k]}` |")
    return "\n".join(rows)


def main():
    sd = studio_dark()
    cl = dict(sd)
    cl.update(classic_colors())
    print(ladder(cl))
    print()
    print(table(sd, "Studio Dark today (lanes = surface.inset)"))
    print()
    print(table(cl, "Classic proposal"))
    if "--write" in sys.argv:
        write(cl)


RATIONALE = {
    "surface.inset": "Meter/display wells: Live's darkest role (L* 8); unchanged from today.",
    "control.well": "New role: slider and number wells one step lighter than displays (Live ControlBackground, L* 11), so a well reads as a hole in the panel, not a black bar.",
    "bg.app": "Gap between panels (Live SurfaceArea, L* 14). Panels are separated by a darker gap instead of hairlines: calmer edges.",
    "bg.desktop": "Window backdrop behind areas (Live Desktop, L* 17).",
    "surface.panel": "Main panel surface lifted from L* 16 to Live's 23: the whole UI gets lighter and lower-contrast, the main reason Live is easier on the eyes.",
    "surface.detail": "Device/clip detail area (Live DetailViewBackground, L* 26): the bottom area reads as its own place.",
    "surface.raised": "Track headers, device title rows (Live SurfaceHighlight, L* 30, today 20).",
    "surface.hover": "Selected header / off-button face, 5 L* above raised (ours; Live has no single role). Today the selected track header is only 1.16:1 from an unselected one: hard to see which track is selected.",
    "control.fill": "New role: value fill of sliders, bars and knob arcs (Live ControlFillHandle, L* 40). Today fills are the orange accent everywhere, which is colour noise: the accent should mean 'chosen/on', not 'has a value'.",
    "text.dim": "Disabled and hint text, L* 54 (Live TextDisabled 49, today 46). Today it is 2.85:1 on panels (values in device rows are drawn in it); 54 reaches 3:1 on the lighter Classic panel.",
    "loop.bar": "New role: loop brace and locators (Live LoopColor, L* 60, a grey, not the accent).",
    "text.primary": "Soft grey text, L* 80 (today 91, Live ControlForeground 74). Live's own value gives 4.6:1 on its headers; 80 keeps the soft look and passes 4.5:1 on every Classic surface incl. off-button faces (better than Live). Much less glare than today's near-white.",
    "text.secondary": "Param names, L* 68 (ours): 4.9:1 on panel. Off-button labels should move to text.primary (code: View.button / widgets.button use text_secondary today, 2.7:1 on a Classic button face).",
    "line.divider": "= bg.app. Hairlines between panels become the darker gap colour.",
    "line.grid": "Beat lines 3 L* above the lane (today 6 above a near-black lane).",
    "line.grid.bar": "Bar lines 8 L* above the lane (today 15): grid stays readable, stops shouting.",
    "arrangement.lane": "New role: lane background, today surface.inset (L* 8, near black). Live's lanes sit close to its panels; L* 18 keeps clips and waveforms the brightest thing on screen without the black-hole contrast.",
    "area.header": "Area header strip = detail surface.",
    "waveform.body": "Clip body behind the rainbow waveform (ours).",
    "text.on.accent": "New role: near-black text on lit (accent) controls, as Live does; today hard-coded black in view.button/widgets.button.",
}


def write(cl):
    path = os.path.join(ROOT, "design", "themes", "classic-tuning.json")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    sd = studio_dark()
    color = {}
    for k in list(CLASSIC_L) + ["text.on.accent"]:
        color[k] = {"value": cl[k], "was": sd.get(k), "L": round(lstar(cl[k]), 1), "why": RATIONALE.get(k, "")}
    doc = json.load(open(path)) if os.path.exists(path) else {}
    doc.setdefault("color", {}).update(color)
    json.dump(doc, open(path, "w"), indent=2, ensure_ascii=False)
    open(path, "a").write("\n")
    print(f"\nwrote {path}")


if __name__ == "__main__":
    main()
