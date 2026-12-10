"""Live workflow (docs/live-workflow.md): Live-style arrangement editing over MCP, both as keys in
the Arrange + Session layout (ui_drag / ui_key) and through the arrange_edit tool; every edit is
one undo step."""
import harness as H
from cases import case
from cases import common as C

Q = C.Q


def _clips(ctx, t):
    tr = C.track_by_id(C.project(ctx), t)
    return sorted(tr["clips"], key=lambda c: c["start"])


def _end(ctx, t):
    return max((c["start"] + c["length"] for c in _clips(ctx, t)), default=0)


def _clip_node(tree, cid):
    return H.find(tree, lambda n: n.get("id", "").endswith(f".clip.{cid}"))


def _sel(ctx):
    n = H.find(ctx.tree(), "arrangement.selection")
    return (n or {}).get("value") or {}


@case("live_keys", cap=120, tags=("edit", "live"), order=24)
def live_keys(ctx):
    """Arrange + Session layout: drag-select time in a clip body, ⌘E split, ⌘D duplicate, ⌘C/⌘V, ⌘⇧⌫, ⌘Z"""
    m = ctx.m
    m.call("workspace_switch", name="arrange_session")
    d = C.demo_song(ctx, bars=2)  # two tracks, one 8-beat clip each
    t, cid = d["tracks"][0], d["clips"][0]
    tree = ctx.wait_tree(lambda tt: _clip_node(tt, cid), "the first clip in the tree")
    x, y, w, h = _clip_node(tree, cid)["bounds"]
    per_q = w / 8.0
    body_y = y + h * 0.7  # below the 13 pt title strip: Live's time-selection zone
    with ctx.step("drag in the clip body selects time"):
        m.call("ui_drag", **{"from": {"x": x + 2 * per_q, "y": body_y}, "to": {"x": x + 4 * per_q, "y": body_y}})
        s = H.wait_until(ctx.run, lambda: _sel(ctx) if _sel(ctx).get("on") else None, "a time selection", cap=5)
        ctx.check(s["start"] == 2 * Q and s["end"] == 4 * Q, "selection 2..4 beats", s)
        ctx.check(s["tracks"] == [t], "on the dragged track", s)
    with ctx.step("⌘E splits at both edges; ⌘Z is one step"):
        m.call("ui_key", key="e", cmd=True)
        cl = H.wait_until(ctx.run, lambda: _clips(ctx, t) if len(_clips(ctx, t)) == 3 else None, "three pieces", cap=5)
        ctx.check([c["start"] for c in cl] == [0, 2 * Q, 4 * Q], "pieces at 0 / 2 / 4 beats", [c["start"] for c in cl])
        m.call("project_undo")
        ctx.check(len(_clips(ctx, t)) == 1, "one undo restores the clip", len(_clips(ctx, t)))
    with ctx.step("⌘D duplicates the selection after itself (selection follows)"):
        m.call("ui_key", key="d", cmd=True)
        H.wait_until(ctx.run, lambda: len(_clips(ctx, t)) >= 3 or None, "duplicate applied", cap=5)
        ctx.check(_end(ctx, t) == 8 * Q, "overwrites inside the song (end stays 8 beats)", _end(ctx, t))
        ctx.check(_sel(ctx).get("start") == 4 * Q, "selection moved onto the copy", _sel(ctx))
    with ctx.step("⌘C, click 10 beats (insert marker), ⌘V"):
        m.call("ui_key", key="c", cmd=True)
        m.call("ui_click", x=x + 10 * per_q, y=body_y)
        m.call("ui_key", key="v", cmd=True)
        H.wait_until(ctx.run, lambda: _end(ctx, t) >= 12 * Q or None, "pasted at 10 beats", cap=5)
        ctx.check(_end(ctx, t) == 12 * Q, "paste ends at 12 beats", _end(ctx, t))
    with ctx.step("⌘⇧⌫ deletes the time selection and closes the gap"):
        before = _end(ctx, t)
        m.call("ui_drag", **{"from": {"x": x + 8.4 * per_q, "y": body_y}, "to": {"x": x + 9.6 * per_q, "y": body_y}})  # off the clip edges (trim handles); snaps to 8..10
        m.call("ui_key", key="delete", cmd=True, shift=True)
        H.wait_until(ctx.run, lambda: _end(ctx, t) < before or None, "gap closed", cap=5)
        ctx.check(_end(ctx, t) == before - 2 * Q, "song 2 beats shorter on that track", {"before": before, "after": _end(ctx, t)})
    C.small_shot(ctx, "live_keys.png")


@case("live_arrange_edit", cap=90, tags=("edit", "live"), order=25)
def live_arrange_edit(ctx):
    """arrange_edit tool: split, insert silence, delete time, duplicate time, paste_range, nudge, fades, MIDI consolidate"""
    m = ctx.m
    d = C.demo_song(ctx, bars=2)
    t1, t2 = d["tracks"]
    both = [t1, t2]
    with ctx.step("split + undo"):
        r = m.call("arrange_edit", op="split", tracks=both, start=3 * Q, end=3 * Q)
        ctx.check(r.get("count") == 2, "two splits (one per track)", r)
        ctx.check(len(_clips(ctx, t1)) == 2 and len(_clips(ctx, t2)) == 2, "both tracks cut")
        m.call("project_undo")
        ctx.check(len(_clips(ctx, t1)) == 1 and len(_clips(ctx, t2)) == 1, "one undo restores both tracks")
    with ctx.step("insert silence / delete time / duplicate time"):
        m.call("arrange_edit", op="insert_silence", tracks=both, start=2 * Q, end=4 * Q)
        ctx.check(_end(ctx, t1) == 10 * Q, "gap of 2 beats opened", _end(ctx, t1))
        m.call("arrange_edit", op="delete_time", tracks=both, start=2 * Q, end=4 * Q)
        ctx.check(_end(ctx, t1) == 8 * Q, "gap closed again", _end(ctx, t1))
        r = m.call("arrange_edit", op="duplicate_time", tracks=[t1], start=0, end=4 * Q)
        ctx.check(_end(ctx, t1) == 12 * Q and r.get("start") == 4 * Q, "copy inserted after the range", r)
    with ctx.step("paste_range onto the other track, nudge, fades"):
        r = m.call("arrange_edit", op="paste_range", tracks=[t1], start=0, end=2 * Q, track=t2, at=16 * Q)
        ctx.check(r.get("count") == 1 and _end(ctx, t2) == 18 * Q, "pasted 2 beats at 16 beats on track 2", r)
        last = _clips(ctx, t2)[-1]["id"]
        m.call("arrange_edit", op="nudge", clips=[last], delta=Q)
        ctx.check(_end(ctx, t2) == 19 * Q, "nudged one beat right", _end(ctx, t2))
        m.call("arrange_edit", op="fades", clips=[last])
        c = next(c for c in _clips(ctx, t2) if c["id"] == last)
        ctx.check(c.get("fade_in", 0) > 0 and c.get("fade_out", 0) > 0, "fades on the clip", c)
    with ctx.step("MIDI: split then consolidate back into one clip"):
        mt = C.track(ctx, "Keys", kind="midi")
        mc = m.call("midi_clip_add", track=mt, start=0, length=8 * Q)["created"]
        m.call("notes_add", clip=mc, notes=[{"tick": Q, "length": Q, "key": 60}, {"tick": 5 * Q, "length": Q, "key": 64}])
        m.call("arrange_edit", op="split", tracks=[mt], start=4 * Q, end=4 * Q)
        mtr = C.track_by_id(C.project(ctx), mt)
        ctx.check(len(mtr.get("midi_clips", [])) == 2, "MIDI clip split in two", len(mtr.get("midi_clips", [])))
        r = m.call("arrange_edit", op="consolidate", tracks=[mt], start=0, end=8 * Q)
        mtr = C.track_by_id(C.project(ctx), mt)
        ctx.check(r.get("count") == 1 and len(mtr.get("midi_clips", [])) == 1, "one MIDI clip again", r)
