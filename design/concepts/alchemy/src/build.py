#!/usr/bin/env python3
"""Build the Alchemy table boards (D99).

src/pages/<name>.html  ->  ../<name>.html  (as.css / as.js inlined, so each board is self-contained)
--render: renders each board to ../renders/<name>.png with headless Chrome (JS on; the app's
browser pane does not run JS for local files). Height is measured first (--dump-dom reads the
height the page writes into <meta name=h>), then the page is shot at 1600 x height.

usage: python3 -I design/concepts/alchemy/src/build.py [--render] [names...]
"""
import os, re, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.dirname(HERE)
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
PAGES = ["altar", "reliquary", "lab", "layout", "sanctuary", "style-vial-slide", "style-cauldron-growth", "3magic-pixel", "3magic-layout"]


def build(name):
    src = open(os.path.join(HERE, "pages", name + ".html"), encoding="utf-8").read()
    css = open(os.path.join(HERE, "al.css"), encoding="utf-8").read()
    js = open(os.path.join(HERE, "al.js"), encoding="utf-8").read() + "\n" + open(os.path.join(HERE, "paint.js"), encoding="utf-8").read() + "\n" + open(os.path.join(HERE, "pixel.js"), encoding="utf-8").read()
    html = src.replace("<!--@css-->", "<style>\n" + css + "</style>").replace("<!--@js-->", "<script>\n" + js + "</script>")
    html = html.replace("<!--@measure-->", "<script>window.addEventListener('load',()=>{const m=document.createElement('meta');m.name='h';m.content=String(Math.ceil(document.documentElement.scrollHeight));document.head.appendChild(m);});</script>")
    path = os.path.join(OUT, name + ".html")
    open(path, "w", encoding="utf-8").write(html)
    return path


def chrome(args, prof):
    cmd = ["perl", "-e", "alarm 60; exec @ARGV", CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars",
           "--user-data-dir=" + prof, "--virtual-time-budget=4000", "--force-device-scale-factor=1"] + args
    return subprocess.run(cmd, capture_output=True, text=True)


def render(name, path):
    prof = tempfile.mkdtemp(prefix="as-chrome-")
    r = chrome(["--window-size=1600,1200", "--dump-dom", "file://" + path], prof)
    m = re.search(r'<meta name="h" content="(\d+)"', r.stdout)
    h = min(int(m.group(1)) if m else 2400, 16000)
    out = os.path.join(OUT, "renders", name + ".png")
    chrome([f"--window-size=1600,{h}", "--screenshot=" + out, "file://" + path], prof)
    print(f"{name}: {h}px -> {os.path.relpath(out, OUT)}")


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    names = args or PAGES
    paths = {n: build(n) for n in names}
    if "--render" in sys.argv:
        for n in names:
            render(n, paths[n])
            sys.stdout.flush()
    else:
        for n in names:
            print("built", os.path.relpath(paths[n], OUT))
