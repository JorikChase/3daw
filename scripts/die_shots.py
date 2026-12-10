#!/usr/bin/env python3
"""D79 3die screenshots over MCP: every panel in every 3die variant -> docs/theme/3die/<variant>/.

Drives a running 3DAW (`zig-out/bin/3daw --theme 3die --no-plugin-scan --port 7491`). Builds one demo song (the
theme_shots.py song, a MIDI track for the piano roll, a volume automation lane, every tool and
analysis device on its own track), plays it with the master muted (meters and scopes need the
engine), then for each variant saves:

  workspace (top bar, browser specimen map, arrangement with watermark, rack summaries),
  arrangement, mixer, piano_roll, automation, palette (⌘K + orb launcher), dialog (Join),
  and each tool as a full editor area (D67): eq, compressor, reverb, shaper, tune, scope,
  correlation, spectrum, loudness, width.

    python3 -I scripts/die_shots.py --port 7491 [--variants 3die,3die-amber] [--only eq,palette]

Standard library only; shots are stored as 1280 px JPEGs (macOS `sips`).
"""
import argparse, importlib.util, os, subprocess, sys, tempfile, time

sys.dont_write_bytecode = True  # importing theme_shots must not leave __pycache__ in scripts/

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("theme_shots", os.path.join(HERE, "theme_shots.py"))
ts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ts)
Q = ts.Q

VARIANTS = ["3die", "3die-specimen", "3die-amber", "3die-phosphor", "3die-mono", "3die-paper"]
TOOLS = ["eq", "compressor", "reverb", "shaper", "tune", "scope", "correlation", "spectrum", "loudness", "width"]
ANALYSIS = {"scope", "correlation", "spectrum", "loudness", "width"}


def shot(m, path):
    """PNG from the app, stored as JPEG (1280 px, q76) to keep docs/theme/3die small."""
    m.shot(path)
    jpg = path[:-4] + ".jpg"
    subprocess.run(["/usr/bin/sips", "-Z", "1280", "-s", "format", "jpeg", "-s", "formatOptions", "76", path, "--out", jpg], capture_output=True)
    os.remove(path)


def area_with(m, editor):
    al = m.call("area_list")

    def walk(n):
        if n.get("editor") == editor and n.get("shown", True):
            return n["id"]
        for c in n.get("children", []):
            r = walk(c)
            if r:
                return r
        return None

    return walk(al["root"])


def build(m):
    tmp = tempfile.mkdtemp(prefix="3daw-die-")
    tracks, medias = {}, {}
    for nm, kind, col in [("Kick", "kick", 0xF2EE3A), ("Bass", "bass", 0x6AB7F0), ("Vox", "vox", 0xFF3FD0), ("Pad", "pad", 0xA8E03A), ("Hats", "hats", 0x5FD38A)]:
        p = os.path.join(tmp, kind + ".wav")
        ts.write_wav(p, ts.synth(kind))
        medias[nm] = m.call("media_import", path=p)["media"]
        tid = m.call("track_add", name=nm, color=col)["created"]
        tracks[nm] = tid
        starts = {"Kick": [0, 4, 8, 12], "Bass": [0, 8], "Vox": [2, 10], "Pad": [0], "Hats": [1, 5, 9, 13]}[nm]
        for s in starts:
            ln = 16 if nm == "Pad" else (8 if nm in ("Bass", "Vox") else 3)
            m.call("clip_add", track=tid, media=medias[nm], start=s * 4 * Q, length=ln * 4 * Q if nm == "Pad" else ln * 4 * Q // 2, name=kind)
    vox = tracks["Vox"]
    for kind in ["eq", "compressor", "reverb"]:
        dev = m.call("device_add", track=vox, kind=kind)["created"]
        if kind == "eq":
            ts.shape_eq(m, dev)
    # automation: Vox volume swell
    try:
        lane = m.call("auto_lane_add", track=vox, addr={"owner": vox, "param": 0})["created"]
        for tick, val in [(0, 0.55), (4 * 4 * Q, 0.85), (8 * 4 * Q, 0.4), (12 * 4 * Q, 0.75), (16 * 4 * Q, 0.6)]:
            m.call("auto_point_add", lane=lane, tick=tick, value=val)
    except RuntimeError as e:
        print("  automation:", e)
    # MIDI: a chord riff for the piano roll
    midi = m.call("track_add", name="Keys", color=0xC9B8FF, kind="midi")["created"]
    clip = m.call("midi_clip_add", track=midi, start=0, length=16 * Q, name="riff")["created"]
    notes = []
    for bar, root in enumerate([60, 57, 53, 55]):
        for k in (0, 4, 7, 11):
            notes.append({"tick": bar * 4 * Q, "length": 3 * Q, "key": root + k, "velocity": 0.5 + 0.1 * (k % 3)})
        notes.append({"tick": bar * 4 * Q + 3 * Q, "length": Q // 2, "key": root + 12, "velocity": 0.9})
    m.call("notes_add", clip=clip, notes=notes)
    tools = {}
    for kind in TOOLS:
        tid = m.call("track_add", name=kind.upper(), color=0x77756A)["created"]
        src = medias["Pad"] if kind in ANALYSIS else medias["Vox"]
        m.call("clip_add", track=tid, media=src, start=0, length=16 * 4 * Q, name="pad" if kind in ANALYSIS else "vox")
        dev = m.call("device_add", track=tid, kind=kind)["created"]
        if kind == "eq":
            ts.shape_eq(m, dev)
        tools[kind] = (tid, dev)
    m.call("transport_loop", on=True, start=0, end=16 * Q)
    for tr in m.call("project_get").get("tracks", []):
        if tr.get("name") in ("Main", "Master"):
            m.call("track_set_mute", track=tr["id"], on=True)
            m.call("track_set_gain", track=tr["id"], db=-60)
    return tracks, tools, midi, clip


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7491)
    ap.add_argument("--variants", default=",".join(VARIANTS))
    ap.add_argument("--only", default="")
    ap.add_argument("--out", default="docs/theme/3die")
    a = ap.parse_args()
    only = set(x for x in a.only.split(",") if x)
    want = lambda k: not only or k in only
    m = ts.Mcp(a.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "die-shots", "version": "0"}})
    m.call("ui_theme_set", id="3die")
    try:
        m.call("workspace_switch", name="arrange_session")
    except RuntimeError as e:
        print("  workspace:", e)
    tracks, tools, midi, clip = build(m)
    try:
        m.call("transport_play")
    except RuntimeError as e:
        print("  play:", e)
    time.sleep(3.0)
    for var in [v for v in a.variants.split(",") if v]:
        out = os.path.join(a.out, var.replace("3die-", "") if var != "3die" else "lemon")
        os.makedirs(out, exist_ok=True)
        print("variant:", m.call("ui_theme_set", id=var)["name"])
        detail = area_with(m, "device_chain") or area_with(m, "tool") or area_with(m, "clip") or area_with(m, "mixer")
        main_a = area_with(m, "arrangement")
        # workspace + arrangement: Vox selected, its automation lanes shown
        m.call("area_set", area=detail, editor="device_chain")
        t = m.tree()
        for nid in (f"arrangement.track.{tracks['Vox']}.header",):
            if nid in t:
                m.call("ui_click", id=nid)
        auto_id = f"arrangement.track.{tracks['Vox']}.header.automation"
        auto_id = auto_id if auto_id in t else None
        time.sleep(0.6)
        if want("workspace"):
            shot(m, os.path.join(out, "workspace.png"))
        if want("automation") and auto_id:
            m.call("ui_click", id=auto_id)
            time.sleep(0.4)
            shot(m, os.path.join(out, "automation.png"))
            m.call("ui_click", id=auto_id)
        if want("arrangement") and main_a:
            m.call("area_set", area=main_a, action="maximize")
            time.sleep(0.3)
            shot(m, os.path.join(out, "arrangement.png"))
            m.call("area_set", area=main_a, action="maximize")
        if want("mixer"):
            m.call("area_set", area=detail, editor="mixer")
            time.sleep(0.5)
            shot(m, os.path.join(out, "mixer.png"))
        if want("piano_roll"):
            m.call("area_set", area=detail, editor="clip")
            t = m.tree()
            cid = f"arrangement.track.{midi}.midi_clip.{clip}"
            if cid in t:
                m.call("ui_double_click", id=cid)
            time.sleep(0.5)
            shot(m, os.path.join(out, "piano_roll.png"))
        for kind in TOOLS:
            if not want(kind):
                continue
            tid, dev = tools[kind]
            m.call("area_set", area=detail, editor="tool", device=dev)
            time.sleep(1.2 if kind in ANALYSIS else 0.5)
            shot(m, os.path.join(out, f"{kind}.png"))
        m.call("area_set", area=detail, editor="device_chain")
        if want("palette"):
            m.call("ui_key", key="k", cmd=True)
            time.sleep(0.3)
            m.call("ui_type", text="comp")
            time.sleep(0.5)
            shot(m, os.path.join(out, "palette.png"))
            m.call("ui_key", key="escape")
        if want("dialog"):
            t = m.tree()
            j = "transport.collab" if "transport.collab" in t else None
            if j:
                m.call("ui_click", id=j)
                time.sleep(0.4)
                shot(m, os.path.join(out, "dialog.png"))
                m.call("ui_key", key="escape")
    try:
        m.call("transport_stop")
    except RuntimeError:
        pass


if __name__ == "__main__":
    main()
