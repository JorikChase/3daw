"""Clip loop and right-click menus (docs/live-workflow.md): Live's defaults (a new MIDI clip loops;
audio loops once warped), a looped clip's right edge dragged out repeats it with loop seams, the
clip menu from a right-click in the waveform body, and Live's selection menu on an empty lane.
Full-size crops are attached (docs/ux/live-selection/)."""
import harness as H
from cases import case
from cases import common as C

Q = C.Q


def _clip(ctx, t, cid, key="clips"):
    tr = C.track_by_id(C.project(ctx), t)
    return next(c for c in tr[key] if c["id"] == cid)


def _node(tree, suffix):
    return H.find(tree, lambda n: n.get("id", "").endswith(suffix))


def _menu(tree):
    return [n.get("name", "") for n in H.nodes(tree) if n.get("id", "").startswith("ctx_menu.item.")]


@case("live_clip_loop", cap=150, tags=("edit", "live"), order=27)
def live_clip_loop(ctx):
    """MIDI clips loop by default, audio once warped; drag a looped clip's edge out (seams); right-click body = clip menu; empty lane = selection menu"""
    m = ctx.m
    m.call("workspace_switch", name="arrange_session")
    d = C.demo_song(ctx, bars=1)  # two audio tracks, one 4-beat clip each
    t1, _t2 = d["tracks"]
    c1 = d["clips"][0]
    mt = C.track(ctx, "Keys", kind="midi", color=0x9B7BFF)
    mc = m.call("midi_clip_add", track=mt, start=0, length=2 * Q)["created"]
    for k, key in enumerate((60, 64, 67, 72)):
        m.call("note_add", clip=mc, tick=k * Q // 2, length=Q // 2, key=key)

    with ctx.step("Live's defaults: the new MIDI clip loops, unwarped audio does not, warped audio does"):
        lp = _clip(ctx, mt, mc, "midi_clips").get("loop") or {}
        ctx.check(lp.get("on") is True and lp.get("end") == 2 * Q, "MIDI clip loops over its 2 beats", lp)
        ctx.check(not (_clip(ctx, t1, c1).get("loop") or {}).get("on"), "unwarped audio: loop off", _clip(ctx, t1, c1).get("loop"))
        m.call("clip_set_warp", clip=c1, on=True, mode="complex")
        lp = H.wait_until(ctx.run, lambda: (_clip(ctx, t1, c1).get("loop") or {}) if (_clip(ctx, t1, c1).get("loop") or {}).get("on") else None, "audio loop on", cap=5)
        ctx.check(lp["end"] > lp["start"], "over the clip as it stands", lp)

    with ctx.step("drag the MIDI clip's right edge out to 8 beats: it repeats"):
        tree = ctx.wait_tree(lambda tt: _node(tt, f".midi_clip.{mc}"), "the MIDI clip")
        x, y, w, h = _node(tree, f".midi_clip.{mc}")["bounds"]
        per_q = w / 2.0
        m.call("ui_drag", **{"from": {"x": x + w - 1, "y": y + h / 2}, "to": {"x": x + 8 * per_q, "y": y + h / 2}})
        c = H.wait_until(ctx.run, lambda: _clip(ctx, mt, mc, "midi_clips") if _clip(ctx, mt, mc, "midi_clips")["length"] >= 7 * Q else None, "longer clip", cap=5)
        ctx.check(c["length"] == 8 * Q, "8 beats long (snapped)", c["length"])
        ctx.check((c.get("loop") or {}).get("end") == 2 * Q, "the loop stays 2 beats: four passes", c.get("loop"))
        m.call("arrange_edit", op="split", tracks=[t1], start=0, end=0)  # no-op, keeps the frame fresh
        ctx.run.attach("clip-loop-extended.png", m.screenshot("arrangement"))

    with ctx.step("right-click in the waveform body opens the clip menu (Loop, Rename, Colour …)"):
        tree = ctx.wait_tree(lambda tt: _node(tt, f".clip.{c1}"), "audio clip")
        x, y, w, h = _node(tree, f".clip.{c1}")["bounds"]
        m.call("ui_right_click", x=x + w / 2, y=y + h - 8)
        tree = ctx.wait_tree(lambda tt: H.find(tt, "ctx_menu"), "a menu")
        ctx.check((H.find(tree, "ctx_menu").get("value") or {}).get("panel") == "clip", "the clip menu", H.find(tree, "ctx_menu").get("value"))
        ctx.check("Loop" in _menu(tree), "Loop in it", _menu(tree))
        ctx.run.attach("right-click-clip.png", m.screenshot("arrangement"))
        m.call("ui_key", key="escape")

    with ctx.step("right-click an empty lane: Live's selection menu (paste, time edits)"):
        m.call("ui_right_click", x=x + w + 3 * per_q, y=y + h / 2)
        tree = ctx.wait_tree(lambda tt: H.find(tt, "ctx_menu"), "a menu")
        ctx.check((H.find(tree, "ctx_menu").get("value") or {}).get("panel") == "selection", "the selection menu", H.find(tree, "ctx_menu").get("value"))
        names = _menu(tree)
        ctx.check(any(n.startswith("Paste") for n in names) and "Time" in names, "Paste and Time ▸", names)
        ctx.run.attach("right-click-lane.png", m.screenshot("arrangement"))
        m.call("ui_key", key="escape")
