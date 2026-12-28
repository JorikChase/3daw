#!/usr/bin/env python3
"""D195 / D196: the Vantage HUD look in the whole app, on one panel, and in the Synth Station.
Offscreen, no sound. Writes docs/tests/hud-look/ (shots/, results.json).

    zig build && python3 -I scripts/usertest_hud_look.py
"""
import json, os, signal, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Mcp, Q, Session, launch, select_track
import looks_pass

OUT = "docs/tests/hud-look"


def leaves(n):
    ks = n.get("children") or []
    return [n] if not ks else [x for k in ks for x in leaves(k)]


with Session("hud-look", OUT, args=("--offscreen", "--size", "1600x1000")) as S:
    m = S.m

    def click(i):
        b = S.tree()[i]["bounds"]
        m.call("ui_click", x=b[0] + b[2] / 2, y=b[1] + b[3] / 2)
        time.sleep(0.3)

    looks_pass.demo(m)
    time.sleep(0.5)
    plain = {k: v["bounds"] for k, v in S.tree().items()}
    listed = {t["id"]: t["name"] for t in m.call("ui_theme_list")["themes"]}
    S.check("look", "listed", listed.get("vantage") == "Vantage HUD", listed.get("vantage"))
    m.call("ui_theme_set", id="vantage")
    time.sleep(0.4)
    g = m.call("ui_theme_get")
    S.check("look", "no.contrast.warnings", not g.get("warnings"), g.get("warnings"))
    now = {k: v["bounds"] for k, v in S.tree().items()}
    S.check("look", "nothing.moves", now == plain, f"{len(now)} controls")
    vox = next(t for t in m.call("project_get")["tracks"] if any(d["kind"] == "eq" for d in t.get("devices", [])))
    select_track(m, vox["id"])
    time.sleep(0.4)
    S.shot("arrangement-devices")
    for lay in ("mixing", "sound_design", "editing"):
        m.call("workspace_switch", name=lay)
        time.sleep(0.4)
        S.shot("layout-" + lay.replace("_", "-"))
    m.call("workspace_switch", name="arrange_session")
    m.call("ui_key", key="k", cmd=True)
    time.sleep(0.3)
    S.shot("palette")
    m.call("ui_key", key="escape")

    # one panel in the HUD look, the app in Classic; then the look in light colours
    t = m.call("track_add", name="Station", kind="midi")["created"]
    m.call("instrument_set", track=t, kind="station")
    select_track(m, t)
    area = next(x["id"] for x in leaves(m.call("area_list")["root"]) if x.get("editor") == "arrangement")
    m.call("area_set", area=area, editor="synth_station")
    m.call("ui_theme_set", id="classic")
    m.call("ui_panel_look", area=area, look="vantage", palette="vantage")
    time.sleep(0.4)
    S.shot("one-panel-in-classic")
    m.call("area_set", area=area, action="maximize")
    click("station.preset.0")
    click("station.preset_cat.1")
    click(next(k for k in S.tree() if k.startswith("station.preset_row.")))
    click("station.close.0")
    c = m.call("midi_clip_add", track=t, start=0, length=16 * Q)["created"]
    m.call("notes_add", clip=c, notes=[{"key": k, "tick": 0, "length": 16 * Q, "velocity": 0.8} for k in (45, 57, 64)])
    m.call("transport_play")
    m.call("engine_advance", samples=36000)
    for d, n in enumerate(("page", "patch", "play")):
        click(f"station.design.{d}")
        S.shot("station-" + n)
    click("station.arrs.0")
    S.shot("station-layouts")
    click("station.close.0")
    click("station.design.1")
    m.call("ui_panel_look", area=area, look="vantage", palette="studio-light")
    time.sleep(0.3)
    S.shot("station-light-colours")

    # the look only moves when something changes: at rest two pictures a moment apart agree
    m.call("transport_stop")
    m.call("engine_advance", samples=480000)
    a = m.rpc("tools/call", {"name": "ui_screenshot", "arguments": {}})
    time.sleep(0.5)
    b = m.rpc("tools/call", {"name": "ui_screenshot", "arguments": {}})
    S.check("motion", "at.rest.nothing.moves", a["content"][0]["data"] == b["content"][0]["data"], "two screenshots 0.5 s apart")

    # Layouts > Motion > Off, still there after quitting and starting again; so is the look
    def motion_item(name, press):
        """Opens Layouts > Motion; returns the item's node (pressed if asked)."""
        m.call("ui_key", key="escape")
        m.call("ui_click", id="transport.layouts")
        time.sleep(0.3)
        for want in ("Motion", name):
            n = next(x for k, x in S.tree().items() if k.startswith("ctx_menu.item.") and (x.get("name") or "").split("  ")[0] == want)
            if want != name or press:
                m.call("ui_click", id=n["id"])
                time.sleep(0.3)
        return n

    m.call("ui_theme_set", id="vantage")
    motion_item("Off", True)
    before = motion_item("Off", False)
    S.shot("motion-menu")
    m.call("ui_key", key="escape")
    time.sleep(1.5)
    S.proc.send_signal(signal.SIGINT)
    S.proc.wait(timeout=20)
    S.proc, S.port, _ = launch(S.binary, S.home, S.env, S.args)
    S.m = m = Mcp(S.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "hud-look", "version": "0"}})
    time.sleep(0.8)
    after = motion_item("Off", False)
    m.call("ui_key", key="escape")
    S.check("motion", "off.kept.after.restart", before.get("states") == after.get("states") and "true" in json.dumps(after.get("states")), [before.get("states"), after.get("states")])
    S.check("look", "kept.after.restart", "vantage" in json.dumps(m.call("ui_theme_get"))[:400], json.dumps(m.call("ui_theme_get"))[:80])

json.dump({"rows": S.rows, "shots": S.shots}, open(os.path.join(OUT, "results.json"), "w"), indent=1)
bad = [r for r in S.rows if not r["pass"]]
print(f"{len(S.rows) - len(bad)}/{len(S.rows)}")
sys.exit(1 if bad else 0)
