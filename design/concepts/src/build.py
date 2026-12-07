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
SWATCH_KEYS = ["devBody", "display", "line", "ctl", "track", "grid", "text", "text2", "mod"]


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


# D58: one base — data + neon + brutal, sci-fi instrument panels, minimal by default.
# The three takes share the neon tool hues and differ in rawness, glow and panel framing.
NEON_DARK = {"eq": ("#2ee6ff", "#0f5f6e"), "comp": ("#b6ff3b", "#4a6a14"), "multi": ("#9b7bff", "#3f327a"), "sat": ("#ff7a2e", "#7a3512"),
             "limit": ("#ff3b6b", "#7a1830"), "delay": ("#2bffb0", "#0e6a4a"), "tune": ("#ff4dff", "#6e1f6e"), "shaper": ("#ffe14d", "#6e5f18"),
             "good": ("#ffffff", "#6b6c71")}
NEON_LIGHT = {"eq": ("#0091b3", "#7fd3e6"), "comp": ("#4f8a00", "#b2d77a"), "multi": ("#5b3df0", "#b3a6f5"), "sat": ("#d4500a", "#f0a77e"),
              "limit": ("#d6123f", "#f08aa2"), "delay": ("#00936a", "#7fd9bb"), "tune": ("#c014c0", "#e79ae7"), "shaper": ("#9c7a00", "#e3cc70"),
              "good": ("#111111", "#8a8b90")}
CODES = {"eq": "01", "comp": "02", "multi": "03", "sat": "04", "limit": "05", "delay": "06", "tune": "07", "shaper": "08", "good": "09"}
COMMON_STYLE = {"labelSize": 9, "labelUpper": True, "valueSize": 10, "valueMono": True, "valueWeight": 400, "readoutSize": 20, "readoutWeight": 400,
                "readoutTool": True, "chipOn": "outline", "analyzer": "line", "bandColor": "tool", "bandFill": "tint", "curveCol": "tool", "curveWidth": 2}

DIRECTIONS = {
    # ------------------------------------------------------------------ A
    "raw": {
        "name": "Raw",
        "tagline": "Maximum brutal, minimum neon. Black, 1 px hairlines, square corners, monospace everywhere; neon is spent only on data and set values. Nothing decorates.",
        "themes": {
            "dark": {**BASE_DARK, "devBody": "#0a0a0b", "devHeader": "#0a0a0b", "display": "#000000", "ctl": "#141416", "ctlHover": "#1e1e21",
                     "ctlPressed": "#2a2a2e", "track": "#26262a", "grid": "#111113", "gridStrong": "#222226", "line": "#2e2e33", "inset": "#050506"},
            "light": {**BASE_LIGHT, "devBody": "#f5f5f3", "devHeader": "#f5f5f3", "display": "#ffffff", "ctl": "#ebebe8", "ctlHover": "#e0e0dc",
                      "ctlPressed": "#d2d2ce", "track": "#d6d6d2", "grid": "#f0f0ee", "gridStrong": "#dcdcd8", "line": "#1c1d1f", "inset": "#fafaf8"},
        },
        "tools": tools(NEON_DARK, NEON_LIGHT),
        "style": {**COMMON_STYLE, "glow": False, "corner": "square", "panelRadius": 0, "ctlRadius": 0, "panelStroke": True, "displayStroke": True,
                  "header": "raw", "knob": "bar", "barStyle": "outline", "monoAll": True, "handle": "square", "curveWidth": 1.5},
        "shaperLane": "volume",
        "idea": [
            "<b>Brutal = honest structure.</b> Every panel and display is a 1 px hairline box on black; no fills to separate areas, no radius, no shadow. The grid of boxes <i>is</i> the layout.",
            "<b>Neon only on data and values.</b> The tool's neon draws its curve, its analyzer edge and the value cursor of each bar. Chrome is black, grey and white. No glow.",
            "<b>Mono everywhere</b> (JetBrains Mono): labels in caps with wide tracking, numbers in fixed columns. The panel reads like a data sheet.",
            "<b>Controls: outlined bars with a 2 px neon value cursor</b> and a 10-step tick scale (major tick at 50 %). Bipolar bars fill from the centre. Knobs only as small macro discs.",
            "<b>Cheapest to draw and the most theme-neutral base:</b> any theme adds geometry and material on top of a skeleton that already reads.",
        ],
        "renderer": [
            "Hairline strokes snapped to device pixels at every UI zoom (D35): a stroke mode on the rect SDF.",
            "AA polylines (plot kind) for curves; no glow, no gradients needed.",
            "Second mono atlas face for caps labels with tracking.",
        ],
    },
    # ------------------------------------------------------------------ B
    "signal": {
        "name": "Signal",
        "tagline": "Neon-forward. Near-black panels, small chamfers, data lines glow like a scope trace; ring knobs with a lit value arc. Minimal chrome, maximum light from the data.",
        "themes": {
            "dark": {**BASE_DARK, "devBody": "#121316", "devHeader": "#17181c", "display": "#05060a", "ctl": "#1f2126", "ctlHover": "#292b31",
                     "ctlPressed": "#34363d", "track": "#2a2c32", "grid": "#101218", "gridStrong": "#1c1f27", "line": "#23252b"},
            "light": {**BASE_LIGHT, "devBody": "#ecebe8", "devHeader": "#e2e1de", "display": "#f9f9f7", "ctl": "#d6d6d2", "ctlHover": "#cbcbc6",
                      "ctlPressed": "#bdbdb8", "track": "#cfcfcb", "grid": "#ececea", "gridStrong": "#d9d9d5", "line": "#cfcfcb"},
        },
        "tools": tools(NEON_DARK, NEON_LIGHT),
        "style": {**COMMON_STYLE, "glow": True, "glowScale": 1.4, "corner": "chamfer", "panelRadius": 5, "ctlRadius": 2, "header": "dot", "knob": "ring",
                  "monoAll": False, "handle": "ring", "curveWidth": 2},
        "shaperLane": "volume",
        "idea": [
            "<b>The display is a scope.</b> Displays are near-black wells; every live trace is a 2 px neon line with an additive glow and a gradient fill that fades to the floor. The brightest thing on screen is always the signal.",
            "<b>Chamfered 5 px panel corners</b> are the only sci-fi gesture in the chrome; everything else is flat near-black and grey type.",
            "<b>Ring knobs:</b> a dim 270° track, the value arc lit in the tool's neon (with glow), modulation as a thin cyan outer arc with a live dot.",
            "<b>Inter for words, mono for numbers.</b> Labels are 9 px caps; values 10 px mono; readouts 20 px mono in the tool's neon.",
            "<b>Glow is a token</b> (<code>viz.glow</code>, 0 turns it off); the light theme drops it and leans on line weight instead.",
        ],
        "renderer": [
            "AA polylines with glow: Gaussian falloff written with alpha 0 (pure additive in our premultiplied blend).",
            "Gradient fills under curves; arc SDF for ring knobs; chamfer corner mode on the rect SDF.",
        ],
    },
    # ------------------------------------------------------------------ C
    "instrument": {
        "name": "Instrument",
        "tagline": "Sci-fi instrument panels. Chamfered frames with corner brackets and ruler ticks, coded headers, LED segment meters, dial knobs with tick scales, scanline material. Still minimal: framing, not ornament.",
        "themes": {
            "dark": {**BASE_DARK, "devBody": "#0d1013", "devHeader": "#12161a", "display": "#04070a", "ctl": "#1a2026", "ctlHover": "#232a31",
                     "ctlPressed": "#2e363e", "track": "#25303a", "grid": "#0c1218", "gridStrong": "#18222c", "line": "#26303a", "text": "#dfe7ee", "text2": "#93a1ad"},
            "light": {**BASE_LIGHT, "devBody": "#e9ecee", "devHeader": "#dde2e6", "display": "#f7f9fa", "ctl": "#d3d9de", "ctlHover": "#c8cfd5",
                      "ctlPressed": "#bac2c9", "track": "#c6ced5", "grid": "#e7ebee", "gridStrong": "#d3dae0", "line": "#b6c0c8"},
        },
        "tools": tools(NEON_DARK, NEON_LIGHT),
        "style": {**COMMON_STYLE, "glow": True, "glowScale": 0.9, "corner": "chamfer", "panelRadius": 9, "ctlRadius": 3, "panelStroke": True,
                  "displayStroke": True, "header": "code", "knob": "ring", "knobTicks": True, "meterLed": True, "monoAll": True, "frame": "brackets",
                  "material": "scan", "handle": "diamond", "curveWidth": 2},
        "shaperLane": "volume",
        "idea": [
            "<b>Every device is a module in a console.</b> Chamfered 9 px frame, a 1 px outline, corner brackets in the tool's neon and a ruler of ticks along the foot. The frame says \"instrument\"; inside it stays as plain as Raw.",
            "<b>Coded header:</b> a slanted neon tab with the glyph, a module number (<code>01 EQ</code>, <code>02 COMPRESSOR</code>), caps mono title, status in caps, a dotted rule. Numbers double as keyboard/MCP addresses.",
            "<b>LED segment meters</b> (3 px segments, 1 px gaps) for level and gain reduction; <b>dial knobs</b> with a 21-tick scale whose ticks light up to the value; diamond band handles.",
            "<b>Scanline material</b> at 3 % on panel bodies: the only texture. It is a token (<code>material: scan</code>) and drawn procedurally in the shader.",
            "<b>The bridge to deep themes (D59).</b> Everything that makes this take sci-fi (frame, brackets, ticks, material, header shape) is a theme property, so a theme can push it further or strip it back to Raw.",
        ],
        "renderer": [
            "Chamfer corners and stroke mode on the rect SDF; a frame builder that emits brackets and ticks as plain rects/segments.",
            "Procedural materials by id in the fragment shader (scanlines, dot grid) — no textures.",
            "Arc SDF with tick marks (ticks are tiny rect instances); LED meters are rect instances.",
            "Glow on lines and on the header status dot.",
        ],
    },
}

# Exploratory theme for the theme-system board (D59). Deliberately pushed; R17 owns the real 3die-style themes.
WORKDESK = {
    "name": "Workdesk (exploratory theme)",
    "themes": {"dark": {**BASE_DARK, "devBody": "#0b0e0a", "devHeader": "#121810", "display": "#03060a", "ctl": "#18200f", "ctlHover": "#212b16",
                        "ctlPressed": "#2c381d", "track": "#2a3420", "grid": "#0d1a24", "gridStrong": "#163044", "line": "#3a4a2a", "text": "#eef5d6",
                        "text2": "#a8b78c", "text3": "#647253", "mod": "#38e1ff", "inset": "#070a06"}},
    "tools": tools({"eq": ("#e8ff3a", "#ff6a1a"), "comp": ("#ff8a1a", "#e8ff3a"), "multi": ("#38e1ff", "#e8ff3a"), "sat": ("#ff5a1a", "#ffd23a"),
                    "limit": ("#ff2a4a", "#e8ff3a"), "delay": ("#7dff6a", "#38e1ff"), "tune": ("#ff4de1", "#e8ff3a"), "shaper": ("#ffd23a", "#ff5a1a"),
                    "good": ("#ffffff", "#e8ff3a")},
                   {k: ("#e8ff3a", "#ff6a1a") for k in CODES}),
    "style": {**COMMON_STYLE, "glow": True, "glowScale": 1.8, "corner": "notch", "panelRadius": 16, "ctlRadius": 6, "panelStroke": True, "displayStroke": True,
              "header": "code", "knob": "ring", "knobTicks": True, "meterLed": True, "monoAll": True, "frame": "brackets", "material": "dots",
              "wellGrad": ["#0b1d33", "#020305"], "handle": "diamond", "curveWidth": 2.5, "readoutSize": 24},
    "shaperLane": "volume",
}
for k in WORKDESK["tools"]:
    WORKDESK["tools"][k]["light"] = WORKDESK["tools"][k]["dark"]
WORKDESK["themes"]["light"] = WORKDESK["themes"]["dark"]
for d in list(DIRECTIONS.values()) + [WORKDESK]:
    d["codes"] = CODES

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
<header><h1>{name}<small>R14 · D58 base, take {letter} of 3</small></h1>
<div class="themes"><button data-set-theme="dark" aria-pressed="true">Studio Dark</button><button data-set-theme="light" aria-pressed="false">Studio Light</button></div>
<p class="tag">{tagline}</p></header>

<h2>The family: a rack of nine devices</h2>
<div class="scroll"><canvas data-draw="family" data-w="1188" data-h="172"></canvas></div>
<p class="cap">Every built-in device at rack height (172 px, <code>size.device.height</code>). Same chrome, same glyph grid; only the tool neon and the display content change.</p>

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

<p class="note">Concept board for docs/research/R14-identity.md (D58 base, D59 theme system). Superseded boards (Lumen, Prism, Overprint) are in git history at 776c80c. Original work under D6: no vendor artwork, layouts, colours or names were copied; every value here was chosen in this repo. Canvas stills of live data (D36: no UI animation). Fonts fall back to system UI if Inter / JetBrains Mono are not installed.</p>
</main>
<script>window.DIRECTION = {direction};</script>
<script>{js}</script>
</body></html>
"""

MONO = "'JetBrains Mono',ui-monospace,monospace"
TYPE = {
    "raw": [("label · 9 px Mono 600 caps +1", f"font:600 9px {MONO};letter-spacing:1px;text-transform:uppercase", "Threshold"),
            ("ui · 11 px Mono 400", f"font:400 11px {MONO}", "COMPRESSOR / SC: KICK"),
            ("value · 10 px Mono 400", f"font:400 10px {MONO}", "-18.0 dB  3.0 ms  4.0:1"),
            ("readout · 20 px Mono, tool neon", f"font:400 20px {MONO};color:#b6ff3b", "-6.2 dB")],
    "signal": [("label · 9 px Inter 600 caps +0.5", "font:600 9px Inter,system-ui;letter-spacing:.5px;text-transform:uppercase", "Threshold"),
               ("ui · 11 px Inter 400 (D35)", "font:400 11px Inter,system-ui", "Compressor · sidechain: Kick"),
               ("value · 10 px Mono 400", f"font:400 10px {MONO}", "−18.0 dB  3.0 ms  4.0:1"),
               ("readout · 20 px Mono, tool neon + glow", f"font:400 20px {MONO};color:#b6ff3b;text-shadow:0 0 8px rgba(182,255,59,.7)", "−6.2 dB")],
    "instrument": [("code + label · 9 px Mono 600 caps +1.2", f"font:600 9px {MONO};letter-spacing:1.2px;text-transform:uppercase", "02 Compressor"),
                   ("ui · 11 px Mono 400", f"font:400 11px {MONO}", "SC: KICK · RMS · 4X"),
                   ("value · 10 px Mono 400", f"font:400 10px {MONO}", "−18.0 dB  3.0 ms  4.0:1"),
                   ("readout · 20 px Mono, tool neon", f"font:400 20px {MONO};color:#b6ff3b", "−6.2 dB")],
}

TOKEN_MAP = {"line": "device.line", "devBody": "device.body", "devHeader": "device.header", "display": "display.well", "ctl": "control.fill", "ctlHover": "control.hover",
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


THEME_FILE = {
    "$theme": {"name": "Workdesk", "extends": "base:raw", "version": 1, "kind": "experimental",
               "note": "A theme is data, not code: it overrides tokens, shapes, frames, materials and controls per element class."},
    "color": {"device.body": "#0b0e0a", "display.well": {"gradient": ["#0b1d33", "#020305"]}, "device.line": "#3a4a2a", "text.primary": "#eef5d6"},
    "palette.family": {"tool.*.a": "family:acid", "family:acid": ["#e8ff3a", "#ff8a1a", "#38e1ff", "#ff5a1a", "#ff2a4a", "#7dff6a", "#ff4de1", "#ffd23a"]},
    "shape": {"panel": {"corner": "notch", "size": 16, "stroke": 1}, "display": {"corner": "notch", "size": 6, "stroke": 1},
              "control": {"corner": "notch", "size": 6}, "handle.band": {"shape": "diamond"}},
    "frame": {"device": ["brackets", "foot.ticks"], "header": {"shape": "tab.slant", "code": True, "rule": "dots"}},
    "material": {"device.body": {"kind": "dots", "pitch": 8, "alpha": 0.06}},
    "control": {"knob": {"style": "ring", "ticks": 21}, "meter": {"style": "led", "segment": 3, "gap": 1}},
    "viz": {"glow": 11, "curve.width": 2.5},
    "type": {"family.ui": "mono", "readout.size": 24},
}

THEMES_PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>R14 Theme System</title>
<style>
:root {{ color-scheme: dark; --bg:#0a0a0b; --panel:#141416; --text:#e6e6e3; --text2:#a4a5a8; --line:#2e2e33; --code:#050506; }}
* {{ box-sizing:border-box; }}
body {{ margin:0; background:var(--bg); color:var(--text); font:13px/1.5 Inter, 'SF Pro Text', system-ui, sans-serif; }}
main {{ max-width:1260px; margin:0 auto; padding:24px 16px 64px; }}
h1 {{ margin:0; font-size:24px; font-weight:650; }} h1 small {{ font-size:13px; font-weight:400; color:var(--text2); margin-left:8px; }}
h2 {{ font-size:13px; font-weight:650; margin:28px 0 8px; text-transform:uppercase; letter-spacing:.08em; color:var(--text2); }}
p {{ max-width:900px; }} .cap {{ font-size:12px; color:var(--text2); }}
.cols {{ display:grid; grid-template-columns:repeat(auto-fit, minmax(600px, 1fr)); gap:20px; }}
.scroll {{ overflow-x:auto; }} canvas {{ display:block; margin-bottom:12px; }}
pre {{ background:var(--code); border:1px solid var(--line); padding:10px; overflow:auto; font:11px/1.45 'JetBrains Mono', ui-monospace, monospace; }}
ul {{ max-width:900px; padding-left:18px; }} li {{ margin:3px 0; }}
</style></head><body><main>
<h1>Theme system<small>R14 · D59 · same panels, two themes</small></h1>
<p>The same EQ and compressor, drawn by the same code from the same data. Left: the minimal base (take A, Raw). Right: an exploratory "alien workdesk" theme that changes geometry, frames, material, controls, type and every colour — only through a theme file. R17 designs the real extreme themes (3die-style) against this format.</p>
<div class="cols">
<div class="scroll"><h2>Base · Raw</h2><canvas data-draw="eq" data-dir="raw" data-w="600" data-h="330"></canvas><canvas data-draw="comp" data-dir="raw" data-w="600" data-h="330"></canvas></div>
<div class="scroll"><h2>Theme · Workdesk (exploratory)</h2><canvas data-draw="eq" data-dir="workdesk" data-w="600" data-h="330"></canvas><canvas data-draw="comp" data-dir="workdesk" data-w="600" data-h="330"></canvas></div>
</div>
<h2>What changed — the whole theme file</h2>
<pre>{themefile}</pre>
<h2>What did not change</h2>
<ul><li>Layout, sizes, hit targets, ids (MCP tree, D13) and the data path.</li><li>Semantic meaning: selection stays <code>accent</code>, modulation stays the modulation colour, red stays danger/gain reduction.</li><li>D36: no theme adds animation; glow and materials are static.</li></ul>
<p class="cap">Original work (D6). Canvas stills. See docs/research/R14-identity.md §5–§6.</p>
</main>
<script>window.DIRECTIONS = {dirs}; window.DIRECTION = window.DIRECTIONS.raw;</script>
<script>{js}</script>
</body></html>
"""


def themes_page():
    def pack(d):
        x = {k: d[k] for k in ("name", "themes", "tools", "style", "shaperLane", "codes")}
        x["meter"] = METER; x["swatchKeys"] = SWATCH_KEYS
        return x
    dirs = {"raw": pack(DIRECTIONS["raw"]), "workdesk": pack(WORKDESK)}
    page = THEMES_PAGE.format(themefile=html.escape(json.dumps(THEME_FILE, indent=2)), dirs=json.dumps(dirs), js=JS)
    (OUT / "R14-themes.html").write_text(page)
    print("wrote", OUT / "R14-themes.html")


def main():
    # rev 3: the Raw/Signal/Instrument take boards were superseded by the three looks
    # (build_looks.py); pass --takes to regenerate them anyway. The theme board stays.
    import sys
    for i, (key, d) in enumerate(DIRECTIONS.items() if "--takes" in sys.argv else []):
        direction = {k: d[k] for k in ("name", "themes", "tools", "style", "shaperLane", "codes")}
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
    themes_page()


if __name__ == "__main__":
    main()
