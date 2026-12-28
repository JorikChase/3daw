#!/usr/bin/env python3
"""D194 / D198 the Synth Station's stepped and drawn LFOs: user test over MCP -> docs/tests/synth-station/lfo/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: nothing comes to the
front, nothing is audible) and draws curves with the pointer: steps, points, bends, line types,
ready-made shapes, in the LFO section, expanded, and in the patch view; undo, MCP and the
sound; in the default and in the HUD look.

    python3 -I scripts/usertest_station_lfo.py [--bin zig-out/bin/3daw]
"""
import argparse, json, os, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Q, Session, select_track  # noqa: E402

TYPE = 219 + 117  # scene A, LFO 1: type (core/station.zig `lfoAt`)
STEPS, DRAWN = 7, 8


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/synth-station/lfo")
    a = ap.parse_args()
    with Session("station-lfo", a.out, a.bin, args=("--offscreen", "--size", "1600x1000")) as S:
        run(S)
    json.dump({"rows": S.rows, "shots": S.shots}, open(os.path.join(S.out, "results.json"), "w"), indent=1)
    for f in S.shots:
        subprocess.run(["/usr/bin/sips", "-Z", "1600", os.path.join(S.out, "shots", f)], capture_output=True)
    n, of = S.passed()
    print(f"{n}/{of}")
    return 0 if n == of else 1


def run(S):
    m = S.m

    def box(id_):
        return S.tree()[id_]["bounds"]

    def click(id_):
        b = box(id_)
        m.call("ui_click", x=b[0] + b[2] / 2, y=b[1] + b[3] / 2)
        time.sleep(0.3)

    def curve(id_="station.curve.0"):
        return S.tree()[id_]["value"]

    def stroke(id_, a, b, **mods):
        """Drag from a to b, given in parts of the target's box."""
        r = box(id_)
        p = lambda q: {"x": r[0] + r[2] * q[0], "y": r[1] + r[3] * q[1]}
        m.call("ui_drag", **{"from": p(a), "to": p(b), "modifiers": mods})
        time.sleep(0.3)

    def choose(name):
        click(f"station.pick.{TYPE}")
        click(next(k for k, v in S.tree().items() if k.startswith("station.choose.") and v["name"] == name))

    t = m.call("track_add", name="Station", kind="midi")["created"]
    dev = m.call("instrument_set", track=t, kind="station")["created"]
    select_track(m, t)
    time.sleep(0.5)

    def leaves(n):
        ks = n.get("children") or []
        return [n] if not ks else [x for k in ks for x in leaves(k)]
    arr = next(x for x in leaves(m.call("area_list")["root"]) if x.get("editor") == "arrangement")
    m.call("area_set", area=arr["id"], editor="synth_station")
    m.call("area_set", area=arr["id"], action="maximize")
    time.sleep(0.6)

    # ---------------------------------------------------------------- the list
    click(f"station.pick.{TYPE}")
    names = [v["name"] for k, v in S.tree().items() if k.startswith("station.choose.")]
    S.check("type", "listed", "Steps" in names and "Drawn" in names and "Formula" not in names, names)
    S.shot("types")
    click("station.close.0")

    # ---------------------------------------------------------------- steps
    choose("Steps")
    S.shot("steps-page")
    S.check("steps", "eight", curve()["steps"] == 8 and curve()["lane"] == 0, curve())
    stroke("station.curve.0", (0.03, 0.95), (0.97, 0.05))
    v = curve()
    ys = [p[1] for p in v["points"]][:8]
    S.check("steps", "stroke.draws.all", ys == sorted(ys) and ys[0] < 0.15 and ys[-1] > 0.85, ys)
    m.call("project_undo")
    time.sleep(0.3)
    S.check("steps", "one.undo", curve()["lane"] == 0, curve())
    m.call("project_redo")
    time.sleep(0.3)
    click("station.big.3")
    for _ in range(8):
        click("station.curve_tool.1")
    S.check("steps", "sixteen", curve()["steps"] == 16, curve()["steps"])
    click("station.curve_tool.3")
    S.shot("steps-big")
    click("station.curve_tool.2")
    S.check("steps", "glide", curve()["glide"], curve())
    S.shot("steps-glide")
    click("station.curve_tool.2")

    # ---------------------------------------------------------------- drawn
    choose("Drawn")
    S.check("drawn", "keeps.the.steps", len(curve()["points"]) == 17, len(curve()["points"]))
    click("station.curve_tool.12")
    S.shot("shapes")
    click(next(k for k, v in S.tree().items() if k.startswith("station.curve_shape.") and v["name"] == "Pump"))
    n = len(curve()["points"])
    stroke("station.curve.0", (0.7, 0.4), (0.625, 0.75))
    v = curve()
    S.check("drawn", "point.added.and.moved", len(v["points"]) == n + 1 and any(abs(p[0] - 0.625) < 0.01 and abs(p[1] - 0.25) < 0.02 for p in v["points"]), v["points"])
    b0 = [p[2] for p in v["points"]]
    stroke("station.curve.0", (0.8, 0.2), (0.8, 0.35), alt=True)
    S.check("drawn", "option.bends", [p[2] for p in curve()["points"]] != b0, curve()["points"])
    click("station.curve_tool.9")
    S.check("drawn", "one.line.smooth", curve()["segs"].count("s") == 1, curve()["segs"])
    S.shot("drawn-big")
    click("station.big.3")
    S.shot("drawn-page")

    # ---------------------------------------------------------------- MCP
    lane = curve()["lane"]
    y0 = curve()["points"][0][1]
    m.call("curve_edit", target=lane, op="flip")
    time.sleep(0.3)
    S.check("mcp", "curve_edit", abs(curve()["points"][0][1] - (1 - y0)) < 0.01, curve()["points"])
    m.call("station_set_curve", device=dev, scene=0, lfo=0, shape={"points": [{"x": 0, "y": 1}, {"x": 0.5, "y": 0, "seg": "hold"}, {"x": 1, "y": 1, "seg": "hold"}]})
    time.sleep(0.3)
    S.check("mcp", "station_set_curve", len(curve()["points"]) == 3 and curve()["lane"] == lane, curve())

    # ---------------------------------------------------------------- the sound: this gate on the level
    vol = next(k for k, v in S.tree().items() if k.startswith("station.param.") and v["name"] == "A Volume")
    a, b = box("station.src.17"), box(vol)
    m.call("ui_drag", **{"from": {"x": a[0] + a[2] / 2, "y": a[1] + a[3] / 2}, "to": {"x": b[0] + b[2] / 2, "y": b[1] + b[3] / 2}})
    time.sleep(0.3)
    cable = next(k for k in S.tree() if k.startswith("station.cable.")) if any(k.startswith("station.cable.") for k in S.tree()) else None
    S.check("sound", "cabled", S.tree()["station.preset.0"]["value"]["cables"] > 0, cable)
    clip = m.call("midi_clip_add", track=t, start=0, length=16 * Q)["created"]
    m.call("notes_add", clip=clip, notes=[{"key": 57, "tick": 0, "length": 16 * Q, "velocity": 0.8}])
    m.call("transport_play")
    lv = []
    for _ in range(60):
        m.call("engine_advance", samples=2048)
        lv.append(m.call("instrument_readout", device=dev).get("level", 0))
    lv = lv[6:]
    S.check("sound", "level.follows", min(lv) < 0.7 * max(lv), f"level {min(lv):.4f} .. {max(lv):.4f}")
    S.shot("playing")

    # ---------------------------------------------------------------- the patch view, the HUD look
    click("station.design.1")
    S.shot("patch")
    k = "station.canvas.curve.0"
    S.check("patch", "small.picture", k in S.tree(), sorted(x for x in S.tree() if ".curve." in x))
    if k in S.tree():
        n = len(curve(k)["points"])
        stroke(k, (0.25, 0.5), (0.25, 0.2))
        S.check("patch", "point.added", len(curve(k)["points"]) == n + 1, curve(k)["points"])
    m.call("ui_theme_set", id="vantage")
    time.sleep(0.5)
    S.shot("hud-patch")
    click("station.design.0")
    click("station.big.3")
    S.shot("hud-drawn")
    choose("Steps")
    S.shot("hud-steps")
    m.call("transport_stop")
    rows = [k for k in S.tree() if ".row." in k]
    S.check("timeline", "no.tool.row", not rows, rows[:3])


if __name__ == "__main__":
    sys.exit(main())
