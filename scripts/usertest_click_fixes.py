#!/usr/bin/env python3
"""Click-through fixes and D188–D190: user test over MCP -> docs/tests/click-fixes/{report.md,
results.json, shots/}.

  1. D189: a new set has 8 empty scenes.
  2. Live's view buttons (control bar, right end) switch Arrangement ⇄ Session by mouse.
  3. The Edit menu right of File: Undo / Redo by mouse.
  4. D188: a sample dragged from the browser shows its clip (name, length, waveform) under the
     pointer before it is let go (held drag + screenshot); below the last track a ghost lane;
     Esc or letting go elsewhere makes nothing; letting go on the ghost lane makes the track.
  5. D188 / click-through 2: the same onto a Session slot, and right of the last track a new one.
  6. Session keys: ⌘I inserts a scene, ⇧⌘M a MIDI clip in the selected slot, ⏎ launches it.
  7. D190: Esc leaves a workflow guide.

Launches its own 3DAW (scratch HOME, --offscreen --no-audio --no-plugin-scan, file dialogs on
the MCP stub) from a ReleaseFast build.

    zig build app -Doptimize=ReleaseFast
    python3 -I scripts/usertest_click_fixes.py [--bin zig-out/bin/3daw]
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Q  # noqa: E402
from usertest_click_through import T, P, click, key, menu_pick, wait, make_media, lane_xy, normal, settle  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/click-fixes")
    a = ap.parse_args()
    findings, notes = [], []
    with Session("click-fixes", a.out, a.bin, env={"TDAW_NO_UPDATE_CHECK": "1"}, args=("--offscreen",)) as S:
        run(S, findings, notes)
    return S.write_report(
        "Click-through fixes, D188 drag preview, D189 scenes, D190 Esc in guides",
        "A new set in the default (Live) layout, driven over MCP through the OS input queue (`ui_click`, `ui_drag`, `ui_key`); `project_get` and `ui_get_tree` read the result. A held drag (`ui_drag` with `hold`) stops before the release so the screen can be read and shot mid-drag. The sample is a generated 4-second drum loop in a scratch folder added to the browser's Places.",
        findings, notes)


def main_editor(S):
    return T(S).get("area.main", {}).get("value", {}).get("editor")


def preview(S):
    n = T(S).get("drop.preview")
    return (n or {}).get("value") or {}, n


def tracks(S):
    return normal(P(S))


def run(S, findings, notes):
    m = S.m
    S.lib = make_media(S.scratch)

    # ---- 1. D189: a real new set (audio on, as at a user's first launch) has 8 empty scenes
    new_set(S)
    # the rest runs in the test instance (--no-audio): Live's default set, laid down over MCP
    for name, kind in (("1 MIDI", "midi"), ("2 MIDI", "midi"), ("3 Audio", "audio"), ("4 Audio", "audio")):
        m.call("track_add", name=name, kind=kind)
    for _ in range(8):
        m.call("scene_add")
    settle(S)

    # ---- 2. view buttons
    t = T(S)
    S.check("view buttons", "shown", "transport.view_arr" in t and "transport.view_sess" in t, [k for k in t if k.startswith("transport.view")])
    S.check("view buttons", "arrangement_lit", t.get("transport.view_arr", {}).get("states", {}).get("checked") is True, t.get("transport.view_arr", {}).get("states"))
    click(S, id="transport.view_sess")
    time.sleep(0.2)
    S.check("view buttons", "to_session", main_editor(S) == "session", main_editor(S))
    S.shot("session")
    click(S, id="transport.view_arr")
    time.sleep(0.2)
    S.check("view buttons", "to_arrangement", main_editor(S) == "arrangement", main_editor(S))

    # ---- 3. Edit menu
    n0 = len(tracks(S))
    key(S, "t", cmd=True)
    settle(S)
    n1 = len(tracks(S))
    click(S, id="transport.edit")
    names = [n.get("name") for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith("ctx_menu.item.")]
    S.check("edit menu", "items", [x.split("  ")[0] for x in names] == ["Undo", "Redo", "Cut", "Copy", "Paste", "Duplicate", "Delete", "Select All"], names)
    S.shot("edit-menu")
    menu_pick(S, "Undo")
    settle(S)
    S.check("edit menu", "undo", n1 == n0 + 1 and len(tracks(S)) == n0, f"tracks {n0} → ⌘T {n1} → Edit ▸ Undo {len(tracks(S))}")
    click(S, id="transport.edit")
    menu_pick(S, "Redo")
    settle(S)
    S.check("edit menu", "redo", len(tracks(S)) == n1, f"Edit ▸ Redo: {len(tracks(S))}")
    key(S, "z", cmd=True)
    settle(S)

    # ---- 4. D188 in the arrangement
    m.call("dialog_answer", paths=[S.lib])
    click(S, id="browser.place.add_folder")
    it = wait(lambda: next((k for k, n in T(S).items() if k.startswith("browser.item.") and n["name"] == "beat.wav"), None), 5)
    S.check("browser", "sample_listed", bool(it), it)
    if not it:
        return
    trs = tracks(S)
    aud = next(t for t in trs if t["name"] == "3 Audio")
    x, y = lane_xy(S, aud["id"], 4 * Q + Q // 8)  # just past beat 5: the preview snaps to it
    m.call("ui_drag", **{"from": {"id": it}, "to": {"x": x, "y": y}, "steps": 10, "hold": True})
    time.sleep(0.3)
    pv, node = preview(S)
    S.check("D188 lane", "preview_on_lane", pv.get("kind") == "lane" and pv.get("track") == aud["id"], pv)
    S.check("D188 lane", "snapped", pv.get("at") is not None and pv["at"] % (Q // 4) == 0 and abs(pv["at"] - 4 * Q) <= 4 * Q, f"at {pv.get('at')} (on the grid, near the pointer)")
    at_shown = pv.get("at")
    S.check("D188 lane", "length_and_waveform", pv.get("length") == 8 * Q and pv.get("waveform") is True, f"length {pv.get('length')} (4 s at 120 BPM = {8 * Q}), waveform {pv.get('waveform')}")
    S.shot("drag-preview-on-lane")
    S.check("D188 lane", "nothing_placed_yet", not aud["clips"] and not by(S, aud["id"])["clips"], "no clip before the release")
    key(S, "escape")
    m.call("ui_hover", x=x, y=y)
    time.sleep(0.2)
    S.check("D188 lane", "esc_cancels", not by(S, aud["id"])["clips"] and len(tracks(S)) == len(trs), f"clips {len(by(S, aud['id'])['clips'])}, tracks {len(tracks(S))}")

    # the ghost lane under the last track
    last = trs[-1]
    lb = T(S)[f"arrangement.track.{last['id']}.lane"]["bounds"] if f"arrangement.track.{last['id']}.lane" in T(S) else T(S)[f"arrangement.track.{last['id']}"]["bounds"]
    gy = lb[1] + lb[3] + 12
    gx = x
    m.call("ui_drag", **{"from": {"id": it}, "to": {"x": gx, "y": gy}, "steps": 10, "hold": True})
    time.sleep(0.3)
    pv, node = preview(S)
    S.check("D188 new lane", "ghost_lane", pv.get("kind") == "new_lane", pv)
    S.shot("drag-preview-new-lane")
    key(S, "escape")
    m.call("ui_hover", x=gx, y=gy)
    time.sleep(0.2)
    S.check("D188 new lane", "esc_no_track", len(tracks(S)) == len(trs), f"tracks {len(trs)} → {len(tracks(S))}")
    # leave the lane (onto the track headers) and let go: no track
    hb = T(S).get(f"arrangement.track.{last['id']}.header", {}).get("bounds") or T(S)[f"arrangement.track.{last['id']}"]["bounds"]
    m.call("ui_drag", **{"from": {"id": it}, "to": {"x": hb[0] + hb[2] / 2, "y": gy}, "via": [{"x": gx, "y": gy}], "steps": 8})
    settle(S)
    S.check("D188 new lane", "left_lane_no_track", len(tracks(S)) == len(trs), f"let go over the headers: tracks {len(trs)} → {len(tracks(S))}")
    # let go on the ghost lane: the track, with the clip
    m.call("ui_drag", **{"from": {"id": it}, "to": {"x": gx, "y": gy}, "steps": 10})
    ok = wait(lambda: len(tracks(S)) == len(trs) + 1, 5)
    nt = tracks(S)[-1] if ok else {}
    S.check("D188 new lane", "drop_makes_track", bool(ok) and len(nt.get("clips", [])) == 1, f"tracks {len(trs)} → {len(tracks(S))}, new {nt.get('name')} clips {[c.get('name') for c in nt.get('clips', [])]}")
    S.check("D188 new lane", "track_under_last", bool(ok) and [t["name"] for t in tracks(S)][:-1] == [t["name"] for t in trs], [t["name"] for t in tracks(S)])
    S.shot("dropped-on-new-lane")
    # let go on a lane: the clip where the preview was
    m.call("ui_drag", **{"from": {"id": it}, "to": {"x": x, "y": y}, "steps": 10})
    ok = wait(lambda: by(S, aud["id"])["clips"], 5)
    c = (by(S, aud["id"])["clips"] or [{}])[0]
    S.check("D188 lane", "drop_where_shown", c.get("start") == at_shown and c.get("length") == 8 * Q, f"clip at {c.get('start')} (preview {at_shown}), length {c.get('length')}")

    # ---- 5. D188 / click-through 2: Session slots
    click(S, id="transport.view_sess")
    time.sleep(0.2)
    sc = [s["id"] for s in P(S)["scenes"]]
    a4 = next(t for t in tracks(S) if t["name"] == "4 Audio")
    sid = f"session.track.{a4['id']}.slot.{sc[1]}"
    m.call("ui_drag", **{"from": {"id": it}, "to": {"id": sid}, "steps": 10, "hold": True})
    time.sleep(0.3)
    pv, _ = preview(S)
    S.check("D188 slot", "preview_in_slot", pv.get("kind") == "slot" and pv.get("track") == a4["id"] and pv.get("scene") == sc[1], pv)
    S.shot("drag-preview-slot")
    key(S, "escape")
    m.call("ui_hover", id=sid)
    m.call("ui_drag", **{"from": {"id": it}, "to": {"id": sid}, "steps": 10})
    cid = wait(lambda: T(S).get(sid, {}).get("value", {}).get("clip"), 5)
    S.check("D188 slot", "drop_fills_slot", bool(cid), f"{sid}: clip {cid}")
    # right of the last column: a ghost column, a new track with the clip in that scene
    last_col = tracks(S)[-1]
    lc = T(S)[f"session.track.{last_col['id']}.slot.{sc[2]}"]["bounds"]
    nx, ny = lc[0] + lc[2] * 1.5 + 2, lc[1] + lc[3] / 2
    m.call("ui_drag", **{"from": {"id": it}, "to": {"x": nx, "y": ny}, "steps": 10, "hold": True})
    time.sleep(0.3)
    pv, _ = preview(S)
    S.check("D188 slot", "ghost_column", pv.get("kind") == "new_column" and pv.get("scene") == sc[2], pv)
    S.shot("drag-preview-new-column")
    key(S, "escape")
    m.call("ui_hover", x=nx, y=ny)
    n_before = len(tracks(S))
    m.call("ui_drag", **{"from": {"id": it}, "to": {"x": nx, "y": ny}, "steps": 10})
    ok = wait(lambda: len(tracks(S)) == n_before + 1, 5)
    nt = tracks(S)[-1]
    sid2 = f"session.track.{nt['id']}.slot.{sc[2]}"
    S.check("D188 slot", "new_column_track", bool(ok) and bool(T(S).get(sid2, {}).get("value", {}).get("clip")), f"tracks {n_before} → {len(tracks(S))}, {sid2}")
    S.shot("session-after-drops")

    # ---- 6. Session keys
    midi = next(t for t in tracks(S) if t["name"] == "1 MIDI")
    click(S, id=f"session.track.{midi['id']}.slot.{sc[0]}")
    n_sc = len(P(S)["scenes"])
    key(S, "i", cmd=True)
    settle(S)
    sc2 = [s["id"] for s in P(S)["scenes"]]
    S.check("session keys", "cmd_i_inserts_scene", len(sc2) == n_sc + 1 and sc2[0] == sc[0] and sc2[2] == sc[1], f"scenes {n_sc} → {len(sc2)} (new one second)")
    key(S, "m", cmd=True, shift=True)
    settle(S)
    slot = f"session.track.{midi['id']}.slot.{sc2[1]}"
    cid = T(S).get(slot, {}).get("value", {}).get("clip", 0)
    S.check("session keys", "shift_cmd_m_midi_clip", cid != 0, f"{slot}: clip {cid}")
    key(S, "return")
    def launched():
        m.call("engine_advance", samples=2400)
        return next((x for x in m.call("status_get")["session"] if x["track"] == midi["id"] and (x.get("playing") or x.get("queued"))), None)
    st = wait(launched, 3) or {}
    S.check("session keys", "return_launches", st.get("playing") == cid or st.get("queued") == cid, st)
    m.call("transport_stop")
    click(S, id="transport.view_arr")

    # ---- 7. D190
    click(S, id="transport.help")
    menu_pick(S, "Guide: Make a track")
    time.sleep(0.3)
    on = lambda: [k for k, n in T(S).items() if k in ("guide.skip", "guide.exit") and n["states"].get("visible")]
    S.check("D190", "guide_open", bool(on()), on())
    key(S, "escape")
    S.check("D190", "esc_leaves", not on(), on())
    click(S, id="transport.help")
    names = [n.get("name") for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith("ctx_menu.item.")]
    S.check("D190", "resume_offered", any((x or "").startswith("Resume") for x in names), names)
    key(S, "escape")

    findings += [
        "D188: the dragged sample's clip outline, name, length and waveform show under the pointer at the snapped beat; the ghost lane and ghost column appear only while the pointer is there, and only a release there makes a track.",
        "D189: a new set opens with 8 empty scenes, so the Session view has slots to fill at once.",
        "D190: Esc leaves a workflow guide; Resume in the ? menu brings it back.",
        "Live's two view buttons and an Edit menu give the mouse paths the click-through test found missing.",
    ]
    notes += ["Clip View ⌘I (Insert Warp Marker) and ⇧⌘I (Insert Transient) are covered by the unit test `clip view: transients …` (src/ui/clip_view_test.zig).",
              "The waveform in the preview is read from the file when the drag starts (Places files; up to 64 MB). An online sound not yet downloaded shows a one-bar outline with its name."]


def new_set(S):
    """A launch with audio on (no --no-audio) and no prefs: the set a user gets."""
    import signal, subprocess
    from usertest_lib import REPO
    from theme_shots import Mcp
    home = os.path.join(S.scratch, "home-new-set")
    os.makedirs(home, exist_ok=True)
    logp = os.path.join(home, "app.log")
    env = dict(os.environ, HOME=home, TDAW_DIALOGS="stub", TDAW_NO_UPDATE_CHECK="1")
    p = subprocess.Popen([os.path.abspath(S.binary), "--offscreen", "--no-plugin-scan"], stdout=open(logp, "w"), stderr=subprocess.STDOUT, env=env, cwd=REPO)
    try:
        def port_of():
            text = open(logp, errors="replace").read()
            if "MCP server at" not in text:
                return None
            return int(text.split("MCP server at ", 1)[1].split()[0].rsplit(":", 1)[1].split("/")[0])
        port = wait(port_of, 60)
        if port is None:
            return S.check("new set", "launched", False, open(logp, errors="replace").read()[-600:])
        mm = Mcp(port)
        mm.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "click-fixes", "version": "0"}})
        p_ = mm.call("project_get")
        S.check("new set", "eight_scenes", len(p_["scenes"]) == 8, f"{len(p_['scenes'])} scenes: {[x['name'] for x in p_['scenes']]}")
        S.check("new set", "starter_tracks", [t["name"] for t in normal(p_)] == ["1 MIDI", "2 MIDI", "3 Audio", "4 Audio"], [t["name"] for t in normal(p_)])
        mm.call("ui_click", id="transport.view_sess")
        time.sleep(0.3)
        tr = {n["id"]: n for n in mm.call("ui_get_tree")["nodes"]}
        S.check("new set", "session_shows_8_rows", sum(1 for k in tr if k.startswith("session.scene.") and k.endswith(".launch")) == 8, "scene launchers drawn")
        S.n_shot += 1
        fn = f"{S.n_shot:02d}-new-set-session-8-scenes.png"
        mm.shot(os.path.join(S.out, "shots", fn))
        S.shots.append(fn)
    finally:
        p.send_signal(signal.SIGINT)
        try:
            p.wait(timeout=15)
        except Exception:
            p.kill()


def by(S, tid):
    return next(t for t in P(S)["tracks"] if t["id"] == tid)


if __name__ == "__main__":
    sys.exit(main())
