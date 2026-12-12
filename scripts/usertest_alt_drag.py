#!/usr/bin/env python3
"""⌥-drag duplicates (Live): user test and A/B over MCP -> docs/tests/alt-drag/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window renders
for screenshots but never comes to the front; dialogs on the stub) in the Arrange + Session layout
and does what Jorik does in Live (Live 12 manual: "hold down the Alt (Win) / Option (Mac) modifier
while dragging to copy"; §6.7 moving clips, §6.9 time selections, §6.10 the grid):

  1. ⌥-drag the Drums clip by its title bar onto the Bass track, 8 beats later: the copy cursor
     and an outline (with a "+") while dragging, the copy where it is released, the original
     where it was, one undo step named "Duplicate clips";
  2. ⌥ pressed during a plain drag turns the move into a copy; ⌥ let go before the release turns
     a copy back into a move;
  3. two ⌘-clicked clips ⌥-dragged together, across tracks;
  4. a time selection over two tracks ⌥-dragged later: copies of the parts inside it, the
     originals untouched.

Every gesture goes through the OS input queue (ui_drag; `end_modifiers` = a modifier changed on
the way). Each result is rendered (render_offline) and the renders prove the copy plays the same
sound at its new place. A/B: the old way (select, ⌘C, click the destination, ⌘V) vs one ⌥-drag.

    python3 -I scripts/usertest_alt_drag.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav, diff_db, fmt_db  # noqa: E402

SR = 48000
BPM = 120
FPB = SR * 60 // BPM


def bursts(beats, f0, df, amp=0.5):
    out = []
    for i in range(beats * FPB):
        k, b = divmod(i, FPB)
        t = b / SR
        out.append(amp * math.sin(2 * math.pi * (f0 + k * df) * t) * math.exp(-t * 14))
    return out


def mono(chans):
    return [0.5 * (a + b) for a, b in zip(chans[0], chans[1])] if len(chans) > 1 else list(chans[0])


def corr(a, b):
    n = min(len(a), len(b))
    sab = sum(a[i] * b[i] for i in range(n))
    saa = sum(a[i] * a[i] for i in range(n))
    sbb = sum(b[i] * b[i] for i in range(n))
    return sab / math.sqrt(saa * sbb) if saa > 0 and sbb > 0 else 0.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/alt-drag")
    a = ap.parse_args()
    findings = [
        "Live's manual states the rule (⌥ while dragging copies) for clips, time selections, devices and Session slots; it does not say whether ⌥ may change mid-drag. On screen Live switches at once when ⌥ goes down or up during a drag; 3DAW does the same (macOS modifier changes are forwarded as pointer moves, objc.zig flagsChanged:).",
        "A plain single-clip drag still moves the clip live (as before); when ⌥ goes down during it, the clip goes back to where it started inside the same undo step and the copy is added to that step, so the drag stays one step.",
        "On a take lane a plain drag swipes a comp, and ⌥-drag moves the clip (takes_ui, unchanged); there ⌥ does not copy.",
        "The device chain has no drag-to-reorder yet, so there is nothing to ⌥-copy there; Sampler Rack pads (⌥-drag copies a pad) and Session slots now switch move ⇄ copy with ⌥ during the drag too.",
    ]
    with Session("alt-drag", a.out, a.bin, args=("--offscreen",)) as S:
        run(S)
    return S.write_report(
        "⌥-drag duplicates (Live)",
        "Song: Drums (8 beats of audio, one sine burst per beat at its own pitch) and Bass (8 beats, other pitches) at 120 BPM, plus an empty audio track Perc, in the Arrange + Session layout zoomed with W. Every input goes through the OS event queue (ui_drag / ui_click / ui_key), the mouse's path. Live behaviour from the Live 12 manual only (clean-room).",
        findings)


def run(S):
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    src = {"drums": bursts(8, 300, 80), "bass": bursts(8, 1100, 60, 0.35)}
    media = {}
    for k, x in src.items():
        p = os.path.join(S.scratch, k + ".wav")
        write_wav(p, x, SR)
        media[k] = m.call("media_import", path=p)["media"]
    t1 = m.call("track_add", name="Drums", color=0xF2A33A)["created"]
    t2 = m.call("track_add", name="Bass", color=0x4CC2D6)["created"]
    t3 = m.call("track_add", name="Perc", color=0x9BD36B)["created"]
    c1 = m.call("clip_add", track=t1, media=media["drums"], start=0, length=8 * Q, name="drums")["created"]
    c2 = m.call("clip_add", track=t2, media=media["bass"], start=0, length=8 * Q, name="bass")["created"]

    def clips(t):
        tr = next(x for x in m.call("project_get")["tracks"] if x["id"] == t)
        return sorted(tr.get("clips", []), key=lambda c: c["start"])

    def node(suffix, tree=None):
        tree = tree or S.tree()
        return next((n for i, n in tree.items() if i.endswith(suffix)), None)

    def head_label():
        h = m.call("history_get", all=True)
        nodes = h.get("nodes") or []
        head = h.get("head")
        if head is None:
            for ms in h.get("milestones", []):
                if "head" in ms.get("kinds", []):
                    head = ms["id"]
        n = next((x for x in nodes if x["id"] == head), None)
        return (n or {}).get("label", "?")

    def render(name, beats=24):
        f = os.path.join(S.scratch, name + ".wav")
        m.call("render_offline", start=0, end=beats * Q, path=f)
        _, ch = read_wav(f)
        time.sleep(0.2)
        return mono(ch)

    def seg(x, b0, b1):
        return x[int(b0 * FPB):int(b1 * FPB)]

    def pristine():
        return [(c["start"], c["length"]) for c in clips(t1)] == [(0, 8 * Q)] and [(c["start"], c["length"]) for c in clips(t2)] == [(0, 8 * Q)] and not clips(t3)

    def reset():
        n = 0
        while not pristine() and n < 20:
            m.call("project_undo")
            n += 1
        time.sleep(0.2)
        empty_click()
        return n

    geo = {}

    def refresh():
        t = S.tree()
        n1, n2 = node(f".clip.{c1}", t), node(f".clip.{c2}", t)
        geo["b1"], geo["b2"] = n1["bounds"], n2["bounds"]
        geo["per_q"] = geo["b1"][2] / 8.0
        geo["x0"] = geo["b1"][0]
        geo["h"] = geo["b1"][3]
        geo["y_title"] = {t1: geo["b1"][1] + 5, t2: geo["b2"][1] + 5, t3: geo["b2"][1] + 5 + (geo["b2"][1] - geo["b1"][1])}
        geo["y_body"] = {t1: geo["b1"][1] + geo["h"] * 0.7, t2: geo["b2"][1] + geo["h"] * 0.7}

    def bx(beat):
        return geo["x0"] + beat * geo["per_q"] + 0.5

    def cmd_click(x, y):
        m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y}, "modifiers": {"cmd": True}, "steps": 1})

    def empty_click():
        m.call("ui_click", x=bx(20), y=geo["y_title"][t3] + 3 * geo["h"])

    time.sleep(0.3)
    b = node(f".clip.{c1}")["bounds"]
    m.call("ui_click", x=b[0] + b[2] / 2, y=b[1] + b[3] * 4 + 200)  # empty space: focus the arrangement
    m.call("ui_key", key="w")
    time.sleep(0.3)
    refresh()
    arr = node("arrangement") or {"bounds": [0, 0, 1440, 900]}
    right = arr["bounds"][0] + arr["bounds"][2]
    for _ in range(6):  # zoom out (-) until beat 24 is on screen
        if bx(24) < right - 20:
            break
        m.call("ui_key", key="-")
        time.sleep(0.2)
        refresh()
    S.data["geo"] = dict(geo, y_title={str(k): v for k, v in geo["y_title"].items()}, y_body={str(k): v for k, v in geo["y_body"].items()})
    S.shot("song")
    base = render("00-before")

    # ------------------------------------------------------------ 1. ⌥-drag one clip onto another track
    tb = Timer("B: ⌥-drag the Drums clip onto Perc at beat 8")
    frm = {"x": bx(0.5), "y": geo["y_title"][t1]}
    to = {"x": bx(8.5), "y": geo["y_title"][t3]}
    m.call("ui_drag", **{"from": frm, "to": to, "modifiers": {"alt": True}, "hold": True})
    tr = m.call("ui_get_tree")
    cur = (tr.get("pointer") or {}).get("cursor")
    dn = next((n for n in tr["nodes"] if n["id"] == "arrangement.drag"), None)
    S.check("one clip", "drag.copy_cursor", cur == "copy", f"cursor while ⌥-dragging: {cur}")
    S.check("one clip", "drag.state", dn is not None and (dn.get("value") or {}).get("copy") is True and (dn.get("value") or {}).get("delta") == 8 * Q, f"arrangement.drag: {dn and dn.get('value')}")
    S.check("one clip", "drag.nothing_yet", len(clips(t3)) == 0 and len(clips(t1)) == 1, "nothing changes before the release")
    S.shot("alt-drag-in-progress")
    empty_click()  # a held gesture ends without a release: nothing applied
    S.check("one clip", "drag.held_not_applied", len(clips(t3)) == 0, "the held drag (screenshot) changed nothing")
    m.call("ui_drag", **{"from": frm, "to": to, "modifiers": {"alt": True}})
    tb.step("⌥-drag Drums by its title bar onto Perc, beat 8")
    tb.stop()
    time.sleep(0.3)
    c3 = clips(t3)
    S.check("one clip", "copy.landed", len(c3) == 1 and c3[0]["start"] == 8 * Q and c3[0]["length"] == 8 * Q and c3[0]["media"] == media["drums"], f"Perc clips (start, length in beats): {[(c['start'] / Q, c['length'] / Q) for c in c3]}")
    S.check("one clip", "copy.original_stays", [(c["id"], c["start"]) for c in clips(t1)] == [(c1, 0)], f"Drums clips: {[(c['id'], c['start'] / Q) for c in clips(t1)]}")
    lab = head_label()
    S.check("one clip", "history.step_named", lab == "duplicate_clips", f"history head label {lab!r} (the History panel shows \"Duplicate clips\")")
    sel = (S.tree().get("arrangement.selection") or {}).get("value") or {}
    S.check("one clip", "copy.selected", sel.get("start") == 8 * Q and t3 in sel.get("tracks", []), f"selection after the drop: {sel.get('start', 0) / Q:g}..{sel.get('end', 0) / Q:g} beats on {sel.get('tracks')}")
    S.shot("alt-drag-dropped")
    xb = render("01-alt-drag")
    cc = corr(seg(xb, 8, 16), src["drums"])
    S.check("one clip", "render.copy_plays_same", cc > 0.999, f"render beats 8..16 vs the Drums sample: correlation {cc:.5f}")
    S.check("one clip", "render.original_unchanged", diff_db(seg(xb, 0, 8), seg(base, 0, 8)) < -100, f"beats 0..8 vs before: {fmt_db(diff_db(seg(xb, 0, 8), seg(base, 0, 8)))} dBFS")
    m.call("project_undo")
    time.sleep(0.2)
    S.check("one clip", "undo.one_step", not clips(t3) and pristine(), "one ⌘Z takes the copy away")
    reset()
    # A: the old way, same result
    ta = Timer("A: click Drums, ⌘C, click Perc at beat 8, ⌘V")
    refresh()
    m.call("ui_click", x=bx(0.5), y=geo["y_title"][t1])
    ta.step("click the Drums clip")
    m.call("ui_key", key="c", cmd=True)
    ta.step("⌘C")
    m.call("ui_click", x=bx(8.1), y=geo["y_title"][t3] + geo["h"] * 0.5)
    ta.step("click Perc at beat 8")
    m.call("ui_key", key="v", cmd=True)
    ta.step("⌘V")
    ta.stop()
    time.sleep(0.3)
    xa = render("01-copy-paste")
    same = diff_db(xa, xb)
    S.check("one clip", "ab.same_render", same < -100, f"⌘C/⌘V render vs ⌥-drag render: {fmt_db(same)} dBFS")
    S.ab("Put a copy of the Drums clip on Perc at beat 8", ta.as_dict(same < -100), tb.as_dict(len(c3) == 1),
         "B: one gesture instead of four (and no clipboard used); the renders are identical.", {"render difference": f"{fmt_db(same)} dBFS"})
    reset()

    # ------------------------------------------------------------ 2. ⌥ changed during the drag
    refresh()
    m.call("ui_drag", **{"from": {"x": bx(0.5), "y": geo["y_title"][t1]}, "to": {"x": bx(12.5), "y": geo["y_title"][t1]}, "via": [{"x": bx(6.5), "y": geo["y_title"][t1]}], "end_modifiers": {"alt": True}})
    time.sleep(0.3)
    cl = [(c["start"] / Q, c["length"] / Q) for c in clips(t1)]
    S.check("switch", "plain_then_alt.copies", cl == [(0, 8), (12, 8)], f"plain drag, ⌥ pressed on the way: Drums clips {cl}")
    lab = head_label()
    m.call("project_undo")
    time.sleep(0.2)
    S.check("switch", "plain_then_alt.one_step", pristine(), f"one ⌘Z restores the song (head was {lab!r})")
    reset()
    refresh()
    m.call("ui_drag", **{"from": {"x": bx(0.5), "y": geo["y_title"][t1]}, "to": {"x": bx(12.5), "y": geo["y_title"][t1]}, "via": [{"x": bx(6.5), "y": geo["y_title"][t1]}], "modifiers": {"alt": True}, "end_modifiers": {}})
    time.sleep(0.3)
    cl = [(c["start"] / Q, c["length"] / Q) for c in clips(t1)]
    S.check("switch", "alt_then_plain.moves", cl == [(12, 8)], f"⌥-drag, ⌥ let go before the release: Drums clips {cl}")
    S.shot("alt-released-moved")
    reset()

    # ------------------------------------------------------------ 3. two selected clips
    refresh()
    cmd_click(bx(0.5), geo["y_title"][t1])
    cmd_click(bx(0.5), geo["y_title"][t2])
    m.call("ui_drag", **{"from": {"x": bx(0.5), "y": geo["y_title"][t1]}, "to": {"x": bx(12.5), "y": geo["y_title"][t2]}, "modifiers": {"alt": True}, "hold": True})
    S.shot("two-clips-alt-drag")
    empty_click()
    cmd_click(bx(0.5), geo["y_title"][t1])
    cmd_click(bx(0.5), geo["y_title"][t2])
    m.call("ui_drag", **{"from": {"x": bx(0.5), "y": geo["y_title"][t1]}, "to": {"x": bx(12.5), "y": geo["y_title"][t2]}, "modifiers": {"alt": True}})
    time.sleep(0.3)
    p2, p3 = [(c["start"] / Q, c["media"]) for c in clips(t2)], [(c["start"] / Q, c["media"]) for c in clips(t3)]
    S.check("two clips", "copies.one_row_down", (12, media["drums"]) in p2 and (12, media["bass"]) in p3 and len(clips(t1)) == 1, f"Bass {p2}, Perc {p3} (start beats, media)")
    S.check("two clips", "history.named", head_label() == "duplicate_clips", f"head {head_label()!r}")
    S.shot("two-clips-dropped")
    reset()

    # ------------------------------------------------------------ 4. a time selection
    refresh()
    m.call("ui_drag", **{"from": {"x": bx(2.2), "y": geo["y_body"][t1]}, "to": {"x": bx(3.8), "y": geo["y_body"][t2]}})
    sel = (S.tree().get("arrangement.selection") or {}).get("value") or {}
    S.check("time selection", "range", (sel.get("start"), sel.get("end")) == (2 * Q, 4 * Q), f"selection {sel.get('start', 0) / Q:g}..{sel.get('end', 0) / Q:g} beats on {sel.get('tracks')}")
    m.call("ui_drag", **{"from": {"x": bx(3), "y": geo["y_body"][t1]}, "to": {"x": bx(13), "y": geo["y_body"][t1]}, "modifiers": {"alt": True}})
    time.sleep(0.3)
    a1, a2 = [(c["start"] / Q, c["length"] / Q) for c in clips(t1)], [(c["start"] / Q, c["length"] / Q) for c in clips(t2)]
    S.check("time selection", "copies.parts", (0, 8) in a1 and (12, 2) in a1 and (0, 8) in a2 and (12, 2) in a2, f"Drums {a1}, Bass {a2} (originals whole, copies 12..14)")
    xr = render("04-range-copy")
    S.check("time selection", "render.copy_sound", corr(seg(xr, 12, 14), seg(base, 2, 4)) > 0.999, f"beats 12..14 vs the original 2..4: correlation {corr(seg(xr, 12, 14), seg(base, 2, 4)):.5f}")
    S.shot("range-copied")
    m.call("project_undo")
    time.sleep(0.2)
    S.check("time selection", "undo.one_step", pristine(), "one ⌘Z")


if __name__ == "__main__":
    sys.exit(main())
