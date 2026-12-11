#!/usr/bin/env python3
"""Radial one-stroke branch menu (radial rev 2): user test and A/B over MCP -> docs/tests/radial/.

Launches its own 3DAW (scratch HOME, --no-audio --no-plugin-scan) and picks menu items the way
Jorik would with the mouse:

  * one held right-button stroke (Control held = the right button on macOS) from the press point
    through the parent pill to the leaf: clip Colour ▸ Mint, track header Track colour ▸ Green,
    Customize ▸ Look ▸ Console (two levels, one stroke), and a fast flick (one move per leg);
  * releasing on a sub-level runs nothing and leaves the menu open; coming back steps back;
  * the shapes are stable: the same leaf sits at the same place on every open;
  * near the window edge the branches stay inside the window.

A/B, the same choices made three ways in the same build:
  A1 the list (cascading) menu: right-click, click the parent, click the leaf;
  A2 the radial with clicks (rev 1 habit): right-click, click the pill, click the leaf;
  B  the radial with one stroke (rev 2).
Measured: input events, pointer travel (pt), MCP wall time, and whether the right thing happened.

    python3 -I scripts/usertest_radial.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q  # noqa: E402
from theme_shots import write_wav, synth  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/radial")
    a = ap.parse_args()
    findings = [
        'Added for this test (small): `ui_drag` takes `via` waypoints, so one MCP call is one bent held stroke (Control held = the right button); the `ctx_menu` tree value gains `cx`, `cy` (the hub, which near an edge differs from the press point `x`, `y`).',
    ]
    with Session("radial", a.out, a.bin) as S:
        run(S, findings)
    return S.write_report("Radial one-stroke branch menu",
                          "Three audio tracks (Drums, Bass, Pad) with one clip each, the default layout, the radial menu style (D89 default). A stroke is a `ui_drag` with Control held (= the right button, as on macOS) and `via` waypoints, so the press, every move and the release go through the OS input queue exactly as a held right-button drag does. MCP wall time counts UI frames (each pointer move of a stroke is one frame, 8 per leg), not hand speed: the stroke's real advantage is fewer separate aims (events), shown with the pointer travel.",
                          findings)


def dist(pts):
    return sum(math.hypot(b[0] - a[0], b[1] - a[1]) for a, b in zip(pts, pts[1:]))


def run(S, findings):
    m = S.m
    try:
        m.call("ui_menu_style", style="radial")
    except RuntimeError:
        pass
    tracks = []
    for nm, kind, col in (("Drums", "drums", 0xFF5A4F), ("Bass", "bass", 0x4C9BFF), ("Pad", "pad", 0x9B7BFF)):
        p = os.path.join(S.scratch, kind + ".wav")
        write_wav(p, synth(kind, seconds=4.0))
        media = m.call("media_import", path=p)["media"]
        tid = m.call("track_add", name=nm, color=col)["created"]
        clip = m.call("clip_add", track=tid, media=media, start=0, length=8 * Q, name=kind)["created"]
        tracks.append((tid, clip))
    time.sleep(0.4)

    def tree():
        return S.tree()

    def clip_node(cid, t=None):
        t = t or tree()
        return next((n for i, n in t.items() if i.endswith(f".clip.{cid}")), None)

    def item(name, t=None):
        t = t or tree()
        for i, n in t.items():
            if i.startswith("ctx_menu.item.") and n.get("name", "").startswith(name):
                return i, n
        return None, None

    def centre(n):
        x, y, w, h = n["bounds"]
        return (x + w / 2, y + h / 2)

    def menu():
        return (tree().get("ctx_menu") or {}).get("value")

    def escape():
        for _ in range(4):
            if not menu():
                return
            m.call("ui_key", key="escape")

    def clip_color(t, cid):
        tr = next(x for x in m.call("project_get")["tracks"] if x["id"] == t)
        return next(c for c in tr["clips"] if c["id"] == cid).get("color")

    def track_color(t):
        return next(x for x in m.call("project_get")["tracks"] if x["id"] == t).get("color")

    def look():
        try:
            return m.call("ui_theme_get").get("id")
        except Exception:
            return None

    def plan(press, path_names):
        """Open the menu at `press` with a plain right-click, hover the path (no button: the
        branches open as they would under the stroke) and read each pill's centre. Returns the
        centre and the anchors, then closes the menu."""
        m.call("ui_right_click", x=press[0], y=press[1])
        mv = menu() or {}
        pts = [(mv.get("cx", mv.get("x", press[0])), mv.get("cy", mv.get("y", press[1])))]
        ids = []
        for nm in path_names:
            i, n = item(nm)
            if not n:
                escape()
                return None, ids
            ids.append(i)
            c = centre(n)
            pts.append(c)
            m.call("ui_hover", x=c[0], y=c[1])
        escape()
        return pts, ids

    def stroke(press, pts, steps=8):
        """One held right-button stroke: press at `press`, through every point of `pts` but the last
        (the hub, then each pill), release on the leaf (its centre is past the pick radius)."""
        return m.call("ui_drag", **{"from": {"x": press[0], "y": press[1]}, "to": {"x": pts[-1][0], "y": pts[-1][1]},
                                    "via": [{"x": p[0], "y": p[1]} for p in pts[:-1]], "modifiers": {"ctrl": True}, "steps": steps})

    def clicks(press, path_names, tm):
        m.call("ui_right_click", x=press[0], y=press[1])
        tm.step("right-click")
        pos = [press]
        for nm in path_names:
            i, n = item(nm)
            if not n:
                return pos, False
            c = centre(n)
            m.call("ui_click", x=c[0], y=c[1])
            tm.step(f"click {nm}")
            pos.append(c)
        return pos, True

    # ---------------------------------------------------------------- 1. clip Colour ▸ Mint, one stroke
    tid, cid = tracks[1]
    cn = clip_node(cid)
    press = (cn["bounds"][0] + cn["bounds"][2] * 0.4, cn["bounds"][1] + cn["bounds"][3] * 0.6)
    pts, ids = plan(press, ["Colour", "Mint"])
    S.check("stroke", "plan.clip_colour_mint", pts is not None and len(pts) == 3, f"anchors {[(round(x), round(y)) for x, y in (pts or [])]}; ids {ids}")
    S.data["clip_mint_ids"] = ids
    c0 = clip_color(tid, cid)
    if pts:
        m.call("ui_drag", **{"from": {"x": press[0], "y": press[1]}, "to": {"x": pts[1][0], "y": pts[1][1]}, "modifiers": {"ctrl": True}, "hold": True})
        S.shot("stroke-held-at-colour")
        m.call("ui_key", key="escape")
        escape()
        tb = Timer("B: one right-button stroke")
        stroke(press, pts)
        tb.step("press–drag–release")
        tb.stop()
        c1 = clip_color(tid, cid)
        okb = c1 != c0 and menu() is None
        S.check("stroke", "stroke.clip_colour_mint", okb, f"clip colour {c0} -> {c1}; menu closed {menu() is None}")
        S.shot("stroke-clip-mint-done")
        travel_b = dist(pts)
        # A2: radial with clicks
        m.call("project_undo")
        ta2 = Timer("A2: radial, clicks")
        pos, ok = clicks(press, ["Colour", "Mint"], ta2)
        ta2.stop()
        oka2 = ok and clip_color(tid, cid) == c1
        escape()
        travel_a2 = dist(pos)
        # A1: list menu
        m.call("project_undo")
        m.call("ui_menu_style", style="list")
        ta1 = Timer("A1: list menu, clicks")
        pos1, ok = clicks(press, ["Colour", "Mint"], ta1)
        ta1.stop()
        S.shot("list-clip-colour")
        oka1 = ok and clip_color(tid, cid) == c1
        escape()
        travel_a1 = dist(pos1)
        m.call("ui_menu_style", style="radial")
        S.check("A/B", "ab.clip_mint_all_paths_agree", oka1 and oka2 and okb, f"list {oka1}, radial clicks {oka2}, stroke {okb}")
        S.ab("Clip ▸ Colour ▸ Mint", ta1.as_dict(oka1), tb.as_dict(okb),
             "B. One gesture instead of three, and the hand never stops: the leaf is a fixed direction from the press, so it can be learnt as a shape (the list's position depends on where the click lands near an edge).",
             {"A1 list: events / travel": f"{len(ta1.steps)} / {travel_a1:.0f} pt / {ta1.seconds:.2f} s", "A2 radial clicks: events / travel": f"{len(ta2.steps)} / {travel_a2:.0f} pt / {ta2.seconds:.2f} s", "B stroke: events / travel": f"1 / {travel_b:.0f} pt / {tb.seconds:.2f} s"})
        S.data["ab_clip_mint"] = {"A1": ta1.as_dict(oka1), "A2": ta2.as_dict(oka2), "B": tb.as_dict(okb), "travel": [travel_a1, travel_a2, travel_b]}

    # ---------------------------------------------------------------- 2. stable shapes
    pts2, _ = plan(press, ["Colour", "Mint"])
    same = pts2 is not None and pts is not None and all(abs(a[0] - b[0]) < 0.5 and abs(a[1] - b[1]) < 0.5 for a, b in zip(pts, pts2))
    S.check("shape", "shape.stable_across_opens", same, f"first {[(round(x), round(y)) for x, y in pts or []]} again {[(round(x), round(y)) for x, y in pts2 or []]}")
    if pts:
        v = [(pts[k + 1][0] - pts[k][0], pts[k + 1][1] - pts[k][1]) for k in range(len(pts) - 1)]
        out = all(math.hypot(pts[k + 1][0] - pts[0][0], pts[k + 1][1] - pts[0][1]) > math.hypot(pts[k][0] - pts[0][0], pts[k][1] - pts[0][1]) for k in range(len(pts) - 1))
        turn = [abs(math.degrees(math.atan2(v[k][0] * v[k + 1][1] - v[k][1] * v[k + 1][0], v[k][0] * v[k + 1][0] + v[k][1] * v[k + 1][1]))) for k in range(len(v) - 1)]
        S.check("shape", "shape.outward", out and all(tt < 90 for tt in turn), f"every leg ends further out; turns {[round(tt) for tt in turn]}°")

    # ---------------------------------------------------------------- 3. header Track colour ▸ Green
    tid0 = tracks[0][0]
    hid = f"arrangement.track.{tid0}.header"
    hn = tree().get(hid)
    if hn:
        # on the track's name (Live's track menu); since D117 the header's centre holds the I/O
        # column, whose controls take the click
        hp = (hn["bounds"][0] + 54, hn["bounds"][1] + 10)
        p3, ids3 = plan(hp, ["Track colour", "Green"])
        t0 = track_color(tid0)
        # what a hand does first: press on the header, drag straight to the drawn pill, then the leaf
        if p3:
            stroke(hp, p3[1:])
        td = track_color(tid0)
        mv = menu()
        S.check("edges", "edge.header_direct_stroke", td != t0, f"press at the header {tuple(round(v) for v in hp)}, hub at {tuple(round(v) for v in p3[0]) if p3 else None}: colour {t0} -> {td}; menu left open {mv}")
        if td == t0:
            S.shot("edge-header-direct-stroke-misfires")
            findings.append(f"**Radial, near the window edge (bigger, design call):** on a track header the hub is clamped {round(p3[0][0] - hp[0])}, {round(p3[0][1] - hp[1])} pt away from the press, but a held stroke is still measured from the hub. The press point itself already lies in the Customize wedge, so pressing on the header and dragging straight to the drawn Track colour pill opens Customize ▸ Show instead. Going to the hub first works. A fix that reads the stroke relative to the press (the hub offset added to every sample) passes a new corner test but breaks two existing gesture tests that aim at the drawn pills: it is a choice between aiming at what is drawn and a shape that works anywhere. Patch: side-session-notes/usertests-radial-press-relative.patch.")
        escape()
        m.call("project_undo") if td != t0 else None
        if p3:
            stroke(hp, p3)
        t1 = track_color(tid0)
        S.check("stroke", "stroke.header_track_colour_green_via_hub", p3 is not None and t1 != t0, f"track colour {t0} -> {t1}; path {ids3} anchors {[(round(x), round(y)) for x, y in (p3 or [])]}")
        S.shot("stroke-header-green")
    else:
        S.check("stroke", "stroke.header_present", False, f"no {hid}")

    # ---------------------------------------------------------------- 4. two levels, one stroke: Customize ▸ Look ▸ Console
    mid = (900, 520)
    l0 = look()
    p4, ids4 = plan(mid, ["Customize", "Look", "Console"])
    if p4:
        tb = Timer("B: one stroke, two levels")
        stroke(mid, p4)
        tb.step("press–drag–release")
        tb.stop()
        l1 = look()
        okb = l1 is not None and "console" in str(l1).lower()
        S.check("stroke", "stroke.two_levels_customize_look_console", okb, f"look {l0} -> {l1}; ids {ids4}")
        S.shot("stroke-two-levels-console")
        m.call("ui_theme_set", id=l0 or "classic")
        ta2 = Timer("A2: radial, clicks")
        pos, ok = clicks(mid, ["Customize", "Look", "Console"], ta2)
        ta2.stop()
        oka2 = ok and "console" in str(look()).lower()
        escape()
        m.call("ui_theme_set", id=l0 or "classic")
        m.call("ui_menu_style", style="list")
        ta1 = Timer("A1: list menu, clicks")
        pos1, ok = clicks(mid, ["Customize", "Look", "Console"], ta1)
        ta1.stop()
        oka1 = ok and "console" in str(look()).lower()
        S.shot("list-customize-look")
        escape()
        m.call("ui_theme_set", id=l0 or "classic")
        m.call("ui_menu_style", style="radial")
        S.ab("Customize ▸ Look ▸ Console (two levels)", ta1.as_dict(oka1), tb.as_dict(okb),
             "B. Two levels deep is still one gesture; with clicks it is four. Travel is about the same, but the stroke needs no stop to aim at each level.",
             {"A1 list: events / travel": f"{len(ta1.steps)} / {dist(pos1):.0f} pt / {ta1.seconds:.2f} s", "A2 radial clicks: events / travel": f"{len(ta2.steps)} / {dist(pos):.0f} pt / {ta2.seconds:.2f} s", "B stroke: events / travel": f"1 / {dist(p4):.0f} pt / {tb.seconds:.2f} s"})
    else:
        S.check("stroke", "plan.customize_look_console", False, f"path not found: {ids4}")

    # ---------------------------------------------------------------- 5. fast flick (one move per leg)
    tid2, cid2 = tracks[2]
    cn2 = clip_node(cid2)
    press2 = (cn2["bounds"][0] + cn2["bounds"][2] * 0.4, cn2["bounds"][1] + cn2["bounds"][3] * 0.6)
    p5, _ = plan(press2, ["Colour", "Mint"])
    cc0 = clip_color(tid2, cid2)
    if p5:
        stroke(press2, p5, steps=1)
    cc1 = clip_color(tid2, cid2)
    S.check("stroke", "flick.one_move_per_leg", cc1 != cc0, f"clip colour {cc0} -> {cc1}")

    # ---------------------------------------------------------------- 6. release on a sub-level: nothing runs, menu stays
    if pts:
        cc = clip_color(tid, cid)
        m.call("ui_drag", **{"from": {"x": press[0], "y": press[1]}, "to": {"x": pts[1][0], "y": pts[1][1]}, "modifiers": {"ctrl": True}})
        mv = menu()
        S.check("stroke", "release_on_sublevel.no_action", mv is not None and clip_color(tid, cid) == cc, f"menu {mv}; colour unchanged {clip_color(tid, cid) == cc}")
        S.shot("released-on-colour")
        escape()
        # back-step: out to Colour, then back towards the centre, release there
        m.call("ui_drag", **{"from": {"x": press[0], "y": press[1]}, "to": {"x": press[0] + 2, "y": press[1] + 2}, "via": [{"x": pts[1][0], "y": pts[1][1]}], "modifiers": {"ctrl": True}})
        mv = menu() or {}
        S.check("stroke", "back_step.to_top_level", mv.get("depth") == 0 and clip_color(tid, cid) == cc, f"depth after coming back {mv.get('depth')}")
        escape()

    # ---------------------------------------------------------------- 7. window edges
    W, H = 1440, 900
    for nm, pt in (("bottom-right", (W - 12, H - 40)), ("top-left", (14, 120))):
        m.call("ui_right_click", x=pt[0], y=pt[1])
        i, n = item("Customize")
        if n:
            m.call("ui_hover", x=centre(n)[0], y=centre(n)[1])
            i2, n2 = item("Look")
            if n2:
                m.call("ui_hover", x=centre(n2)[0], y=centre(n2)[1])
        t = tree()
        boxes = [n["bounds"] for k, n in t.items() if k.startswith("ctx_menu.item.")]
        inside = all(b[0] >= 0 and b[1] >= 0 and b[0] + b[2] <= W + 0.5 and b[1] + b[3] <= H + 0.5 for b in boxes)
        S.check("edges", f"edge.{nm}.inside_window", boxes and inside, f"{len(boxes)} items, all inside {inside}")
        S.shot(f"edge-{nm}")
        mv = menu() or {}
        S.data[f"edge_{nm}"] = {"press": pt, "hub": (mv.get("cx"), mv.get("cy"))}
        escape()


if __name__ == "__main__":
    sys.exit(main())
