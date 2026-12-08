"""Session view (D75): slot grid, clip + scene launch, stop, capture into the arrangement."""
import time

import harness as H
from cases import case
from cases import common as C

Q = C.Q


def _slot_states(ctx):
    return {s["track"]: s for s in ctx.m.call("status_get").get("session", [])}


def _build(ctx):
    m = ctx.m
    kick, chord = C.media(ctx, "kick"), C.media(ctx, "chord")
    t1, t2 = C.track(ctx, "Kick"), C.track(ctx, "Chords")
    s1 = m.call("scene_add", name="Verse")["created"]
    s2 = m.call("scene_add", name="Chorus")["created"]
    si = {s1: s1, s2: s2}  # tools and tree ids both use scene ids
    clips = {}
    for t, med in ((t1, kick), (t2, chord)):
        for sid in (s1, s2):
            clips[(t, sid)] = m.call("session_clip_add", track=t, scene=si[sid], length=4 * Q, media=med, name=f"{t}-{sid}")["created"]
    return t1, t2, s1, s2, si, clips


@case("session_view", cap=120, tags=("session", "audio"), order=30)
def session_view(ctx):
    """Session grid in the UI; launch a clip and a scene, stop all, capture to the arrangement"""
    m = ctx.m
    t1, t2, s1, s2, si, clips = _build(ctx)
    with ctx.step("grid shows in the Session editor"):
        m.call("workspace_switch", name="arrange_session")
        tree = ctx.tree()
        if not H.visible(H.find(tree, "session")):
            m.call("area_set", area="area.main", editor="session")
        tree = ctx.wait_tree(lambda t: H.visible(H.find(t, "session")), "session editor visible")
        for (t, sid), cid in clips.items():
            slot = H.find(tree, f"session.track.{t}.slot.{si[sid]}")
            ctx.check(slot is not None, f"slot track {t} scene {si[sid]} in the tree")
        ctx.check(H.find(tree, f"session.scene.{si[s1]}.launch") is not None, "scene launch buttons")
        C.small_shot(ctx, "session.png")
    ctx.needs_audio()
    with ctx.step("launch one clip"):
        ctx.m.call("session_clip_launch", clip=clips[(t1, s1)])
        st = H.wait_until(ctx.run, lambda: _slot_states(ctx).get(t1, {}).get("playing"), "clip playing", cap=5)
        ctx.check(True, "a stopped transport starts the clip at once")
        ctx.check(m.call("status_get")["playing"], "transport running")
        ctx.check(not _slot_states(ctx).get(t2, {}).get("playing"), "other track not playing")
    with ctx.step("launch a scene (quantised to the bar)"):
        m.call("session_scene_launch", scene=si[s2])
        both = H.wait_until(ctx.run, lambda: (lambda s: s.get(t1, {}).get("playing") and s.get(t2, {}).get("playing") and s)(_slot_states(ctx)), "both tracks playing the scene", cap=6)
        ctx.check(True, "scene launch plays every track in the row")
        tree = ctx.tree()
        lit = [n["id"] for n in H.nodes(tree) if n["id"].startswith("session.track.") and isinstance(n.get("value"), dict) and n["value"].get("playing")]
        ctx.check(any(f".slot.{si[s2]}" in i for i in lit), "slots in the launched scene show playing", lit)
    with ctx.step("stop all"):
        m.call("session_stop_all")
        H.wait_until(ctx.run, lambda: not any(s.get("playing") for s in _slot_states(ctx).values()), "all session clips stopped", cap=6)
        ctx.check(True, "stop all stops every slot")
        m.call("transport_stop")
    with ctx.step("capture into the arrangement", cap=40):
        before_ids = {c["id"] for t in (t1, t2) for c in C.track_by_id(C.project(ctx), t)["clips"]}
        before = len(before_ids)
        m.call("transport_locate", tick=0)
        m.call("session_capture", on=True)
        ctx.check(m.call("status_get").get("session_capture") is True, "status_get.session_capture on")
        m.call("session_scene_launch", scene=si[s1])
        H.wait_until(ctx.run, lambda: _slot_states(ctx).get(t1, {}).get("playing"), "scene playing", cap=6)
        time.sleep(2.6)  # > one 4-beat pass at 120 BPM
        m.call("session_stop_all")
        H.wait_until(ctx.run, lambda: not any(s.get("playing") for s in _slot_states(ctx).values()), "stopped", cap=6)
        m.call("session_capture", on=False)
        m.call("transport_stop")
        p = C.project(ctx)
        after = sum(len(C.track_by_id(p, t)["clips"]) for t in (t1, t2))
        ctx.check(after > before, f"capture wrote arrangement clips ({before} -> {after})")
        arr = [c for t in (t1, t2) for c in C.track_by_id(p, t)["clips"] if c["id"] not in before_ids]
        ctx.check(any(c["start"] < 2 * Q for c in arr), "captured clips start near the song position they played at", [c["start"] for c in arr][:6])
    with ctx.step("back to arrangement"):
        ok, r = m.try_call("session_back_to_arrangement")
        ctx.check(ok, "session_back_to_arrangement answers", r)
        ctx.check(m.call("status_get").get("back_to_arrangement") is False, "arrangement playback restored")


@case("session_capture_offline", cap=40, tags=("session",), order=31)
def session_capture_offline(ctx):
    """Deterministic capture (session_capture_spans) works without the audio engine"""
    m = ctx.m
    t1, t2, s1, s2, si, clips = _build(ctx)
    before_ids = {c["id"] for c in C.track_by_id(C.project(ctx), t1)["clips"]}
    before = len(before_ids)
    m.call("session_capture_spans", spans=[{"clip": clips[(t1, s1)], "start": 0, "length": 4 * Q, "phase": 0}, {"clip": clips[(t1, s2)], "start": 4 * Q, "length": 4 * Q, "phase": 0}])
    tr = C.track_by_id(C.project(ctx), t1)
    new = sorted((c for c in tr["clips"] if c["id"] not in before_ids), key=lambda c: c["start"])
    ctx.check(len(new) == 2, f"two spans -> {len(new)} arrangement clips")
    ctx.check([c["start"] for c in new] == [0, 4 * Q], "clips land at the span starts", [c["start"] for c in new])
    m.call("project_undo")
    ctx.check(len(C.track_by_id(C.project(ctx), t1)["clips"]) == before, "one undo removes the capture")
