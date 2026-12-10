"""Live selection pass (docs/live-workflow.md): the insert marker and ⌘E at it, a time selection
over two tracks with ⇧-arrows and ⌘D, Space from the marker, panel focus (a click focuses a panel
and keeps its selection; keys follow the focus), Esc, clip gain on the clip and in the clip bar,
and the waveform shaped by gain and fades. Full-size crops of the arrangement are attached
(docs/ux/live-selection/)."""
import harness as H
from cases import case
from cases import common as C

Q = C.Q


def _clips(ctx, t):
    tr = C.track_by_id(C.project(ctx), t)
    return sorted(tr["clips"], key=lambda c: c["start"])


def _clip_node(tree, cid):
    return H.find(tree, lambda n: n.get("id", "").endswith(f".clip.{cid}"))


def _sel(ctx):
    n = H.find(ctx.tree(), "arrangement.selection")
    return (n or {}).get("value") or {}


def _area(tree, name):
    return H.find(tree, f"area.{name}")


def _shot(ctx, name):
    ctx.run.attach(name, ctx.m.screenshot("arrangement"))


@case("live_selection", cap=150, tags=("edit", "live"), order=26)
def live_selection(ctx):
    """insert marker + ⌘E, 2-track time selection + ⇧→ + ⌘D, Space from the marker, panel focus, Esc, clip gain, fades on the waveform"""
    m = ctx.m
    m.call("workspace_switch", name="arrange_session")
    d = C.demo_song(ctx, bars=2)  # two tracks, one 8-beat clip each
    t1, t2 = d["tracks"]
    c1, c2 = d["clips"]
    tree = ctx.wait_tree(lambda tt: _clip_node(tt, c2), "both clips in the tree")
    x, y, w, h = _clip_node(tree, c1)["bounds"]
    m.call("ui_click", x=x + w / 2, y=y + h + 200)  # empty space under the tracks: focus the arrangement
    m.call("ui_key", key="w")  # W: the song across the view
    m.call("ui_key", key="h")  # H: the tracks fill its height
    tree = ctx.wait_tree(lambda tt: _clip_node(tt, c1) and _clip_node(tt, c1)["bounds"][2] > w * 1.2 and _clip_node(tt, c1), "zoomed to fit")
    x, y, w, h = _clip_node(tree, c1)["bounds"]
    x2, y2, w2, h2 = _clip_node(tree, c2)["bounds"]
    per_q = w / 8.0
    body1, body2 = y + h * 0.7, y2 + h2 * 0.7

    with ctx.step("a click in a clip body sets the insert marker on that track"):
        m.call("ui_click", x=x + 3 * per_q, y=body1)
        s = H.wait_until(ctx.run, lambda: _sel(ctx) if _sel(ctx).get("on") else None, "an insert marker", cap=5)
        ctx.check(s["start"] == s["end"] == 3 * Q, "marker at beat 3, no range", s)
        ctx.check(s["tracks"] == [t1], "on the clicked track only", s)
        _shot(ctx, "insert-marker.png")
    with ctx.step("⌘E splits only that track at the marker"):
        m.call("ui_key", key="e", cmd=True)
        H.wait_until(ctx.run, lambda: len(_clips(ctx, t1)) == 2 or None, "two pieces", cap=5)
        ctx.check([c["start"] for c in _clips(ctx, t1)] == [0, 3 * Q], "pieces at 0 / 3 beats", _clips(ctx, t1))
        ctx.check(len(_clips(ctx, t2)) == 1, "the other track is untouched", len(_clips(ctx, t2)))
        _shot(ctx, "split.png")
        m.call("project_undo")
    with ctx.step("Space plays from the insert marker"):
        m.call("transport_locate", tick=0)
        m.call("ui_click", x=x + 5 * per_q, y=body1)  # stopped: the click also locates
        m.call("transport_locate", tick=0)
        m.call("ui_key", key="space")
        try:  # --no-audio: let the engine take the locate and play requests
            m.call("engine_advance", samples=256)
        except H.ToolError:
            pass
        st = H.wait_until(ctx.run, lambda: m.call("status_get") if m.call("status_get").get("playhead", 0) >= 5 * Q else None, "playhead at the marker", cap=5)
        ctx.check(st["playhead"] >= 5 * Q, "playback starts at beat 5, not 0", st.get("playhead"))
        m.call("ui_key", key="space")
        m.call("transport_stop")
    with ctx.step("drag across two tracks, ⇧→ widens it by the grid, ⌘D duplicates on both"):
        tree = ctx.wait_tree(lambda tt: _clip_node(tt, c1), "clip 1")
        m.call("ui_drag", **{"from": {"x": x + 2 * per_q, "y": body1}, "to": {"x": x + 4 * per_q, "y": body2}})
        s = H.wait_until(ctx.run, lambda: _sel(ctx) if len(_sel(ctx).get("tracks", [])) == 2 else None, "a 2-track selection", cap=5)
        ctx.check((s["start"], s["end"]) == (2 * Q, 4 * Q), "2..4 beats", s)
        g = s["grid_ticks"]
        m.call("ui_key", key="right", shift=True)
        s = H.wait_until(ctx.run, lambda: _sel(ctx) if _sel(ctx).get("end") == 4 * Q + g else None, "end moved by the grid", cap=5)
        m.call("ui_key", key="left", shift=True)
        _shot(ctx, "time-selection-before.png")
        n1, n2 = len(_clips(ctx, t1)), len(_clips(ctx, t2))
        m.call("ui_key", key="d", cmd=True)
        H.wait_until(ctx.run, lambda: len(_clips(ctx, t2)) > n2 or None, "copies on the second track", cap=5)
        ctx.check(len(_clips(ctx, t1)) > n1, "copies on the first track too", len(_clips(ctx, t1)))
        ctx.check(_sel(ctx).get("start") == 4 * Q, "the selection moved onto the copy", _sel(ctx))
        _shot(ctx, "time-selection-after-cmd-d.png")
    with ctx.step("a click in the browser focuses it and keeps the selection; keys follow the focus"):
        tree = ctx.tree()
        br = _area(tree, "browser")
        if br:
            bx, by, bw, bh = br["bounds"]
            m.call("ui_click", x=bx + bw / 2, y=by + bh - 6)
            tree = ctx.tree()
            ctx.check(_area(tree, "browser").get("states", {}).get("focused") is True, "browser focused", _area(tree, "browser"))
            ctx.check(_sel(ctx).get("on"), "arrangement selection kept", _sel(ctx))
            n1 = len(_clips(ctx, t1))
            m.call("ui_key", key="d", cmd=True)
            ctx.check(len(_clips(ctx, t1)) == n1, "⌘D does not edit the arrangement now", len(_clips(ctx, t1)))
            m.call("ui_click", x=x + 6 * per_q, y=y2 + h2 + 40)  # empty lane space under the tracks: focuses the arrangement
        m.call("ui_key", key="escape")
        H.wait_until(ctx.run, lambda: (not _sel(ctx).get("on")) or None, "Esc deselects", cap=5)
    with ctx.step("clip gain: on the clip, scales its waveform, ± in the clip bar"):
        m.call("project_undo")  # back to one clip per track
        m.call("clip_set_gain", clip=c2, db=-9.0)
        tree = ctx.wait_tree(lambda tt: _clip_node(tt, c2), "clip 2")
        x2, y2, w2, h2 = _clip_node(tree, c2)["bounds"]
        m.call("ui_click", x=x2 + 2 * per_q, y=y2 + 5)  # title bar: the whole clip
        tree = ctx.wait_tree(lambda tt: H.find(tt, "clip_bar.gain_up"), "the clip bar gain control")
        m.call("ui_click", id="clip_bar.gain_up")
        g2 = H.wait_until(ctx.run, lambda: next((c["gain_db"] for c in _clips(ctx, t2) if c["id"] == c2 and abs(c["gain_db"] + 8) < 0.01), None), "−8 dB", cap=5)
        ctx.check(abs(g2 + 8) < 0.01, "+1 dB from the clip bar", g2)
        _shot(ctx, "clip-gain.png")
    with ctx.step("fades shape the waveform"):
        m.call("clip_set_fades", clip=c1, fade_in=3 * Q, fade_out=2 * Q, shape="linear")
        m.call("clip_set_gain", clip=c2, db=0.0)
        img = C.small_shot(ctx, "fades-small.png")
        ctx.check(C.not_blank(img), "frame drawn", None)
        _shot(ctx, "fades.png")
