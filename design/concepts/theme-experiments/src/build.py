#!/usr/bin/env python3
"""D95 theme experiments: builds design/concepts/theme-experiments/<id>.html (one board per direction,
plus index.html) and, with --render, PNGs in design/concepts/theme-experiments/renders/ (headless Chrome).

    python3 -I design/concepts/theme-experiments/src/build.py [--render]
"""
import html, json, pathlib, subprocess, sys, tempfile

HERE = pathlib.Path(__file__).resolve().parent
OUT = HERE.parent
JS = (HERE / "boards.js").read_text()
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"


def wheel(cols):
    """12 pitch-class colours from a 6-colour palette (each colour then its lighter step)."""
    out = []
    for i in range(12):
        c = cols[(i * 7) % len(cols)]  # walk by fifths so neighbouring semitones differ
        out.append(c)
    return out


DIRS = {
    "soft-console": {
        "name": "Soft Console",
        "idea": "Pastel hardware: warm violet-grey plates, soft top light, 6–10 pt radii, pastel clip and pad colours that stay calm over a long session. Gentle shadows lift keys and pads.",
        "font": "'Inter', 'SF Pro Rounded', ui-rounded, system-ui, sans-serif",
        "light": False, "material": "soft", "shadow": "rgba(0,0,0,0.35)", "clipTint": 0.55, "padRest": 0.55,
        "r": {"panel": 10, "ctl": 6, "clip": 6, "note": 5, "pad": 10, "step": 4, "pill": 12},
        "c": {"bg": "#26232c", "panel": "#312d39", "panelLine": None, "header": "#3a3544", "raised": "#3f3a4a", "inset": "#1d1b22",
              "lane": "#2b2832", "lane2": "#2e2b35", "grid": "#36323f", "gridBar": "#4a4556",
              "text": "#ece6f5", "text2": "#b9b1c8", "text3": "#8d859c", "accent": "#ffb3a1", "accentSoft": "#4d3a3d", "onAccent": "#2a1f24",
              "play": "#9de3b5", "rec": "#ff8f8f", "solo": "#ffd98a", "focus": "#ffffff",
              "keyWhite": "#ddd6e8", "keyBlack": "#3a3544", "keyLabel": "#4a4556", "rowWhite": "#2e2b35", "rowBlack": "#29262f",
              "onClip": "#241f2a", "onNote": "#241f2a", "track": "#4a4556", "stepOff": "#3a3544", "stepOff2": "#433d4f",
              "meter": ["#9de3b5", "#ffd98a", "#ff8f8f"]},
        "clips": ["#ffb3a1", "#9fd8ff", "#c9b3ff", "#9de3b5", "#ffd98a", "#ffa8d6"],
    },
    "arcade": {
        "name": "Arcade",
        "idea": "Saturated and bevelled, game-like: deep indigo cabinet, candy-bright clips and pads with a lit top edge and a press that sinks. Loud by design; the boldest of the four.",
        "font": "'Inter', system-ui, sans-serif",
        "light": False, "material": "bevel", "shadow": "rgba(0,0,0,0.55)", "clipTint": 0.35, "padRest": 0.45,
        "r": {"panel": 8, "ctl": 7, "clip": 6, "note": 6, "pad": 10, "step": 5, "pill": 12},
        "c": {"bg": "#14122b", "panel": "#1e1b3d", "panelLine": "#2c2858", "header": "#262250", "raised": "#2c2858", "inset": "#100e24",
              "lane": "#1a1736", "lane2": "#1d1a3b", "grid": "#262250", "gridBar": "#3a3570",
              "text": "#f4f2ff", "text2": "#bdb8e6", "text3": "#8a84bf", "accent": "#ffcf2e", "accentSoft": "#3d3418", "onAccent": "#1a1400",
              "play": "#2ee6a8", "rec": "#ff3d6e", "solo": "#ffcf2e", "focus": "#ffffff",
              "keyWhite": "#d9d6f5", "keyBlack": "#2c2858", "keyLabel": "#3a3570", "rowWhite": "#1d1a3b", "rowBlack": "#18152f",
              "onClip": "#100e24", "onNote": "#100e24", "track": "#3a3570", "stepOff": "#2c2858", "stepOff2": "#342f66",
              "meter": ["#2ee6a8", "#ffcf2e", "#ff3d6e"]},
        "clips": ["#ff3d6e", "#3db8ff", "#a35cff", "#2ee6a8", "#ffcf2e", "#ff7a2e"],
    },
    "warm-paper": {
        "name": "Warm Paper",
        "idea": "A warm light theme for daylight sessions: cream paper, ink text, mid-saturated clip colours (vermilion, teal, ochre, cobalt, plum, green) that read on paper, soft shadows, 6–10 pt radii.",
        "font": "'Inter', system-ui, sans-serif",
        "light": True, "material": "soft", "shadow": "rgba(60,40,20,0.18)", "clipTint": 0.82, "padRest": 0.72,
        "r": {"panel": 10, "ctl": 6, "clip": 6, "note": 5, "pad": 10, "step": 4, "pill": 12},
        "c": {"bg": "#efe8dc", "panel": "#faf6ee", "panelLine": "#e2d8c6", "header": "#f1eadd", "raised": "#ffffff", "inset": "#e8dfd0",
              "lane": "#f6f0e6", "lane2": "#f2ebdf", "grid": "#e6dccb", "gridBar": "#cfc2ad",
              "text": "#2b2620", "text2": "#5b5348", "text3": "#7a7063", "accent": "#d24f22", "accentSoft": "#f5d6c6", "onAccent": "#ffffff",
              "play": "#2f8f60", "rec": "#cf332d", "solo": "#c98c00", "focus": "#1d5fd1",
              "keyWhite": "#ffffff", "keyBlack": "#3a332b", "keyLabel": "#7a7063", "rowWhite": "#fbf8f2", "rowBlack": "#f1eade",
              "onClip": "#ffffff", "onNote": "#ffffff", "track": "#d8cdbb", "stepOff": "#ebe3d5", "stepOff2": "#e3d9c8",
              "meter": ["#2f8f60", "#c98c00", "#cf332d"]},
        "clips": ["#d24f22", "#1b7f92", "#b8860b", "#3a5fc4", "#8547b8", "#2f8a4e"],
    },
    "nocturne": {
        "name": "Nocturne",
        "idea": "Dark with jewel tones: a deep blue-green night, emerald, sapphire, amethyst, garnet, topaz and aquamarine accents at medium lightness so nothing glares; low-contrast chrome, high-contrast text.",
        "font": "'Inter', system-ui, sans-serif",
        "light": False, "material": "soft", "shadow": "rgba(0,0,0,0.4)", "clipTint": 0.6, "padRest": 0.58,
        "r": {"panel": 8, "ctl": 5, "clip": 5, "note": 4, "pad": 8, "step": 3, "pill": 12},
        "c": {"bg": "#111a1c", "panel": "#182326", "panelLine": None, "header": "#1d2a2d", "raised": "#223236", "inset": "#0c1314",
              "lane": "#152022", "lane2": "#172326", "grid": "#1f2c2f", "gridBar": "#2c3c40",
              "text": "#dfeae6", "text2": "#a2b8b2", "text3": "#7a948d", "accent": "#e3b04b", "accentSoft": "#3a3220", "onAccent": "#1a1408",
              "play": "#3fcf8e", "rec": "#e0567a", "solo": "#e3b04b", "focus": "#ffffff",
              "keyWhite": "#c9d8d3", "keyBlack": "#223236", "keyLabel": "#2c3c40", "rowWhite": "#172326", "rowBlack": "#131d1f",
              "onClip": "#0c1314", "onNote": "#0c1314", "track": "#2c3c40", "stepOff": "#223236", "stepOff2": "#283a3e",
              "meter": ["#3fcf8e", "#e3b04b", "#e0567a"]},
        "clips": ["#3fcf8e", "#4f9dff", "#a77bff", "#e0567a", "#e3b04b", "#2fc4c4"],
    },
}
for d in DIRS.values():
    d["pitch"] = wheel(d["clips"])
    d["pads"] = d["clips"] + d["clips"][:2]

PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{name} · theme experiment</title>
<style>
:root {{ color-scheme: {scheme}; }}
body {{ margin:0; background:{bg}; color:{text}; font:14px/1.5 Inter, system-ui, sans-serif; }}
main {{ width:1560px; margin:0 auto; padding:18px 0 30px; }}
h1 {{ margin:0; font-size:26px; font-weight:700; }} h1 small {{ font-size:13px; font-weight:500; color:{text2}; margin-left:10px; }}
p {{ margin:6px 0 14px; color:{text2}; max-width:1100px; }}
canvas {{ display:block; border-radius:12px; }}
#sw {{ display:flex; flex-wrap:wrap; gap:6px; margin-top:14px; }}
.s {{ display:flex; align-items:center; gap:6px; font-size:11px; padding:3px 8px 3px 3px; border-radius:8px; background:{panel}; }}
.s i {{ width:18px; height:18px; border-radius:5px; display:block; }} .s code {{ color:{text2}; }}
</style></head><body><main>
<h1>{name}<small>D95 theme experiment · arrangement · mixer · piano roll · drum rack</small></h1>
<p>{idea}</p>
<canvas id="board"></canvas>
<div id="sw"></div>
</main>
<script>window.DIR = {dir};</script>
<script>{js}</script>
</body></html>"""

INDEX = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Theme experiments</title>
<style>body{{margin:0;background:#1b1b1f;color:#eee;font:14px Inter,system-ui,sans-serif}}main{{max-width:1500px;margin:0 auto;padding:20px}}
.g{{display:grid;grid-template-columns:1fr 1fr;gap:18px}}a{{color:#ffd98a}}img{{width:100%;border-radius:10px;display:block}}</style></head><body><main>
<h1>D95 theme experiments</h1><p>Four directions; the same four panels in each. Renders are in <code>renders/</code>.</p><div class="g">{cards}</div></main></body></html>"""


def build():
    for key, d in DIRS.items():
        page = PAGE.format(name=d["name"], idea=html.escape(d["idea"]), scheme="light" if d["light"] else "dark", bg=d["c"]["bg"], text=d["c"]["text"],
                           text2=d["c"]["text2"], panel=d["c"]["panel"], dir=json.dumps(d), js=JS)
        (OUT / f"{key}.html").write_text(page)
    cards = "".join(f'<div><h3><a href="{k}.html">{d["name"]}</a></h3><img src="renders/{k}.png" alt="{d["name"]} board"><p>{html.escape(d["idea"])}</p></div>' for k, d in DIRS.items())
    (OUT / "index.html").write_text(INDEX.format(cards=cards))
    print("built", len(DIRS), "boards")


def render():
    (OUT / "renders").mkdir(exist_ok=True)
    for key in DIRS:
        png = OUT / "renders" / f"{key}.png"
        with tempfile.TemporaryDirectory() as prof:
            subprocess.run(["perl", "-e", "alarm 60; exec @ARGV", CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars", f"--user-data-dir={prof}",
                            "--force-device-scale-factor=1", "--virtual-time-budget=3000", "--window-size=1600,1500", f"--screenshot={png}", f"file://{OUT / (key + '.html')}"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        print(png.name, png.exists() and png.stat().st_size)


if __name__ == "__main__":
    build()
    if "--render" in sys.argv:
        render()
