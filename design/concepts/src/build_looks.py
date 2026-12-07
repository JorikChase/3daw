#!/usr/bin/env python3
"""Builds the three R14 looks (rev 3) and renders them to PNG.

    python3 design/concepts/src/build_looks.py            # HTML only
    python3 design/concepts/src/build_looks.py --render   # HTML + PNGs in design/concepts/renders/

Rendering uses headless Chrome (macOS path); it hangs after the screenshot, so each run is killed by an alarm.
"""
import pathlib, subprocess, sys, tempfile

HERE = pathlib.Path(__file__).resolve().parent
OUT = HERE.parent
REN = OUT / "renders"
JS = (HERE / "looks.js").read_text()
W = 1560

LOOKS = {
    "terminal": ("A · TERMINAL", "#000000", "#c6ff00", "Menlo, monospace",
                 "Ultra-dense terminal grid. Black, 1 px hairline boxes with inset titles, a dot grid, 10 px mono everywhere. Monochrome + one acid neon. "
                 "Controls are numeric drag fields [ −18.0 dB ] with a 1 px fill rule; tables instead of knobs. Data as 1 px lines and raw number columns."),
    "field": ("B · FIELD", "#0e0e0f", "#22e3ff", "'Avenir Next', Arial, sans-serif",
              "Airy, big type, borderless. Each tool is a solid neon colour field; data is drawn on it in black as filled terrain. Huge numbers (56–110 px), "
              "fat sliders and pill chips, generous gaps. Floating cards, no outlines anywhere."),
    "console": ("C · CONSOLE", "#03060c", "#ff8a00", "'DIN Alternate', Arial, sans-serif",
                "Framed instrument modules. Heavy chamfered frames with notches, inner rims and screws; per-tool neon (EQ cyan, comp orange, Tune magenta, shaper lime). "
                "LED cell matrices for spectra, waveforms and gain reduction, 7-segment readouts, big glowing dials with lit tick rings, dotted glowing curves."),
}
VIEWS = [("workspace", 940, "Workspace — Live-style topology: top bar, browser, arrangement (linked clips A/B/C, playlists/takes), compact rack summaries, one editor detached as a floating window."),
         ("eq", 700, "EQ — full editor area"), ("comp", 700, "Compressor — full editor area"), ("tune", 700, "Tune — full editor area"), ("shaper", 700, "Shaper — full editor area")]

PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
:root {{ color-scheme: dark; }}
body {{ margin:0; background:{bg}; color:#e8e8e8; font:14px/1.5 {font}; }}
main {{ width:{w}px; margin:0 auto; padding:20px 0 40px; }}
h1 {{ margin:0 0 6px; font-size:28px; color:{acc}; letter-spacing:.04em; }}
p.lead {{ margin:0 0 16px; max-width:1200px; color:#b8b8b8; }}
h2 {{ font-size:13px; letter-spacing:.12em; text-transform:uppercase; color:#8a8a8a; margin:22px 0 8px; font-weight:600; }}
canvas {{ display:block; }}
.note {{ color:#777; font-size:12px; margin-top:24px; }}
</style></head><body><main>
<h1>{title}</h1><p class="lead">{lead}</p>
{body}
<p class="note">R14 rev 3 · D58 base, three distinct looks · same content in each · original drawings (D6) · stills of live data (D36). Render fonts are macOS system stand-ins; shipping fonts must be OFL (see docs/research/R14-identity.md §4).</p>
</main><script>{js}</script></body></html>"""


def build():
    for key, (title, bg, acc, font, lead) in LOOKS.items():
        body = "".join(f'<h2>{cap}</h2><canvas data-look="{key}" data-view="{v}" data-w="{W}" data-h="{h}"></canvas>' for v, h, cap in VIEWS)
        (OUT / f"R14-look-{key}.html").write_text(PAGE.format(title=title, bg=bg, acc=acc, font=font, lead=lead, body=body, w=W, js=JS))
    body = "".join(f'<h2>{LOOKS[k][0]}</h2><canvas data-look="{k}" data-view="workspace" data-w="{W}" data-h="940"></canvas>' for k in LOOKS)
    (OUT / "R14-looks-compare.html").write_text(PAGE.format(title="R14 · three looks, same workspace", bg="#111", acc="#fff", font="Arial, sans-serif",
                                                            lead="The same Live-style workspace drawn in the three looks: Terminal, Field, Console.", body=body, w=W, js=JS))
    print("built boards")


CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"


def shot(html, png, height):
    with tempfile.TemporaryDirectory() as prof:
        subprocess.run(["perl", "-e", "alarm 45; exec @ARGV", CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars", f"--user-data-dir={prof}",
                        "--force-device-scale-factor=1", "--virtual-time-budget=3000", f"--window-size={W + 40},{height}", f"--screenshot={png}", f"file://{html}"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(png, png.exists() and png.stat().st_size)


def render():
    REN.mkdir(exist_ok=True)
    full = 140 + sum(h + 50 for _, h, _ in VIEWS)
    for key in LOOKS:
        shot(OUT / f"R14-look-{key}.html", REN / f"R14-look-{key}.png", full)
    shot(OUT / "R14-looks-compare.html", REN / "R14-looks-compare.png", 140 + 3 * 990)


if __name__ == "__main__":
    build()
    if "--render" in sys.argv:
        render()
