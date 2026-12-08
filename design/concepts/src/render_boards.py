#!/usr/bin/env python3
"""Render every research concept board (design/concepts/R*.html) to design/concepts/renders/<name>.png.

Headless Chrome screenshots the window, not the page, so each board is rendered in a tall window and
the uniform background below the content is trimmed (pure-Python PNG crop; standard library only).

    python3 -I design/concepts/src/render_boards.py [name-substring ...]

Headless Chrome hangs after writing the screenshot; each run is killed by an alarm (perl).
"""
import pathlib, struct, subprocess, sys, tempfile, zlib

HERE = pathlib.Path(__file__).resolve().parent
BOARDS = HERE.parent
OUT = BOARDS / "renders"
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
W, H = 1600, 12000


def read_png(path):
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    pos, idat, w = 8, b"", 0
    while pos < len(data):
        ln, typ = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + ln]
        if typ == b"IHDR":
            w, h, depth, ctype = struct.unpack(">IIBB", body[:10])
            assert depth == 8 and ctype in (2, 6), "8-bit RGB/RGBA only"
            bpp = 4 if ctype == 6 else 3
        elif typ == b"IDAT":
            idat += body
        pos += 12 + ln
    raw = zlib.decompress(idat)
    stride = w * bpp
    rows, prev = [], bytearray(stride)
    for y in range(h):
        f = raw[y * (stride + 1)]
        line = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = line[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            if f == 1:
                line[i] = (line[i] + a) & 255
            elif f == 2:
                line[i] = (line[i] + b) & 255
            elif f == 3:
                line[i] = (line[i] + (a + b) // 2) & 255
            elif f == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append(bytes(line))
        prev = line
    return w, bpp, rows


def write_png(path, w, bpp, rows):
    def chunk(t, b):
        return struct.pack(">I", len(b)) + t + b + struct.pack(">I", zlib.crc32(t + b) & 0xFFFFFFFF)
    ihdr = struct.pack(">IIBBBBB", w, len(rows), 8, 6 if bpp == 4 else 2, 0, 0, 0)
    raw = b"".join(b"\x00" + r for r in rows)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def trim(path, margin=24):
    w, bpp, rows = read_png(path)

    def blank(r):  # one colour across the row (within ±6, so background gradients count as blank)
        lo = [min(r[c::bpp]) for c in range(bpp)]
        hi = [max(r[c::bpp]) for c in range(bpp)]
        return all(h - l <= 6 for l, h in zip(lo, hi))

    last = len(rows) - 1
    while last > 0 and blank(rows[last]):
        last -= 1
    write_png(path, w, bpp, rows[:min(len(rows), last + 1 + margin)])
    return last + 1 + margin


def render(html, png):
    with tempfile.TemporaryDirectory() as prof:
        subprocess.run(["perl", "-e", "alarm 60; exec @ARGV", CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars",
                        f"--user-data-dir={prof}", "--force-device-scale-factor=1", "--virtual-time-budget=4000",
                        f"--window-size={W},{H}", f"--screenshot={png}", f"file://{html}"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if not png.exists():
        print("  failed:", html.name)
        return
    h = trim(png)
    print(f"  {png.relative_to(BOARDS.parent.parent)}  {W}x{h}  {png.stat().st_size // 1024} KiB")


def main():
    OUT.mkdir(exist_ok=True)
    want = sys.argv[1:]
    for html in sorted(BOARDS.glob("R*.html")):
        if want and not any(w in html.name for w in want):
            continue
        render(html, OUT / (html.stem + ".png"))


if __name__ == "__main__":
    main()
