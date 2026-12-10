#!/usr/bin/env python3
"""Radial context-menu screenshots over MCP (docs/ux/radial/).

Drives a running 3DAW (`HOME=<scratch> zig-out/bin/3daw --no-audio --no-plugin-scan`; the MCP
port is printed in its log), builds a small project, then right-clicks a clip and a track
header, opens the colour sub-level and Customize > Look (a second-level sub-level, at the
header and mid-window), and saves
`ui_screenshot` PNGs as OUT/<prefix>-<name>.png:

    python3 -I scripts/radial_shots.py --port 7494 --prefix after

Standard library only; reuses the helpers of scripts/theme_shots.py.
"""
import argparse, os, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp, write_wav, synth, Q  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7494)
    ap.add_argument("--out", default="docs/ux/radial")
    ap.add_argument("--prefix", default="after")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    m = Mcp(a.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "radial-shots", "version": "0"}})
    try:
        m.call("ui_menu_style", style="radial")
    except RuntimeError:
        pass  # radial is the default (D89)

    tmp = tempfile.mkdtemp(prefix="3daw-radial-")
    tracks = []
    for nm, kind, col in (("Drums", "drums", 0xFF5A4F), ("Bass", "bass", 0x4C9BFF), ("Pad", "pad", 0x9B7BFF)):
        p = os.path.join(tmp, kind + ".wav")
        write_wav(p, synth(kind, seconds=4.0))
        media = m.call("media_import", path=p)["media"]
        tid = m.call("track_add", name=nm, color=col)["created"]
        clip = m.call("clip_add", track=tid, media=media, start=0, length=8 * Q, name=kind)["created"]
        tracks.append((tid, clip))
    time.sleep(0.5)

    def shot(name):
        time.sleep(0.4)
        m.shot(os.path.join(a.out, f"{a.prefix}-{name}.png"))

    def item(name):
        for n in m.call("ui_get_tree")["nodes"]:
            if n["id"].startswith("ctx_menu.item.") and n.get("name", "").startswith(name):
                return n["id"]
        raise RuntimeError("no menu item " + name)

    def escape():
        for _ in range(4):
            m.call("ui_key", key="escape")

    tree = m.call("ui_get_tree")["nodes"]
    ids = {n["id"]: n for n in tree}
    tid, clip = tracks[1]
    clip_id = next(i for i in ids if i.endswith(f".clip.{clip}") or i == f"arrangement.clip.{clip}")
    header = next(i for i in ids if i == f"arrangement.track.{tid}.header")

    # clip menu, then its Colour sub-level
    m.call("ui_right_click", id=clip_id)
    shot("clip")
    m.call("ui_click", id=item("Colour"))
    shot("clip-colour")
    escape()

    # track header menu, its Track colour sub-level, then Customize > Look
    m.call("ui_right_click", id=header)
    shot("header")
    m.call("ui_click", id=item("Track colour"))
    shot("header-colour")
    escape()
    m.call("ui_right_click", id=header)
    m.call("ui_click", id=item("Customize"))
    m.call("ui_click", id=item("Look"))
    shot("header-customize-look")
    escape()

    # mid-window (empty arrangement): Customize > Look away from every edge
    m.call("ui_right_click", x=900, y=450)
    m.call("ui_click", id=item("Customize"))
    m.call("ui_click", id=item("Look"))
    shot("lane-customize-look")
    escape()


if __name__ == "__main__":
    main()
