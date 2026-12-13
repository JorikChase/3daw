#!/usr/bin/env python3
"""R28b floating-glass prototype screenshots over MCP (docs/research/R28b-liquid-aero.md).

Launch a 3DAW with the prototype switched on, then run this to build a busy demo arrangement and
save `ui_screenshot` PNGs (raw, the caller converts them):

    TDAW_AERO_GLASS=all HOME=<scratch> zig-out/bin/3daw --offscreen --no-audio --no-plugin-scan --port 7497
    python3 -I scripts/aero_glass_shots.py --port 7497 --out <dir> --name all

    TDAW_AERO_GLASS=frost TDAW_AERO_GLASS_FOLLOW=1 ... (same launch)
    python3 -I scripts/aero_glass_shots.py --port 7497 --out <dir> --name frost --at 760,330
    python3 -I scripts/aero_glass_shots.py --port 7497 --out <dir> --name move --path 12 --no-song

`--at x,y` puts a FOLLOW pane at that point (ui_hover); `--path N` saves N frames of the pane gliding
across the clips on an eased arc (a frame strip / GIF source). Standard library only.
"""
import argparse, base64, math, os, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp, synth, write_wav, Q  # noqa: E402


def song(m):
    tmp = tempfile.mkdtemp(prefix="3daw-aero-")
    names = [("Kick", "kick", 0xFF8A00), ("Bass", "bass", 0x00E5FF), ("Vox", "vox", 0xFF2BD6), ("Pad", "pad", 0x8F6BFF),
             ("Hats", "hats", 0xB6FF00), ("Vox 2", "vox", 0xFFD400), ("Bass 2", "bass", 0x2F7BFF), ("Perc", "hats", 0xFF4F4F)]
    medias = {}
    for nm, kind, col in names:
        if kind not in medias:
            p = os.path.join(tmp, kind + ".wav")
            write_wav(p, synth(kind, seconds=4.0))
            medias[kind] = m.call("media_import", path=p)["media"]
        tid = m.call("track_add", name=nm, color=col)["created"]
        for s in range(0, 32, 2):
            if (s * 7 + len(nm)) % 5 == 0:
                continue  # gaps, so the backdrop is busy and uneven
            m.call("clip_add", track=tid, media=medias[kind], start=s * 4 * Q, length=2 * 4 * Q, name=f"{kind} {s // 2 + 1}")


def save(m, path):
    img = m.call("ui_screenshot")
    with open(path, "wb") as f:
        f.write(base64.b64decode(img["data"]))
    print(" ", path)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7497)
    ap.add_argument("--out", required=True)
    ap.add_argument("--name", required=True)
    ap.add_argument("--at", default="")
    ap.add_argument("--path", type=int, default=0)
    ap.add_argument("--no-song", action="store_true")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    m = Mcp(a.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "aero-glass-shots", "version": "0"}})
    if not a.no_song:
        song(m)
        time.sleep(0.8)
    if a.at:
        x, y = (float(v) for v in a.at.split(","))
        m.call("ui_hover", x=x, y=y)
        time.sleep(0.5)
    if a.path:
        win = m.call("ui_get_tree")["window"]
        w, h = win["w"], win["h"]
        for i in range(a.path):
            t = i / max(a.path - 1, 1)
            e = 0.5 - 0.5 * math.cos(math.pi * t)  # eased
            x = w * (0.32 + 0.42 * e)
            y = h * (0.36 + 0.10 * math.sin(math.pi * e))
            m.call("ui_hover", x=x, y=y)
            time.sleep(0.25)
            save(m, os.path.join(a.out, f"{a.name}-{i:02d}.png"))
        return
    save(m, os.path.join(a.out, f"{a.name}.png"))


if __name__ == "__main__":
    main()
