#!/usr/bin/env python3
"""D169: legibility numbers for the default look and its palette directions.

Resolves Classic (the default look, D122) the way src/ui/theme.zig does, lays each palette patch
(docs/showcase/default-look/palettes/*.json, the same JSON `ui_theme_patch` takes) over it and
measures the pairs the default look's controls actually draw:

  body       text.primary on every surface                                   AA 4.5 (aim AAA 7)
  secondary  text.secondary on every surface                                 AA 4.5
  hint       text.dim on the note field (surface.inset) and on panels        AA 4.5 (placeholder text)
  key off    control.text on surface.hover: an unlit button / toggle         AA 4.5
  key on     text.on.accent on accent: a lit button ("Send")                AA 4.5, and not dark-on-saturated
  off≠dis    ΔL* control.text vs text.dim: unlit must not look disabled      ≥ 30
  on≠off     accent vs surface.hover: lit vs unlit fill, without hue         UI 3.0
  accent     accent on bg.app and on surface.raised (caret, indicators)      UI 3.0
  state      state.play / state.record on surface.raised                     UI 3.0
  focus      focus.ring on surface.panel                                     UI 3.0
  clips      the ink View.inkOn picks on each clip colour                    AA 4.5

    python3 -I scripts/default_look_contrast.py            # markdown to stdout
    python3 -I scripts/default_look_contrast.py --json
"""
import glob, json, os, sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_contrast import resolve, hexrgb, over, ratio, lab, lum  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PAL = os.path.join(ROOT, "docs", "showcase", "default-look", "palettes")
SURF = ["bg.app", "surface.panel", "area.header", "surface.raised", "device.body", "surface.inset"]


def palettes():
    out = [("0", "Current (Classic)", {})]
    for p in sorted(glob.glob(os.path.join(PAL, "*.json"))):
        d = json.load(open(p))
        num = os.path.basename(p).split("-")[0]
        out.append((num, d["$theme"]["name"], d))
    return out


def colours(patch):
    _, _, col, clips, _, _ = resolve("classic")
    col = dict(col)
    col.update({k: v for k, v in patch.get("color", {}).items() if isinstance(v, str)})
    return col, patch.get("clipColors", clips)


def saturation(c):
    mx, mn = max(c[:3]) / 255, min(c[:3]) / 255
    return 0 if mx == 0 else (mx - mn) / mx


def measure(patch):
    col, clips = colours(patch)
    C = lambda k: hexrgb(col[k])
    app = over(C("bg.app"), (0, 0, 0, 255))
    on = lambda k: over(C(k), app)
    rows = []

    def add(group, label, value, need, unit=":1"):
        rows.append({"group": group, "pair": label, "value": round(value, 2), "need": need, "unit": unit, "pass": value >= need})

    for s in SURF:
        add("body", f"text.primary on {s}", ratio(C("text.primary"), on(s)), 4.5)
    for s in SURF:
        add("secondary", f"text.secondary on {s}", ratio(C("text.secondary"), on(s)), 4.5)
    add("hint", "text.dim on surface.inset (note placeholder)", ratio(C("text.dim"), on("surface.inset")), 4.5)
    add("hint", "text.dim on surface.panel", ratio(C("text.dim"), on("surface.panel")), 4.5)
    ctext = C("control.text") if "control.text" in col else C("text.secondary")
    add("key off", "control.text on surface.hover (unlit key)", ratio(ctext, on("surface.hover")), 4.5)
    toa = C("text.on.accent") if "text.on.accent" in col else (0, 0, 0, 255)
    acc = C("accent")
    add("key on", "text.on.accent on accent (lit key)", ratio(toa, acc), 4.5)
    dark_on_sat = lum(toa) < lum(acc) and saturation(acc) > 0.55
    rows.append({"group": "key on", "pair": "lit key is dark text on a saturated fill", "value": "yes" if dark_on_sat else "no", "need": "no", "unit": "", "pass": not dark_on_sat})
    add("off≠dis", "ΔL* control.text vs text.dim (unlit vs disabled)", abs(lab(ctext)[0] - lab(C("text.dim"))[0]), 30, "")
    add("on≠off", "accent vs surface.hover (lit vs unlit fill)", ratio(acc, on("surface.hover")), 3.0)
    add("accent", "accent on bg.app", ratio(acc, app), 3.0)
    add("accent", "accent on surface.raised", ratio(acc, on("surface.raised")), 3.0)
    for k in ("state.play", "state.record"):
        add("state", f"{k} on surface.raised", ratio(C(k), on("surface.raised")), 3.0)
    add("focus", "focus.ring on surface.panel", ratio(C("focus.ring"), on("surface.panel")), 3.0)
    ink_dark = C("ink.dark") if "ink.dark" in col else toa
    worst = None
    for c in clips:
        cc = hexrgb(c)
        ink = C("text.primary") if lum(cc) <= 0.18 else ink_dark
        r = ratio(ink, cc)
        if worst is None or r < worst[1]:
            worst = (c, r)
    add("clips", f"clip name ink, worst clip ({worst[0]})", worst[1], 4.5)
    return rows


def main():
    res = [{"n": n, "name": name, "rows": measure(p)} for n, name, p in palettes()]
    if "--json" in sys.argv:
        print(json.dumps(res, indent=1, ensure_ascii=False))
        return
    groups = []
    for r in res[0]["rows"]:
        if r["group"] not in groups:
            groups.append(r["group"])
    print("| # | palette | " + " | ".join(groups) + " | fails |")
    print("|---|---|" + "---|" * (len(groups) + 1))
    for p in res:
        cells = []
        for g in groups:
            rs = [r for r in p["rows"] if r["group"] == g]
            nums = [r for r in rs if isinstance(r["value"], (int, float))]
            if nums:
                w = min(nums, key=lambda r: r["value"] / r["need"])
                cell = f"{w['value']:.1f}{w['unit']}"
            else:
                cell = rs[0]["value"]
            cells.append(cell + ("" if all(r["pass"] for r in rs) else " ✗"))
        nf = sum(not r["pass"] for r in p["rows"])
        print(f"| {p['n']} | {p['name']} | " + " | ".join(cells) + f" | {nf} |")
    print()
    for p in res:
        fails = [r for r in p["rows"] if not r["pass"]]
        if fails:
            print(f"- **{p['n']} {p['name']}**: " + "; ".join(f"{r['pair']} {r['value']}{r['unit']} (needs {r['need']})" for r in fails))


if __name__ == "__main__":
    main()
