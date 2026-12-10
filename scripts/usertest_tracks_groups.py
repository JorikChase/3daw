#!/usr/bin/env python3
"""D121: track reordering and group tracks as in Live — user test over MCP -> docs/tests/tracks-groups/.

One 3DAW (scratch HOME, `--no-audio --no-plugin-scan`) is driven like a user through the OS input
queue (ui_click / ui_drag / ui_key): drag one and several track headers with a drop line, into and
out of a group, ⌘G / ⇧⌘G, nesting, fold / unfold with the members' clips summarised in the group
lane, the half-lit group Solo, reordering in the mixer (Edit + Mix) and in the Session view, the
3DAW Default layout (headers on the left) and auto-scroll near the edge. Offline renders prove the
group bus sums its members (and that a group's fader and mute act on the sum).

    python3 -I scripts/usertest_tracks_groups.py [--bin zig-out/bin/3daw]

The A/B replays the same task with the controls 3DAW had before D121 (they are still there: ⌘G on
one track, the Output chooser) against the D121 path, counting user steps and wall time.
"""
import argparse, math, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav, diff_db, fmt_db, peak_db  # noqa: E402

Q = 705600
BAR = 4 * Q
SR = 48000


def tone(freq, seconds=4.0, amp=0.2):
    return [amp * math.sin(2 * math.pi * freq * i / SR) for i in range(int(seconds * SR))]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    args = ap.parse_args()
    out = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "docs", "tests", "tracks-groups")
    with Session("tracks-groups", out, binary=args.bin) as S:
        run(S)
    findings = [
        "Live 12 manual sections followed: §6.1 item 11 (drag tracks above / below others), §18.2 Arranging Tracks (dragging a non-adjacent selection closes it up), §18.3 Group Tracks (Group / Ungroup, ⌘G / ⇧⌘G, drag into / out of groups, nesting, the Unfold button, the clips overview in the group lane, the half-coloured Solo of a group holding a soloed track, members routed to the group), §18.4 (returns and Main at the bottom), §42.19 Commands for Tracks (shortcuts).",
        "Not stated in the manual, 3DAW's choice: the new group takes the topmost selected track's place and colour and is called \"Group\"; dropping on the middle of a group's title puts the tracks at the end of the group; ⇧⌘G on a member (not a group) takes it out of its group.",
        "Session view: only audio / MIDI columns are shown (group columns with group slots, §18.3, are not drawn yet), so a Session drag reorders columns and keeps each track's group.",
        "Pre-D121 ⌘G put only the selected track into a new group; adding more members meant choosing the group in each track's Output chooser, which left them wherever they were in the list (Live keeps members under their group). Reordering tracks had no UI at all (MCP `track_move` only).",
    ]
    sys.exit(S.write_report("D121 track reordering and group tracks", INTRO, findings))


INTRO = ("Song: five audio tracks (Kick 110 Hz, Snare 220 Hz, Hat 440 Hz, Bass 55 Hz, Pad 330 Hz, a sine each, 4 s from bar 1), "
         "return A, Main. Workspaces: Arrange + Session (D117, headers on the right), its Session view (Tab), Edit + Mix (its mixer, ⌘=) and 3DAW Default "
         "(headers on the left). Every input goes through the OS event queue, as a mouse and keyboard would. "
         "Clean-room: Live behaviour from the Live 12 manual only (sections listed under Findings).")


def run(S):
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    names = ["Kick", "Snare", "Hat", "Bass", "Pad"]
    freqs = [110, 220, 440, 55, 330]
    colors = [0xf2a33a, 0xe5584f, 0x4c9bff, 0x9b7bff, 0x3fbf7f]
    ids = {}
    for k, (n, f) in enumerate(zip(names, freqs)):
        p = os.path.join(S.scratch, f"{n}.wav")
        write_wav(p, tone(f))
        media = m.call("media_import", path=p)["media"]
        t = m.call("track_add", name=n, color=colors[k])["created"]
        m.call("clip_add", track=t, media=media, start=0, length=8 * Q, name=n)
        ids[n] = t
    r = m.call("track_add", name="A Reverb")["created"]
    m.call("track_set_role", track=r, role="ret")
    ids["A Reverb"] = r
    # D116: a new project starts with one MIDI and one audio track: drop them for a clean list
    for t in m.call("project_get")["tracks"]:
        if t["id"] not in ids.values() and t.get("role", "normal") != "main":
            m.call("track_remove", track=t["id"])
    ids["Main"] = next(t["id"] for t in m.call("project_get")["tracks"] if t.get("role") == "main")
    S.flush()

    def tracks():
        return m.call("project_get")["tracks"]

    def order():
        tr = tracks()
        byid = {t["id"]: t for t in tr}

        def depth(t):
            d, up, hops = 0, t.get("parent", 0), 0
            while up and hops < 64:
                d += 1
                up = byid.get(up, {}).get("parent", 0)
                hops += 1
            return d
        return " ".join(">" * depth(t) + t["name"] for t in tr)

    def hdr(name_or_id):
        tid = ids.get(name_or_id, name_or_id)
        return f"arrangement.track.{tid}.header"

    def title(name_or_id):
        """A point on the track's name strip (the tree's header node spans the whole header)."""
        t = S.tree()
        b = t[hdr(name_or_id)]["bounds"]
        top = t["arrangement"]["bounds"][1]
        return {"x": b[0] + 40, "y": max(b[1], top) + 10}  # the visible part (scrolled rows go under the ruler)

    def row(tree, name_or_id, u):
        tid = ids.get(name_or_id, name_or_id)
        b = tree[f"arrangement.track.{tid}"]["bounds"]
        h = tree[hdr(tid)]["bounds"]
        return {"x": h[0] + h[2] / 2, "y": b[1] + b[3] * u}

    def drag(src, to, hold=False, mods=None):
        if isinstance(src, str) and src.startswith("arrangement.track.") and src.endswith(".header"):
            src = title(int(src.split(".")[2]))
        a = {"from": src, "to": to, "steps": 12, "hold": hold}
        if mods:
            a["modifiers"] = mods
        m.call("ui_drag", **a)
        time.sleep(0.15)

    def held(src, to, shot):
        """Hold the drag at `to` for a screenshot (drop line / outline), cancel it with a click on
        the dragged title (a new press ends a held drag), then do the drag for real."""
        drag(src, to, hold=True)
        S.shot(shot)
        p = title(int(src.split(".")[2])) if src.startswith("arrangement.track.") else src
        if isinstance(p, dict):
            m.call("ui_click", x=p["x"], y=p["y"])
        else:
            m.call("ui_click", id=p)
        time.sleep(0.15)
        drag(src, to)

    def click(node, **mods):
        pt = title(int(node.split(".")[2])) if node.startswith("arrangement.track.") and node.endswith(".header") else None
        if mods:  # ui_click has no modifiers: a drag that does not move, keys held
            m.call("ui_drag", **{"from": pt or node, "to": pt or node, "steps": 1, "modifiers": mods})
        elif pt:
            m.call("ui_click", x=pt["x"], y=pt["y"])
        else:
            m.call("ui_click", id=node)
        time.sleep(0.1)

    def vis(t, node):
        return bool((t.get(node) or {}).get("states", {}).get("visible", False))

    def key(k, **mods):
        m.call("ui_key", key=k, **mods)
        time.sleep(0.15)

    S.check("setup", "order.start", order() == "Kick Snare Hat Bass Pad A Reverb Main", order())
    S.shot("start")

    # ---- 1. drag one header (headers on the right)
    t = S.tree()
    to = row(t, "Kick", 0.15)
    held(hdr("Pad"), to, "drag-pad-above-kick-drop-line")
    S.check("reorder", "one.pad_to_top", order() == "Pad Kick Snare Hat Bass A Reverb Main", order())
    key("z", cmd=True)
    S.check("reorder", "one.undo_one_step", order() == "Kick Snare Hat Bass Pad A Reverb Main", order())
    key("z", cmd=True, shift=True)
    S.check("reorder", "one.redo", order() == "Pad Kick Snare Hat Bass A Reverb Main", order())

    # ---- 2. several (non-adjacent) selected: they close up at the drop (§18.2)
    click(hdr("Kick"))
    click(hdr("Hat"), cmd=True)
    t = S.tree()
    to = row(t, "Bass", 0.85)
    drag(hdr("Hat"), to)
    S.check("reorder", "several.close_up_below_bass", order() == "Pad Snare Bass Kick Hat A Reverb Main", order())
    S.shot("several-moved")
    key("z", cmd=True)
    S.check("reorder", "several.undo_one_step", order() == "Pad Kick Snare Hat Bass A Reverb Main", order())

    # ---- 3. returns stay among returns, Main stays last, tracks stay above returns
    t = S.tree()
    drag(hdr("Snare"), row(t, "A Reverb", 0.5))
    S.check("reorder", "track_onto_return_lands_last_track", order() == "Pad Kick Hat Bass Snare A Reverb Main", order())
    t = S.tree()
    drag(hdr("A Reverb"), row(t, "Kick", 0.2))
    S.check("reorder", "return_stays_in_returns", order().endswith("A Reverb Main"), order())
    t = S.tree()
    drag(hdr("Main"), row(t, "Kick", 0.2))
    S.check("reorder", "main_stays_last", order().endswith("Main"), order())

    # ---- 4. ⌘G groups the selection where the topmost was (§18.3)
    click(hdr("Kick"))
    click(hdr("Bass"), cmd=True)
    key("g", cmd=True)
    S.check("group", "cmd_g.group_at_topmost", order() == "Pad Group >Kick >Bass Hat Snare A Reverb Main", order())
    g = next(x["id"] for x in tracks() if x["name"] == "Group")
    ids["Group"] = g
    gt = next(x for x in tracks() if x["id"] == g)
    S.check("group", "cmd_g.role_name_colour", gt.get("role") == "group" and gt.get("color") == colors[0], f"role {gt.get('role')}, colour {gt.get('color'):#08x} (Kick's)")
    t = S.tree()
    S.check("group", "header.own_controls", all(t.get(f"{hdr(g)}.{c}") for c in ("mute", "solo", "gain", "pan", "fold")) and not t.get(f"{hdr(g)}.arm"), "activator, S, volume, pan, fold; no arm")
    S.shot("grouped")
    key("z", cmd=True)
    S.check("group", "cmd_g.undo_one_step", order() == "Pad Kick Hat Bass Snare A Reverb Main", order())
    key("z", cmd=True, shift=True)
    S.check("group", "cmd_g.redo", order() == "Pad Group >Kick >Bass Hat Snare A Reverb Main", order())

    # ---- 5. drag into the group (onto its title: outlined), between members, out again
    t = S.tree()
    to = row(t, g, 0.5)
    held(hdr("Snare"), to, "drag-onto-group-outline")
    S.check("group", "drag_onto_group_title", order() == "Pad Group >Kick >Bass >Snare Hat A Reverb Main", order())
    t = S.tree()
    drag(hdr("Pad"), row(t, "Bass", 0.2))
    S.check("group", "drag_between_members", order() == "Group >Kick >Pad >Bass >Snare Hat A Reverb Main", order())
    t = S.tree()
    drag(hdr("Pad"), row(t, "Hat", 0.8))
    S.check("group", "drag_out_of_group", order() == "Group >Kick >Bass >Snare Hat Pad A Reverb Main", order())
    t = S.tree()
    drag(hdr(g), row(t, "Pad", 0.8))
    S.check("group", "group_moves_with_members", order() == "Hat Pad Group >Kick >Bass >Snare A Reverb Main", order())

    # ---- 6. nest: group the group with Pad; ⇧⌘G the outer one
    click(hdr("Pad"))
    click(hdr(g), cmd=True)
    key("g", cmd=True)
    S.check("nest", "group_of_group", order() == "Hat Group >Pad >Group >>Kick >>Bass >>Snare A Reverb Main", order())
    S.shot("nested")
    outer = next(x["id"] for x in tracks() if x["name"] == "Group" and x["id"] != g)
    click(hdr(outer))
    key("g", cmd=True, shift=True)
    S.check("nest", "ungroup_outer_members_stay", order() == "Hat Pad Group >Kick >Bass >Snare A Reverb Main", order())

    # ---- 7. fold: members hidden, the overview in the group lane
    click(f"{hdr(g)}.fold")
    t = S.tree()
    S.check("fold", "members_hidden", not vis(t, hdr("Kick")), "Kick's header hidden")
    S.check("fold", "fold_toggle_checked", t.get(f"{hdr(g)}.fold", {}).get("states", {}).get("checked") is True, "Fold group: checked")
    S.shot("folded-overview")
    t = S.tree()
    drag(hdr("Hat"), row(t, g, 0.9))
    S.check("fold", "drop_after_folded_group", order() == "Pad Group >Kick >Bass >Snare Hat A Reverb Main", order())
    click(f"{hdr(g)}.fold")
    t = S.tree()
    S.check("fold", "unfold_shows_members", vis(t, hdr("Kick")), "Kick's header visible")

    # ---- 8. solo: a member soloed → the group's Solo half lit, the group stays audible
    click(f"{hdr('Kick')}.solo")
    S.shot("member-solo-group-half")
    S.flush()

    def render(name, beats=8):
        f = os.path.join(out_audio(S), f"{name}.wav")
        m.call("render_offline", start=0, end=beats * Q, path=f)
        return read_wav(f)[1][0]
    kick_only = render("solo-kick")
    S.check("solo", "member_solo_through_group", peak_db(kick_only) > -20, f"render with Kick soloed inside the group: peak {fmt_db(peak_db(kick_only))} dBFS")
    click(f"{hdr('Kick')}.solo")

    # ---- 9. the group bus sums its members (render)
    gsum = render_solo(S, m, g, render, "solo-group")
    parts = [render_solo(S, m, ids[n], render, f"solo-{n.lower()}") for n in ("Kick", "Bass", "Snare")]
    summed = [a + b + c for a, b, c in zip(*parts)]
    d = diff_db(gsum, summed)
    S.check("summing", "group_equals_sum_of_members", d < -60, f"solo(Group) − (solo Kick + solo Bass + solo Snare): max diff {fmt_db(d)} dBFS")
    m.call("track_set_gain", track=g, db=-6.0206)
    half = render_solo(S, m, g, render, "solo-group-minus6")
    d6 = diff_db(half, [0.5 * x for x in summed])
    S.check("summing", "group_fader_acts_on_sum", d6 < -60, f"group at −6.02 dB vs ½ × sum: max diff {fmt_db(d6)} dBFS")
    m.call("track_set_gain", track=g, db=0)
    m.call("track_set_mute", track=g, on=True)
    muted = render("group-muted")
    S.check("summing", "group_mute_silences_members", peak_db(muted) > -20 and diff_db(muted, [a + b for a, b in zip(render_one(S, m, ids["Pad"], render), render_one(S, m, ids["Hat"], render))]) < -60, f"with the group muted the mix = Pad + Hat only (peak {fmt_db(peak_db(muted))} dBFS)")
    m.call("track_set_mute", track=g, on=False)

    # ---- 10. mixer (Edit + Mix, ⌘=)
    m.call("workspace_switch", name="edit_mix")
    time.sleep(0.3)
    key("=", cmd=True)
    t = S.tree()
    have = all(t.get(f"mixer.track.{ids[n]}.title") for n in ("Pad", "Hat"))
    S.check("mixer", "strip_titles", have, "mixer.track.<id>.title nodes")
    if have:
        hb = t[f"mixer.track.{ids['Pad']}.title"]["bounds"]
        held(f"mixer.track.{ids['Hat']}.title", {"x": hb[0] + 4, "y": hb[1] + hb[3] / 2}, "mixer-drag")
        S.check("mixer", "strip_reordered", order().startswith("Hat Pad Group"), order())
        t = S.tree()
        gb = t[f"mixer.track.{g}.title"]["bounds"]
        drag(f"mixer.track.{ids['Pad']}.title", {"x": gb[0] + gb[2] / 2, "y": gb[1] + gb[3] / 2})
        S.check("mixer", "strip_into_group", order() == "Hat Group >Kick >Bass >Snare >Pad A Reverb Main", order())
        key("z", cmd=True)
    key("=", cmd=True)

    # ---- 11. Session view (Arrange + Session, Tab)
    m.call("workspace_switch", name="arrange_session")
    time.sleep(0.3)
    m.call("ui_click", id="arrangement")
    key("tab")
    t = S.tree()
    hs = t.get(f"session.track.{ids['Hat']}.title")
    ps = t.get(f"session.track.{ids['Snare']}.title")
    S.check("session", "column_titles", bool(hs and ps), "session.track.<id>.title nodes")
    if hs and ps:
        b = ps["bounds"]
        drag(f"session.track.{ids['Hat']}.title", {"x": b[0] + b[2] - 4, "y": b[1] + b[3] / 2})
        S.check("session", "column_reordered", order() == "Pad Group >Kick >Bass >Snare >Hat A Reverb Main" or "Hat" in order().split("Snare", 1)[1], order())
        S.shot("session-reordered")
        key("z", cmd=True)
    key("tab")

    # ---- 12. 3DAW Default (headers on the left)
    m.call("workspace_switch", name="3daw_default")
    time.sleep(0.3)
    t = S.tree()
    hk = t[hdr("Hat")]["bounds"]
    S.check("default", "headers_left", hk[0] < 300, f"header x {hk[0]}")
    drag(hdr("Hat"), row(t, "Pad", 0.85))
    S.check("default", "drag_in_default_layout", order().startswith("Pad Hat Group"), order())
    S.shot("default-layout")

    # ---- 13. auto-scroll near the bottom edge
    for k in range(24):
        m.call("track_add", name=f"Extra {k + 1}", index=0)
    time.sleep(0.3)
    t = S.tree()
    y0 = t[hdr("Pad")]["bounds"][1]
    arr = t["arrangement"]["bounds"]
    edge = {"x": t[hdr("Pad")]["bounds"][0] + 30, "y": arr[1] + arr[3] - 8}
    first = next(x["id"] for x in tracks() if x["name"] == "Extra 24")  # the top row
    src = title(first)
    # rest at the edge: 8 waypoints at the same point, 40 moves each (every move is a UI frame)
    m.call("ui_drag", **{"from": src, "to": edge, "via": [edge] * 8, "steps": 40})
    time.sleep(0.3)
    t2 = S.tree()
    y1 = t2[hdr("Pad")]["bounds"][1]
    S.shot("autoscroll")
    S.check("autoscroll", "scrolls_while_held_at_edge", y1 < y0 - 200, f"Pad's header y {y0:.0f} → {y1:.0f} while the drag rests near the bottom (one row of reordering would move it < 100 pt)")
    pos = [x["name"] for x in tracks()].index("Extra 24")
    S.check("autoscroll", "dropped_further_down", pos > 10, f"Extra 24 (was index 0) now at index {pos}")

    ab(S, m)


def out_audio(S):
    d = os.path.join(S.out, "audio")
    os.makedirs(d, exist_ok=True)
    return d


def render_solo(S, m, tid, render, name):
    m.call("track_set_solo", track=tid, on=True)
    x = render(name)
    m.call("track_set_solo", track=tid, on=False)
    return x


def render_one(S, m, tid, render):
    m.call("track_set_solo", track=tid, on=True)
    x = render("tmp", 8)
    m.call("track_set_solo", track=tid, on=False)
    try:
        os.remove(os.path.join(out_audio(S), "tmp.wav"))
    except OSError:
        pass
    return x


def tpt(S, tid):
    t = S.tree()
    b = t[f"arrangement.track.{tid}.header"]["bounds"]
    return {"x": b[0] + 40, "y": max(b[1], t["arrangement"]["bounds"][1]) + 10}


def ab(S, m):
    """Task: put Kick, Hat and Pad (non-adjacent) into one group, kept together under it."""
    def fresh():
        m.call("project_new")
        time.sleep(0.3)
        for t in m.call("project_get")["tracks"]:
            if t.get("role", "normal") != "main":
                m.call("track_remove", track=t["id"])
        ids = {}
        for n in ("Kick", "Snare", "Hat", "Bass", "Pad"):
            ids[n] = m.call("track_add", name=n)["created"]
        time.sleep(0.3)
        return ids

    def names():
        tr = m.call("project_get")["tracks"]
        byid = {t["id"]: t for t in tr}
        return " ".join((">" if byid.get(t.get("parent", 0)) else "") + t["name"] for t in tr)

    m.call("workspace_switch", name="arrange_session")
    # A: the pre-D121 controls: ⌘G on one track, then the Output chooser of each other track
    ids = fresh()
    A = Timer("pre-D121 controls: ⌘G on one track + Output chooser per extra member")
    m.call("ui_click", **tpt(S, ids['Kick']))
    A.step("click Kick")
    m.call("ui_key", key="g", cmd=True)
    A.step("⌘G")
    time.sleep(0.2)
    ok_menu = True
    for n in ("Hat", "Pad"):
        m.call("ui_click", id=f"arrangement.track.{ids[n]}.header.output")
        A.step(f"open {n}'s Output")
        time.sleep(0.15)
        t = S.tree()
        item = next((k for k, v in t.items() if v.get("role") == "menuitem" and v.get("name") == "Group"), None)
        if item is None:
            ok_menu = False
            break
        m.call("ui_click", id=item)
        A.step("choose Group")
        time.sleep(0.15)
    A.stop()
    a_res = names()
    a_ok = a_res.startswith("Group >Kick >Hat >Pad")
    # B: D121
    ids = fresh()
    B = Timer("D121: click, ⌘-click, ⌘-click, ⌘G")
    m.call("ui_click", **tpt(S, ids['Kick']))
    B.step("click Kick")
    p = tpt(S, ids['Hat'])
    m.call("ui_drag", **{"from": p, "to": p, "steps": 1, "modifiers": {"cmd": True}})
    B.step("⌘-click Hat")
    p = tpt(S, ids['Pad'])
    m.call("ui_drag", **{"from": p, "to": p, "steps": 1, "modifiers": {"cmd": True}})
    B.step("⌘-click Pad")
    m.call("ui_key", key="g", cmd=True)
    B.step("⌘G")
    time.sleep(0.2)
    B.stop()
    b_res = names()
    b_ok = b_res == "Group >Kick >Hat >Pad Snare Bass Main"
    S.check("ab", "A.result", ok_menu, a_res)
    S.check("ab", "B.result", b_ok, b_res)
    S.ab("Group three non-adjacent tracks", A.as_dict(f"{'yes' if a_ok else 'no'}: {a_res}"), B.as_dict(f"{'yes' if b_ok else 'no'}: {b_res}"),
         f"D121 takes {len(B.steps)} steps instead of {len(A.steps)} and leaves the members together under their group, as Live does; the old path routed them to the group but left them where they were.",
         {"steps A → B": f"{len(A.steps)} → {len(B.steps)}", "time A → B": f"{A.seconds:.2f} s → {B.seconds:.2f} s"})
    # reorder: before D121 there was no UI for it at all
    ids = fresh()
    C = Timer("D121: drag Pad's header above Kick")
    t = S.tree()
    b = t[f"arrangement.track.{ids['Kick']}"]["bounds"]
    h = t[f"arrangement.track.{ids['Kick']}.header"]["bounds"]
    m.call("ui_drag", **{"from": tpt(S, ids['Pad']), "to": {"x": h[0] + h[2] / 2, "y": b[1] + 3}, "steps": 12})
    C.step("drag Pad's header")
    time.sleep(0.2)
    C.stop()
    c_res = names()
    S.check("ab", "C.result", c_res.startswith("Pad Kick"), c_res)
    S.ab("Move the last track to the top", {"label": "pre-D121: no UI (MCP track_move only)", "steps": ["not possible in the UI"], "seconds": None, "correct": "no"},
         C.as_dict(f"yes: {c_res}"), "Reordering had no UI before D121; now it is one drag.", {"steps": f"n/a → {len(C.steps)}"})


if __name__ == "__main__":
    main()
