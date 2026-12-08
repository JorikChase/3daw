#!/usr/bin/env python3
"""Alien Studio screenshots over MCP (D65/D78, docs/alien-studio/README.md).

Drives a running 3DAW (`HOME=<scratch> zig-out/bin/3daw --no-audio --no-plugin-scan --port 7493`), builds a
small demo song (synthesised audio as sample orbs, Tune on the vocal, an instrument plug-in as
the organism's seed when one is installed), switches to the Alien Studio workspace and saves
`ui_screenshot` PNGs into OUT (default docs/alien-studio/shots/):

    python3 -I scripts/alien_shots.py --port 7493 [--plugin org.surge-synth-team.surge-xt --format clap]

Standard library only; reuses the helpers of scripts/theme_shots.py.
"""
import argparse, os, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp, synth, write_wav, Q  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7493)
    ap.add_argument("--out", default="docs/alien-studio/shots")
    ap.add_argument("--plugin", default="org.surge-synth-team.surge-xt")
    ap.add_argument("--format", default="clap")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    m = Mcp(a.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "alien-shots", "version": "0"}})

    def shot(name):
        time.sleep(0.4)
        m.shot(os.path.join(a.out, name))

    # demo song
    tmp = tempfile.mkdtemp(prefix="3daw-alien-")
    tracks = {}
    for nm, kind, col in [("Vox", "vox", 0xFF4FD8), ("Pad", "pad", 0x2FE6D6), ("Bass", "bass", 0x4FB8FF), ("Kick", "kick", 0xFFB23A), ("Hats", "hats", 0xB4FF39)]:
        p = os.path.join(tmp, f"{kind}.wav")
        write_wav(p, synth(kind, seconds=6.0))
        media = m.call("media_import", path=p)["media"]
        tid = m.call("track_add", name=nm, color=col)["created"]
        tracks[nm] = tid
        for s in ([0, 8] if nm in ("Vox", "Bass") else [0]):
            m.call("clip_add", track=tid, media=media, start=s * 4 * Q, length=8 * 4 * Q // 2, name=kind)
    tune = m.call("device_add", track=tracks["Vox"], kind="tune")["created"]
    synth_track = None
    if a.plugin:
        try:
            synth_track = m.call("track_add", name="Organism", color=0xB4FF39)["created"]
            m.call("track_set_kind", track=synth_track, kind="midi")
            m.call("instrument_set", track=synth_track, format=a.format, uid=a.plugin, name="Surge XT")
            time.sleep(3.0)  # the host instantiates the plug-in
            print("instrument:", a.plugin)
        except RuntimeError as e:
            print("  instrument:", e)

    # the workspace (its preset brings the Alien Studio look)
    m.call("workspace_switch", name="Alien Studio")
    time.sleep(0.5)
    t = m.tree()
    # select the instrument track (organism seed), the vocal's Tune shows in the voice area
    if synth_track is not None and f"arrangement.track.{synth_track}.header" in t:
        m.call("ui_click", id=f"arrangement.track.{synth_track}.header")
    print("theme:", m.call("ui_theme_get").get("id"))
    shot("01-alien-studio-lagoon.png")

    # grow a generation and pick a child (applies its genome to the plug-in)
    t = m.tree()
    grow = [k for k in t if k.startswith("organism.act.0")]
    if grow:
        m.call("ui_click", id=grow[0])
        time.sleep(1.2)
        t = m.tree()
        kids = sorted(k for k in t if k.startswith("organism.specimen."))
        if len(kids) > 3:
            m.call("ui_click", id=kids[3])
            m.call("ui_click", id="organism.act.0")
            time.sleep(1.2)
            m.call("ui_click", id="organism.act.2")  # set B
        shot("02-organism-grown.png")
        t = m.tree()
        if "organism.act.5" in t:
            x, y, w, h = t["organism.act.5"]["bounds"]
            m.call("ui_drag", **{"from": {"x": x + 2, "y": y + h / 2}, "to": {"x": x + w * 0.45, "y": y + h / 2}, "steps": 4})
        shot("03-organism-morph.png")

    # the voice area shows Tune (select the vocal track)
    t = m.tree()
    if f"arrangement.track.{tracks['Vox']}.header" in t:
        m.call("ui_click", id=f"arrangement.track.{tracks['Vox']}.header")
    t = m.tree()
    if f"device_panel.tab.{tune}" in t:
        m.call("ui_click", id=f"device_panel.tab.{tune}")
    shot("04-voice-tune-and-orbs.png")

    # moods
    for tid, name in [("alien-studio-abyss", "05-mood-abyss.png"), ("alien-studio-daylight", "06-mood-daylight.png")]:
        m.call("ui_theme_set", id=tid)
        shot(name)
    m.call("ui_theme_set", id="alien-studio")
    # motion chip: on → calm → off
    for _ in range(2):
        m.call("ui_click", id="organism.act.6")
    shot("07-motion-off.png")
    m.call("ui_click", id="organism.act.6")
    # other workspaces get their own look back
    m.call("workspace_switch", name="3DAW Default")
    time.sleep(0.4)
    print("after leaving:", m.call("ui_theme_get").get("id"))
    shot("08-left-workspace-theme-restored.png")
    # Alien Studio theme on an ordinary workspace (theme only, D60 topology)
    m.call("ui_theme_set", id="alien-studio")
    shot("09-theme-on-default-workspace.png")


if __name__ == "__main__":
    main()
