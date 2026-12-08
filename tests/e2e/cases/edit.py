"""Take lanes + comping, automation draw + record."""
import time

import harness as H
from cases import case
from cases import common as C

Q = C.Q


@case("takes_comping", cap=90, tags=("edit",), order=20)
def takes_comping(ctx):
    """Loop-record takes into lanes, show lanes, comp a range, move a clip, flatten, undo"""
    m = ctx.m
    med = C.media(ctx, "chord")  # 4 s = 8 quarters at 120 BPM
    t = C.track(ctx, "Vox takes")
    with ctx.step("three loop passes -> take lanes"):
        m.call("takes_add_loop", track=t, media=med, start=0, length=6 * Q, loop_start=0, loop_end=2 * Q, name="vox")
        tr = C.track_by_id(C.project(ctx), t)
        pls = tr.get("playlists", [])
        ctx.require(len(pls) >= 2, f"{len(pls)} take lanes (playlists) created", pls)
        ctx.check(tr.get("show_lanes") is True, "lanes shown after loop takes")
        lanes = {c.get("lane") for c in tr["clips"]}
        ctx.check(len(lanes) >= 2, "clips spread over main + take lanes", sorted(lanes))
        tree = ctx.wait_tree(lambda tt: H.visible_ids(tt, f"arrangement.track.{t}.take_lane."), "take lane rows in the UI")
        rows = [i for i in H.visible_ids(tree, f"arrangement.track.{t}.take_lane.") if i.count(".") == 4]
        ctx.check(len(rows) == len(pls), f"{len(rows)} take-lane rows in the tree", rows)
        ctx.check(H.state(tree, f"arrangement.track.{t}.header.takes", "checked") is True, "takes toggle checked")
        C.small_shot(ctx, "takes.png")
    with ctx.step("comp a range from a take"):
        pl = pls[0]["id"]
        before = C.track_by_id(C.project(ctx), t)["clips"]
        m.call("playlist_comp", playlist=pl, start=Q, end=2 * Q)
        after = C.track_by_id(C.project(ctx), t)["clips"]
        main_before = [c for c in before if c.get("lane", 0) == 0]
        main_after = [c for c in after if c.get("lane", 0) == 0]
        ctx.check(main_after != main_before, "comping changed the main lane", {"before": len(main_before), "after": len(main_after)})
        covered = any(c["start"] <= Q and c["start"] + c["length"] >= 2 * Q for c in main_after)
        ctx.check(covered, "main lane covers the comped range [1, 2) beats")
    with ctx.step("move a clip between lanes"):
        tk = next(c for c in C.track_by_id(C.project(ctx), t)["clips"] if c.get("lane", 0) != 0)
        m.call("clip_set_lane", clip=tk["id"], lane=0)
        moved = next(c for c in C.track_by_id(C.project(ctx), t)["clips"] if c["id"] == tk["id"])
        ctx.check(moved.get("lane", 0) == 0, "clip_set_lane moved a take to the main lane", moved.get("lane"))
    with ctx.step("hide/show lanes, flatten, undo"):
        m.call("track_set_lanes_shown", track=t, on=False)
        ctx.wait_tree(lambda tt: not H.visible_ids(tt, f"arrangement.track.{t}.take_lane."), "lane rows hidden")
        m.call("track_set_lanes_shown", track=t, on=True)
        m.call("takes_flatten", track=t)
        tr = C.track_by_id(C.project(ctx), t)
        ctx.check(not tr.get("playlists") and tr.get("show_lanes") is False, "flatten removes the lanes", {"playlists": tr.get("playlists"), "show": tr.get("show_lanes")})
        ctx.check(tr["clips"] and all(c.get("lane", 0) == 0 for c in tr["clips"]), "flatten keeps the comp on the main lane", len(tr["clips"]))
        m.call("project_undo")
        tr = C.track_by_id(C.project(ctx), t)
        ctx.check(len(tr.get("playlists", [])) == len(pls), "undo brings the lanes back", len(tr.get("playlists", [])))


def _lane(p, tid, addr):
    tr = C.track_by_id(p, tid)
    lane = next((l for l in tr.get("auto_lanes", []) if l.get("addr") == addr), None)
    pts = [x for x in tr.get("auto_points", []) if lane and x.get("lane") == lane["id"]]
    return lane, sorted(pts, key=lambda x: x["tick"])


@case("automation_draw", cap=60, tags=("edit", "automation"), order=21)
def automation_draw(ctx):
    """Draw automation (volume lane, points, shapes), see it in the UI, render follows it"""
    m = ctx.m
    d = C.demo_song(ctx, bars=2)
    t = d["tracks"][1]
    addr = {"owner": t, "param": 0}
    with ctx.step("lane + points"):
        lane = m.call("auto_lane_add", track=t, addr=addr)["created"]
        pts = [{"tick": 0, "value": 0.0}, {"tick": 2 * Q, "value": 1.0, "shape": "s_curve"}, {"tick": 4 * Q, "value": 0.2, "shape": "step"}, {"tick": 8 * Q, "value": 0.8}]
        m.call("auto_points_add", lane=lane, points=pts)
        l, got = _lane(C.project(ctx), t, addr)
        ctx.require(l is not None, "volume lane in project_get")
        ctx.check([p["tick"] for p in got] == [0, 2 * Q, 4 * Q, 8 * Q], "4 points at the drawn ticks", [p["tick"] for p in got])
        ctx.check([p.get("shape") for p in got][1:3] == ["s_curve", "step"], "point shapes kept", [p.get("shape") for p in got])
    with ctx.step("lane visible in the arrangement"):
        m.call("ui_click", id=f"arrangement.track.{t}.header.automation")
        tree = ctx.wait_tree(lambda tt: H.visible_ids(tt, f"arrangement.track.{t}.auto."), "automation lane row")
        dots = [i for i in H.ids_with_prefix(tree, f"arrangement.track.{t}.auto.{lane}.point.")]
        ctx.check(len(dots) >= 4, f"{len(dots)} breakpoint nodes", dots[:6])
        C.small_shot(ctx, "automation.png")
    with ctx.step("replace a range, undo", cap=20):
        m.call("auto_points_add", lane=lane, points=[{"tick": 3 * Q, "value": 0.5}], replace_from=2 * Q, replace_to=5 * Q)
        _, got = _lane(C.project(ctx), t, addr)
        ctx.check([p["tick"] for p in got] == [0, 3 * Q, 8 * Q], "replace_from/to swaps the range", [p["tick"] for p in got])
        m.call("project_undo")
        _, got = _lane(C.project(ctx), t, addr)
        ctx.check(len(got) == 4, "undo restores the drawn points", len(got))
    with ctx.step("offline render follows the volume curve", cap=60):
        m.call("track_set_mute", track=d["tracks"][0], on=True)  # chords only
        m.call("auto_points_add", lane=lane, points=[{"tick": 0, "value": 0.0, "shape": "hold"}, {"tick": 4 * Q, "value": 1.0, "shape": "hold"}], replace_from=0, replace_to=9 * Q)
        sr, ch, s, r = ctx.render(0, 8 * Q, "auto.wav")
        frames = len(s) // ch
        first = s[: frames // 2 * ch][ch * sr // 10: ch * sr]   # 0.1 s .. 0.5 s: value 0
        second = s[frames // 2 * ch:][ch * sr // 10: ch * sr]  # after beat 4: value 1
        a, b = H.rms_db(first), H.rms_db(second)
        ctx.check(b - a > 30, f"volume 0 -> 1 is audible in the render ({a:.0f} -> {b:.0f} dBFS)", {"first": a, "second": b, "render": r})


@case("automation_record", cap=60, tags=("edit", "automation", "audio"), order=22)
def automation_record(ctx):
    """Arm automation record, play, drag a track fader: points land in the volume lane"""
    m = ctx.m
    ctx.needs_audio()
    d = C.demo_song(ctx, bars=4)
    t = d["tracks"][1]
    gain = f"arrangement.track.{t}.header.gain"
    tree = ctx.tree()
    ctx.require(H.visible(H.find(tree, gain)), "track gain slider visible")
    with ctx.step("record a fader move"):
        m.call("automation_record", on=True, mode="latch")
        ctx.check(m.call("status_get").get("auto_record") is True, "status_get.auto_record on")
        ctx.check(H.state(ctx.tree(), "transport.auto_record", "checked") is True, "transport.auto_record button lit")
        ctx.play(settle=0.3)
        x, y, w, h = H.find(ctx.tree(), gain)["bounds"]
        m.call("ui_drag", **{"from": gain, "to": {"x": x + w * 0.95, "y": y + h / 2}, "steps": 12})
        time.sleep(0.3)
        m.call("ui_drag", **{"from": {"x": x + w * 0.95, "y": y + h / 2}, "to": {"x": x + w * 0.1, "y": y + h / 2}, "steps": 12})
        time.sleep(0.3)
        m.call("transport_stop")
        m.call("automation_record", on=False)
    lane, pts = _lane(C.project(ctx), t, {"owner": t, "param": 0})
    ctx.require(lane is not None, "a volume lane was created by recording")
    ctx.check(len(pts) >= 4, f"{len(pts)} points recorded", len(pts))
    vals = [p["value"] for p in pts]
    ctx.check(max(vals) - min(vals) > 0.3, "recorded values follow the drag up and down", [round(v, 2) for v in vals[:12]])
    ticks = [p["tick"] for p in pts]
    ctx.check(ticks == sorted(ticks) and ticks[-1] > ticks[0], "points move forward in song time", ticks[:6])
    ctx.check(m.call("status_get").get("auto_record") is False, "auto record off again")
