#!/usr/bin/env python3
"""Builds the R17 experimental "3die" theme boards: design/concepts/R17-*.html.

Self-contained pages (no external assets); r17.js is inlined. Run:
    python3 design/concepts/src/build_r17.py
"""
import pathlib, html

HERE = pathlib.Path(__file__).resolve().parent
OUT = HERE.parent
JS = (HERE / "r17.js").read_text()
PALS = [("lemon", "Lemon Signal"), ("specimen", "Specimen"), ("amber", "Amber Record"), ("phosphor", "Washed Phosphor"), ("monofield", "Mono Field"), ("paper", "Paper Data")]

HEAD = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
:root {{ color-scheme: dark; --bg:#050505; --panel:#0b0b0a; --ink:#f2ee3a; --text:#f4f1e6; --dim:#77756a; --line:#2a2a22; }}
* {{ box-sizing:border-box; }}
body {{ margin:0; background:var(--bg); color:var(--text); font:13px/1.55 'Space Grotesk', Inter, system-ui, sans-serif; }}
main {{ max-width:1320px; margin:0 auto; padding:20px 16px 80px; }}
a {{ color:var(--ink); }}
header {{ display:flex; flex-wrap:wrap; gap:12px 20px; align-items:baseline; border-bottom:1px solid var(--line); padding-bottom:12px; }}
h1 {{ margin:0; font:700 22px/1.2 'Space Mono','JetBrains Mono',ui-monospace,monospace; letter-spacing:.08em; text-transform:uppercase; color:var(--ink); }}
h1 small {{ font:400 11px 'Space Mono',ui-monospace,monospace; letter-spacing:.1em; color:var(--dim); margin-left:10px; }}
h2 {{ font:700 11px 'Space Mono',ui-monospace,monospace; letter-spacing:.18em; text-transform:uppercase; color:var(--ink); margin:34px 0 8px; }}
h2::before {{ content:"> "; color:var(--dim); }}
h4 {{ font:600 11px 'Space Mono',ui-monospace,monospace; letter-spacing:.1em; text-transform:uppercase; margin:10px 0 6px; color:var(--text); }}
p, li {{ max-width:900px; }} .cap {{ color:var(--dim); font-size:12px; }}
nav.pals {{ margin-left:auto; display:flex; flex-wrap:wrap; gap:4px; }}
nav.pals button {{ font:600 10px 'Space Mono',ui-monospace,monospace; letter-spacing:.08em; text-transform:uppercase; padding:5px 8px; background:transparent; color:var(--text); border:1px solid var(--line); cursor:pointer; }}
nav.pals button:hover {{ border-color:var(--ink); }}
nav.pals button[aria-pressed="true"] {{ background:var(--ink); color:var(--bg); border-color:var(--ink); }}
.scroll {{ overflow-x:auto; padding-bottom:6px; }} canvas {{ display:block; }}
.grid {{ display:grid; grid-template-columns:repeat(auto-fill, minmax(380px, 1fr)); gap:14px; }}
.tile {{ border:1px solid var(--line); padding:8px; }} .tile h4 {{ margin-top:0; }}
.swrow {{ display:flex; flex-wrap:wrap; gap:6px; margin-bottom:4px; }}
.sw {{ display:flex; align-items:center; gap:6px; border:1px solid var(--line); padding:4px 6px; min-width:132px; }}
.sw i {{ width:20px; height:20px; border:1px solid rgba(128,128,128,.35); flex:none; }}
.sw b {{ font:600 10px 'Space Mono',ui-monospace,monospace; }} .sw code {{ font:10px 'Space Mono',ui-monospace,monospace; color:var(--dim); margin-left:auto; }}
table {{ border-collapse:collapse; width:100%; font-size:12px; }} th, td {{ text-align:left; border-bottom:1px solid var(--line); padding:6px 8px; vertical-align:top; }}
th {{ font:600 10px 'Space Mono',ui-monospace,monospace; letter-spacing:.1em; text-transform:uppercase; color:var(--dim); }}
.spec {{ font-size:22px; line-height:1.2; color:var(--ink); }}
.cards {{ display:grid; grid-template-columns:repeat(auto-fill, minmax(300px,1fr)); gap:12px; }}
.card {{ border:1px solid var(--line); padding:12px; }} .card b {{ color:var(--ink); }}
.note {{ font-size:12px; color:var(--dim); border-left:2px solid var(--ink); padding-left:10px; margin-top:28px; max-width:980px; }}
</style></head><body><main>
<header><h1>{h1}<small>{sub}</small></h1>
<nav class="pals" aria-label="Palette">{palbtns}</nav></header>
"""
FOOT = """<p class="note">R17 concept board, experimental theme for 3DAW (D59). The minimal D58 base stays the default. Original drawings: palettes, the 3DAW Dot face, icons, logos and motifs are made in this repo; references (3die.fr, The Age of Data, Blade Runner 2049 screen graphics, Ryoji Ikeda, iori.me) are described and linked in docs/research/R17-3die-theme.md, never copied. Canvas stills (D36). Fonts named here fall back to system fonts unless installed.</p>
</main><script>{js}</script></body></html>"""


def page(name, title, h1, sub, body, pals=True):
    btns = "".join(f'<button data-pal="{k}" aria-pressed="{str(i == 0).lower()}">{html.escape(n)}</button>' for i, (k, n) in enumerate(PALS)) if pals else ""
    (OUT / f"R17-{name}.html").write_text(HEAD.format(title=title, h1=h1, sub=sub, palbtns=btns) + body + FOOT.format(js=JS))
    print("wrote", OUT / f"R17-{name}.html")


FONTS = [
    ("Space Mono", "OFL 1.1", "UI labels, values (mono)", "Retro-futurist geometric mono; pairs with Space Grotesk", "'Space Mono'"),
    ("Space Grotesk", "OFL 1.1", "Words, names, ⌘K results", "Techy grotesk cut from Space Mono", "'Space Grotesk'"),
    ("Doto", "OFL 1.1", "Dot-matrix readouts (alt. to 3DAW Dot)", "Variable dot roundness (ROND) and weight", "'Doto'"),
    ("Varela Round", "OFL 1.1, RFN", "Rounded lowercase display (3die nav feel)", "Rounded geometric; ship unmodified (Reserved Font Name)", "'Varela Round'"),
    ("Nunito", "OFL 1.1", "Rounded display, variable", "Rounded terminals, wght 200–1000; no RFN, can be subset", "'Nunito'"),
    ("Unbounded", "OFL 1.1", "Wide display, wordmark", "Wide rounded-square display, wght 200–900", "'Unbounded'"),
    ("Martian Mono", "OFL 1.1", "Wide data mono for meters/columns", "wdth 75–112.5 axis, squarish", "'Martian Mono'"),
    ("Departure Mono", "MIT", "Pixel mono for status lines", "Lo-fi pixel grid (11 px multiples)", "'Departure Mono'"),
    ("Sixtyfour / Workbench", "OFL 1.1", "CRT text with BLED + SCAN axes", "Built-in scanline/bleed axes; renderer must support variable axes", "'Sixtyfour'"),
    ("Handjet", "OFL 1.1", "LED/segment readouts", "Element grid + shape axes", "'Handjet'"),
    ("JetBrains Mono", "OFL 1.1", "Fallback mono (already the base value font)", "Base theme face (R14)", "'JetBrains Mono'"),
    ("Archivo (wdth 125)", "OFL 1.1", "Wide technical headers", "Free stand-in for proprietary wide grotesks", "'Archivo'"),
]

PAIRINGS = [
    ("A · Signal mono", "Space Mono (labels, values) + Space Grotesk (words) + 3DAW Dot (readouts)", "Closest to 3die's yellow pixel type; one family voice; all OFL."),
    ("B · Rounded + data", "Nunito or Varela Round (big lowercase nav/titles) + Martian Mono (data)", "The 3die landing-page voice: giant rounded lowercase against tiny data."),
    ("C · Terminal", "Departure Mono (status/HUD) + Doto (readouts) + JetBrains Mono (values)", "Phosphor/CRT and Ikeda-like data columns."),
    ("D · Wide tech", "Unbounded or Archivo Expanded (headers, wordmark) + Space Mono", "Spaceship-console headers; no proprietary extended faces needed."),
]


def elements():
    sw = "".join(f'<div data-swatches="{k}"></div>' for k, _ in PALS)
    ftab = "".join(f"<tr><td><span class='spec' style=\"font-family:{css},var(--ff,monospace)\">{html.escape(n)} Aa 0.9 dB</span></td><td>{html.escape(l)}</td><td>{html.escape(r)}</td><td>{html.escape(c)}</td></tr>" for n, l, r, c, css in FONTS)
    pairs = "".join(f"<div class='card'><b>{html.escape(a)}</b><p>{html.escape(b)}</p><p class='cap'>{html.escape(c)}</p></div>" for a, b, c in PAIRINGS)
    body = f"""
<h2>Palettes (proposals, yellow-led first)</h2>
<p>Six palettes, each a complete theme colour set (bg, panel, well, line, ink, text, dim, hot, cool, six accents). The yellow is <i>eyeballed</i> from 3die.fr on screen (≈ #f2ee3a), not sampled from files; Jorik should supply the exact brand yellow. Every board on this page re-renders in the palette chosen above.</p>
{sw}
<h2>Type pairings</h2>
<div class="cards">{pairs}</div>
<h2>Font candidates (licences verified, bundle-safe in an AGPL app)</h2>
<div class="scroll"><table><tr><th>font</th><th>licence</th><th>role</th><th>notes</th></tr>{ftab}</table></div>
<p class="cap">OFL fonts ship with their OFL.txt and stay under OFL (not relicensed to AGPL). RFN fonts (Varela Round, Comfortaa, Quicksand, IBM Plex, Orbitron, Share Tech Mono, Monaspace) must ship unmodified — no subsetting or instancing without renaming. Not bundleable: Monument Extended, Eurostile (proprietary).</p>
<h2>3DAW Dot — an original 5×7 dot face</h2>
<div class="scroll"><canvas data-draw="typedots" data-w="1100" data-h="140"></canvas></div>
<p class="cap">Drawn from bitmaps in this repo, so it is ours and needs no font file: square for labels, round for big readouts, LED with lit off-dots for transport, a static glitch variant, and giant outlined dots as a backdrop watermark (the 3die info-page move).</p>
<h2>Logo / wordmark ideas for 3DAW (original)</h2>
<div class="scroll"><canvas data-draw="logos" data-w="1100" data-h="140"></canvas></div>
<h2>Iconography — 7×7 pixel set</h2>
<div class="scroll"><canvas data-draw="icons" data-w="900" data-h="140"></canvas></div>
<h2>Frames and shapes</h2>
<div class="scroll"><canvas data-draw="shapes" data-w="1100" data-h="140"></canvas></div>
<h2>Textures and materials (procedural)</h2>
<div class="scroll"><canvas data-draw="textures" data-w="1100" data-h="140"></canvas></div>
<h2>Cursors, selection, focus, presence</h2>
<div class="scroll"><canvas data-draw="cursors" data-w="1100" data-h="110"></canvas></div>
<h2>Grid</h2>
<p>One source unit: the dot cell. UI unit = 4 px; dot-type cell = 1.6 / 2.2 / 4 px steps; panel gutters 8; frames chamfer in multiples of 4 (6, 10, 12, 16); every module height a multiple of 24 (rack 168 ≈ base 172). A Grünberger-style "source-related grid": shapes, type and icons come from the same cell, so the theme can rescale it as one number.</p>
"""
    page("elements", "R17 Elements", "3die theme · elements", "R17 / palettes · type · marks · icons · frames · textures", body)


VIZTILES = [("spectrumDots", "Spectrum as dot columns + glowing EQ sum", "LED dot matrix; top cells hot. Reads at a glance, cheap as rect/arc instances."),
            ("spectrumBinary", "Spectrum as binary cells", "Age-of-Data tile language: energy = cell density."),
            ("spectrumRaw", "Raw spectrum + data column", "Ikeda move: 1 px white bins, numeric Hz/dB column, one hot row."),
            ("spectrumLines", "Spectrum history as stacked lines", "Waterfall as occluding ridge lines; newest in ink."),
            ("waveDots", "Waveform in dots", "Peak dots in ink, body at 45 %; matches 3DAW Dot."),
            ("waveBars", "Waveform as RMS-in-peak bars", "Peak ghost + RMS ink, playhead in hot."),
            ("waveFalse", "False-colour waveform", "Colour from a procedural field, inverted-photo feel (3die info page)."),
            ("pitchTrail", "Pitch as particle trail", "Detected pitch = scattered hot dots, corrected = solid line, notes as outlined capsules with dot names."),
            ("meterCells", "Meters as cell stacks", "LED segments, GR hangs from the top in hot."),
            ("barcodeMeter", "Meters as barcodes", "Ikeda: 0.5 dB steps as 1 px bars, peak as a single hot line."),
            ("lfoOrbit", "LFO / shaper as an orbit", "One cycle drawn in polar form with a 16-step dial; the playhead is a radial hand."),
            ("grOrb", "Gain reduction as an orb", "Radial history of GR around a dot readout."),
            ("specimenGraph", "Routing as a specimen map", "iori.me move: glowing nodes with outlined mono tags (> VOX +3), scale bar.")]


def dataviz():
    tiles = "".join(f"<div class='tile'><h4>{html.escape(t)}</h4><canvas data-draw='viz' data-viz='{k}' data-w='380' data-h='200'></canvas><p class='cap'>{html.escape(c)}</p></div>" for k, t, c in VIZTILES)
    page("dataviz", "R17 Data Viz", "3die theme · data", "R17 / spectra · waveforms · pitch · meters · LFO", f"<h2>Data-viz motifs</h2><div class='grid'>{tiles}</div>")


def panels():
    body = """
<h2>Whole screen — the workdesk</h2>
<div class="scroll"><canvas data-draw="workdesk" data-w="1290" data-h="830"></canvas></div>
<p class="cap">Live-style topology (D60 baseline): top bar, browser with specimen-map routing, arrangement, mixer, device rack (EQ, compressor, Tune, shaper). Giant outlined dot letters sit behind as a watermark.</p>
<h2>Top bar</h2><div class="scroll"><canvas data-draw="panel" data-panel="top" data-w="1290" data-h="50"></canvas></div>
<h2>Arrangement</h2><div class="scroll"><canvas data-draw="panel" data-panel="arrange" data-w="1000" data-h="340"></canvas></div>
<div class="grid">
<div class="tile"><h4>Mixer</h4><canvas data-draw="panel" data-panel="mixer" data-w="380" data-h="360"></canvas></div>
<div class="tile"><h4>EQ</h4><canvas data-draw="panel" data-panel="eq" data-w="380" data-h="360"></canvas></div>
<div class="tile"><h4>Compressor</h4><canvas data-draw="panel" data-panel="comp" data-w="380" data-h="360"></canvas></div>
<div class="tile"><h4>Tune</h4><canvas data-draw="panel" data-panel="tune" data-w="380" data-h="360"></canvas></div>
<div class="tile"><h4>Shaper</h4><canvas data-draw="panel" data-panel="shaper" data-w="380" data-h="360"></canvas></div>
</div>
<h2>Device rack</h2><div class="scroll"><canvas data-draw="panel" data-panel="rack" data-w="1290" data-h="300"></canvas></div>
<h2>⌘K palette + orb launcher</h2><div class="scroll"><canvas data-draw="panel" data-panel="cmdk" data-w="760" data-h="260"></canvas></div>
<p class="cap">⌘K (D50) in the theme: notch frame, brackets, inverted selection block, prefixes in mono. Right: an orb launcher (hold, drag toward a tool), a radial alternative for picking devices, after 3die's audio-tools page.</p>
"""
    page("panels", "R17 Panels", "3die theme · panels", "R17 / workdesk · top bar · arrangement · mixer · rack · EQ · comp · Tune · shaper · ⌘K", body)


def index():
    body = """
<h2>Boards</h2>
<div class="cards">
<div class="card"><b><a href="R17-panels.html">R17-panels</a></b><p>Whole screen and every panel in the theme: workdesk, top bar, arrangement, mixer, rack, EQ, compressor, Tune, shaper, ⌘K + orb launcher.</p></div>
<div class="card"><b><a href="R17-elements.html">R17-elements</a></b><p>Six palettes, type pairings, font licences, the 3DAW Dot face, logo ideas, pixel icons, frames, textures, cursors, grid.</p></div>
<div class="card"><b><a href="R17-dataviz.html">R17-dataviz</a></b><p>Thirteen ways to draw spectra, waveforms, pitch, meters, LFOs and routing the R17 way.</p></div>
</div>
<h2>The strongest ideas</h2>
<ol>
<li><b>Yellow dot type on black.</b> An original 5×7 dot face (3DAW Dot) in the 3die yellow for every readout, with giant outlined dot words as the backdrop watermark.</li>
<li><b>Specimen-map HUD.</b> Tracks, routing and browser items as outlined mono tags (<code>&gt; VOX +3</code>) with a status line of live counters and a scale bar instead of a ruler label — the iori.me microscope language applied to a DAW.</li>
<li><b>Data drawn raw.</b> Spectra as dot columns, binary cells or 1 px bins with a numeric column; meters as LED cells or barcodes; detected pitch as a particle scatter under the corrected line (Ikeda + The Age of Data).</li>
<li><b>Orb launcher.</b> A radial hold-and-drag device picker next to ⌘K, after 3die's audio-tools page.</li>
<li><b>Tiered fidelity.</b> BR2049's three technology tiers mapped to roles: transport and master in pure Mono Field, devices in Lemon, archives/browser in Washed Phosphor — one theme, three tints by area.</li>
</ol>
<h2>References (described, never copied)</h2>
<ul>
<li><a href="https://3die.fr/">3die.fr</a> — landing (3D chrome sphere + yellow rounded lowercase nav), info page (yellow pixel type over false-colour photo, CRT set), start (GPU particle flock around a four-point star), audio tools (orb + radial menu).</li>
<li><a href="https://www.theageofdata.net/">The Age of Data</a> — Christoph Grünberger (ed., design), Niggli 2021: binary tile spreads, all-caps mono web.</li>
<li><a href="https://territorystudio.com/project/blade-runner-2049/">Territory Studio — Blade Runner 2049</a> screen graphics: tiers, analog texture, washed monochromes.</li>
<li><a href="https://www.ryojiikeda.com/project/datamatics/">Ryoji Ikeda — datamatics</a>: black/white pure data with sparse accents.</li>
<li><a href="https://iori.me/">iori.me</a> — specimen-map node web with outlined tags and scale bar.</li>
</ul>
<p>Full study, sources and the mapping onto the R14 theme format: <code>docs/research/R17-3die-theme.md</code>.</p>
<h2>Palette preview</h2>
<div class="scroll"><canvas data-draw="panel" data-panel="rack" data-w="1290" data-h="300"></canvas></div>
"""
    page("index", "R17 3die Theme", "3die theme", "R17 · experimental theme research · index", body)


if __name__ == "__main__":
    elements(); dataviz(); panels(); index()
