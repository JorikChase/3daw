#!/usr/bin/env python3
"""D194 Synth Station: user test over MCP -> docs/tests/synth-station/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window renders
for screenshots but never comes to the front, nothing is audible) and works the panel with the
pointer: presets, knobs, lists, cables, scenes, expanded sections, the device rack, undo.

    python3 -I scripts/usertest_synth_station.py [--bin zig-out/bin/3daw]
"""
import argparse, json, os, signal, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Mcp, Q, Session, launch, select_track  # noqa: E402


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
    designs(S, click, drag, info, real)


def designs(S, click, drag, info, real):
    """D193 values, D195 the three designs and the user's own layouts, D196 any look."""
    m = S.m

    def named(end, pre="station."):
        return next(k for k, v in S.tree().items() if k.startswith(pre) and k.count(".param.") and v["name"].endswith(end))

    # ---------------------------------------------------------------- values: type, copy, reset, paste
    cut = named("A Filter 1 Cutoff")
    p = cut.rsplit(".", 1)[1]
    m.call("ui_hover", id=cut)
    m.call("ui_key", key="enter")
    m.call("ui_type", text="1.5 kHz")
    m.call("ui_key", key="enter")
    time.sleep(0.3)
    S.check("values", "typed.with.unit", abs(real(p) - 1500) < 15, real(p))
    m.call("ui_key", key="c", cmd=True)
    m.call("ui_double_click", id=cut)
    time.sleep(0.3)
    S.check("values", "double_click.resets", abs(real(p) - 1500) > 100, real(p))
    m.call("ui_hover", id=cut)
    m.call("ui_key", key="v", cmd=True)
    time.sleep(0.5)
    S.check("values", "pasted", abs(real(p) - 1500) < 40, real(p))

    # ---------------------------------------------------------------- the patch view
    before = m.call("project_get")["revision"] if "revision" in (m.call("project_get") or {}) else None
    click("station.design.1")
    S.shot("patch")
    t = S.tree()
    mods = {v["name"] for k, v in t.items() if k.startswith("station.canvas.mod.")}
    S.check("patch", "modules.shown", {"Osc 1", "Voice", "Output", "Amp Env"} <= mods, sorted(mods))
    boxes = [t[k]["bounds"] for k in t if k.startswith("station.canvas.body.")]
    S.check("patch", "modules.apart", not [1 for i, a in enumerate(boxes) for b in boxes[:i] if hit(a, b)], f"{len(boxes)} boxes")
    if before is not None:
        S.check("patch", "switch.changes.nothing", m.call("project_get")["revision"] == before, before)
    n0 = info().get("cables")
    vol = next(k for k, v in t.items() if k.startswith("station.canvas.param.") and v["name"] == "A Pan")
    drag("station.canvas.src.1", vol)
    S.check("patch", "cable.by.plug", info().get("cables") == n0 + 1, f"{n0} -> {info().get('cables')}")
    click("station.add.2")
    S.shot("patch-add")
    row = next(k for k, v in S.tree().items() if k.startswith("station.add_row.") and v["name"] == "Chorus")
    n = len([k for k in S.tree() if k.startswith("station.canvas.mod.")])
    click(row)
    S.check("patch", "effect.added", "Chorus" in {v["name"] for k, v in S.tree().items() if k.startswith("station.canvas.mod.")}, n)
    fx = [k for k in S.tree() if k.startswith("station.canvas.mod.") and 22 <= int(k.rsplit(".", 1)[1]) <= 25]
    names = [S.tree()[k]["name"] for k in fx]
    if len(fx) > 1:
        drag(fx[-1], fx[0])
        after = [S.tree()[k]["name"] for k in fx]
        S.check("patch", "effect.carried.to.front", after == [names[-1]] + names[:-1], f"{names} -> {after}")
    S.shot("patch-edited")

    # ---------------------------------------------------------------- the playing view
    click("station.design.2")
    S.shot("play")
    S.check("play", "all.there", all(k in S.tree() for k in ("station.pad.0", "station.preset_cat.0", "station.param.766")), "pad, sounds, macros")
    b = S.tree()["station.pad.0"]["bounds"]
    drag("station.pad.0", (b[0] + b[2] * 0.75, b[1] + b[3] * 0.25))
    S.check("play", "pad.moves.two.macros", abs(real(766) - 0.75) < 0.02 and abs(real(767) - 0.75) < 0.02, (real(766), real(767)))

    # ---------------------------------------------------------------- the user's own layout
    click("station.design.0")
    t = S.tree()
    b = t["station.divide.0"]["bounds"]
    drag("station.divide.0", (b[0] + 120, b[1] + 50))
    drag("station.grab.6", "station.grab.3")  # Modulation <-> LFOs
    click("station.arrs.0")
    click("station.arr_save.0")
    m.call("ui_key", key="backspace", cmd=True)
    m.call("ui_type", text="Wide oscillators")
    S.shot("layout-naming")
    m.call("ui_key", key="enter")
    click("station.close.0")
    S.check("layout", "saved", info().get("layout") == "Wide oscillators", info())
    S.shot("layout-own")
    click("station.scene.1")

    # ---------------------------------------------------------------- any look
    def leaves(n):
        ks = n.get("children") or []
        return [n] if not ks else [x for k in ks for x in leaves(k)]
    area = next(x["id"] for x in leaves(m.call("area_list")["root"]) if x.get("editor") == "synth_station")
    for look, d in (("studio-light", 1), ("terminal", 0), ("warm-paper", 2)):
        m.call("ui_panel_look", area=area, look=look, palette=look)
        click(f"station.design.{d}")
        S.shot(f"look-{look}")
    m.call("ui_panel_look", area=area, look="", palette="")
    click("station.design.0")
    m.call("area_set", area=area, action="maximize")
    time.sleep(0.5)
    rk = "station_rack.design.%d"
    if rk % 1 in S.tree():
        for d, nm in ((1, "patch"), (2, "play")):
            click(rk % d)
            S.shot("rack-" + nm)

    # ---------------------------------------------------------------- after a restart
    time.sleep(1.5)
    S.proc.send_signal(signal.SIGINT)
    S.proc.wait(timeout=20)
    S.proc, S.port, _ = launch(S.binary, S.home, S.env, S.args)
    S.m = m = Mcp(S.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-synth-station", "version": "0"}})
    if not any(x.get("kind") == "midi" for x in m.call("project_get").get("tracks", [])):
        t = m.call("track_add", name="Station", kind="midi")["created"]
        m.call("instrument_set", track=t, kind="station")
        select_track(m, t)
    time.sleep(0.8)
    S.check("restart", "layout.kept", info().get("layout") == "Wide oscillators", info())


def hit(a, b):
    return min(a[0] + a[2], b[0] + b[2]) - max(a[0], b[0]) > 2 and min(a[1] + a[3], b[1] + b[3]) - max(a[1], b[1]) > 2


if __name__ == "__main__":
    sys.exit(main())
