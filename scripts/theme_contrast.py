#!/usr/bin/env python3
"""D95: contrast numbers for theme files (WCAG 2.x contrast ratio, ΔE76 for semantic colours).

Resolves a theme's `extends` chain over design/tokens.json the way src/ui/theme.zig does for colours,
clip colours, tool neons and meter stops, then measures:
  text      text.primary / secondary / dim on bg.app, surface.panel, area.header, surface.raised, device.body  (AA 4.5)
  on-accent text.on.accent on accent; control.text on surface.hover (unlit key)                              (AA 4.5)
  meters    each meter stop on its well (surface.inset)                                                       (UI 3.0)
  tools     every tool neon on display.well                                                                   (UI 3.0)
  state     state.play / state.record / accent on surface.raised                                             (UI 3.0)
  clips     best of the theme's dark or light ink on each raw clip colour                                    (AA 4.5)
  semantic  ΔE76 between accent, focus.ring, modulation, automation, state.record, state.warn                 (≥ 20)

    python3 -I scripts/theme_contrast.py soft-console arcade ...   # markdown to stdout
    python3 -I scripts/theme_contrast.py --json soft-console ...
"""
import json, os, sys

sys.dont_write_bytecode = True
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
THEMES = os.path.join(ROOT, "design", "themes")
TOOLS = ["eq", "compressor", "limiter", "multiband", "delay", "saturator", "reverb", "tune", "shaper", "goodizer", "plugin", "analyzer"]


def hexrgb(h):
    h = h.lstrip("#")
    r, g, b = int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16)
    a = int(h[6:8], 16) if len(h) >= 8 else 255
    return (r, g, b, a)


def over(fg, bg):
    a = fg[3] / 255
    return tuple(round(fg[i] * a + bg[i] * (1 - a)) for i in range(3)) + (255,)


def lum(c):
    def ch(v):
        v /= 255
        return v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4
    return 0.2126 * ch(c[0]) + 0.7152 * ch(c[1]) + 0.0722 * ch(c[2])


def ratio(a, b):
    la, lb = lum(a), lum(b)
    return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)


def lab(c):
    def ch(v):
        v /= 255
        return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4
    r, g, b = ch(c[0]), ch(c[1]), ch(c[2])
    x = (r * 0.4124 + g * 0.3576 + b * 0.1805) / 0.95047
    y = r * 0.2126 + g * 0.7152 + b * 0.0722
    z = (r * 0.0193 + g * 0.1192 + b * 0.9505) / 1.08883
    f = lambda t: t ** (1 / 3) if t > 0.008856 else 7.787 * t + 16 / 116
    return (116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))


def de(a, b):
    la, lb = lab(a), lab(b)
    return sum((la[i] - lb[i]) ** 2 for i in range(3)) ** 0.5


def resolve(tid):
    tokens = json.load(open(os.path.join(ROOT, "design", "tokens.json")))
    chain, cur, variant = [], tid, None
    while cur and cur != "base":
        p = os.path.join(THEMES, cur + ".json")
        d = json.load(open(p)) if os.path.exists(p) else {"$theme": {"extends": "base", "variant": "light" if cur == "studio-light" else "dark"}}
        chain.append(d)
        meta = d.get("$theme", {})
        variant = variant or meta.get("variant")
        cur = meta.get("extends", "base")
    variant = variant or "dark"
    col = {k: v["value"] for k, v in tokens["themes"][variant]["color"].items() if isinstance(v, dict) and "value" in v}
    meter = [s["color"] for s in tokens["meter"]["stops"]]
    clips = list(tokens.get("clipColors", {}).get(variant, tokens.get("clipColors", [])) if isinstance(tokens.get("clipColors"), dict) else tokens.get("clipColors", []))
    tools, name = {}, tid
    for d in reversed(chain):
        col.update({k: v for k, v in d.get("color", {}).items() if isinstance(v, str)})
        if "clipColors" in d:
            clips = d["clipColors"]
        for k, v in d.get("tool", {}).items():
            tools[k] = v.get("a", tools.get(k))
        m = d.get("meter")
        if isinstance(m, list):
            meter = [m[i] if i < len(m) else meter[i] for i in range(len(meter))]
    name = chain[0].get("$theme", {}).get("name", tid)
    return name, variant, col, clips, tools, meter


def measure(tid):
    name, variant, col, clips, tools, meter = resolve(tid)
    C = lambda k: hexrgb(col[k])
    app = over(C("bg.app"), (0, 0, 0, 255))
    on = lambda k: over(C(k), app)
    rows = {}

    def add(group, label, value, need):
        rows.setdefault(group, []).append((label, value, need))

    for txt in ["text.primary", "text.secondary", "text.dim"]:
        for bg in ["bg.app", "surface.panel", "area.header", "surface.raised", "device.body"]:
            if bg in col:
                add("text", f"{txt} on {bg}", ratio(C(txt), on(bg)), 4.5)
    if "text.on.accent" in col:
        add("on-accent", "text.on.accent on accent", ratio(C("text.on.accent"), C("accent")), 4.5)
    add("on-accent", "control.text on surface.hover", ratio(C(col.get("control.text") and "control.text" or "text.secondary"), on("surface.hover")), 4.5)
    for i, m in enumerate(meter):
        add("meters", f"meter stop {i + 1} {m} on surface.inset", ratio(hexrgb(m), on("surface.inset")), 3.0)
    well = C("display.well")
    for t in TOOLS:
        if t in tools:
            add("tools", f"tool {t} {tools[t]} on display.well", ratio(hexrgb(tools[t]), well), 3.0)
    for k in ["state.play", "state.record", "accent"]:
        add("state", f"{k} on surface.raised", ratio(C(k), on("surface.raised")), 3.0)
    dark_ink, light_ink = C("text.primary"), C("bg.app")
    if variant == "light":
        dark_ink, light_ink = light_ink, dark_ink
    for c in clips:
        cc = hexrgb(c)
        add("clips", f"clip {c} best ink", max(ratio(cc, dark_ink), ratio(cc, light_ink), ratio(cc, (255, 255, 255, 255)), ratio(cc, (0, 0, 0, 255))), 4.5)
    sem = ["accent", "focus.ring", "modulation", "automation", "state.record", "state.warn"]
    for i, a in enumerate(sem):
        for b in sem[i + 1:]:
            add("semantic", f"{a} vs {b}", de(C(a), C(b)), 20.0)
    return name, variant, rows


def summary(tid):
    name, variant, rows = measure(tid)
    out = {"id": tid, "name": name, "variant": variant, "groups": {}}
    for g, items in rows.items():
        worst = min(items, key=lambda r: r[1] / r[2])
        out["groups"][g] = {"min": round(worst[1], 2), "need": worst[2], "worst": worst[0], "fails": [f"{l}: {v:.2f}" for l, v, n in items if v < n]}
    return out


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    res = [summary(t) for t in args]
    if "--json" in sys.argv:
        print(json.dumps(res, indent=2))
        return
    groups = ["text", "on-accent", "meters", "tools", "state", "clips", "semantic"]
    print("| look | " + " | ".join(groups) + " | fails |")
    print("|---|" + "---|" * (len(groups) + 1))
    for r in res:
        cells = []
        nf = 0
        for g in groups:
            x = r["groups"].get(g)
            if not x:
                cells.append("–")
                continue
            nf += len(x["fails"])
            unit = "" if g == "semantic" else ":1"
            cells.append(f"{x['min']:.1f}{unit}" + (" ✗" if x["fails"] else ""))
        print(f"| {r['name']} ({r['variant']}) | " + " | ".join(cells) + f" | {nf} |")
    for r in res:
        for g, x in r["groups"].items():
            for f in x["fails"]:
                print(f"- {r['name']}: {f}")


if __name__ == "__main__":
    main()
