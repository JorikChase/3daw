#!/usr/bin/env python3
"""Builds the R14 identity concept boards: design/concepts/R14-<direction>.html.

Each board is one self-contained HTML file (no external assets): the page text below, the
direction's tokens as JSON, and board.js inlined. Run: python3 design/concepts/src/build.py
"""
import json, pathlib, html

HERE = pathlib.Path(__file__).resolve().parent
OUT = HERE.parent
JS = (HERE / "board.js").read_text()

BASE_DARK = {  # shared base, from design/tokens.json Studio Dark where a key exists
    "inset": "#161719", "text": "#e6e6e3", "text2": "#a4a5a8", "text3": "#6b6c71",
    "focus": "#ffffff", "mod": "#4cc2d6", "hoverOverlay": "rgba(255,255,255,0.08)", "pressedOverlay": "rgba(255,255,255,0.19)",
}
BASE_LIGHT = {
    "inset": "#e2e2df", "text": "#1c1d1f", "text2": "#55565b", "text3": "#8a8b90",
    "focus": "#000000", "mod": "#1f8fa3", "hoverOverlay": "rgba(0,0,0,0.06)", "pressedOverlay": "rgba(0,0,0,0.14)",
}
METER = [[0, "#2f9e5b"], [0.7, "#62d26f"], [0.9, "#f5c542"], [1, "#ff4b4b"]]
SWATCH_KEYS = ["devBody", "devHeader", "display", "ctl", "track", "grid", "text", "text2", "mod"]


def tools(dark, light, on_dark="#101012"):
    """dark/light: {id: (a, b)} -> board format."""
    def on(c):
        r, g, b = (int(c[i:i + 2], 16) for i in (1, 3, 5))
        return "#101012" if (0.299 * r + 0.587 * g + 0.114 * b) > 150 else "#ffffff"
    out = {}
    for k in dark:
        out[k] = {
            "dark": {"a": dark[k][0], "b": dark[k][1], "onA": on(dark[k][0]), "onB": on(dark[k][1])},
            "light": {"a": light[k][0], "b": light[k][1], "onA": on(light[k][0]), "onB": on(light[k][1])},
        }
    return out


DIRECTIONS = {
    # ------------------------------------------------------------------ A
    "lumen": {
        "name": "Lumen",
        "tagline": "Instrument displays. Grey, quiet panels; each tool owns one luminous hue that lights only its live data and value arcs.",
        "themes": {
            "dark": {**BASE_DARK, "devBody": "#1e1f22", "devHeader": "#26272b", "display": "#0e0f11", "ctl": "#2c2d32", "ctlHover": "#36373d",
                     "ctlPressed": "#42434a", "track": "#34353b", "grid": "#1b1c20", "gridStrong": "#2a2c31"},
            "light": {**BASE_LIGHT, "devBody": "#ecebe8", "devHeader": "#dfdedb", "display": "#f8f8f6", "ctl": "#d6d6d2", "ctlHover": "#cbcbc6",
                      "ctlPressed": "#bdbdb8", "track": "#cfcfcb", "grid": "#ebebe8", "gridStrong": "#d9d9d5"},
        },
        "tools": tools(
            {"eq": ("#5cc8ff", "#2a6f93"), "comp": ("#b4e05a", "#5d7a26"), "multi": ("#a08cff", "#54479a"), "sat": ("#ff8a5c", "#94462a"),
             "limit": ("#ff6b8b", "#93354a"), "delay": ("#4fe0c0", "#227a68"), "tune": ("#e87cff", "#7f3c8f"), "shaper": ("#ffd54a", "#8f7520"),
             "good": ("#e6e6e3", "#7a7b80")},
            {"eq": ("#0a84c8", "#7cc4ea"), "comp": ("#5a8a00", "#a9cc6a"), "multi": ("#6a55e0", "#b3a7f0"), "sat": ("#d9541f", "#f0a585"),
             "limit": ("#d6335a", "#ee99ad"), "delay": ("#0a9c84", "#7fd6c6"), "tune": ("#b23ad0", "#dc9ce9"), "shaper": ("#a87e00", "#e8cc72"),
             "good": ("#3a3b40", "#9a9ba0")}),
        "style": {"glow": True, "panelRadius": 4, "header": "dot", "knob": "ring", "ctlRadius": 3, "labelSize": 9, "labelUpper": True,
                  "valueSize": 10, "valueMono": True, "valueWeight": 400, "readoutSize": 18, "readoutWeight": 400, "readoutTool": True,
                  "chipOn": "outline", "analyzer": "line", "bandColor": "tool", "bandFill": "tint", "handle": "ring", "curveCol": "tool", "curveWidth": 2},
        "shaperLane": "volume",
        "idea": [
            "<b>Panels stay Studio Dark.</b> Chrome, labels and tracks are grey; colour appears only where something is <i>measured</i> or <i>set</i>: the curve, the analyzer, a knob's value arc, a meter.",
            "<b>One hue per tool</b> (equal lightness, spaced round the wheel) is that tool's whole identity: the 3 px header tick, the glyph, the value arcs and the data. Global <code>accent</code> keeps meaning selection; <code>modulation</code> cyan keeps meaning modulation.",
            "<b>Light from inside the display.</b> Displays are a step darker than the panel (a well). Curves are 2 px lines with a soft additive glow (dark theme only) over a gradient fill that fades to nothing at the floor.",
            "<b>Controls: ring knobs.</b> 270° track, value arc in the tool hue (bipolar arcs start at 12 o'clock), modulation as a thin outer arc with a live dot. Labels are 9 px caps; values are mono 10 px.",
            "<b>Closest to the current app.</b> Lowest risk for D26/D44 (flat, dense, grey); it adds light, not new surfaces.",
        ],
        "renderer": [
            "Line/curve instances with analytic AA and width (EQ, transfer, GR trace, pitch, shaper).",
            "Glow: draw the same polyline a second time, wider, with a gaussian falloff in the SDF and additive blend. No blur pass needed.",
            "Vertical gradient fills under curves (two-colour per instance, interpolated in the fragment shader).",
            "Arc instances (ring knobs, modulation arcs) as an SDF: annulus clipped to an angle range.",
        ],
    },
    # ------------------------------------------------------------------ B
    "prism": {
        "name": "Prism",
        "tagline": "Colour comes from the signal. Controls are neutral grey bars; spectra, bands and notes wear the frequency rainbow already used for clips (D28/D49).",
        "themes": {
            "dark": {**BASE_DARK, "devBody": "#202124", "devHeader": "#26272a", "display": "#111214", "ctl": "#2e2f33", "ctlHover": "#38393e",
                     "ctlPressed": "#44454b", "track": "#3a3b41", "grid": "#1c1d21", "gridStrong": "#2b2d32"},
            "light": {**BASE_LIGHT, "devBody": "#efeeeb", "devHeader": "#e4e3e0", "display": "#1a1b1e", "ctl": "#d8d8d4", "ctlHover": "#cdcdc8",
                      "ctlPressed": "#c0c0bb", "track": "#c9c9c4", "grid": "#26272b", "gridStrong": "#34363b"},
        },
        "tools": tools(
            {k: ("#5d606a", "#3e4048") for k in ["eq", "comp", "multi", "sat", "limit", "delay", "tune", "shaper", "good"]},
            {k: ("#a9acb4", "#7e818a") for k in ["eq", "comp", "multi", "sat", "limit", "delay", "tune", "shaper", "good"]}),
        "style": {"glow": False, "panelRadius": 3, "header": "prism", "knob": "bar", "ctlRadius": 2, "labelSize": 10, "labelUpper": False,
                  "valueSize": 10, "valueMono": False, "valueWeight": 500, "readoutSize": 16, "readoutWeight": 500, "readoutTool": False,
                  "chipOn": "outline", "analyzer": "columns", "bandColor": "freq", "bandFill": "tint", "handle": "disc", "curveCol": "freq", "curveWidth": 2},
        "shaperLane": "filter",
        "idea": [
            "<b>Colour is data, never decoration.</b> Controls, chrome and tool headers are neutral. Everything coloured is coloured by what it <i>is</i>: a frequency gets its place on the spectrum ramp, a pitch gets its pitch-class colour, gain reduction gets heat.",
            "<b>One ramp across the whole app.</b> The EQ analyzer, band handles, the frequency slider's fill, the shaper's filter lane and the timeline's rainbow waveforms all use <code>waveform.presets.spectrum</code>. A user who picks the Ice or Heat ramp re-colours the tools too.",
            "<b>Tune uses a 12-colour pitch-class wheel</b> (walked by fifths so neighbouring semitones contrast). Note capsules, scale rows and the corrected pitch line share it, so a G is the same colour everywhere, including the piano roll if adopted there.",
            "<b>Controls: flat horizontal bars</b> (label left, value right, fill from the left; bipolar from the centre), knobs only for macros. Dense, Live-like, keyboard-friendly. A parameter in a domain with colour (Hz, note) fills with that colour.",
            "<b>Light theme keeps dark displays.</b> Spectra and pitch curves read best on black; the light theme lightens chrome and panels only (like a studio rack under daylight).",
        ],
        "renderer": [
            "A 1D ramp lookup in the shader (already exists: the 256×N ramp texture for D49 waveforms). Analyzer columns and curves sample it by log-Hz; no per-vertex colour from the CPU.",
            "Column/bar instances for the analyzer (one quad per column, gradient to transparent) — cheapest of the three directions.",
            "Per-vertex colour along a polyline (curve coloured by x), or a ramp lookup by x in the line shader.",
            "Pitch-class palette as a 12-entry uniform array.",
        ],
    },
    # ------------------------------------------------------------------ C
    "overprint": {
        "name": "Overprint",
        "tagline": "Flat printed inks. Each tool has two inks; shapes are solid fills that overlap (multiply on paper, screen on black). Wedge dials and big numbers.",
        "themes": {
            "dark": {**BASE_DARK, "devBody": "#202124", "devHeader": "#26272a", "display": "#17181a", "ctl": "#2f3034", "ctlHover": "#393a3f",
                     "ctlPressed": "#46474d", "track": "#3a3b41", "grid": "#222327", "gridStrong": "#303237", "focus": "#ffffff"},
            "light": {**BASE_LIGHT, "devBody": "#f2f0ea", "devHeader": "#e8e5dd", "display": "#fbfaf6", "ctl": "#e2dfd6", "ctlHover": "#d8d4ca",
                      "ctlPressed": "#ccc8bd", "track": "#d6d2c8", "grid": "#efece5", "gridStrong": "#e0dcd2", "text": "#141414"},
        },
        "tools": tools(
            {"eq": ("#3b74ff", "#ff4f9a"), "comp": ("#ff5a2e", "#1fb5a8"), "multi": ("#7a4dff", "#ffb800"), "sat": ("#ff7a00", "#d81b60"),
             "limit": ("#e8173c", "#2a9dff"), "delay": ("#00a37a", "#ff6fae"), "tune": ("#c026d3", "#ffd000"), "shaper": ("#00b84a", "#ff3dc8"),
             "good": ("#ffcc00", "#ff3d6e")},
            {"eq": ("#2f63f0", "#ff4f9a"), "comp": ("#f04a1e", "#14a397"), "multi": ("#6a3df0", "#ffb000"), "sat": ("#f06a00", "#c8105a"),
             "limit": ("#d8102f", "#1f8fff"), "delay": ("#00936c", "#ff5fa0"), "tune": ("#b01fc2", "#ffc800"), "shaper": ("#00a842", "#f02dbb"),
             "good": ("#ffc400", "#f02d60")}),
        "style": {"glow": False, "panelRadius": 6, "header": "block", "knob": "wedge", "ctlRadius": 4, "labelSize": 9, "labelUpper": True,
                  "valueSize": 12, "valueMono": False, "valueWeight": 650, "readoutSize": 26, "readoutWeight": 650, "readoutTool": False,
                  "chipOn": "fill", "analyzer": "steps", "bandColor": "sign", "bandFill": "ink", "handle": "square", "curveCol": "text", "curveWidth": 2},
        "shaperLane": "volume",
        "idea": [
            "<b>Two inks per tool.</b> Ink A is the tool (header block, wedges, primary shape); ink B is its counterpoint (cuts vs boosts, output vs input, raw vs corrected pitch). Where shapes overlap the inks mix (multiply on light, screen on dark), so layering itself is readable.",
            "<b>Solid shapes, not lines.</b> EQ bands are filled lenses, the compressor's GR is a solid block hanging from the top, Tune notes are solid capsules, the shaper is a filled silhouette. The one thin line is the summed result, in ink-black/white.",
            "<b>Tool header = a block of ink A</b> with the name in caps. In a rack of ten devices you find the compressor by colour at a glance; this is the most branded of the three directions.",
            "<b>Controls: wedge dials</b> (a filled pie from the start angle; modulation as an ink-B band outside) and big 12–26 px semibold numbers. Fewer, larger controls per panel; the rest goes into an Advanced fold.",
            "<b>Light-theme native.</b> It reads like print on paper; the dark theme uses screen blending. Furthest from today's Studio Dark look, so it needs a D26/D44 check (block headers are colour fields, not glass).",
        ],
        "renderer": [
            "Filled polygons (curve-to-baseline areas) via a triangle-strip or per-column instance path; overlap needs blend modes.",
            "Multiply / screen blending: a second pipeline per blend state (WebGPU blend state is per pipeline), or blend in-shader by drawing shapes into an offscreen layer and compositing. Two extra pipelines is the cheap route.",
            "Pie-wedge SDF (angle range on a disc) for dials.",
            "Display-size glyphs (22–26 px semibold): one more atlas face per size, or MSDF text.",
        ],
    },
}

PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>R14 {name}</title>
<style>
:root {{ color-scheme: dark; --bg:#1c1d1f; --panel:#26272a; --text:#e6e6e3; --text2:#a4a5a8; --line:#0f1011; --code:#161719; }}
:root[data-theme="light"] {{ color-scheme: light; --bg:#f3f3f1; --panel:#ffffff; --text:#1c1d1f; --text2:#55565b; --line:#d6d6d2; --code:#ececea; }}
* {{ box-sizing:border-box; }}
body {{ margin:0; background:var(--bg); color:var(--text); font:13px/1.5 Inter, 'SF Pro Text', system-ui, sans-serif; }}
main {{ max-width:1220px; margin:0 auto; padding:24px 16px 64px; }}
header {{ display:flex; gap:16px; align-items:baseline; flex-wrap:wrap; border-bottom:1px solid var(--line); padding-bottom:12px; }}
h1 {{ margin:0; font-size:26px; font-weight:650; letter-spacing:-0.01em; }}
h1 small {{ font-size:13px; font-weight:400; color:var(--text2); margin-left:8px; }}
h2 {{ font-size:14px; font-weight:650; margin:32px 0 8px; text-transform:uppercase; letter-spacing:0.06em; color:var(--text2); }}
h4 {{ margin:8px 0 6px; font-size:12px; font-weight:600; color:var(--text2); }}
.tag {{ color:var(--text2); max-width:760px; margin:6px 0 0; }}
.themes {{ margin-left:auto; display:flex; gap:4px; }}
.themes button {{ font:inherit; font-size:12px; padding:4px 10px; border-radius:3px; border:1px solid var(--line); background:var(--panel); color:var(--text); cursor:pointer; }}
.themes button:hover {{ filter:brightness(1.15); }}
.themes button[aria-pressed="true"] {{ outline:2px solid var(--text); outline-offset:1px; }}
ul.idea {{ padding-left:18px; max-width:900px; }} ul.idea li {{ margin:4px 0; }}
.scroll {{ overflow-x:auto; padding:4px 0 8px; }}
canvas {{ display:block; }}
.grid2 {{ display:grid; grid-template-columns:repeat(auto-fit, minmax(600px, 1fr)); gap:16px; }}
.cap {{ font-size:12px; color:var(--text2); margin:6px 0 0; max-width:760px; }}
.swgroup {{ margin-bottom:10px; }} .swrow {{ display:flex; flex-wrap:wrap; gap:8px; }}
.sw {{ display:grid; grid-template-columns:auto auto 1fr; grid-template-rows:auto auto; column-gap:6px; align-items:center; background:var(--panel); border:1px solid var(--line); border-radius:3px; padding:6px 8px; min-width:150px; }}
.sw i {{ grid-row:1 / 3; width:22px; height:22px; border-radius:3px; border:1px solid rgba(128,128,128,.3); }}
.sw i.b {{ width:12px; }}
.sw b {{ font-weight:600; font-size:12px; }} .sw code {{ grid-column:3; font:11px 'JetBrains Mono', ui-monospace, monospace; color:var(--text2); }}
.sw:not(:has(i.b)) b, .sw:not(:has(i.b)) code {{ grid-column:2 / 4; }}
.type div {{ display:flex; gap:16px; align-items:baseline; border-bottom:1px solid var(--line); padding:4px 0; }}
.type code {{ width:220px; flex:none; font:11px 'JetBrains Mono', ui-monospace, monospace; color:var(--text2); }}
pre {{ background:var(--code); border:1px solid var(--line); border-radius:3px; padding:10px; overflow:auto; font:11px/1.45 'JetBrains Mono', ui-monospace, monospace; }}
details summary {{ cursor:pointer; color:var(--text2); }}
.note {{ font-size:12px; color:var(--text2); border-left:3px solid var(--line); padding-left:10px; margin-top:24px; max-width:900px; }}
</style></head>
<body><main>
<header><h1>{name}<small>R14 identity direction {letter} of 3</small></h1>
<div class="themes"><button data-set-theme="dark" aria-pressed="true">Studio Dark</button><button data-set-theme="light" aria-pressed="false">Studio Light</button></div>
<p class="tag">{tagline}</p></header>

<h2>The family: a rack of nine devices</h2>
<div class="scroll"><canvas data-draw="family" data-w="1188" data-h="172"></canvas></div>
<p class="cap">Every built-in device at rack height (172 px, <code>size.device.height</code>). Same chrome, same glyph grid; only the tool hue and the display content change.</p>

<h2>Idea</h2>
<ul class="idea">{idea}</ul>

<h2>Devices, expanded</h2>
<div class="grid2">
<div class="scroll"><canvas data-draw="eq" data-w="600" data-h="330"></canvas><p class="cap">EQ: summed curve, per-band contributions, post-EQ analyzer (pre-EQ ghost where the direction shows one), band 3 selected with Q whiskers, band 5 dynamic (dashed range), focus on Gain.</p></div>
<div class="scroll"><canvas data-draw="comp" data-w="600" data-h="330"></canvas><p class="cap">Compressor: transfer curve with live level dot, scrolling level history with gain reduction hanging from the top, threshold line, GR and output meters.</p></div>
<div class="scroll"><canvas data-draw="tune" data-w="600" data-h="330"></canvas><p class="cap">Tune: scale rows, target notes, detected pitch (raw) and corrected pitch, pull lines on the selected note, playhead.</p></div>
<div class="scroll"><canvas data-draw="shaper" data-w="600" data-h="330"></canvas><p class="cap">Shaper: one bar, 1/16 grid, curve with bend handles, the shaped audio underneath, playhead with the live value.</p></div>
</div>

<h2>Control vocabulary and states (D57)</h2>
<div class="scroll"><canvas data-draw="controls" data-w="640" data-h="150"></canvas></div>
<p class="cap">Rest, hover, pressed, keyboard focus (2 px ring, <code>focus.ring</code>), modulated, bipolar, disabled. All switch instantly (D36).</p>

<h2>Palette (token proposal)</h2>
<div id="swatches"></div>
<details><summary>Token JSON (proposed additions to design/tokens.json)</summary><pre>{tokens}</pre></details>

<h2>Type ramp</h2>
<div class="type">{typeramp}</div>

<h2>What the renderer needs for this direction</h2>
<ul class="idea">{renderer}</ul>

<p class="note">Concept board for docs/research/R14-identity.md. Original work under D6: no vendor artwork, layouts, colours or names were copied; every value here was chosen in this repo. Canvas stills of live data (D36: no UI animation). Fonts fall back to system UI if Inter / JetBrains Mono are not installed.</p>
</main>
<script>window.DIRECTION = {direction};</script>
<script>{js}</script>
</body></html>
"""

TYPE = {
    "lumen": [("label · 9 px Inter 600 caps +0.5", "font:600 9px Inter,system-ui;letter-spacing:.5px;text-transform:uppercase", "Threshold"),
              ("ui · 11 px Inter 400 (D35)", "font:400 11px Inter,system-ui", "Compressor · sidechain: Kick"),
              ("value · 10 px JetBrains Mono", "font:400 10px 'JetBrains Mono',ui-monospace,monospace", "−18.0 dB  3.0 ms  4.0:1"),
              ("readout · 18 px Mono, tool hue", "font:400 18px 'JetBrains Mono',ui-monospace,monospace;color:#b4e05a", "−6.2 dB")],
    "prism": [("label · 10 px Inter 400", "font:400 10px Inter,system-ui", "Threshold"),
              ("ui · 11 px Inter 400 (D35)", "font:400 11px Inter,system-ui", "Compressor · sidechain: Kick"),
              ("value · 10 px Inter 500 tabular", "font:500 10px Inter,system-ui;font-variant-numeric:tabular-nums", "−18.0 dB  3.0 ms  4.0 : 1"),
              ("readout · 16 px Inter 500 tabular", "font:500 16px Inter,system-ui;font-variant-numeric:tabular-nums", "−6.2 dB")],
    "overprint": [("label · 9 px Inter 600 caps +0.5", "font:600 9px Inter,system-ui;letter-spacing:.5px;text-transform:uppercase", "Threshold"),
                  ("ui · 11 px Inter 400 (D35)", "font:400 11px Inter,system-ui", "Compressor · sidechain: Kick"),
                  ("value · 12 px Inter 650 tabular", "font:650 12px Inter,system-ui;font-variant-numeric:tabular-nums", "−18.0 dB  3.0 ms  4.0 : 1"),
                  ("readout · 26 px Inter 650 tabular", "font:650 26px Inter,system-ui;font-variant-numeric:tabular-nums;letter-spacing:-.01em", "−6.2 dB"),
                  ("header · 11 px Inter 650 caps on ink", "font:650 11px Inter,system-ui;letter-spacing:.6px;text-transform:uppercase;background:#ff5a2e;color:#fff;padding:2px 8px;border-radius:3px", "Compressor")],
}

TOKEN_MAP = {"devBody": "device.body", "devHeader": "device.header", "display": "display.well", "ctl": "control.fill", "ctlHover": "control.hover",
             "ctlPressed": "control.pressed", "track": "control.track", "grid": "display.grid", "gridStrong": "display.grid.major"}


def token_json(key, d):
    out = {"themes": {}, "tool": {}, "viz": {}}
    for th in ("dark", "light"):
        out["themes"][th] = {"color": {TOKEN_MAP[k]: {"value": v} for k, v in d["themes"][th].items() if k in TOKEN_MAP}}
    for tid, t in d["tools"].items():
        out["tool"][tid] = {th: {"a": t[th]["a"], "b": t[th]["b"], "on.a": t[th]["onA"]} for th in ("dark", "light")}
    s = d["style"]
    out["viz"] = {"direction": key, "curve.width": s["curveWidth"], "glow": 6 if s["glow"] else 0,
                  "analyzer": s["analyzer"], "band.colour": s["bandColor"], "band.fill": s["bandFill"], "blend": "screen|multiply" if s["bandFill"] == "ink" else "over",
                  "control": s["knob"], "header": s["header"], "radius.panel": s["panelRadius"], "radius.control": s["ctlRadius"]}
    return json.dumps(out, indent=2)


def main():
    for i, (key, d) in enumerate(DIRECTIONS.items()):
        direction = {k: d[k] for k in ("name", "themes", "tools", "style", "shaperLane")}
        direction["meter"] = METER
        direction["swatchKeys"] = SWATCH_KEYS
        page = PAGE.format(
            name=d["name"], letter="ABC"[i], tagline=d["tagline"],
            idea="".join(f"<li>{x}</li>" for x in d["idea"]),
            renderer="".join(f"<li>{html.escape(x)}</li>" for x in d["renderer"]),
            tokens=html.escape(token_json(key, d)),
            typeramp="".join(f"<div><code>{html.escape(a)}</code><span style=\"{b}\">{c}</span></div>" for a, b, c in TYPE[key]),
            direction=json.dumps(direction), js=JS)
        (OUT / f"R14-{key}.html").write_text(page)
        print("wrote", OUT / f"R14-{key}.html")


if __name__ == "__main__":
    main()
