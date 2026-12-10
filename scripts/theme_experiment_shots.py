#!/usr/bin/env python3
"""D95 theme experiments: the same scenes in every look -> docs/tests/theme-experiments/shots/<size>/<theme>-<scene>.jpg

Drives a running 3DAW over MCP, e.g.

    zig-out/bin/3daw --no-plugin-scan --no-audio --prefs <tmp> --size 1440x900 --port 7491
    python3 -I scripts/theme_experiment_shots.py --port 7491 --size 1440x900

Builds the die_shots demo song (five audio tracks with devices, a MIDI clip) plus a drum track with
a pattern, then for each theme saves: arrangement (clips, device chain below), mixer, device_chain
(an EQ → compressor → reverb chain, detail area enlarged), piano_roll and dialog (the ⇧⌘R render
dialog). Same song, same selection, same order in every look.
"""
import argparse, importlib.util, os, subprocess, sys, time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("die_shots", os.path.join(HERE, "die_shots.py"))
ds = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ds)
Q = ds.Q
THEMES = "classic,console,soft-console,soft-console-light,arcade,warm-paper,nocturne"
SCENES = ["arrangement", "mixer", "device_chain", "piano_roll", "dialog"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7491)
    ap.add_argument("--size", default="1440x900", help="folder name under shots/ (the app's --size)")
    ap.add_argument("--themes", default=THEMES)
    ap.add_argument("--only", default="")
    ap.add_argument("--out", default="docs/tests/theme-experiments/shots")
    a = ap.parse_args()
    only = set(x for x in a.only.split(",") if x)
    want = lambda k: not only or k in only
    out = os.path.join(a.out, a.size)
    width = int(a.size.split("x")[0])  # retina frames are stored at the window's point size
    os.makedirs(out, exist_ok=True)
    m = ds.ts.Mcp(a.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "theme-experiment-shots", "version": "0"}})
    try:
        m.call("workspace_switch", name="arrange_session")
    except RuntimeError as e:
        print("  workspace:", e)
    tracks, tools, midi, clip = ds.build(m)
    drums_t = m.call("track_add", name="Drums", color=0xE3B04B, kind="midi")["created"]
    m.call("device_add", track=drums_t, kind="drums")
    dclip = m.call("midi_clip_add", track=drums_t, start=0, length=16 * Q, name="beat")["created"]
    hits = [(s, k) for s in range(16) for k, on in ((36, s % 4 == 0), (38, s % 8 == 4), (42, s % 2 == 0), (46, s in (6, 14))) if on]
    m.call("notes_add", clip=dclip, notes=[{"tick": s * Q // 4, "length": Q // 4, "key": k, "velocity": 0.8} for s, k in hits])
    try:  # meters need signal: play (the app runs --no-audio or with the master muted)
        m.call("transport_play")
    except RuntimeError as e:
        print("  play:", e)
    time.sleep(2.0)

    # the browser lists this Mac's installed plug-ins by vendor: hidden, so the shots show only 3DAW
    br = ds.area_with(m, "browser")
    if br:
        try:
            m.call("area_set", area=br, visible=False)
        except RuntimeError as e:
            print("  browser:", e)

    def shot(theme, scene):
        png = os.path.join(out, f"{theme}-{scene}.png")
        m.shot(png)  # stored as JPEG q80 at the window's own size, so the repo stays small
        subprocess.run(["/usr/bin/sips", "-Z", str(width), "-s", "format", "jpeg", "-s", "formatOptions", "80", png, "--out", png[:-4] + ".jpg"], capture_output=True)
        os.remove(png)

    for theme in [t for t in a.themes.split(",") if t]:
        print("theme:", m.call("ui_theme_set", id=theme)["name"])
        detail = ds.area_with(m, "device_chain") or ds.area_with(m, "tool") or ds.area_with(m, "clip") or ds.area_with(m, "mixer")
        m.call("area_set", area=detail, editor="device_chain")
        hdr = f"arrangement.track.{tracks['Vox']}.header"
        if hdr in m.tree():
            m.call("ui_click", id=hdr)
        time.sleep(0.5)
        if want("arrangement"):
            shot(theme, "arrangement")
        if want("mixer"):
            m.call("area_set", area=detail, editor="mixer")
            time.sleep(0.5)
            shot(theme, "mixer")
            m.call("area_set", area=detail, editor="device_chain")
        if want("device_chain"):
            m.call("area_set", area=detail, action="maximize")
            time.sleep(0.5)
            shot(theme, "device_chain")
            m.call("area_set", area=detail, action="maximize")
        if want("piano_roll"):
            m.call("area_set", area=detail, editor="clip")
            cid = f"arrangement.track.{midi}.midi_clip.{clip}"
            if cid in m.tree():
                m.call("ui_double_click", id=cid)
            time.sleep(0.5)
            shot(theme, "piano_roll")
            m.call("area_set", area=detail, editor="device_chain")
        if want("dialog"):
            m.call("ui_key", key="r", cmd=True, shift=True)  # D115: the render dialog (Export Audio)
            time.sleep(0.6)
            shot(theme, "dialog")
            m.call("ui_key", key="escape")
            time.sleep(0.2)
        print("  warnings:", m.call("ui_theme_get").get("warnings"))
    try:
        m.call("transport_stop")
    except RuntimeError:
        pass


if __name__ == "__main__":
    main()
