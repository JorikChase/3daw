#!/usr/bin/env python3
"""D194 Synth Station: user test over MCP -> docs/tests/synth-station/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window renders
for screenshots but never comes to the front, nothing is audible) and works the panel with the
pointer: presets, knobs, lists, cables, scenes, expanded sections, the device rack, undo.

    python3 -I scripts/usertest_synth_station.py [--bin zig-out/bin/3daw]
"""
import argparse, json, os, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Q, Session, select_track  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/synth-station")
    a = ap.parse_args()
    with Session("synth-station", a.out, a.bin, args=("--offscreen", "--size", "1600x1000")) as S:
        run(S)
    # report.md there is written by hand; this keeps the raw rows and smaller pictures
    json.dump({"rows": S.rows, "shots": S.shots}, open(os.path.join(S.out, "results.json"), "w"), indent=1)
    for f in S.shots:
        subprocess.run(["/usr/bin/sips", "-Z", "1600", os.path.join(S.out, "shots", f)], capture_output=True)
    n, of = S.passed()
    print(f"{n}/{of}")
    return 0 if n == of else 1


def run(S):
    m = S.m

    def center(id_, tree=None):
        b = (tree or S.tree())[id_]["bounds"]
        return b[0] + b[2] / 2, b[1] + b[3] / 2

    def click(id_):
        x, y = center(id_)
        m.call("ui_click", x=x, y=y)
        time.sleep(0.3)

    def drag(a, b):
        t = S.tree()
        (x0, y0), (x1, y1) = center(a, t), (center(b, t) if isinstance(b, str) else b)
        m.call("ui_drag", **{"from": {"x": x0, "y": y0}, "to": {"x": x1, "y": y1}})
        time.sleep(0.3)

    def info():
        return (S.tree().get("station.preset.0") or {}).get("value") or {}

    def real(p):
        return S.tree()[f"station.param.{p}"]["value"]["real"]

    t = m.call("track_add", name="Station", kind="midi")["created"]
    dev = m.call("instrument_set", track=t, kind="station")["created"]
    select_track(m, t)
    time.sleep(0.5)
    S.shot("rack")
    rack = [k for k in S.tree() if k.startswith("station_rack.")]
    S.check("rack", "panel.in_rack", len(rack) > 20, f"{len(rack)} controls in the device rack")

    # ---------------------------------------------------------------- the full panel
    def leaves(n):
        ks = n.get("children") or []
        return [n] if not ks else [x for k in ks for x in leaves(k)]
    ls = leaves(m.call("area_list").get("root") or {})
    arr = next((x for x in ls if x.get("editor") == "arrangement"), None)
    S.check("area", "arrangement.found", arr is not None, [(x.get("id"), x.get("editor")) for x in ls])
    m.call("area_set", area=arr["id"], editor="synth_station")
    m.call("area_set", area=arr["id"], action="maximize")
    time.sleep(0.6)
    t0 = S.tree()
    mine = {k: v for k, v in t0.items() if k.startswith("station.")}
    S.check("area", "panel.in_area", len(mine) > 80, f"{len(mine)} controls")
    S.shot("page")
    over = [(a, b) for a in mine for b in mine if a < b and ".param." in a and ".param." in b and hit(mine[a]["bounds"], mine[b]["bounds"])]
    S.check("area", "knobs.apart", not over, over[:4])

    # ---------------------------------------------------------------- presets
    click("station.preset.0")
    S.shot("presets")
    click("station.preset_cat.1")
    row = next(k for k in S.tree() if k.startswith("station.preset_row."))
    name = S.tree()[row]["name"]
    click(row)
    S.check("preset", "loaded", info().get("preset") == name, f"{name}: {info()}")
    click("station.close.0") if "station.close.0" in S.tree() else None
    m.call("project_undo")
    time.sleep(0.3)
    S.check("preset", "one_undo", info().get("preset") != name, info())
    m.call("project_redo")
    time.sleep(0.3)
    S.shot("preset-loaded")

    # ---------------------------------------------------------------- a cable
    n0 = info().get("cables")
    knob = next(k for k, v in S.tree().items() if k.startswith("station.param.") and v["name"].endswith("Resonance"))
    drag("station.src.18", knob)
    S.check("cable", "made", info().get("cables") == n0 + 1, f"{n0} -> {info().get('cables')} on {knob}")
    S.shot("cable")

    # ---------------------------------------------------------------- played: scope, spectrum, live rings
    clip = m.call("midi_clip_add", track=t, start=0, length=16 * Q)["created"]
    m.call("notes_add", clip=clip, notes=[{"key": k, "tick": 0, "length": 16 * Q, "velocity": 0.8} for k in (45, 57, 64)])
    m.call("engine_advance", samples=96_000)  # the preset's preview note plays out first
    q = m.call("instrument_readout", device=dev)
    S.check("play", "preview.ended", q.get("voices") == 0, q)
    m.call("transport_play")
    m.call("engine_advance", samples=36_000)
    time.sleep(0.4)
    S.shot("playing")
    ro = m.call("instrument_readout", device=dev)
    S.check("play", "sounds", ro.get("level", 0) > 0.01 and ro.get("voices", 0) > 0, ro)
    S.check("play", "clip.keys", ro.get("last_key") in (45, 57, 64), ro)
    m.call("transport_stop")

    # ---------------------------------------------------------------- a list, and expanded sections
    pick = next(k for k in S.tree() if k.startswith("station.pick."))
    click(pick)
    S.shot("list")
    click("station.close.0")
    for i, n in enumerate(["oscillators", "filters", "envelopes", "lfos", "voice", "effects", "modulation"]):
        click(f"station.big.{i}")
        S.shot("big-" + n)
        click(f"station.big.{i}")


def hit(a, b):
    return min(a[0] + a[2], b[0] + b[2]) - max(a[0], b[0]) > 2 and min(a[1] + a[3], b[1] + b[3]) - max(a[1], b[1]) > 2


if __name__ == "__main__":
    sys.exit(main())
