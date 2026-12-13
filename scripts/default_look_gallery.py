#!/usr/bin/env python3
"""D169 palette gallery: the same real screens of the default look, once per palette direction.

Launches its own 3DAW (`--offscreen --no-audio --no-plugin-scan`, scratch HOME: the window renders
but never comes to the front), builds a small song (four audio tracks with clips, a volume
automation lane, a MIDI track, a device chain), and for the current look and each palette patch in
docs/showcase/default-look/palettes/*.json (applied with `ui_theme_patch`, so nothing on disk
changes) saves:

    1-arrangement  2-mixer  3-device  4-report  5-render  6-menu-list  7-menu-radial

as docs/showcase/default-look/<n>-<palette>/<screen>.png (1440 × 900, re-encoded with sips), plus
2× crops of the device area, the report form, the render dialog and the list menu (<screen>b-*-zoom.png).

    zig build -Doptimize=ReleaseFast && python3 -I scripts/default_look_gallery.py [--bin zig-out/bin/3daw]
"""
import argparse, glob, json, os, shutil, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import launch, Q  # noqa: E402
from theme_shots import Mcp, write_wav, synth  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(REPO, "docs", "showcase", "default-look")
PAL = os.path.join(OUT, "palettes")


def shot(m, path, crop=None):
    """crop: (x, y, w, h) in window pt, kept at 2x; else the whole window at 1x."""
    import base64
    raw = base64.b64decode(m.call("ui_screenshot")["data"])
    open(path, "wb").write(raw)
    if crop:
        x, y, w, h = [int(round(v * 2)) for v in crop]
        subprocess.run(["/usr/bin/sips", "-c", str(h), str(w), "--cropOffset", str(y), str(x), path, "--out", path], capture_output=True)
        subprocess.run(["/usr/bin/sips", "-s", "format", "png", path, "--out", path], capture_output=True)
    else:
        subprocess.run(["/usr/bin/sips", "-s", "format", "png", "-Z", "1440", path, "--out", path], capture_output=True)
    print(f"  {os.path.relpath(path, REPO)}  {os.path.getsize(path) // 1024} KiB")


def tree(m):
    return {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}


def escape(m, n=4):
    for _ in range(n):
        m.call("ui_key", key="escape")
        time.sleep(0.05)


def song(m, scratch):
    m.call("workspace_switch", name="arrange_session")
    media = {}
    for k in ("drums", "bass", "pad", "vox"):
        p = os.path.join(scratch, k + ".wav")
        write_wav(p, synth(k if k != "vox" else "pad", seconds=4.0))
        media[k] = m.call("media_import", path=p)["media"]
    ids = {}
    for nm, k, col in (("Drums", "drums", 0xFF6B6B), ("Bass", "bass", 0x4C9BFF), ("Pad", "pad", 0xB072FF), ("Vox", "vox", 0x3DD9A5)):
        tid = m.call("track_add", name=nm, color=col)["created"]
        ids[nm] = tid
        for s0, ln in ((0, 8), (8, 4), (16, 8)):
            m.call("clip_add", track=tid, media=media[k], start=s0 * Q, length=ln * Q, name=f"{k} {s0 // 8 + 1}")
    keys = m.call("track_add", name="Keys", kind="midi", color=0xFFD23F)["created"]
    mc = m.call("midi_clip_add", track=keys, start=0, length=16 * Q)["created"]
    m.call("notes_add", clip=mc, notes=[{"tick": k * Q, "length": Q // 2, "key": 48 + (k * 5) % 12} for k in range(16)])
    lane = m.call("auto_lane_add", track=ids["Bass"], addr={"owner": ids["Bass"], "param": 0})["created"]
    m.call("auto_points_add", lane=lane, points=[{"tick": 0, "value": 0.35}, {"tick": 4 * Q, "value": 0.8}, {"tick": 10 * Q, "value": 0.55}, {"tick": 16 * Q, "value": 0.95}, {"tick": 22 * Q, "value": 0.4}])
    for k in ("eq", "compressor", "saturator", "reverb"):
        m.call("device_add", track=ids["Vox"], kind=k)
    ret = m.call("track_add", name="Verb")["created"]
    m.call("track_set_role", track=ret, role="ret")
    m.call("device_add", track=ret, kind="reverb")
    time.sleep(0.5)
    # show the Bass automation lane (the header's A key)
    t = tree(m)
    a = [n for k, n in t.items() if k.startswith(f"arrangement.track.{ids['Bass']}.") and ("auto" in k.lower() or (n.get("name") or "").lower().startswith("auto"))]
    print("  automation keys:", [n["id"] for n in a])
    if a:
        m.call("ui_click", id=a[0]["id"])
        time.sleep(0.3)
    return ids


def select_header(m, tid):
    n = tree(m).get(f"arrangement.track.{tid}.header")
    if n:
        x, y, w, h = n["bounds"]
        m.call("ui_click", x=x + min(54, w / 4), y=y + 10)


def lane_point(m, tid):
    lb = tree(m)[f"arrangement.track.{tid}"]["bounds"]
    return 0.42 * 1440, lb[1] + lb[3] * 0.5


def capture(m, ids, d, audit=False):
    os.makedirs(d, exist_ok=True)
    # 1 arrangement (Vox selected: its device chain below)
    escape(m)
    select_header(m, ids["Vox"])
    time.sleep(0.3)
    shot(m, os.path.join(d, "1-arrangement.png"))
    # 2 mixer
    m.call("area_set", area="devices", editor="mixer")
    time.sleep(0.3)
    shot(m, os.path.join(d, "2-mixer.png"))
    m.call("area_set", area="mixer", editor="device_chain")
    # 3 a device (the Vox chain; the EQ editor is the chain's first device)
    select_header(m, ids["Vox"])
    time.sleep(0.3)
    ar = [n for n in tree(m).values() if n.get("role") == "area" and (n.get("value") or {}).get("editor") == "device_chain"]
    print("  device area:", [(n["id"], n["bounds"]) for n in ar])
    if ar:
        x0, y0, w0, h0 = ar[0]["bounds"]
        shot(m, os.path.join(d, "3-device.png"), (x0, y0, min(w0, 900), h0))
    else:
        shot(m, os.path.join(d, "3-device.png"))
    # 4 Report an issue (from the empty lane's list menu)
    m.call("ui_menu_style", style="list")
    x, y = lane_point(m, ids["Pad"])
    m.call("ui_right_click", x=x, y=y)
    items = [n for n in tree(m).values() if n["id"].startswith("ctx_menu.item.") and n["id"].count(".") == 2]
    rep = [n for n in items if n.get("name", "").startswith("Report")]
    if rep:
        m.call("ui_click", id=rep[-1]["id"])
        m.call("ui_type", text="Clip fades jump when I zoom")
        time.sleep(0.3)
        shot(m, os.path.join(d, "4-report.png"))
        if audit:
            b = tree(m)["report"]["bounds"]
            shot(m, os.path.join(d, "4b-report-zoom.png"), (b[0] - 8, b[1] - 8, b[2] + 16, b[3] + 16))
        c = tree(m).get("report.cancel")
        if c:
            m.call("ui_click", id="report.cancel")
    escape(m)
    # 5 Render dialog
    m.call("ui_key", key="r", cmd=True, shift=True)
    time.sleep(0.4)
    shot(m, os.path.join(d, "5-render.png"))
    if audit:
        dl = [n for n in tree(m).values() if n["id"].startswith("dialog.render") and n["id"].count(".") == 1]
        if dl:
            b = dl[0]["bounds"]
            shot(m, os.path.join(d, "5b-render-zoom.png"), (b[0] - 6, b[1] - 6, min(b[2] + 12, 1440 - b[0]), min(b[3] + 12, 900 - b[1])))
    escape(m)
    # 6 list menu, one level open (Colour), on a clip
    clip = [n for n in tree(m).values() if n.get("role") == "clip" and n.get("name", "").startswith("pad")]
    if clip:
        cx, cy, cw, ch = clip[0]["bounds"]
        px, py = cx + cw * 0.5, cy + ch * 0.6
    else:
        px, py = x, y
    m.call("ui_right_click", x=px, y=py)
    it = [n for n in tree(m).values() if n["id"].startswith("ctx_menu.item.") and n.get("name", "").startswith("Colo")]
    if it:
        b = it[0]["bounds"]
        m.call("ui_hover", x=b[0] + b[2] / 2, y=b[1] + b[3] / 2)
    time.sleep(0.2)
    shot(m, os.path.join(d, "6-menu-list.png"))
    if audit:
        nodes = [n["bounds"] for n in tree(m).values() if n["id"].startswith("ctx_menu.item.")]
        if nodes:
            x0, y0 = min(b[0] for b in nodes) - 8, min(b[1] for b in nodes) - 8
            x1, y1 = max(b[0] + b[2] for b in nodes) + 8, max(b[1] + b[3] for b in nodes) + 8
            shot(m, os.path.join(d, "6b-menu-zoom.png"), (x0, y0, x1 - x0, y1 - y0))
    escape(m)
    # 7 radial, Colour open (D170 layout)
    m.call("ui_menu_style", style="radial")
    m.call("ui_right_click", x=px, y=py)
    it = [n for n in tree(m).values() if n["id"].startswith("ctx_menu.item.") and n.get("name", "").startswith("Colo")]
    if it:
        b = it[0]["bounds"]
        m.call("ui_hover", x=b[0] + b[2] / 2, y=b[1] + b[3] / 2)
    time.sleep(0.2)
    shot(m, os.path.join(d, "7-menu-radial.png"))
    mv = tree(m).get("ctx_menu", {}).get("value") or {}
    if audit and mv.get("cx") is not None:
        cx, cy = mv["cx"], mv["cy"]
        x0, y0 = max(0, cx - 220), max(0, cy - 230)
        shot(m, os.path.join(d, "7b-radial-zoom.png"), (x0, y0, min(560, 1440 - x0), min(460, 900 - y0)))
    escape(m)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--only", default="", help="comma list of palette numbers (0 = current)")
    a = ap.parse_args()
    import tempfile
    scratch = tempfile.mkdtemp(prefix="3daw-gallery-")
    home = os.path.join(scratch, "home")
    proc, port, _ = launch(a.bin, home, args=("--offscreen", "--size", "1440x900"))
    try:
        m = Mcp(port)
        m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "default-look-gallery", "version": "0"}})
        ids = song(m, scratch)
        pals = [("0", "current", "{}")]
        for p in sorted(glob.glob(os.path.join(PAL, "*.json"))):
            n, slug = os.path.basename(p)[:-5].split("-", 1)
            pals.append((n, slug, open(p).read()))
        only = set(a.only.split(",")) if a.only else None
        for n, slug, patch in pals:
            if only and n not in only:
                continue
            print(f"palette {n} {slug}")
            m.call("ui_theme_set", id="classic")
            m.call("ui_theme_patch", json=patch)
            time.sleep(0.4)
            d = os.path.join(OUT, f"{n}-{slug}")
            shutil.rmtree(d, ignore_errors=True)
            capture(m, ids, d, audit=True)
        m.call("ui_theme_patch", json="{}")
    finally:
        import signal
        proc.send_signal(signal.SIGINT)
        try:
            proc.wait(timeout=20)
        except Exception:
            proc.kill()
        log = open(os.path.join(home, "app.log"), errors="replace").read()[-800:]
        shutil.rmtree(scratch, ignore_errors=True)
        print(log)


if __name__ == "__main__":
    main()
